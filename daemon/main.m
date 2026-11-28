//
//  main.m
//  airplayremoted
//
//  独立的反控服务进程。跑在 root 下，由 launchd 开机拉起，和 ZXTouch 同一个思路：
//
//    - 不注入 SpringBoard，所以不受"注入器认不认 plist"影响
//    - root 身份，带 hid.client.event-dispatch，IOHIDEvent 才发得出去
//    - 由 launchd 看护，被杀了自动重启，也不会因为 App 退后台而被挂起
//
//  App 只做界面，通过 127.0.0.1:6100 和这里通信。
//

#import <Foundation/Foundation.h>
#import <signal.h>
#import <unistd.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <string.h>
#import <stdio.h>
#import <time.h>
#import <stdlib.h>
#import <limits.h>
#import <sys/wait.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <mach-o/dyld.h>
#import <errno.h>

#import "ARServer.h"
#import "ARHID.h"
#import "ARPower.h"
#import "ARPrefs.h"
#import "ARLog.h"
#import "ARVersion.h"

/**
 * 最早期的启动标记。
 *
 * 这是排查 daemon 起没起来唯一可靠的东西：
 *   - 没有 boot.marker          → launchd 压根没 exec 这个二进制
 *                                （LaunchDaemons plist 没读到 / Program 路径错 / 没重启）
 *   - 有 boot.marker 没 daemon.log → 进程起来了，但在进 main 之前就死了
 *                                （dyld 找不到库，或者 amfi 拒签 Killed: 9）
 *   - 两个都有                   → 二进制本身没问题，看日志里绑端口的结果
 *
 * 用纯 POSIX 写，不碰 Foundation：这一步必须发生在任何 ObjC 初始化之前。
 */
