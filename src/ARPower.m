//
//  ARPower.m
//  AirPlayRemote
//

#import "ARPower.h"
#import "ARLog.h"
#import "ARHID.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <notify.h>
#import <dlfcn.h>
#include <mach/mach.h>

/// keepAwake 是全局开关
static BOOL gKeepAwake = NO;

/*
 * ── 本文件不做任何 method_setImplementation hook ────────────────────────────
 *
 * 原因（这一轮栽的跟头，两次进安全模式都是它害的）：
 *
 *   1. turnOffScreenIfNecessary 原型返回 BOOL，之前 hook 成了 void。
 *      arm64e 上返回值走 x0 寄存器，void 版本不写 x0，x0 里是残留值。
 *      SpringBoard 拿它当"要不要熄屏"的判断依据 → 行为不可预测 → 崩。
 *
 *   2. arm64e 的 IMP 带 PAC 签名。method_setImplementation 换 IMP 后
 *      签名与调用点不一致，PAC 校验失败 → 直接 abort。
 *
 *   3. hook 的是 SpringBoard 自己的锁屏/熄屏逻辑。任何异常都发生在
 *      SpringBoard 主线程上，连续崩几次就进安全模式。
 *
 * ZXTouch 一个 hook 都没有，它只做 HID 事件注入 —— 那才是稳的路。
 *
 * 现在的做法：
 *   保持常亮 → IOPMAssertion（daemon 有，插件没有）
 *   点亮屏幕 → 只发 HID 电源键
 * 全程不碰系统方法，不改任何 IMP。
 */

#pragma mark - 消息派发小工具

static id ARMsg(id obj, NSString *name) {
    if (!obj) return nil;
    @try {
        SEL sel = NSSelectorFromString(name);
        if (![obj respondsToSelector:sel]) return nil;
        return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
    } @catch (NSException *e) {
        return nil;
    }
}

static BOOL ARMsgBool(id obj, NSString *name, BOOL *found) {
    if (found) *found = NO;
    if (!obj) return NO;
    @try {
        SEL sel = NSSelectorFromString(name);
        if (![obj respondsToSelector:sel]) return NO;
        if (found) *found = YES;
        return ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel);
    } @catch (NSException *e) {
        if (found) *found = NO;
        return NO;
    }
}

/*
 * 取 SBLockScreenManager 单例。
 *
 * 只读，不改任何东西。但私有类的状态机在系统刚起来时可能还没就绪，
 * sharedInstance 内部偶尔会撞上断言 —— 所以整段包 @try/@catch，
 * 读不到就当"状态未知"，绝不让异常冒出去。
 */
static id ARLockScreenManager(void) {
    @try {
        Class c = objc_getClass("SBLockScreenManager");
        if (!c) return nil;
        id inst = ARMsg((id)c, @"sharedInstance");
        return inst;
    } @catch (NSException *e) {
        return nil;
    }
}

#pragma mark - daemon：Darwin 通知读屏幕状态
//
// daemon 进程里没有 SBLockScreenManager（那是 SpringBoard 的类），
// 但 SpringBoard 会把屏幕/锁屏状态同步到这几个 Darwin 通知上，
// root 进程读得到。注意：这些 key 只能"读"，post 它们不会有任何效果 ——
// 点亮屏幕必须靠 HID 电源键。

static __attribute__((unused)) BOOL ARNotifyState(const char *name, uint64_t *out) {
    int token = 0;
    if (notify_register_check(name, &token) != NOTIFY_STATUS_OK) return NO;
    uint64_t st = 0;
    int rc = notify_get_state(token, &st);
    notify_cancel(token);
    if (rc != NOTIFY_STATUS_OK) return NO;
    if (out) *out = st;
    return YES;
}

