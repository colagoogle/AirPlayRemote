//
//  ARMain.m
//  AirPlayRemote
//
//  注入 SpringBoard 的入口。
//
//  这里刻意不用 Logos 的 %ctor：Logos 生成的代码会把 dylib 绑到
//  CydiaSubstrate.framework 上，roothide / 缺兼容层的越狱解不出这个路径，
//  dylib 就静默加载失败 —— 表现是"插件装了、但完全没反应"。
//  纯 __attribute__((constructor)) 只依赖 libSystem，任何越狱都能加载。
//
//  另外：constructor 第一件事是往盘上落一个标记文件。
//  dylib 到底有没有被注入，这件事光看端口是猜不出来的 ——
//  App 自己会起兜底服务，端口照样通。有了标记文件，
//  「注入成功 / 注入失败 / 加载了但服务没起来」三种情况才分得开。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <unistd.h>
#import <fcntl.h>
#import <string.h>
#import <time.h>
#import <stdlib.h>
#import "ARVersion.h"
#import "ARLog.h"
#import "ARHID.h"
#import "ARPower.h"
#import "ARServer.h"

/// SpringBoard 侧落标记的位置，App 侧（ARBuiltin）按同样顺序读
static const char *kARMarkerPaths[] = {
    "/var/mobile/Library/Preferences/com.cola.airplayremote.loaded",
    "/tmp/com.cola.airplayremote.loaded",
    NULL,
};

/*
 * 纯 C 实现：dyld 初始化阶段只保证 libSystem 可用，
 * 不碰 NSString / NSFileManager，避免在极早期踩到 Foundation 未初始化。
 */
static void ARWriteLoadedMarker(const char *stage) {
    char body[256];
    snprintf(body, sizeof(body),
             "stage=%s\npid=%d\ntime=%ld\nver=%s\nmode=%s\n",
             stage, getpid(), (long)time(NULL), AR_VERSION_C,
             (stage[0] == 'p') ? "probe" : "real");

    for (int i = 0; kARMarkerPaths[i] != NULL; i++) {
        int fd = open(kARMarkerPaths[i], O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd < 0) continue;
        ssize_t n = write(fd, body, strlen(body));
        close(fd);
        if (n > 0) return;
    }
}

/// 端口被上一次的实例占着（TIME_WAIT / 没退干净）时重试几次
static void ARStartServer(int attempt) {
    if ([[ARServer shared] start]) return;
    // 40 秒内一直重试：App 内的兜底服务可能先占了端口，
    // 用户把 App 划掉或退到后台被杀之后，我们就能接管。
    if (attempt >= 20) {
        ARLogI(@"端口 %u 多次绑定失败，放弃", [ARServer shared].port);
        return;
    }
    ARLogI(@"绑定失败，第 %d 次重试", attempt + 1);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool { ARStartServer(attempt + 1); }
    });
}

static void ARBringUp(void) {
    @autoreleasepool {
        // 走到这里说明 dylib 进了 SpringBoard，并且主队列已经跑起来了
        ARWriteLoadedMarker("up");
        ARLogI(@"dylib 已载入 pid=%d", getpid());

        /*
         * 整个启动流程包异常保护。
         *
         * 这是最后一道防线：我们跑在 SpringBoard 里，任何未捕获的
         * ObjC 异常都会让 SpringBoard 崩掉，连续崩就进安全模式。
         * 所以这里宁可什么都不做，也不能让异常冒出去。
         */
        @try {

        /*
         * SpringBoard 刚起来时 UIScreen 的 nativeBounds 可能还是 0，
         * 这时候算坐标会全部落回原点。等 UI 稳定再起服务。
         */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @autoreleasepool {
                /*
                 * 这个 block 在 SpringBoard 主线程上跑，
                 * 里面抛出的异常同样会让 SpringBoard 崩 ——
                 * 所以这里也要单独包一层，不能指望外层的 @try。
                 */
                @try {
                    [[ARPower shared] installHooks];

                    if (![[ARHID shared] start]) {
                        ARLogI(@"IOHID 符号缺失，触摸注入不可用（亮屏仍然可用）");
                    }

                    ARStartServer(0);
                } @catch (NSException *e) {
                    ARLogI(@"启动回调异常：%@（已忽略）", e.reason);
                }
            }
        });
        } @catch (NSException *e) {
            ARLogI(@"启动过程中异常：%@（已忽略，不让 SpringBoard 崩）", e.reason);
        }
    }
}

/*
 * constructor 跑在 dyld 初始化阶段，这时候不要碰 UIKit / GCD 主队列，
 * 只丢一个 block 出去，等进程 main runloop 起来再干活。
 */
/*
 * 当前进程是不是 SpringBoard。
 *
 * 这个判断是安全底线。dylib 会被三种进程加载：
 *   1. SpringBoard        —— 正常工作的地方
 *   2. App（诊断页 dlopen 试加载）—— 只该落个标记就立刻退出
 *   3. 任何别的进程      —— 一律不碰
 *
 * 之前只靠 AR_PROBE 环境变量来区分第 2 种，但那个变量只有诊断页会设。
 * 只要有任何别的路径把 dylib 加载进来（比如系统预加载、用户手动 dlopen），
 * 构造函数就会去 hook 系统私有类 —— 在 arm64e 上那会直接把进程搞崩，
 * SpringBoard 崩多了就进安全模式。
 *
 * 改成无条件判断进程身份：不在 SpringBoard 里就只写标记、什么都不做。
 */
static BOOL ARRunningInSpringBoard(void) {
    /*
     * 用 getprogname() 而不是 NSProcessInfo ——
     * constructor 跑在 dyld 初始化阶段，Foundation 不保证已经就绪，
     * 碰 NSObject 有可能直接崩（那就正好在 SpringBoard 里崩）。
     *
     * getprogname() 是纯 POSIX，libSystem 里一定有。
     */
    const char *n = getprogname();
    if (!n) return NO;
    return (strcmp(n, "SpringBoard") == 0);
}

__attribute__((constructor)) static void ARMain(void) {
    /*
     * 诊断里会用 dlopen 试加载这个 dylib，用来区分「dylib 本身坏」和
     * 「注入器不认 plist」。那种情况下只落一个 stage=probe 的标记就返回，
     * 绝不启动服务 —— 否则会和 App 自己的兜底服务抢同一个端口。
     */
    if (getenv("AR_PROBE") != NULL) {
        ARWriteLoadedMarker("probe");
        return;
    }

    /*
     * 不在 SpringBoard 里就到此为止。
     *
     * 这一条是这一版最重要的修复：App 闪退 + SpringBoard 连续崩
     * （两次进安全模式）都是构造函数在不该跑的地方跑起来了。
     */
    if (!ARRunningInSpringBoard()) {
        ARWriteLoadedMarker("foreign");
        return;
    }

    ARWriteLoadedMarker("ctor");

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        // 给 SpringBoard 一点时间把主队列跑起来
        sleep(2);
        dispatch_async(dispatch_get_main_queue(), ^{
            ARBringUp();
        });
    });
}