static void ARWriteBootMarker(const char *tag) {
    static const char *dirs[] = {
        "/var/mobile/Library",
        "/var/mobile/Library/Logs",
        "/var/mobile/Library/Logs/AirPlayRemote",
        NULL,
    };
    for (int i = 0; dirs[i]; i++) mkdir(dirs[i], 0755);

    int fd = open("/var/mobile/Library/Logs/AirPlayRemote/boot.marker",
                  O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;

    char buf[256];
    int n = snprintf(buf, sizeof(buf), "%s pid=%d uid=%d ver=%s\n",
                     tag, getpid(), getuid(), AR_VERSION_C);
    if (n > 0) (void)!write(fd, buf, (size_t)n);
    close(fd);
}

/// 从 "--screen 1170x2532" 里解析尺寸
static BOOL ARParseScreen(NSString *arg, CGSize *out) {
    NSArray *parts = [arg componentsSeparatedByString:@"x"];
    if (parts.count != 2) return NO;
    CGFloat w = [parts[0] doubleValue];
    CGFloat h = [parts[1] doubleValue];
    if (w <= 0 || h <= 0) return NO;
    *out = CGSizeMake(w, h);
    return YES;
}

/// 屏幕像素尺寸：命令行 > App 写进配置的 > 运行时 UIScreen
static void ARSetupScreenSize(int argc, char *argv[]) {
    CGSize sz = CGSizeZero;

    for (int i = 1; i < argc - 1; i++) {
        if (strcmp(argv[i], "--screen") == 0) {
            NSString *v = [NSString stringWithUTF8String:argv[i + 1]];
            if (ARParseScreen(v, &sz)) {
                ARLogI(@"屏幕尺寸来自参数：%.0fx%.0f", sz.width, sz.height);
                [ARHID setScreenOverride:sz];
                return;
            }
        }
    }

    // App 每次启动都会把自己的 nativeBounds 落到配置里
    ARPrefs *d = [ARPrefs shared];
    CGFloat w = (CGFloat)[d integerForKey:@"screenW"];
    CGFloat h = (CGFloat)[d integerForKey:@"screenH"];
    if (w > 0 && h > 0) {
        ARLogI(@"屏幕尺寸来自配置：%.0fx%.0f", w, h);
        [ARHID setScreenOverride:CGSizeMake(w, h)];
        return;
    }

    ARLogI(@"没有屏幕尺寸来源，等 UIScreen 或客户端上报");
}

/**
 * 写 LaunchDaemons 的 plist —— 由二进制自己写，不让 shell 拼路径。
 *
 * 用 _NSGetExecutablePath + realpath 拿到自己的真实绝对路径。这样 Program
 * 一定指向真实存在的文件；之前 postinst 拼出来的 /usr/bin/airplayremoted
 * 就是不存在，launchd 每次都 exec 失败而完全不报错。
 *
 * 写多个候选位置是因为这台机器上 dpkg 的解包目录和 launchd 的读取目录
 * 不是同一个：有的层是 <jbroot>/Library、有的是 <jbroot>/var/jb/Library。
 */
static void ARInstallPlist(void) {
    char exe[PATH_MAX] = {0};
    uint32_t size = sizeof(exe);
    if (_NSGetExecutablePath(exe, &size) != 0) {
        ARLogI(@"install-plist：取不到自身路径");
        return;
    }
    char real[PATH_MAX] = {0};
    if (!realpath(exe, real)) {
        strncpy(real, exe, sizeof(real) - 1);
    }
    ARLogI(@"install-plist：自身路径 = %s", real);

    char jb[PATH_MAX] = {0};
    ssize_t n = readlink("/var/jb", jb, sizeof(jb) - 1);
    if (n > 0) ARLogI(@"install-plist：/var/jb -> %s", jb);

    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    if (n > 0) {
        [dirs addObject:[NSString stringWithFormat:@"%s/var/jb/Library/LaunchDaemons", jb]];
        [dirs addObject:[NSString stringWithFormat:@"%s/Library/LaunchDaemons", jb]];
    }
    [dirs addObject:@"/var/jb/Library/LaunchDaemons"];
    [dirs addObject:@"/var/jb/var/jb/Library/LaunchDaemons"];

    NSDictionary *plist = @{
        @"Label": @"com.cola.airplayremote.daemon",
        @"ProgramArguments": @[[NSString stringWithUTF8String:real]],
        @"RunAtLoad": @YES,
        @"KeepAlive": @{@"SuccessfulExit": @NO},
        @"ThrottleInterval": @10,
        @"UserName": @"root",
        @"EnvironmentVariables": @{@"PATH": @"/var/jb/usr/bin:/usr/bin:/bin:/usr/sbin:/sbin"},
    };

    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *d in dirs) {
        NSString *p = [d stringByAppendingPathComponent:@"com.cola.airplayremote.daemon.plist"];
        if ([seen containsObject:p]) continue;
        [seen addObject:p];

        // 目录不存在就建；建不出来说明这一层是只读的（也可能只是不存在）
        NSError *err = nil;
        [fm createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:&err];
        if (![fm fileExistsAtPath:d]) {
            ARLogI(@"install-plist：跳过 %@（目录不存在：%@）", d, err.localizedDescription ?: @"?");
            continue;
        }
        BOOL ok = [plist writeToFile:p atomically:YES];
        ARLogI(@"install-plist：%@ %@", ok ? @"写入" : @"失败", p);
    }
}

/**
 * 自分离 + 自守护。
 *
 * 这一步是这次的核心。1.1.4 里我是从 postinst 直接 `nohup &` 起的，
 * 它和安装脚本在同一个进程组／会话里 —— dpkg 一结束，包管理器收尾时
 * 会给整组发 SIGTERM，日志里就是：
 *     20:50:28 启动 ... 20:50:34 收到 SIGTERM
 * 六秒，正好是安装脚本收尾的时间。
 *
 * daemon(0,0) 会 setsid 脱离控制终端和原会话，之后安装会话怎么死都
 * 波及不到它。外面再套一层 fork 守护：真崩了（比如 5 秒内退出）自动重拉，
 * 连续 5 次都秒退就放弃，避免死循环。
 */
static int ARSupervise(void) {
    int rapid = 0;
    for (;;) {
        pid_t pid = fork();
        if (pid < 0) {
            ARLogI(@"launcher：fork 失败：%s", strerror(errno));
            return 1;
        }
        if (pid == 0) return 0;          // 子进程：回 main 继续跑服务

        time_t started = time(NULL);
        int st = 0;
        waitpid(pid, &st, 0);

        if (time(NULL) - started > 30) rapid = 0;
        else rapid++;

        if (rapid > 5) {
            ARLogI(@"launcher：连续 %d 次启动即退出，放弃（看上面的错误）", rapid);
            return 1;
        }
        ARLogI(@"launcher：服务进程退出（status=%d），2 秒后重启", st);
        sleep(2);
    }
}

