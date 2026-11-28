//
//  ARServer.m
//  AirPlayRemote
//
//  ── 协议（每行一个 JSON，UTF-8，\n 结尾）──────────────────────────────
//
//  请求                              说明
//  {"op":"info"}                     能力 + 屏幕状态 + senderID 是否就绪
//  {"op":"ping"}                     心跳
//  {"op":"auth","token":"..."}       配置了 token 时先认证
//  {"op":"touch","x":585,"y":300,
//   "phase":"down","id":0}           单帧触摸，phase = down/move/up/cancel
//  {"op":"tap","x":585,"y":1200,
//   "ms":60}                         点击
//  {"op":"swipe","x1":100,"y1":2000,
//   "x2":900,"y2":2000,"ms":300}     线性滑动
//  {"op":"gesture","points":
//   [[0,585,2400],[80,585,2200],
//    [300,585,1400],[380,585,1400]]}  编排轨迹：每点 [相对毫秒, x, y, (手指号)]
//  {"op":"wake"} / {"op":"wake",
//   "force":true}                    点亮屏幕
//  {"op":"screen"}                   只查屏幕状态
//  {"op":"keepawake","on":true}      手动开关"不自动锁屏"
//  {"op":"release"}                  松开所有还按着的手指
//
//  ── 手机 App 用（1.0.1 起）──────────────────────────────────────────
//  {"op":"config"}                   读全部可配置项
//  {"op":"set","key":"touchEnabled",
//   "value":true}                    改配置并持久化；key =
//                                    touchEnabled / autoKeepAwake / port / token
//  {"op":"log","since":0,"limit":200} 增量拉日志（seq 严格递增，环形 600 条）
//  {"op":"logclear"}                 清空日志缓冲（seq 不清零，拿返回的 last 当新游标）
//
//  响应统一带 ok 字段，失败时带 err。
//  所有 x / y 都按 iPhone 物理像素（iPhone 12 = 1170x2532），插件内部归一化。
//

#import "ARServer.h"
#import "ARVersion.h"
#import "ARLog.h"
#import "ARHID.h"
#import "ARPower.h"
#import "ARPrefs.h"
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <unistd.h>
#import <arpa/inet.h>
#import <string.h>
#import <errno.h>
#import <fcntl.h>

static const size_t kMaxLine = 64 * 1024;

#pragma mark -

@interface ARClient : NSObject
@property (nonatomic) int fd;
@property (nonatomic, strong) dispatch_source_t source;
@property (nonatomic, strong) NSMutableData *buf;
@property (nonatomic) BOOL authed;
/// 是手机上的 UI 客户端：只读状态、改设置，不算"反控在线"，不参与 keepAwake 判定
@property (nonatomic) BOOL isUI;
@end

@implementation ARClient
@end

#pragma mark -

@interface ARServer ()
/*
 * 监听用的 fd / source 数组。
 *
 * 正常只会有 1 个（一个端口一个 socket）。用数组是因为 startOnPorts:
 * 允许一次绑多个，留着不碍事，也方便 --port 之外将来临时加。
 */
@property (nonatomic, strong) NSMutableArray<NSNumber *> *listenFds;
@property (nonatomic, strong) NSMutableArray<dispatch_source_t> *listenSources;
@property (nonatomic, strong) dispatch_queue_t netQueue;
@property (nonatomic, strong) dispatch_queue_t gestureQueue;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, ARClient *> *clients;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *closedFds;
@property (nonatomic) uint64_t gestureToken;
@property (nonatomic, copy) NSString *token;
@property (nonatomic) BOOL autoKeepAwake;
/// 触摸注入总开关（手机 App 上可以一键关掉，方便排查"到底是不是插件在动屏幕"）
@property (nonatomic) BOOL touchEnabled;
@property (nonatomic) BOOL running;
@property (nonatomic) uint16_t port;
@end

@implementation ARServer