#pragma mark - daemon：IOPMAssertion 阻止息屏
//
// kIOPMAssertionTypePreventUserIdleDisplaySleep 是 root daemon 里
// 唯一可靠的"别灭屏"手段，比 hook setIdleTimerDisabled 干净得多：
// 不依赖任何 SpringBoard 类，进程一退断言自动释放。

typedef int (*FnCreateAssertion)(CFStringRef, int, CFStringRef, uint32_t *);
typedef int (*FnReleaseAssertion)(uint32_t);

static uint32_t gAssertionID = 0;
static FnCreateAssertion  gCreateAssertion = NULL;
static FnReleaseAssertion gReleaseAssertion = NULL;

static void ARResolveAssertionSymbols(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
        if (!h) return;
        gCreateAssertion  = (FnCreateAssertion)dlsym(h, "IOPMAssertionCreateWithName");
        gReleaseAssertion = (FnReleaseAssertion)dlsym(h, "IOPMAssertionRelease");
    });
}

static __attribute__((unused)) BOOL ARHoldDisplayAssertion(void) {
    ARResolveAssertionSymbols();
    if (!gCreateAssertion) {
        ARLogI(@"IOPMAssertionCreateWithName 拿不到，保持常亮不可用");
        return NO;
    }
    if (gAssertionID != 0) return YES;   // 已经有了
    uint32_t aid = 0;
    int rc = gCreateAssertion(CFSTR("PreventUserIdleDisplaySleep"),
                              255,                    // kIOPMAssertionLevelOn
                              CFSTR("AirPlayRemote 反控在线"),
                              &aid);
    if (rc != 0 || aid == 0) {
        ARLogI(@"创建防息屏断言失败：0x%x", rc);
        return NO;
    }
    gAssertionID = aid;
    ARLogI(@"已持有防息屏断言 #%u", aid);
    return YES;
}

static __attribute__((unused)) void ARDropDisplayAssertion(void) {
    if (gAssertionID == 0) return;
    if (gReleaseAssertion) gReleaseAssertion(gAssertionID);
    ARLogI(@"已释放防息屏断言 #%u", gAssertionID);
    gAssertionID = 0;
}

#pragma mark -

@implementation ARPower

+ (instancetype)shared {
    static ARPower *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [ARPower new];
    });
    return inst;
}

/*
 * 保留这个接口只是为了不改动调用方。
 *
 * 现在什么 hook 都不装 —— 这正是 1.2.3 和之前版本最大的区别：
 * 之前这个方法会去 hook SBLockScreenManager / SBBacklightController，
 * 在 arm64e 上直接把 SpringBoard 干崩（连崩几次进安全模式）。
 */
- (void)installHooks {
    ARLogI(@"不安装任何 hook（只用 HID 事件，避免 SpringBoard 崩溃）");
}

#pragma mark - 状态

- (NSDictionary *)screenState {
#if AR_DAEMON
    uint64_t blanked = 0, locked = 0;
    BOOL haveB = ARNotifyState("com.apple.springboard.hasBlankedScreen", &blanked);
    BOOL haveL = ARNotifyState("com.apple.springboard.lockstate", &locked);
    return @{
        @"on":     @(haveB ? (blanked == 0) : NO),
        @"locked": @(haveL ? (locked != 0) : NO),
        @"known":  @(haveB || haveL),
        @"manager": @NO,
        @"source": @"notify",
    };
#else
    /*
     * 只读状态，不改任何东西 —— 读是安全的，hook 才危险。
     */
    id mgr = ARLockScreenManager();
    BOOL onKnown = NO, lockedKnown = NO;
    BOOL on = ARMsgBool(mgr, @"isScreenOn", &onKnown);
    if (!onKnown) on = ARMsgBool(mgr, @"_isScreenOn", &onKnown);
    BOOL locked = ARMsgBool(mgr, @"isUILocked", &lockedKnown);
    if (!lockedKnown) locked = ARMsgBool(mgr, @"isLockScreenVisible", &lockedKnown);

    return @{
        @"on":     @(on),
        @"locked": @(locked),
        @"known":  @(onKnown || lockedKnown),
        @"manager": @(mgr != nil),
        @"source": @"springboard",
    };
#endif
}