/// 指定端口有没有人在应答。给 postinst 和人工排查用。
static int ARStatusOn(uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        printf("down\n");
        return 1;
    }
    struct sockaddr_in a;
    memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET;
    a.sin_len = sizeof(a);
    a.sin_port = htons(port);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    struct timeval tv = {1, 0};
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    int r = connect(fd, (struct sockaddr *)&a, sizeof(a));
    close(fd);
    if (r == 0) {
        printf("up %u\n", port);
        return 0;
    }
    printf("down %u\n", port);
    return 1;
}

/// launchd 会把 stdout/stderr 一路追加，久了能撑到几十兆。启动时收一下。
static void ARTrimLogFile(void) {
    NSString *path = @"/var/mobile/Library/Logs/AirPlayRemote/daemon.log";
    NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    if (!attr) return;
    unsigned long long size = [attr[NSFileSize] unsignedLongLongValue];
    if (size < 1024 * 1024) return;          // 1MB 以内不动
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

/**
 * 端口被占时不要直接退出。
 *
 * 最常见的情况是手机 App 先起来了，App 进程内的兜底服务把 6100 占了；
 * 老逻辑在这里 `return 0`，而 plist 里 KeepAlive.SuccessfulExit=false
 * 表示"正常退出不重启" —— 于是 daemon 永久性不工作，用户只看到
 * "服务来源：应用内兜底"，触摸怎么点都没反应。
 *
 * 改成重试：App 退到后台被杀、或者用户手动关掉 App 之后，
 * 我们能立刻接管；实在抢不到就退出让 launchd 10 秒后再来。
 */
/*
 * 插件（SpringBoard 里的 tweak）是主路，daemon 只是备胎。
 *
 * 如果端口上已经有服务应答，说明插件（或者另一个 daemon）在了 ——
 * daemon 就不抢，直接退出。反过来（没人应答）才由 daemon 接管，
 * 保证车机至少能连上、状态能查。
 */
static BOOL ARPortAlreadyServed(uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NO;
    struct sockaddr_in a;
    memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET;
    a.sin_len = sizeof(a);
    a.sin_port = htons(port);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    struct timeval tv = {1, 0};
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    int r = connect(fd, (struct sockaddr *)&a, sizeof(a));
    close(fd);
    return r == 0;
}

static void ARStartServerRetry(int attempt) {
    // 只绑一个端口，值来自配置（设置页「反控端口」）或 --port。
    uint16_t port = [[ARServer shared] port];
    if (ARPortAlreadyServed(port)) {
        ARLogI(@"端口 %u 已有服务在应答（插件优先），daemon 不接管", port);
        exit(0);
    }
    if ([[ARServer shared] start]) {
        ARLogI(@"就绪，等待车机连接（端口 %u，第 %d 次尝试）", port, attempt);
        return;
    }
    /*
     * 两个端口都被占：几乎一定是 App 进程里的兜底服务抢先了。
     * 以前这里 60 秒后 exit(0)，而 plist 写的是 SuccessfulExit=false，
     * launchd 就不会再拉 —— 于是 daemon 永久性不工作。
     * 现在改成长期重试（10 秒一次，坚持 30 分钟），App 一让位就接管。
     */
    if (attempt >= 180) {
        ARLogI(@"端口 %u 一直被占（30 分钟），先退出，等下次开机或手动重启", port);
        exit(0);
    }
    ARLogI(@"端口 %u 被占（第 %d 次），10 秒后重试", port, attempt);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool { ARStartServerRetry(attempt + 1); }
    });
}