+ (instancetype)shared {
    static ARServer *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [ARServer new]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        _netQueue = dispatch_queue_create("com.cola.airplayremote.net", DISPATCH_QUEUE_SERIAL);
        _gestureQueue = dispatch_queue_create("com.cola.airplayremote.gesture", DISPATCH_QUEUE_SERIAL);
        _clients = [NSMutableDictionary dictionary];
        _closedFds = [NSMutableSet set];
        _listenFds = [NSMutableArray array];
        _listenSources = [NSMutableArray array];
        [self loadConfig];
    }
    return self;
}

- (void)loadConfig {
    ARPrefs *d = [ARPrefs shared];
    NSInteger p = [d integerForKey:@"port"];
    _port = (p >= 1024 && p <= 65535) ? (uint16_t)p : 6100;
    NSString *t = [d stringForKey:@"token"];
    _token = [t isKindOfClass:[NSString class]] ? t : @"";
    // 默认开启：反控一连接就不让手机自动锁屏
    if ([d objectForKey:@"autoKeepAwake"] == nil) _autoKeepAwake = YES;
    else _autoKeepAwake = [d boolForKey:@"autoKeepAwake"];
    // 默认开启触摸；关掉后所有 touch / tap / swipe / gesture 都直接拒绝
    if ([d objectForKey:@"touchEnabled"] == nil) _touchEnabled = YES;
    else _touchEnabled = [d boolForKey:@"touchEnabled"];
}

- (BOOL)running { return _running; }
- (uint16_t)port { return _port; }
- (NSInteger)clientCount { return _clients.count; }

#pragma mark - 监听

- (BOOL)start {
    return [self startOnPorts:@[@(_port)]];
}

- (void)overridePort:(uint16_t)p {
    _port = p;
}

/// 绑一个端口。成功返回 YES，并把 fd 和 source 收进数组。
- (BOOL)bindPort:(uint16_t)p {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        ARLogI(@"socket() 失败：%s", strerror(errno));
        return NO;
    }

    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

    /*
     * 监听 socket 必须是非阻塞的。
     * acceptPending 是个 while 循环，阻塞 socket 上第二轮 accept 会把整个
     * netQueue 卡死 —— 之后所有 readClient 都排在这个队列后面，客户端连得上、
     * 却永远等不到回包（App 上就显示"插件没有响应"）。
     */
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_len = sizeof(addr);
    addr.sin_port = htons(p);
    addr.sin_addr.s_addr = htonl(INADDR_ANY);

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        ARLogI(@"bind %u 失败：%s", p, strerror(errno));
        close(fd);
        return NO;
    }
    if (listen(fd, 8) < 0) {
        ARLogI(@"listen %u 失败：%s", p, strerror(errno));
        close(fd);
        return NO;
    }

    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,
                                                   (uintptr_t)fd, 0, _netQueue);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(src, ^{
        [weakSelf acceptPendingOn:fd];
    });
    dispatch_source_set_cancel_handler(src, ^{
        close(fd);
    });
    dispatch_resume(src);

    [_listenFds addObject:@(fd)];
    [_listenSources addObject:src];
    ARLogI(@"监听 0.0.0.0:%u 已启动（v%@）", p, AR_VERSION);
    return YES;
}

/// 按顺序尝试每个端口，至少成功一个就算起来
- (BOOL)startOnPorts:(NSArray<NSNumber *> *)ports {
    if (_running) return YES;

    BOOL any = NO;
    for (NSNumber *n in ports) {
        uint16_t p = (uint16_t)n.unsignedShortValue;
        if ([self bindPort:p]) any = YES;
    }

    if (!any) return NO;
    _running = YES;
    return YES;
}

- (void)stop {
    if (!_running) return;
    _running = NO;

    for (NSNumber *key in _clients.allKeys) {
        [self closeClient:_clients[key]];
    }
    [_clients removeAllObjects];

    for (dispatch_source_t src in _listenSources) {
        dispatch_source_cancel(src);
    }
    [_listenSources removeAllObjects];
    [_listenFds removeAllObjects];
    [[ARPower shared] setKeepAwake:NO];
    ARLogI(@"监听已停止");
}