#pragma mark - 唤醒

- (BOOL)wake {
#if AR_DAEMON
    /*
     * daemon 里判断屏幕亮没亮只能靠 notify。读到灭就按电源键。
     * 读不到状态时直接按 —— 车机发 wake 的语义就是"我要它亮"。
     */
    uint64_t blanked = 0;
    BOOL haveB = ARNotifyState("com.apple.springboard.hasBlankedScreen", &blanked);
    if (haveB && blanked == 0) {
        ARLogI(@"wake: 屏幕已亮，跳过");
        return YES;
    }
    [[ARHID shared] sendPowerKey];
    ARLogI(@"wake: 已发送电源键");
    return YES;
#else
    /*
     * SpringBoard 里：先看状态，确认熄了/锁了才按电源键。
     *
     * 注意这里绝不调 SBLockScreenManager 的任何"改状态"方法
     * （比如 setIdleTimerDisabled:）—— 那类调用在某些版本上会触发
     * 内部断言，历史上把我们搞崩过。
     */
    BOOL onKnown = NO, lockedKnown = NO;
    BOOL on = NO, locked = NO;
    id mgr = ARLockScreenManager();
    on = ARMsgBool(mgr, @"isScreenOn", &onKnown);
    if (!onKnown) on = ARMsgBool(mgr, @"_isScreenOn", &onKnown);
    locked = ARMsgBool(mgr, @"isUILocked", &lockedKnown);
    if (!lockedKnown) locked = ARMsgBool(mgr, @"isLockScreenVisible", &lockedKnown);

    BOOL sureOff = (lockedKnown && locked) || (onKnown && !on);
    if (!sureOff) {
        // 状态读不出来时，宁可不按 —— 按电源键会把亮着的屏按熄
        ARLogI(@"wake: 屏幕状态未知（on=%d locked=%d），不按电源键", on, locked);
        return NO;
    }

    [[ARHID shared] sendPowerKey];
    ARLogI(@"wake: 已发送电源键（on=%d locked=%d）", on, locked);
    return YES;
#endif
}

/// force = YES 时忽略状态判断，直接按电源键（给 /wake?force=1 用）
- (BOOL)forceWake {
    [[ARHID shared] sendPowerKey];
    ARLogI(@"wake(force): 已发送电源键");
    return YES;
}

#pragma mark - keepAwake

- (void)setKeepAwake:(BOOL)on {
    if (gKeepAwake == on) return;
    gKeepAwake = on;
    ARLogI(@"keepAwake -> %@", on ? @"YES" : @"NO");

#if AR_DAEMON
    if (on) ARHoldDisplayAssertion();
    else    ARDropDisplayAssertion();
    return;
#endif

    /*
     * SpringBoard 里没有 IOPMAssertion（那是 IOKit 的进程级 API，
     * 只有 root 进程能用）。
     *
     * 所以插件模式下的"保持常亮"靠周期性发 HID 电源键？
     * 不行 —— 那会把屏按熄。
     *
     * 实际做法：什么都不做。
     * SpringBoard 侧无法在不 hook 的前提下阻止息屏，
     * 这是"不崩"和"能保持常亮"之间的取舍 —— 我们选不崩。
     *
     * 真正需要保持常亮时，让车机端走 daemon（备胎）那条路，
     * 它有 IOPMAssertion，虽然没有 HID 权限但能防息屏。
     */
    if (on) {
        ARLogI(@"插件模式下无法阻止系统自动息屏（不 hook 系统方法），"
               @"需要常亮请用 daemon");
    }
}

- (BOOL)keepAwake { return gKeepAwake; }

/// 不再有任何 hook，返回空数组
- (NSArray<NSString *> *)installedHooks { return @[]; }

@end
