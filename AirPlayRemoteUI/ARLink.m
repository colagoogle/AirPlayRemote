//
//  ARLink.m
//  AirPlayRemoteUI
//

#import "ARLink.h"
#import "ARPrefs.h"
#import <UIKit/UIKit.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <unistd.h>
#import <arpa/inet.h>
#import <errno.h>
#import <string.h>

static NSString *const ARLinkErrorDomain = @"AirPlayRemoteLink";

/// 单行上限：日志一次 300 条大概 30~60KB，留够余量
static const NSUInteger kARLinkMaxBuf = 2 * 1024 * 1024;
static const NSTimeInterval kARLinkTimeout = 2.0;

@implementation ARLink {
    dispatch_queue_t _q;
    int _fd;
    NSMutableData *_buf;
    BOOL _handshaken;
}

+ (instancetype)shared {
    static ARLink *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [ARLink new]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        _q = dispatch_queue_create("com.cola.airplayremote.ui.link", DISPATCH_QUEUE_SERIAL);
        _fd = -1;
        _buf = [NSMutableData data];
        _handshaken = NO;
        [self reloadPort];
    }
    return self;
}

- (void)reloadPort {
    NSInteger p = [[ARPrefs shared] integerForKey:ARKeyPort];
    _port = (p >= 1024 && p <= 65535) ? (uint16_t)p : ARDefaultPort;
}

- (void)setPort:(uint16_t)port {
    if (port < 1024) return;
    dispatch_async(_q, ^{
        self->_port = port;
        [self closeLocked];
    });
}

- (void)reset {
    dispatch_async(_q, ^{ [self closeLocked]; });
}

#pragma mark - 内部（都在 _q 上）

- (void)closeLocked {
    if (_fd >= 0) {
        close(_fd);
        _fd = -1;
    }
    [_buf setLength:0];
    _handshaken = NO;
    [self publish:NO];
}

- (void)publish:(BOOL)connected {
    if (_connected == connected) return;
    _connected = connected;
    void (^cb)(BOOL) = self.onStateChange;
    if (cb) dispatch_async(dispatch_get_main_queue(), ^{ cb(connected); });
}

- (NSError *)error:(NSString *)msg {
    return [NSError errorWithDomain:ARLinkErrorDomain code:1
                           userInfo:@{NSLocalizedDescriptionKey: msg}];
}

- (BOOL)connectLocked:(NSError **)outErr {
    if (_fd >= 0) return YES;

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        if (outErr) *outErr = [self error:@"创建 socket 失败"];
        return NO;
    }

    // loopback 上端口没监听会立刻 ECONNREFUSED，不会像外网那样卡几十秒
    struct sockaddr_in a;
    memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET;
    a.sin_len = sizeof(a);
    a.sin_port = htons(_port);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    if (connect(fd, (struct sockaddr *)&a, sizeof(a)) < 0) {
        close(fd);
        if (outErr) *outErr = [self error:[NSString stringWithFormat:@"连不上 127.0.0.1:%u", _port]];
        [self publish:NO];
        return NO;
    }

    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    // Darwin 没有 MSG_NOSIGNAL，用 socket 选项挡住对端关闭后的 SIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

    struct timeval tv;
    tv.tv_sec = (time_t)kARLinkTimeout;
    tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    _fd = fd;
    [_buf setLength:0];
    _handshaken = NO;

    if (![self handshakeLocked:outErr]) {
        [self closeLocked];
        return NO;
    }
    return YES;
}