#pragma mark - 连接

- (void)acceptPendingOn:(int)listenFd {
    while (_running) {
        struct sockaddr_in peer;
        socklen_t len = sizeof(peer);
        int fd = accept(listenFd, (struct sockaddr *)&peer, &len);
        if (fd < 0) break;

        int one = 1;
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));

        char ip[INET_ADDRSTRLEN] = {0};
        inet_ntop(AF_INET, &peer.sin_addr, ip, sizeof(ip));
        ARLogI(@"客户端接入：%s:%u", ip, ntohs(peer.sin_port));

        ARClient *c = [ARClient new];
        c.fd = fd;
        c.buf = [NSMutableData data];
        c.authed = (_token.length == 0);

        dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,
                                                       (uintptr_t)fd, 0, _netQueue);
        c.source = src;
        _clients[@(fd)] = c;

        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(src, ^{
            [weakSelf readClient:c];
        });
        dispatch_source_set_cancel_handler(src, ^{
            close(fd);
        });
        dispatch_resume(src);

        [self updateKeepAwake];
    }
}

- (void)closeClient:(ARClient *)c {
    if (!c) return;
    if (c.source) {
        dispatch_source_cancel(c.source);
        c.source = nil;
    }
    [_clients removeObjectForKey:@(c.fd)];
    ARLogI(@"客户端断开：fd %d（剩 %lu）",
          c.fd, (unsigned long)_clients.count);
    [self updateKeepAwake];
}

/// 有反控客户端在线 -> 不自动锁屏；全掉光 -> 恢复系统行为。
/// 手机 App 自己那条连接不算 —— 否则车机断了 App 还开着，手机就一直不锁屏。
- (void)updateKeepAwake {
    if (!_autoKeepAwake) return;
    NSInteger ctrl = 0;
    for (ARClient *c in _clients.allValues) {
        if (!c.isUI) ctrl++;
    }
    BOOL want = (ctrl > 0);
    if ([[ARPower shared] keepAwake] != want) {
        [[ARPower shared] setKeepAwake:want];
    }
}

- (void)readClient:(ARClient *)c {
    uint8_t tmp[4096];
    ssize_t n = recv(c.fd, tmp, sizeof(tmp), 0);
    if (n <= 0) {
        [self closeClient:c];
        return;
    }
    [c.buf appendBytes:tmp length:(NSUInteger)n];

    while (true) {
        NSRange nl = [c.buf rangeOfData:[NSData dataWithBytes:"\n" length:1]
                                 options:0 range:NSMakeRange(0, c.buf.length)];
        if (nl.location == NSNotFound) {
            if (c.buf.length > kMaxLine) {
                ARLogI(@"单行超长，断开该连接");
                [self closeClient:c];
            }
            return;
        }
        NSData *line = [c.buf subdataWithRange:NSMakeRange(0, nl.location)];
        [c.buf replaceBytesInRange:NSMakeRange(0, nl.location + 1) withBytes:NULL length:0];

        if (line.length == 0) continue;
        [self handleLine:line client:c];
    }
}

- (void)send:(NSDictionary *)obj to:(ARClient *)c {
    if (!c || c.fd < 0) return;
    NSError *err = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:0 error:&err];
    if (!data) return;
    NSMutableData *out = [data mutableCopy];
    [out appendBytes:"\n" length:1];
    // MSG_NOSIGNAL：对端已经关掉时不要给 SpringBoard 发 SIGPIPE
    send(c.fd, out.bytes, out.length, MSG_NOSIGNAL);
}

- (void)fail:(NSString *)reason op:(NSString *)op to:(ARClient *)c {
    [self send:@{@"ok": @NO, @"op": op ?: @"", @"err": reason ?: @"error"} to:c];
}

#pragma mark - 指令分发

