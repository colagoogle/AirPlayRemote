//
//  ARBuiltin.m
//  AirPlayRemoteUI
//

#import "ARBuiltin.h"
#import "ARProtocol.h"
#import "ARServer.h"
#import "ARHID.h"
#import "ARPower.h"
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>
#import <string.h>

/// 相对越狱根目录的插件位置（rootful 的根就是 "/"）
static const char *kARDylibCandidates[] = {
    "Library/MobileSubstrate/DynamicLibraries/AirPlayRemote.dylib",
    NULL,
};

/// 和 ARMain.m 里的 kARMarkerPaths 保持一致，顺序也一样
static const char *kARMarkerPaths[] = {
    "/var/mobile/Library/Preferences/com.cola.airplayremote.loaded",
    "/tmp/com.cola.airplayremote.loaded",
    NULL,
};

/// 非阻塞 connect + 300ms 超时：loopback 上端口没监听会立刻 ECONNREFUSED
static BOOL __attribute__((unused)) ARProbePort(uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NO;

    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    struct sockaddr_in a;
    memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET;
    a.sin_len = sizeof(a);
    a.sin_port = htons(port);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    BOOL ok = NO;
    int r = connect(fd, (struct sockaddr *)&a, sizeof(a));
    if (r == 0) {
        ok = YES;
    } else if (errno == EINPROGRESS) {
        fd_set w;
        FD_ZERO(&w);
        FD_SET(fd, &w);
        struct timeval tv;
        tv.tv_sec = 0;
        tv.tv_usec = 300 * 1000;
        if (select(fd + 1, NULL, &w, NULL, &tv) > 0) {
            int soerr = 0;
            socklen_t l = sizeof(soerr);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &l) == 0 && soerr == 0) ok = YES;
        }
    }
    close(fd);
    return ok;
}

/**
 * 连上去发个 hello，从回包里抠出 source（daemon / springboard / app）。
 *
 * 光判断"端口通不通"不够：App 自己也会占端口。知道了 source 才能决定
 * 该不该让位 —— 独立服务在的话，App 这边的兜底必须闭嘴。
 */
static NSString *ARProbeSource(uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return nil;

    struct timeval tv;
    tv.tv_sec = 0;
    tv.tv_usec = 400 * 1000;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    struct sockaddr_in a;
    memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET;
    a.sin_len = sizeof(a);
    a.sin_port = htons(port);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    int r = connect(fd, (struct sockaddr *)&a, sizeof(a));
    if (r != 0) {
        if (errno != EINPROGRESS) { close(fd); return nil; }
        fd_set w;
        FD_ZERO(&w);
        FD_SET(fd, &w);
        struct timeval ct;
        ct.tv_sec = 0;
        ct.tv_usec = 400 * 1000;
        if (select(fd + 1, NULL, &w, NULL, &ct) <= 0) { close(fd); return nil; }
        int soerr = 0;
        socklen_t l = sizeof(soerr);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &l) != 0 || soerr != 0) {
            close(fd);
            return nil;
        }
    }

    // 读要用阻塞模式，否则 read 直接 EAGAIN
    fcntl(fd, F_SETFL, flags);

    const char *hello = "{\"op\":\"hello\",\"role\":\"probe\"}\n";
    ssize_t wn = write(fd, hello, strlen(hello));
    if (wn <= 0) { close(fd); return nil; }

    char buf[1024] = {0};
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0) return nil;

    NSString *line = [[NSString alloc] initWithBytes:buf
                                              length:(NSUInteger)n
                                            encoding:NSUTF8StringEncoding];
    if (!line) return nil;
    for (NSString *k in @[@"daemon", @"springboard", @"app"]) {
        NSString *needle = [NSString stringWithFormat:@"\"source\":\"%@\"", k];
        if ([line rangeOfString:needle].location != NSNotFound) return k;
    }
    return nil;
}

/**
 * App 进程内的兜底服务，默认关闭。
 *
 * 想临时调试（比如没有 daemon 时想看看端口通不通）可以打开：
 *   defaults write com.cola.airplayremote builtinServer -bool YES
 */
static BOOL ARBuiltinDebugEnabled(void) {
    NSNumber *n = [[NSUserDefaults standardUserDefaults] objectForKey:@"builtinServer"];
    return n ? n.boolValue : NO;
}

@implementation ARBuiltin {
    dispatch_queue_t _q;
    BOOL _running;
    /// 刚试过就别在 2 秒轮询里反复试
    NSTimeInterval _lastAttempt;
}

+ (instancetype)shared {
    static ARBuiltin *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [ARBuiltin new]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        _q = dispatch_queue_create("com.cola.airplayremote.builtin", DISPATCH_QUEUE_SERIAL);
        _running = NO;
        _lastAttempt = 0;
    }
    return self;
}

- (BOOL)running { return _running; }

- (void)reset {
    dispatch_async(_q, ^{ self->_lastAttempt = 0; });
}