- (BOOL)handshakeLocked:(NSError **)outErr {
    /*
     * 告诉服务端"我是 UI，不是反控客户端"，别把我的连接算进 keepAwake。
     * 顺手报上屏幕像素尺寸 —— daemon 进程里 UIScreen 可能拿不到，
     * 没有尺寸就没法把车机传来的坐标归一化。
     */
    CGSize px = [UIScreen mainScreen].nativeBounds.size;
    if (px.width <= 0 || px.height <= 0) {
        CGFloat scale = [UIScreen mainScreen].scale > 0 ? [UIScreen mainScreen].scale : 2.0;
        px = CGSizeMake([UIScreen mainScreen].bounds.size.width * scale,
                        [UIScreen mainScreen].bounds.size.height * scale);
    }
    NSDictionary *hello = @{@"op": @"hello",
                            @"role": @"ui",
                            @"ver": @"1.1.0",
                            @"width": @((NSInteger)px.width),
                            @"height": @((NSInteger)px.height)};
    if (![self writeLocked:hello error:outErr]) return NO;
    (void)[self readLocked:NULL];   // 老版本插件不认识 hello，会回 unknown op，忽略即可

    NSString *token = [[ARPrefs shared] stringForKey:ARKeyToken];
    if (![token isKindOfClass:[NSString class]] || token.length == 0) {
        _handshaken = YES;
        return YES;
    }

    if (![self writeLocked:@{@"op": @"auth", @"token": token} error:outErr]) return NO;
    NSDictionary *r = [self readLocked:outErr];
    if (![r[@"ok"] boolValue]) {
        if (outErr) *outErr = [self error:@"认证失败，token 不对"];
        return NO;
    }
    _handshaken = YES;
    return YES;
}

- (BOOL)ensureLocked:(NSError **)outErr {
    if (_fd >= 0 && _handshaken) return YES;
    return [self connectLocked:outErr];
}

- (BOOL)writeLocked:(NSDictionary *)obj error:(NSError **)outErr {
    NSData *json = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
    if (!json) {
        if (outErr) *outErr = [self error:@"请求序列化失败"];
        return NO;
    }
    NSMutableData *out = [json mutableCopy];
    [out appendBytes:"\n" length:1];

    const uint8_t *p = out.bytes;
    NSUInteger left = out.length;
    while (left > 0) {
        ssize_t n = send(_fd, p, left, 0);
        if (n <= 0) {
            if (outErr) *outErr = [self error:@"写 socket 失败"];
            return NO;
        }
        p += n;
        left -= (NSUInteger)n;
    }
    return YES;
}

- (NSDictionary *)readLocked:(NSError **)outErr {
    NSData *nlData = [NSData dataWithBytes:"\n" length:1];
    while (true) {
        NSRange nl = [_buf rangeOfData:nlData options:0 range:NSMakeRange(0, _buf.length)];
        if (nl.location != NSNotFound) {
            NSData *line = [_buf subdataWithRange:NSMakeRange(0, nl.location)];
            [_buf replaceBytesInRange:NSMakeRange(0, nl.location + 1) withBytes:NULL length:0];
            if (line.length == 0) continue;
            id obj = [NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) return obj;
            if (outErr) *outErr = [self error:@"响应不是 JSON"];
            return nil;
        }

        uint8_t tmp[4096];
        ssize_t n = recv(_fd, tmp, sizeof(tmp), 0);
        if (n <= 0) {
            if (outErr) {
                *outErr = (n == 0 || errno != EAGAIN)
                    ? [self error:@"插件断开了连接"]
                    : [self error:@"插件没有响应"];
            }
            return nil;
        }
        [_buf appendBytes:tmp length:(NSUInteger)n];
        if (_buf.length > kARLinkMaxBuf) {
            if (outErr) *outErr = [self error:@"响应过大"];
            return nil;
        }
    }
}

#pragma mark - 对外

- (void)request:(NSDictionary *)req reply:(ARReplyBlock)reply {
    dispatch_async(_q, ^{
        NSError *err = nil;
        NSDictionary *resp = nil;
        if ([self ensureLocked:&err]) {
            if ([self writeLocked:req error:&err]) {
                resp = [self readLocked:&err];
            }
        }
        if (!resp) {
            // 超时 / 断线：这条连接不再可信，下条请求重连
            [self closeLocked];
        } else {
            [self publish:YES];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (reply) reply(resp, err);
        });
    });
}

@end