- (void)handleLine:(NSData *)line client:(ARClient *)c {
    NSError *err = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:line options:0 error:&err];
    if (![obj isKindOfClass:[NSDictionary class]]) {
        [self fail:@"bad json" op:@"" to:c];
        return;
    }
    NSDictionary *req = obj;
    NSString *op = req[@"op"];
    if (![op isKindOfClass:[NSString class]]) {
        [self fail:@"missing op" op:@"" to:c];
        return;
    }

    if ([op isEqualToString:@"hello"]) {
        NSString *role = req[@"role"];
        c.isUI = [role isKindOfClass:[NSString class]] && [role isEqualToString:@"ui"];

        /*
         * 客户端顺手把屏幕像素尺寸报上来。
         * daemon 进程里 UIScreen 常常是空的，归一化坐标算不对就整体偏移，
         * 有了这个值就不用赌 UIScreen 能不能用。
         */
        CGFloat sw = [req[@"width"] doubleValue];
        CGFloat sh = [req[@"height"] doubleValue];
        if (sw > 0 && sh > 0 && [ARHID screenOverride].width <= 0) {
            [ARHID setScreenOverride:CGSizeMake(sw, sh)];
            ARPrefs *prefs = [ARPrefs shared];
            [prefs setInteger:(NSInteger)sw forKey:@"screenW"];
            [prefs setInteger:(NSInteger)sh forKey:@"screenH"];
            ARLogI(@"屏幕尺寸由客户端上报：%.0fx%.0f", sw, sh);
        }

        [self updateKeepAwake];
        [self send:@{@"ok": @YES, @"op": op, @"ver": AR_VERSION,
                     @"source": [self serviceSource],
                     @"role": (c.isUI ? @"ui" : @"control")} to:c];
        return;
    }

    if ([op isEqualToString:@"auth"]) {
        NSString *t = req[@"token"];
        if (![t isKindOfClass:[NSString class]]) { [self fail:@"bad token" op:op to:c]; return; }
        c.authed = (_token.length == 0) || [t isEqualToString:_token];
        [self send:@{@"ok": @(c.authed), @"op": op} to:c];
        return;
    }

    if (!c.authed) {
        [self fail:@"auth required" op:op to:c];
        return;
    }

    if ([op isEqualToString:@"ping"]) {
        [self send:@{@"ok": @YES, @"op": op, @"t": @([[NSDate date] timeIntervalSince1970] * 1000)} to:c];
        return;
    }

    if ([op isEqualToString:@"info"]) {
        [self send:[self infoPayload] to:c];
        return;
    }

    if ([op isEqualToString:@"screen"]) {
        NSMutableDictionary *r = [@{@"ok": @YES, @"op": op} mutableCopy];
        [r addEntriesFromDictionary:[self screenPayload]];
        [self send:r to:c];
        return;
    }

    if ([op isEqualToString:@"config"]) {
        NSMutableDictionary *r = [@{@"ok": @YES, @"op": op} mutableCopy];
        [r addEntriesFromDictionary:[self configPayload]];
        [self send:r to:c];
        return;
    }

    if ([op isEqualToString:@"set"]) {
        NSString *key = req[@"key"];
        if (![key isKindOfClass:[NSString class]]) {
            [self fail:@"missing key" op:op to:c];
            return;
        }
        NSDictionary *res = [self applyConfig:key value:req[@"value"]];
        NSMutableDictionary *r = [@{@"op": op} mutableCopy];
        [r addEntriesFromDictionary:res];
        [r addEntriesFromDictionary:[self configPayload]];
        [self send:r to:c];
        return;
    }

    if ([op isEqualToString:@"log"]) {
        uint64_t since = [req[@"since"] respondsToSelector:@selector(unsignedLongLongValue)]
            ? [req[@"since"] unsignedLongLongValue] : 0;
        NSUInteger limit = req[@"limit"] ? [req[@"limit"] unsignedIntegerValue] : 200;
        NSArray<ARLogEntry *> *list = ARLogSince(since, limit);
        NSMutableArray *arr = [NSMutableArray arrayWithCapacity:list.count];
        for (ARLogEntry *e in list) [arr addObject:[e dictionary]];
        [self send:@{@"ok": @YES, @"op": op,
                     @"last": @(ARLogLatestSeq()),
                     @"count": @(ARLogCount()),
                     @"entries": arr} to:c];
        return;
    }

    if ([op isEqualToString:@"logclear"]) {
        ARLogClearBuffer();
        [self send:@{@"ok": @YES, @"op": op, @"last": @(ARLogLatestSeq())} to:c];
        return;
    }

    if ([op isEqualToString:@"wake"]) {
        BOOL force = [req[@"force"] boolValue];
        BOOL ok = force ? [[ARPower shared] forceWake] : [[ARPower shared] wake];
        NSMutableDictionary *r = [@{@"ok": @(ok), @"op": op} mutableCopy];
        [r addEntriesFromDictionary:[self screenPayload]];
        [self send:r to:c];
        return;
    }

    if ([op isEqualToString:@"keepawake"]) {
        BOOL on = [req[@"on"] boolValue];
        _autoKeepAwake = on;   // 手动指令同时改掉自动策略，避免被连接数覆盖
        [[ARPower shared] setKeepAwake:on];
        [self send:@{@"ok": @YES, @"op": op, @"keepAwake": @(on)} to:c];
        return;
    }

    if ([op isEqualToString:@"release"]) {
        [[ARHID shared] releaseAll];
        [self send:@{@"ok": @YES, @"op": op} to:c];
        return;
    }

    /*
     * 自测点屏：点一下屏幕正中心，不经过车机。
     *
     * 这是分诊"点不动"最快的一步：
     *   ok=1 且屏幕有反应  → HID 注入是好的，问题在车机到手机这条链路上
     *   ok=0                → 注入本身不行（没 senderID / 没权限 / 符号缺失）
     * App 诊断页有按钮直接发这个，不用连电脑、不用连车机。
     */
    if ([op isEqualToString:@"selftouch"]) {
        ARHID *hid = [ARHID shared];
        CGSize s = [hid screenPixels];
        double x = s.width / 2.0;
        double y = s.height / 2.0;
        BOOL down = [hid touch:0 phase:ARTouchPhaseDown x:x y:y];
        usleep(60 * 1000);
        BOOL up = [hid touch:0 phase:ARTouchPhaseUp x:x y:y];

        [self send:@{@"ok": @(down && up),
                     @"op": op,
                     @"down": @(down),
                     @"up": @(up),
                     @"x": @((int)x),
                     @"y": @((int)y),
                     @"hid": @(hid.ready),
                     @"senderID": @(hid.senderID),
                     @"touchEnabled": @(_touchEnabled)} to:c];
        ARLogI(@"自测点屏 (%.0f,%.0f) down=%d up=%d senderID=%llu",
               x, y, down, up, (unsigned long long)hid.senderID);
        return;
    }

    /// 自测电源键：锁屏状态下能亮屏才算真的通了
    if ([op isEqualToString:@"selfkey"]) {
        BOOL ok = [[ARHID shared] sendPowerKey];
        [self send:@{@"ok": @(ok), @"op": op,
                     @"senderID": @([[ARHID shared] senderID])} to:c];
        ARLogI(@"自测电源键 ok=%d", ok);
        return;
    }

    if ([op isEqualToString:@"touch"]) {
        [self handleTouch:req client:c];
        return;
    }

    if ([op isEqualToString:@"tap"]) {
        double x = [req[@"x"] doubleValue], y = [req[@"y"] doubleValue];
        double ms = req[@"ms"] ? [req[@"ms"] doubleValue] : 60.0;
        ms = MAX(20.0, MIN(2000.0, ms));
        uint32_t fid = req[@"id"] ? [req[@"id"] unsignedIntValue] : 0;
        NSArray *pts = @[@[@0, @(x), @(y), @(fid)],
                         @[@(ms), @(x), @(y), @(fid)]];
        [self runGesture:pts];
        [self send:@{@"ok": @YES, @"op": op, @"ms": @(ms)} to:c];
        return;
    }

    if ([op isEqualToString:@"swipe"]) {
        [self handleSwipe:req client:c];
        return;
    }

    if ([op isEqualToString:@"gesture"]) {
        [self handleGesture:req client:c];
        return;
    }

    [self fail:[NSString stringWithFormat:@"unknown op %@", op] op:op to:c];
}

