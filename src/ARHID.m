//
//  ARHID.m
//  AirPlayRemote
//
//  IOHIDEvent 注入。所有私有符号都走 dlsym，缺符号时只降级不崩。
//

#import "ARLog.h"
#import "ARHID.h"
#import "ARPrefs.h"
#import <UIKit/UIKit.h>
#import <mach/mach_time.h>
#import <dlfcn.h>
#import <stdbool.h>
#import <string.h>

#pragma mark - 私有符号声明

typedef CFTypeRef IOHIDEventRef;
typedef CFTypeRef IOHIDEventSystemClientRef;
typedef CFTypeRef IOHIDServiceClientRef;
typedef double    IOHIDFloat;

/// 事件回调：target / refcon / service / event
typedef void (*AREventCallbackRef)(void *target, void *refcon,
                                   IOHIDServiceClientRef service, IOHIDEventRef event);

typedef IOHIDEventRef (*FnCreateDigitizer)(CFAllocatorRef, uint64_t, uint32_t, uint32_t,
                                           uint32_t, uint32_t, uint32_t, IOHIDFloat, IOHIDFloat,
                                           IOHIDFloat, IOHIDFloat, IOHIDFloat, bool, bool, uint32_t);
typedef IOHIDEventRef (*FnCreateFinger)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t,
                                        IOHIDFloat, IOHIDFloat, IOHIDFloat, IOHIDFloat, IOHIDFloat,
                                        bool, bool, uint32_t);
typedef IOHIDEventRef (*FnCreateKeyboard)(CFAllocatorRef, uint64_t, uint16_t, uint16_t, bool, uint32_t);
typedef IOHIDEventSystemClientRef (*FnClientCreate)(CFAllocatorRef);
typedef IOHIDEventSystemClientRef (*FnClientCreateWithType)(CFAllocatorRef, int, CFDictionaryRef);
typedef void (*FnClientDispatch)(IOHIDEventSystemClientRef, IOHIDEventRef);
typedef void (*FnAppend)(IOHIDEventRef, IOHIDEventRef, uint32_t);
typedef void (*FnSetInteger)(IOHIDEventRef, uint32_t, int);
typedef void (*FnSetFloat)(IOHIDEventRef, uint32_t, float);
typedef void (*FnSetSender)(IOHIDEventRef, uint64_t);
typedef int  (*FnGetType)(IOHIDEventRef);
typedef uint64_t (*FnGetSender)(IOHIDEventRef);
typedef void (*FnRegisterCb)(IOHIDEventSystemClientRef, AREventCallbackRef, void *, void *);
typedef void (*FnUnregisterCb)(IOHIDEventSystemClientRef, AREventCallbackRef, void *, void *);
typedef void (*FnSchedule)(IOHIDEventSystemClientRef, CFRunLoopRef, CFStringRef);
typedef void (*FnSetMatching)(IOHIDEventSystemClientRef, CFDictionaryRef);
typedef CFTypeRef (*FnCopyServices)(IOHIDEventSystemClientRef);
typedef CFTypeRef (*FnCopyServiceProperty)(IOHIDServiceClientRef, CFStringRef);

/*
 * IOHID 常量（私有头里的枚举值，直接写死避免依赖头文件）。
 *
 * 字段号全部照抄 ZXTouch 的 pccontrol/Touch.xm —— 它在 iOS 11~16 上
 * 长期可用，是这套触摸注入的事实标准：
 *
 *   0xb0019  IsDisplayIntegrated   1 = 触摸来自内置屏
 *   0x4      按钮掩码               1
 *   0xb0007  flags                 0x23
 *   0xb0008  1
 *   0xb0009  1
 *   0xb0014  手指 major radius      0.04
 *   0xb0015  手指 minor radius      0.04
 */