+ (NSArray<NSString *> *)jailbreakRoots {
    NSMutableArray *roots = [NSMutableArray arrayWithObject:@"/var/jb"];

    /*
     * roothide 的 jbroot 是个随机目录。对没链 libroot 的进程（比如这个 App），
     * /var/jb 可能根本不可见，得直接去容器目录里找 .jbroot-xxx。
     */
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *apps = [fm contentsOfDirectoryAtPath:@"/var/containers/Bundle/Application" error:nil];
    for (NSString *n in apps) {
        if ([n hasPrefix:@".jbroot-"]) {
            [roots addObject:[@"/var/containers/Bundle/Application" stringByAppendingPathComponent:n]];
        }
    }
    return roots;
}

+ (NSString *)installedDylibPath {
    for (NSString *root in [self jailbreakRoots]) {
        for (int i = 0; kARDylibCandidates[i] != NULL; i++) {
            NSString *rel = [NSString stringWithUTF8String:kARDylibCandidates[i]];
            NSString *p = [root stringByAppendingPathComponent:rel];
            if (access(p.UTF8String, F_OK) == 0) return p;
        }
    }
    return nil;
}

+ (NSString *)loadedMarkerPath {
    for (int i = 0; kARMarkerPaths[i] != NULL; i++) {
        if (access(kARMarkerPaths[i], F_OK) == 0) {
            return [NSString stringWithUTF8String:kARMarkerPaths[i]];
        }
    }
    return nil;
}

+ (NSDictionary<NSString *,NSString *> *)loadedMarker {
    NSString *p = [self loadedMarkerPath];
    if (!p) return nil;
    NSString *raw = [NSString stringWithContentsOfFile:p
                                             encoding:NSUTF8StringEncoding
                                                error:nil];
    if (raw.length == 0) return nil;
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    NSArray *lines = [raw componentsSeparatedByCharactersInSet:
                      [NSCharacterSet newlineCharacterSet]];
    for (NSString *line in lines) {
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound || eq.location == 0) continue;
        NSString *k = [line substringToIndex:eq.location];
        NSString *v = [line substringFromIndex:eq.location + 1];
        d[k] = v;
    }
    d[@"path"] = p;
    // 文件在场但一个字段都解析不出来，也算脏数据
    return d.count > 1 ? d : nil;
}

/*
 * 兜底服务在自己进程里跑的时候，ARHID / ARPower 也得在这个进程初始化，
 * 否则 /info 会报 hidReady=NO、senderID=0、屏幕状态未知 —— 明明符号是好的，
 * 界面上却写着"IOKit 符号缺失"，反而把人带偏。
 *
 * 顺序要和 ARMain.m 一致：先 hooks，再 HID，最后起服务。
 * ARHID 内部 schedule 用的是 CFRunLoopGetMain()，所以这里不必切主线程
 * （切了反而在"主线程 -> _q -> 主线程"这种链路里容易自锁）。
 */
- (void)setupInjectorsIfNeeded {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [[ARPower shared] installHooks];
        if (![[ARHID shared] start]) {
            NSLog(@"[AirPlayRemoteUI] IOHID 符号缺失，触摸注入不可用（亮屏仍可用）");
        }
    });
}

- (void)ensureStarted:(void (^)(BOOL))completion {
    dispatch_async(_q, ^{
        /*
         * 默认不起兜底服务 —— 1.1.4 最重要的一条。
         *
         * 沙盒进程没有 HID entitlement，触摸注入必定失败；它唯一的作用是
         * "端口上有个东西能应答"，于是车机连上来、界面显示已连接，然后
         * 怎么点都没反应，比连不上更误导人。更糟的是它占着端口：
         * daemon 绑不上就会一直重试，而车机连的正是那个端口 ——
         * 这个死循环已经踩了三轮。
         *
         * 现在端口完全归 daemon 独占。daemon 没跑，控制页就显示未连接，
         * 诊断页会直说原因。
         */
        if (!ARBuiltinDebugEnabled()) {
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
            return;
        }

        if (self->_running) {
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(YES); });
            return;
        }

        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if (now - self->_lastAttempt < 10.0) {
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
            return;
        }
        self->_lastAttempt = now;

        uint16_t port = [[ARServer shared] port];

        // daemon 只有一个端口，就是配置里那个。它在的话这边就不该抢
        // —— 沙盒里发不出 HID 事件，抢到也没用。
        NSString *who = ARProbeSource(port);
        if (who) {
            NSLog(@"[AirPlayRemoteUI] 已有服务在监听（source=%@），兜底不启动", who);
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
            return;
        }

        // 本进程要自己提供服务了，先把注入通道和 hooks 在这个进程里建起来
        [self setupInjectorsIfNeeded];

        BOOL ok = [[ARServer shared] start];
        NSLog(@"[AirPlayRemoteUI] 兜底服务启动 %@（端口 %u）", ok ? @"成功" : @"失败", port);
        self->_running = ok;
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(ok); });
    });
}

- (void)restart:(void (^)(BOOL))completion {
    dispatch_async(_q, ^{
        if (self->_running) {
            [[ARServer shared] stop];
            self->_running = NO;
            // 让内核把端口彻底收回去，否则紧接着 bind 可能撞 TIME_WAIT
            usleep(300 * 1000);
        }
        self->_lastAttempt = 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self ensureStarted:completion];
        });
    });
}

@end