#pragma mark - 触摸

- (BOOL)checkTouchReady:(ARClient *)c op:(NSString *)op {
    if (!_touchEnabled) {
        ARLogI(@"拒绝 %@：设置里关了触摸注入", op);
        [self fail:@"touch disabled in settings" op:op to:c];
        return NO;
    }
    ARHID *hid = [ARHID shared];
    if (!hid.ready) {
        ARLogI(@"拒绝 %@：IOKit 符号缺失", op);
        [self fail:@"hid not ready (IOKit symbols missing)" op:op to:c];
        return NO;
    }
    if (!hid.hasSenderID) {
        ARLogI(@"拒绝 %@：还没抓到 senderID", op);
        [self fail:@"senderID not captured yet - touch the iPhone screen once" op:op to:c];
        return NO;
    }
    return YES;
}

- (void)handleTouch:(NSDictionary *)req client:(ARClient *)c {
    if (![self checkTouchReady:c op:@"touch"]) return;

    NSString *phase = req[@"phase"];
    double x = [req[@"x"] doubleValue];
    double y = [req[@"y"] doubleValue];
    uint32_t fid = req[@"id"] ? [req[@"id"] unsignedIntValue] : 0;

    ARTouchPhase p;
    if ([phase isEqualToString:@"down"]) p = ARTouchPhaseDown;
    else if ([phase isEqualToString:@"move"]) p = ARTouchPhaseMove;
    else if ([phase isEqualToString:@"up"]) p = ARTouchPhaseUp;
    else if ([phase isEqualToString:@"cancel"]) p = ARTouchPhaseCancel;
    else { [self fail:@"phase must be down/move/up/cancel" op:@"touch" to:c]; return; }

    BOOL ok = [[ARHID shared] touch:fid phase:p x:x y:y];
    [self send:@{@"ok": @(ok), @"op": @"touch", @"phase": phase ?: @""} to:c];

    /*
     * 触摸日志：头 20 个全记，之后每 100 个一条。
     * 以前"点不动"完全没有日志可查，只能靠猜是车机没发、还是 HID 拒了。
     */
    static NSUInteger sTouchCount = 0;
    sTouchCount++;
    if (sTouchCount <= 20 || sTouchCount % 100 == 0) {
        ARLogI(@"触摸 #%lu %@ (%.0f,%.0f) ok=%d",
               (unsigned long)sTouchCount, phase ?: @"?", x, y, ok);
    }
}