static const uint32_t kARFieldDigitizerIsDisplayIntegrated = 0xB0019;
static const uint32_t kARFieldButtonMask                   = 0x4;
static const uint32_t kARFieldFlags                        = 0xB0007;
static const uint32_t kARFieldFlagsAux1                    = 0xB0008;
static const uint32_t kARFieldFlagsAux2                    = 0xB0009;
static const uint32_t kARFieldDigitizerMajorRadius        = 0xB0014;
static const uint32_t kARFieldDigitizerMinorRadius        = 0xB0015;
static const int      kAREventTypeDigitizer = 11;
static const int      kARClientTypeMonitor = 1;
static const uint16_t kARHIDPageConsumer = 0x0C;
static const uint16_t kARHIDUsageConsumerPower = 0x30;

/// digitizer 事件掩码
enum {
    ARMaskRange    = 1 << 0,
    ARMaskTouch    = 1 << 1,
    ARMaskPosition = 1 << 2,
    ARMaskCancel   = 1 << 7,
};

/// 父事件的 transducer 类型：手
static const uint32_t kARTransducerHand = 3;

/// ZXTouch 用的 parent event index / identity
static const uint32_t kARParentIndex     = 99;
static const uint32_t kARParentEventState = 1;

/// child event 的 identity：ZXTouch 固定用 3
static const uint32_t kARChildIdentity = 3;

/// 子事件的 digitizer 状态
enum {
    kARStateDown = 3,
    kARStateMove = 4,
    kARStateUp   = 2,
};

/// daemon 模式下由外部注入的屏幕像素尺寸（0 表示没有）
static CGSize gARScreenOverride = {0, 0};

static struct {
    FnCreateDigitizer        createDigitizer;
    FnCreateFinger           createFinger;
    FnCreateKeyboard         createKeyboard;
    FnClientCreate           clientCreate;
    FnClientCreateWithType   clientCreateWithType;
    FnClientDispatch         clientDispatch;
    FnAppend                 append;
    FnSetInteger             setInteger;
    FnSetFloat               setFloat;
    FnSetSender              setSender;
    FnGetType                getType;
    FnGetSender              getSender;
    FnRegisterCb             registerCb;
    FnUnregisterCb           unregisterCb;
    FnSchedule               schedule;
    FnSetMatching            setMatching;
    FnCopyServices           copyServices;
    FnCopyServiceProperty    copyServiceProperty;
} gSym;

static inline void *ARLookup(const char *name) {
    return dlsym(RTLD_DEFAULT, name);
}

#pragma mark - 工具

static uint64_t ARTick(void) {
    // 事件时间戳必须严格递增，否则 iOS 会把后一帧当成过期丢掉
    static uint64_t last = 0;
    uint64_t t = mach_absolute_time();
    if (t <= last) t = last + 1;
    last = t;
    return t;
}

/// 当前开机时刻（unix - uptime），用来判断缓存的 senderID 是否还属于本次开机
static double ARBootTime(void) {
    NSTimeInterval uptime = [NSProcessInfo processInfo].systemUptime;
    return [[NSDate date] timeIntervalSince1970] - uptime;
}

#pragma mark -

@interface ARHID () {
    IOHIDEventSystemClientRef _client;      // 注入用
    IOHIDEventSystemClientRef _monitor;     // 旁听真实触摸，用来抓 senderID
    uint64_t _senderID;
    BOOL _ready;
    BOOL _started;
    BOOL _fingerDown[10];
}
@property (nonatomic, strong) dispatch_queue_t queue;
@end

@interface ARHID ()
- (void)onRealTouchEvent:(IOHIDEventRef)event;
@end

/// monitor 回调必须是 C 函数
static void ARMonitorCallback(void *target, void *refcon,
                              IOHIDServiceClientRef service, IOHIDEventRef event) {
    if (!event) return;
    ARHID *self = (__bridge ARHID *)target;
    if (!self) return;
    [self onRealTouchEvent:event];
}

@implementation ARHID