int main(int argc, char *argv[]) {
    // 第一件事：证明"这个进程真的被执行到了"，而且是 root。落在任何别的调用之前。
    ARWriteBootMarker("exec");

    // postinst 会用这个自检：返回 0 说明二进制能被 exec（没被 amfi 拒），
    // 返回 137 / Killed: 9 就说明签名这一关过不去。
    // 先处理 --port：它必须在 --status / 起服务之前生效
    for (int i = 1; i + 1 < argc; i++) {
        if (strcmp(argv[i], "--port") == 0) {
            int p = atoi(argv[i + 1]);
            if (p >= 1024 && p <= 65535) {
                [[ARServer shared] overridePort:(uint16_t)p];
            } else {
                printf("端口 %s 不合法（1024-65535）\n", argv[i + 1]);
                return 2;
            }
        }
    }

    BOOL wantDaemon = NO;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--selftest") == 0) {
            printf("selftest ok v=%s uid=%d euid=%d\n", AR_VERSION_C, getuid(), geteuid());
            return 0;
        }
        if (strcmp(argv[i], "--status") == 0) {
            return ARStatusOn([[ARServer shared] port]) == 0 ? 0 : 1;
        }
        if (strcmp(argv[i], "--install-plist") == 0) {
            @autoreleasepool { ARInstallPlist(); }
            return 0;
        }
        if (strcmp(argv[i], "--daemonize") == 0) wantDaemon = YES;
    }

    if (wantDaemon) {
        /*
         * 标准的双 fork 自分离，必须在起线程 / runloop 之前做。
         *
         * 第一层 fork 让调用方（postinst）立刻拿到返回码 —— 这一步不能少，
         * 否则安装脚本会一直挂在这里等守护循环，dpkg 直接卡死。
         * 然后 setsid 脱离原会话，第二层 fork 保证自己不是会话首进程
         * （不是会话首进程就永远不会重新获得控制终端）。
         *
         * 从这一刻起 dpkg / 包管理器收尾时给原进程组发的 SIGTERM 就打不到它了。
         */
        pid_t pid = fork();
        if (pid < 0) {
            ARWriteBootMarker("daemonize-failed");
            return 1;
        }
        if (pid > 0) return 0;        // 调用方：立刻返回

        setsid();
        pid = fork();
        if (pid < 0) _exit(1);
        if (pid > 0) _exit(0);

        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            dup2(devnull, STDOUT_FILENO);
            dup2(devnull, STDERR_FILENO);
            if (devnull > STDERR_FILENO) close(devnull);
        }
        chdir("/");

        if (ARSupervise() != 0) _exit(0);
        ARWriteBootMarker("daemon");
    }

    @autoreleasepool {
        ARTrimLogFile();
        ARLogI(@"airplayremoted 启动（v%@，pid %d，root=%d）",
               AR_VERSION, getpid(), getuid() == 0);

        ARSetupScreenSize(argc, argv);

        // 注入通道：解析 IOKit 符号 + 起 monitor 抓 senderID
        if (![[ARHID shared] start]) {
            ARLogI(@"IOKit 符号解析失败，触摸注入不可用");
        }

        uint16_t dport = [[ARServer shared] port];
        if (ARPortAlreadyServed(dport)) {
            ARLogI(@"端口 %u 已有服务（插件优先），daemon 退出", dport);
            exit(0);
        }
        BOOL ok = [[ARServer shared] start];
        if (!ok) {
            ARLogI(@"端口 %u 绑定失败，转入重试", dport);
            ARStartServerRetry(1);
        }

        // launchd 停止服务时发 SIGTERM；这里干净收尾，把按着的手指放开
        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);
        signal(SIGPIPE, SIG_IGN);

        dispatch_source_t sigSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL,
                                                          SIGTERM, 0,
                                                          dispatch_get_global_queue(0, 0));
        dispatch_source_set_event_handler(sigSrc, ^{
            ARLogI(@"收到 SIGTERM，准备退出");
            [[ARHID shared] releaseAll];
            [[ARServer shared] stop];
            exit(0);
        });
        dispatch_resume(sigSrc);

        if (ok) {
            ARLogI(@"就绪，监听端口 %u —— 车机端「反控端口」填同一个值",
                   [[ARServer shared] port]);
        }

        // senderID 的 monitor 挂在 main run loop 上，必须让它跑起来
        CFRunLoopRun();
    }
    return 0;
}