- (void)handleSwipe:(NSDictionary *)req client:(ARClient *)c {
    if (![self checkTouchReady:c op:@"swipe"]) return;

    double x1 = [req[@"x1"] doubleValue], y1 = [req[@"y1"] doubleValue];
    double x2 = [req[@"x2"] doubleValue], y2 = [req[@"y2"] doubleValue];
    double ms = req[@"ms"] ? [req[@"ms"] doubleValue] : 300.0;
    ms = MAX(50.0, MIN(5000.0, ms));
    uint32_t fid = req[@"id"] ? [req[@"id"] unsignedIntValue] : 0;

    // 按距离决定插值步数：短滑 8 步够，长滑多给几帧更像手
    double dist = hypot(x2 - x1, y2 - y1);
    int steps = (int)MAX(8.0, MIN(40.0, dist / 40.0));

    NSMutableArray *pts = [NSMutableArray arrayWithCapacity:steps + 1];
    for (int i = 0; i <= steps; i++) {
        double k = (double)i / steps;
        double t = ms * k;
        double x = x1 + (x2 - x1) * k;
        double y = y1 + (y2 - y1) * k;
        [pts addObject:@[@(t), @(x), @(y), @(fid)]];
    }
    [self runGesture:pts];
    [self send:@{@"ok": @YES, @"op": @"swipe", @"steps": @(steps), @"ms": @(ms)} to:c];
}