+ (instancetype)shared {
    static ARHID *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [ARHID new]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("com.cola.airplayremote.hid", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

#pragma mark - 符号解析

- (BOOL)resolveSymbols {
    if (gSym.clientCreate) return YES;

    // SpringBoard 一定加载了 IOKit；先试明确路径，拿不到就退回全局符号表
    void *h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if (!h) h = dlopen("/System/Library/PrivateFrameworks/IOKit.framework/IOKit", RTLD_LAZY);

    #define AR_RESOLVE(field, type, name) \
        gSym.field = (type)(h ? dlsym(h, name) : NULL); \
        if (!gSym.field) gSym.field = (type)ARLookup(name);

    AR_RESOLVE(createDigitizer,      FnCreateDigitizer,      "IOHIDEventCreateDigitizerEvent")
    AR_RESOLVE(createFinger,         FnCreateFinger,         "IOHIDEventCreateDigitizerFingerEvent")
    AR_RESOLVE(createKeyboard,       FnCreateKeyboard,       "IOHIDEventCreateKeyboardEvent")
    AR_RESOLVE(clientCreate,         FnClientCreate,         "IOHIDEventSystemClientCreate")
    AR_RESOLVE(clientCreateWithType, FnClientCreateWithType, "IOHIDEventSystemClientCreateWithType")
    AR_RESOLVE(clientDispatch,       FnClientDispatch,       "IOHIDEventSystemClientDispatchEvent")
    AR_RESOLVE(append,               FnAppend,               "IOHIDEventAppendEvent")
    AR_RESOLVE(setInteger,           FnSetInteger,           "IOHIDEventSetIntegerValue")
    AR_RESOLVE(setFloat,             FnSetFloat,             "IOHIDEventSetFloatValue")
    AR_RESOLVE(setSender,            FnSetSender,            "IOHIDEventSetSenderID")
    AR_RESOLVE(getType,              FnGetType,              "IOHIDEventGetType")
    AR_RESOLVE(getSender,            FnGetSender,            "IOHIDEventGetSenderID")
    AR_RESOLVE(registerCb,           FnRegisterCb,           "IOHIDEventSystemClientRegisterEventCallback")
    AR_RESOLVE(unregisterCb,         FnUnregisterCb,         "IOHIDEventSystemClientUnregisterEventCallback")
    AR_RESOLVE(schedule,             FnSchedule,             "IOHIDEventSystemClientScheduleWithRunLoop")
    AR_RESOLVE(setMatching,          FnSetMatching,          "IOHIDEventSystemClientSetMatching")
    AR_RESOLVE(copyServices,         FnCopyServices,         "IOHIDEventSystemClientCopyServices")
    AR_RESOLVE(copyServiceProperty,  FnCopyServiceProperty,  "IOHIDServiceClientCopyProperty")
    #undef AR_RESOLVE

    if (h) dlclose(h);

    BOOL ok = (gSym.createDigitizer && gSym.createFinger && gSym.clientCreate && gSym.clientDispatch);
    if (!ok) {
        ARLogI(@"IOKit 符号解析失败：digitizer=%p finger=%p client=%p dispatch=%p",
              gSym.createDigitizer, gSym.createFinger, gSym.clientCreate, gSym.clientDispatch);
    }
    return ok;
}

#pragma mark - 生命周期

- (BOOL)start {
    if (_started) return _ready;
    _started = YES;

    if (![self resolveSymbols]) {
        _ready = NO;
        return NO;
    }

    _client = gSym.clientCreate(kCFAllocatorDefault);
    if (!_client) {
        ARLogI(@"IOHIDEventSystemClientCreate 失败");
        _ready = NO;
        return NO;
    }
    _ready = YES;
    ARLogI(@"注入通道就绪");

    [self loadCachedSenderID];
    /*
     * 先主动从 HID 服务列表里读一次 SenderID。
     * 这样装完就能用，不需要"先摸一下屏幕"——那一步在 daemon 里虽然
     * 也能做（有 monitor 权限），但用户根本不知道该去摸。
     */
    [self probeSenderIDFromServices];
    [self startMonitor];
    return YES;
}

- (void)stop {
    [self releaseAll];
    if (_monitor) {
        if (gSym.unregisterCb) gSym.unregisterCb(_monitor, ARMonitorCallback, (__bridge void *)self, NULL);
        CFRelease(_monitor);
        _monitor = NULL;
    }
    if (_client) {
        CFRelease(_client);
        _client = NULL;
    }
    _ready = NO;
    _started = NO;
}

- (BOOL)ready { return _ready; }

+ (void)setScreenOverride:(CGSize)size {
    gARScreenOverride = size;
}

+ (CGSize)screenOverride { return gARScreenOverride; }

- (BOOL)hasSenderID { return _senderID != 0; }

- (uint64_t)senderID { return _senderID; }

- (CGSize)screenPixels {
    /*
     * daemon 里没有 UIScreen 服务连接，[UIScreen mainScreen] 往往是 nil 或 0。
     * 这时候用外部塞进来的尺寸（daemon 启动时从配置或参数拿）。
     * 尺寸错了会导致点击位置整体偏移，所以必须有兜底。
     */
    if (gARScreenOverride.width > 0 && gARScreenOverride.height > 0) {
        return gARScreenOverride;
    }

    CGRect r = CGRectZero;
    @try {
        r = [UIScreen mainScreen].nativeBounds;
    } @catch (NSException *e) {
        r = CGRectZero;
    }
    if (r.size.width <= 0 || r.size.height <= 0) {
        // 个别机型在极早期 nativeBounds 还是 0，退回 bounds * scale
        CGSize sz = CGSizeZero;
        @try {
            UIScreen *s = [UIScreen mainScreen];
            r = s.bounds;
            CGFloat scale = s.scale > 0 ? s.scale : 2.0;
            sz = CGSizeMake(r.size.width * scale, r.size.height * scale);
        } @catch (NSException *e) {
            sz = CGSizeZero;
        }
        if (sz.width > 0 && sz.height > 0) return sz;

        // 最后一层：App 启动时把自己的 nativeBounds 写进配置
        ARPrefs *d = [ARPrefs shared];
        CGFloat w = (CGFloat)[d integerForKey:@"screenW"];
        CGFloat h = (CGFloat)[d integerForKey:@"screenH"];
        if (w > 0 && h > 0) return CGSizeMake(w, h);
    }
    return r.size;
}

#pragma mark - senderID

- (void)loadCachedSenderID {
    ARPrefs *d = [ARPrefs shared];
    uint64_t sid = (uint64_t)[d integerForKey:@"senderID"];
    double boot = (double)[d integerForKey:@"bootTime"];
    if (sid == 0) return;
    // 重启后 senderID 会变，缓存必须带开机时间校验
    if (fabs(boot - ARBootTime()) > 120) {
        ARLogI(@"缓存的 senderID 属于上一次开机，丢弃");
        return;
    }
    _senderID = sid;
    ARLogI(@"复用缓存的 senderID：%llu", sid);
}

- (void)cacheSenderID:(uint64_t)sid {
    _senderID = sid;
    // senderID 是 64 位，但实际取值很小（是个 registry entry id），
    // 用 NSInteger 存不会溢出；超过 INT64_MAX 的极端值直接放弃缓存。
    if (sid <= (uint64_t)INT64_MAX) {
        ARPrefs *d = [ARPrefs shared];
        [d setInteger:(NSInteger)sid forKey:@"senderID"];
        [d setInteger:(NSInteger)ARBootTime() forKey:@"bootTime"];
        [d synchronize];
    }
}

/*
 * 触摸屏的 SenderID 就挂在 IOHIDEventService 的属性上。
 * ZXTouch 也是这么拿的 —— 比"旁听一次真实触摸"干净得多，
 * 不用等用户配合，开机即可用。
 */
- (void)probeSenderIDFromServices {
    if (_senderID != 0) return;
    if (!gSym.copyServices || !gSym.copyServiceProperty) {
        ARLogI(@"缺 CopyServices 符号，senderID 只能等真实触摸");
        return;
    }

    IOHIDEventSystemClientRef probe = NULL;
    if (gSym.clientCreateWithType) {
        probe = gSym.clientCreateWithType(kCFAllocatorDefault, kARClientTypeMonitor, NULL);
    }
    if (!probe && gSym.clientCreate) probe = gSym.clientCreate(kCFAllocatorDefault);
    if (!probe) return;

    CFTypeRef services = gSym.copyServices(probe);
    if (!services) {
        CFRelease(probe);
        return;
    }

    CFIndex n = CFArrayGetCount((CFArrayRef)services);
    uint64_t found = 0;

    for (CFIndex i = 0; i < n && found == 0; i++) {
        IOHIDServiceClientRef svc = (IOHIDServiceClientRef)CFArrayGetValueAtIndex((CFArrayRef)services, i);
        if (!svc) continue;

        // 只认触摸屏：PrimaryUsagePage 0x0D / PrimaryUsage 0x04
        CFTypeRef pp = gSym.copyServiceProperty(svc, CFSTR("PrimaryUsagePage"));
        CFTypeRef pu = gSym.copyServiceProperty(svc, CFSTR("PrimaryUsage"));
        long page = (pp && CFGetTypeID(pp) == CFNumberGetTypeID()) ? [(__bridge NSNumber *)pp longValue] : -1;
        long usage = (pu && CFGetTypeID(pu) == CFNumberGetTypeID()) ? [(__bridge NSNumber *)pu longValue] : -1;
        if (pp) CFRelease(pp);
        if (pu) CFRelease(pu);

        if (page != 0x0D || usage != 0x04) continue;

        CFTypeRef sid = gSym.copyServiceProperty(svc, CFSTR("SenderID"));
        if (sid && CFGetTypeID(sid) == CFNumberGetTypeID()) {
            found = [(__bridge NSNumber *)sid unsignedLongLongValue];
        }
        if (sid) CFRelease(sid);
    }

    CFRelease(services);
    if (probe) CFRelease(probe);

    if (found != 0) {
        [self cacheSenderID:found];
        ARLogI(@"从 HID 服务列表拿到 senderID：%llu（无需摸屏）", found);
    } else {
        ARLogI(@"HID 服务里没找到触摸屏的 SenderID，等一次真实触摸兜底");
    }
}

- (void)startMonitor {
    // 有缓存就不用再旁听了
    if (_senderID != 0) return;
    if (!gSym.registerCb || !gSym.schedule) return;

    if (gSym.clientCreateWithType) {
        _monitor = gSym.clientCreateWithType(kCFAllocatorDefault, kARClientTypeMonitor, NULL);
    }
    if (!_monitor) _monitor = gSym.clientCreate(kCFAllocatorDefault);
    if (!_monitor) {
        ARLogI(@"无法创建 monitor client，senderID 需要手填");
        return;
    }

    if (gSym.setMatching) {
        // 只收 touchscreen（Digitizer page 0x0D / usage 0x04）的事件
        NSDictionary *match = @{
            @"PrimaryUsagePage": @(0x0D),
            @"PrimaryUsage": @(0x04),
        };
        gSym.setMatching(_monitor, (__bridge CFDictionaryRef)match);
    }

    gSym.registerCb(_monitor, ARMonitorCallback, (__bridge void *)self, NULL);
    gSym.schedule(_monitor, CFRunLoopGetMain(), kCFRunLoopDefaultMode);
    ARLogI(@"等待真实触摸以捕获 senderID（请手指点一下屏幕）");
}

- (void)onRealTouchEvent:(IOHIDEventRef)event {
    if (_senderID != 0) return;
    if (gSym.getType && gSym.getType(event) != kAREventTypeDigitizer) return;
    if (!gSym.getSender) return;

    uint64_t sid = gSym.getSender(event);
    if (sid == 0) return;

    // 回调在 SpringBoard 主线程 run loop 上，直接写没问题
    [self cacheSenderID:sid];
    ARLogI(@"捕获 senderID：%llu", sid);

    if (_monitor && gSym.unregisterCb) {
        gSym.unregisterCb(_monitor, ARMonitorCallback, (__bridge void *)self, NULL);
    }
}

#pragma mark - 事件构造

/*
 * 造一个完整的手指事件（父 hand + 子 finger）。
 *
 * 字段和顺序严格照抄 ZXTouch 的 pccontrol/Touch.xm：
 *
 *   parent = IOHIDEventCreateDigitizerEvent(alloc, ts, 3, 99, 1, 0, 0, 0,0,0,0,0, 0,0,0)
 *            setInteger(parent, 0xb0019, 1)
 *            setInteger(parent, 0x4, 1)
 *   child  = IOHIDEventCreateDigitizerFingerEvent(alloc, ts, index, 3, state, x/W, y/H, 0,0,0, 1,1,0)
 *            setFloat(child, 0xb0014, 0.04f)
 *            setFloat(child, 0xb0015, 0.04f)
 *            append(parent, child)
 *   setInteger(parent, 0xb0007, 0x23) / 0xb0008 = 1 / 0xb0009 = 1
 *   setSender(parent, senderID)
 *   dispatch(parent)
 *
 * 之前这里 parent 的 index/eventState 和 child 的 state 都填错了，
 * 事件虽然建得出来，但 iOS 认不出来 —— 表现就是"连上了、点不动"。
 */
- (IOHIDEventRef)makeTouchEvent:(uint32_t)finger
                          phase:(ARTouchPhase)phase
                              x:(double)x
                              y:(double)y {
    uint32_t state;
    bool range, touch;
    switch (phase) {
        case ARTouchPhaseDown:
            state = kARStateDown; range = true;  touch = true;  break;
        case ARTouchPhaseMove:
            state = kARStateMove; range = true;  touch = true;  break;
        case ARTouchPhaseCancel:
            state = kARStateUp;   range = false; touch = false; break;
        case ARTouchPhaseUp:
        default:
            state = kARStateUp;   range = false; touch = false; break;
    }

    CGFloat w = [self screenPixels].width;
    CGFloat h = [self screenPixels].height;
    if (w <= 0 || h <= 0) return NULL;
    // IOHID 的 digitizer 坐标是归一化的 0..1
    double nx = MAX(0.0, MIN(1.0, x / w));
    double ny = MAX(0.0, MIN(1.0, y / h));

    uint64_t ts = ARTick();

    /*
     * parent：type=3(hand) index=99 identity=1 eventMask=0 buttonMask=0
     *         x/y/z/tip/barrel 全 0，range=0 touch=0 options=0
     * 参数个数必须和 IOHIDEventCreateDigitizerEvent 的原型严格一致，
     * 少一个就会把后面的值错位 —— 少传一个 bool 还好，传错 eventMask
     * 的话 iOS 会直接丢掉整个事件（连得上、点不动）。
     */
    IOHIDEventRef parent = gSym.createDigitizer(kCFAllocatorDefault, ts,
                                                kARTransducerHand,
                                                kARParentIndex,
                                                kARParentEventState,
                                                0,                      // eventMask
                                                0,                      // buttonMask
                                                0, 0, 0, 0, 0,          // x y z tip barrel
                                                0, 0, 0);               // range touch options
    if (!parent) return NULL;

    if (gSym.setInteger) {
        gSym.setInteger(parent, kARFieldDigitizerIsDisplayIntegrated, 1);
        gSym.setInteger(parent, kARFieldButtonMask, 1);
    }

    /*
     * child：index = 手指编号(1 起)，identity = 3，eventMask = 3/4/2
     *        （identity 固定 3 是 ZXTouch 的做法，eventMask 才是 down/move/up）
     *        坐标是归一化的 x/W、y/H
     */
    IOHIDEventRef child = gSym.createFinger(kCFAllocatorDefault, ts,
                                            finger + 1, kARChildIdentity, state,
                                            nx, ny, 0, 0, 0,
                                            range ? 1 : 0, touch ? 1 : 0, 0);
    if (child) {
        if (gSym.setFloat) {
            gSym.setFloat(child, kARFieldDigitizerMajorRadius, 0.04f);
            gSym.setFloat(child, kARFieldDigitizerMinorRadius, 0.04f);
        }
        if (gSym.setInteger) {
            gSym.setInteger(child, kARFieldDigitizerIsDisplayIntegrated, 1);
        }
        if (gSym.append) gSym.append(parent, child, 0);
        CFRelease(child);
    }

    if (gSym.setInteger) {
        gSym.setInteger(parent, kARFieldFlags, 0x23);
        gSym.setInteger(parent, kARFieldFlagsAux1, 1);
        gSym.setInteger(parent, kARFieldFlagsAux2, 1);
    }

    if (_senderID != 0 && gSym.setSender) {
        gSym.setSender(parent, _senderID);
    }
    return parent;
}

- (BOOL)touch:(uint32_t)finger phase:(ARTouchPhase)phase x:(double)x y:(double)y {
    if (!_ready || !_client) return NO;
    if (finger > 9) return NO;
    if (![self hasSenderID]) {
        // 没有 senderID 时事件会被 iOS 丢掉，早点返回让上层给出提示
        return NO;
    }

    __block BOOL ok = NO;
    dispatch_sync(self.queue, ^{
        IOHIDEventRef ev = [self makeTouchEvent:finger phase:phase x:x y:y];
        if (!ev) return;
        gSym.clientDispatch(_client, ev);
        CFRelease(ev);
        ok = YES;
    });

    if (phase == ARTouchPhaseDown || phase == ARTouchPhaseMove) _fingerDown[finger] = YES;
    else _fingerDown[finger] = NO;
    return ok;
}

- (void)releaseAll {
    if (!_ready || !_client) return;
    CGSize s = [self screenPixels];
    double cx = s.width / 2.0, cy = s.height / 2.0;
    for (uint32_t i = 0; i < 10; i++) {
        if (!_fingerDown[i]) continue;
        IOHIDEventRef ev = [self makeTouchEvent:i phase:ARTouchPhaseUp x:cx y:cy];
        if (ev) {
            gSym.clientDispatch(_client, ev);
            CFRelease(ev);
        }
        _fingerDown[i] = NO;
    }
}

#pragma mark - 电源键

- (BOOL)sendPowerKey {
    if (!_ready || !_client || !gSym.createKeyboard || !gSym.clientDispatch) return NO;

    __block BOOL ok = NO;
    dispatch_sync(self.queue, ^{
        // Consumer page 的 Power：锁屏时按 = 亮屏，亮屏时按 = 息屏
        IOHIDEventRef down = gSym.createKeyboard(kCFAllocatorDefault, ARTick(),
                                                 kARHIDPageConsumer, kARHIDUsageConsumerPower,
                                                 true, 0);
        IOHIDEventRef up = gSym.createKeyboard(kCFAllocatorDefault, ARTick(),
                                               kARHIDPageConsumer, kARHIDUsageConsumerPower,
                                               false, 0);
        if (down) {
            if (_senderID && gSym.setSender) gSym.setSender(down, _senderID);
            gSym.clientDispatch(_client, down);
            CFRelease(down);
            ok = YES;
        }
        // 50ms 内抬起，模拟一次正常按压
        usleep(50 * 1000);
        if (up) {
            if (_senderID && gSym.setSender) gSym.setSender(up, _senderID);
            gSym.clientDispatch(_client, up);
            CFRelease(up);
        }
    });
    return ok;
}

@end