- (void)handleGesture:(NSDictionary *)req client:(ARClient *)c {
    if (![self checkTouchReady:c op:@"gesture"]) return;

    NSArray *raw = req[@"points"];
    if (![raw isKindOfClass:[NSArray class]] || raw.count < 2) {
        [self fail:@"points must have >= 2 entries" op:@"gesture" to:c];
        return;
    }

    NSMutableArray *pts = [NSMutableArray arrayWithCapacity:raw.count];
    for (id item in raw) {
        if (![item isKindOfClass:[NSArray class]] || [(NSArray *)item count] < 3) {
            [self fail:@"each point must be [t,x,y] or [t,x,y,id]" op:@"gesture" to:c];
            return;
        }
        NSArray *a = item;
        NSMutableArray *p = [@[a[0], a[1], a[2]] mutableCopy];
        [p addObject:(a.count > 3 ? a[3] : @0)];
        [pts addObject:p];
    }

    [self runGesture:pts];
    [self send:@{@"ok": @YES, @"op": @"gesture", @"points": @(pts.count)} to:c];
}

/// 按时间轴把轨迹打出去。新轨迹进来会按键自增把旧的顶掉。
- (void)runGesture:(NSArray<NSArray *> *)pts {
    uint64_t token;
    @synchronized (self) {
        token = ++_gestureToken;
    }

    __weak typeof(self) weakSelf = self;
    dispatch_async(_gestureQueue, ^{
        typeof(self) self_ = weakSelf;
        if (!self_) return;

        NSTimeInterval prev = 0;
        NSUInteger n = pts.count;
        for (NSUInteger i = 0; i < n; i++) {
            uint64_t cur;
            @synchronized (self_) { cur = self_->_gestureToken; }
            if (cur != token) {
                ARLogI(@"轨迹被新指令取代，中止");
                [[ARHID shared] releaseAll];
                return;
            }

            NSArray *p = pts[i];
            NSTimeInterval t = [p[0] doubleValue] / 1000.0;
            if (t > prev) {
                // 分段等待，期间还能被取消
                NSTimeInterval wait = t - prev;
                while (wait > 0) {
                    uint64_t now;
                    @synchronized (self_) { now = self_->_gestureToken; }
                    if (now != token) { [[ARHID shared] releaseAll]; return; }
                    NSTimeInterval step = MIN(wait, 0.02);
                    usleep((useconds_t)(step * 1000000.0));
                    wait -= step;
                }
                prev = t;
            }

            double x = [p[1] doubleValue];
            double y = [p[2] doubleValue];
            uint32_t fid = p.count > 3 ? [p[3] unsignedIntValue] : 0;

            ARTouchPhase phase;
            if (i == 0) phase = ARTouchPhaseDown;
            else if (i == n - 1) phase = ARTouchPhaseUp;
            else phase = ARTouchPhaseMove;

            if (![[ARHID shared] touch:fid phase:phase x:x y:y]) {
                ARLogI(@"轨迹第 %lu 点发送失败", (unsigned long)i);
                return;
            }
        }
    });
}

#pragma mark - 状态拼装

- (NSDictionary *)configPayload {
    return @{
        @"ver": AR_VERSION,
        @"config": @{
            @"port": @(_port),
            @"token": _token ?: @"",
            @"autoKeepAwake": @(_autoKeepAwake),
            @"touchEnabled": @(_touchEnabled),
        },
    };
}

/// 改一项配置：内存里立刻生效 + 落盘给下次启动读。
/// 端口是例外 —— 监听 socket 已经在跑了，只能重启 SpringBoard 才能换。
- (NSDictionary *)applyConfig:(NSString *)key value:(id)value {
    ARPrefs *d = [ARPrefs shared];

    if ([key isEqualToString:@"touchEnabled"]) {
        _touchEnabled = [value boolValue];
        [d setBool:_touchEnabled forKey:@"touchEnabled"];
        [d synchronize];
        ARLogI(@"配置：触摸注入 %@", _touchEnabled ? @"开" : @"关");
        return @{@"ok": @YES, @"key": key, @"value": @(_touchEnabled), @"needRestart": @NO};
    }

    if ([key isEqualToString:@"autoKeepAwake"]) {
        _autoKeepAwake = [value boolValue];
        [d setBool:_autoKeepAwake forKey:@"autoKeepAwake"];
        [d synchronize];
        if (_autoKeepAwake) {
            [self updateKeepAwake];
        } else {
            [[ARPower shared] setKeepAwake:NO];
        }
        ARLogI(@"配置：自动常亮 %@（当前客户端 %lu）",
               _autoKeepAwake ? @"开" : @"关", (unsigned long)_clients.count);
        return @{@"ok": @YES, @"key": key, @"value": @(_autoKeepAwake), @"needRestart": @NO};
    }

    if ([key isEqualToString:@"port"]) {
        NSInteger p = [value integerValue];
        if (p < 1024 || p > 65535) {
            return @{@"ok": @NO, @"err": @"端口需在 1024..65535"};
        }
        [d setInteger:p forKey:@"port"];
        [d synchronize];
        ARLogW(@"配置：端口改为 %ld，重启 SpringBoard 后生效", (long)p);
        return @{@"ok": @YES, @"key": key, @"value": @(p), @"needRestart": @YES};
    }

    if ([key isEqualToString:@"token"]) {
        _token = [value isKindOfClass:[NSString class]] ? [value copy] : @"";
        [d setObject:_token forKey:@"token"];
        [d synchronize];
        ARLogI(@"配置：认证 token %@", _token.length ? @"已设置" : @"已清空");
        return @{@"ok": @YES, @"key": key, @"value": _token, @"needRestart": @NO};
    }

    return @{@"ok": @NO, @"err": [NSString stringWithFormat:@"未知配置项 %@", key]};
}

- (NSDictionary *)screenPayload {
    return @{@"screen": [[ARPower shared] screenState]};
}

/// 这个服务是谁在提供：独立 daemon / SpringBoard 里的插件 / App 进程内兜底
- (NSString *)serviceSource {
#if AR_DAEMON
    return @"daemon";
#else
    NSString *name = [[NSProcessInfo processInfo] processName] ?: @"";
    if ([name isEqualToString:@"SpringBoard"]) return @"springboard";
    return @"app";
#endif
}

- (NSDictionary *)infoPayload {
    ARHID *hid = [ARHID shared];
    CGSize px = hid.screenPixels;
    NSMutableDictionary *r = [@{
        @"ok": @YES,
        @"op": @"info",
        @"ver": AR_VERSION,
        @"touch": @(hid.ready && hid.hasSenderID),
        @"hidReady": @(hid.ready),
        @"senderID": @(hid.senderID),
        @"width": @(px.width),
        @"height": @(px.height),
        @"keepAwake": @([[ARPower shared] keepAwake]),
        @"autoKeepAwake": @(_autoKeepAwake),
        @"touchEnabled": @(_touchEnabled),
        @"port": @(_port),
        @"hooks": [[ARPower shared] installedHooks],
        @"clients": @(_clients.count),
        @"source": [self serviceSource],
        @"pid": @(getpid()),
    } mutableCopy];
    [r addEntriesFromDictionary:[self screenPayload]];
    return r;
}

@end
