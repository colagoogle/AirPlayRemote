//
//  ARDiag.m
//  AirPlayRemoteUI
//

#import "ARDiag.h"
#import "ARBuiltin.h"
#import "ARProtocol.h"
#import "ARPrefs.h"
#import <UIKit/UIKit.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>
#import <string.h>
#import <mach-o/loader.h>
#import <mach/machine.h>
#import <limits.h>
#import <mach-o/fat.h>
#import <dlfcn.h>
#import <stdlib.h>

static const char *kDylibRel =
    "Library/MobileSubstrate/DynamicLibraries/AirPlayRemote.dylib";
static const char *kPlistRel =
    "Library/MobileSubstrate/DynamicLibraries/AirPlayRemote.plist";

#pragma mark - 小工具

static NSString *ARErrnoText(int e) {
    switch (e) {
        case 0:         return @"ok";
        case ENOENT:    return @"ENOENT 不存在";
        case EACCES:    return @"EACCES 没权限（App 看不到这一层）";
        case EPERM:     return @"EPERM 被系统拒绝";
        case ENOTDIR:   return @"ENOTDIR 上层不是目录";
        default:        return [NSString stringWithFormat:@"errno=%d", e];
    }
}

/// /var/jb 真实指向（roothide 下是个随机 jbroot）
static NSString *ARReadLink(NSString *path) {
    char buf[PATH_MAX] = {0};
    ssize_t n = readlink(path.UTF8String, buf, sizeof(buf) - 1);
    if (n <= 0) return nil;
    return [NSString stringWithUTF8String:buf];
}

/// 本次开机的时间点（用来判断标记文件是不是上一次开机留下的）
static NSTimeInterval ARBootTime(void) {
    struct timeval tv;
    size_t len = sizeof(tv);
    int mib[2] = {CTL_KERN, KERN_BOOTTIME};
    if (sysctl(mib, 2, &tv, &len, NULL, 0) != 0) return 0;
    return (NSTimeInterval)tv.tv_sec;
}

static NSString *ARDateText(NSTimeInterval t) {
    if (t <= 0) return @"—";
    static NSDateFormatter *f = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        f = [NSDateFormatter new];
        f.dateFormat = @"MM-dd HH:mm:ss";
    });
    return [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:t]];
}

/// 端口是否有人监听
static BOOL ARPortOpen(uint16_t port, int *outErr) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) { if (outErr) *outErr = errno; return NO; }

    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    struct sockaddr_in a;
    memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET;
    a.sin_len = sizeof(a);
    a.sin_port = htons(port);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    BOOL ok = NO;
    int e = 0;
    int r = connect(fd, (struct sockaddr *)&a, sizeof(a));
    if (r == 0) {
        ok = YES;
    } else if (errno == EINPROGRESS) {
        fd_set w;
        FD_ZERO(&w);
        FD_SET(fd, &w);
        struct timeval tv = {0, 300 * 1000};
        if (select(fd + 1, NULL, &w, NULL, &tv) > 0) {
            int soerr = 0;
            socklen_t l = sizeof(soerr);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &l) == 0 && soerr == 0) ok = YES;
            else e = soerr;
        } else {
            e = ETIMEDOUT;
        }
    } else {
        e = errno;
    }
    close(fd);
    if (outErr) *outErr = e;
    return ok;
}

/// 真的发一条 hello，看对面回不回、回的是什么角色
static NSString *ARHandshake(uint16_t port) {
    int e = 0;
    if (!ARPortOpen(port, &e)) {
        return [NSString stringWithFormat:@"没人监听 · %@", ARErrnoText(e)];
    }

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return @"socket 失败";

    struct sockaddr_in a;
    memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET;
    a.sin_len = sizeof(a);
    a.sin_port = htons(port);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&a, sizeof(a)) < 0) {
        int ce = errno;
        close(fd);
        return [NSString stringWithFormat:@"二次连接失败 · %@", ARErrnoText(ce)];
    }

    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    struct timeval tv = {0, 600 * 1000};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    const char *hello = "{\"op\":\"hello\",\"role\":\"diag\"}\n";
    send(fd, hello, strlen(hello), 0);

    fd_set rs;
    FD_ZERO(&rs);
    FD_SET(fd, &rs);
    struct timeval wait = {0, 600 * 1000};
    NSString *res = nil;
    if (select(fd + 1, &rs, NULL, NULL, &wait) > 0) {
        char buf[512] = {0};
        ssize_t n = recv(fd, buf, sizeof(buf) - 1, 0);
        if (n > 0) {
            res = [NSString stringWithFormat:@"有响应：%s", buf];
        } else {
            res = @"连上了但立刻被关闭（对端 accept 后断开）";
        }
    } else {
        res = @"连上了但 600ms 没有回包（端口被别的程序占着，或者服务卡住）";
    }
    close(fd);
    return res;
}

#pragma mark - dylib 检查

/*
 * 解析 Mach-O 的架构。
 *
 * 设备是 A14（arm64e），SpringBoard 是 arm64e 进程，注入器只认 arm64e slice：
 *   thin arm64  → 静默跳过，"文件都在但加载标记永远不出现"（1.2.4 证实）
 *   Linux 工具链编的 arm64e → PAC ABI 不对，加载即崩（1.2.2/1.2.3 的安全模式）
 *   macOS 编的 arm64e thin → 唯一正确组合，ZXTouch rootless 同款路径
 */
static NSString *ARMachOType(NSData *d) {
    if (d.length < 32) return @"文件太小，不是可执行文件";
    const uint8_t *p = d.bytes;
    uint32_t magic = *(const uint32_t *)p;

    if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        // fat：列出每个 slice
        //
        // 注意 fat_arch 里的 cputype/cpusubtype 是小端，
        // 而 fat_header 的 magic 是大端 —— 混着读会得到
        // cputype=201326593 这种荒谬值（之前真出现过）。
        uint32_t n = CFSwapInt32(*(const uint32_t *)(p + 4));
        NSMutableArray *slices = [NSMutableArray array];
        for (uint32_t i = 0; i < n && i < 8; i++) {
            const struct fat_arch *a = (const struct fat_arch *)(p + 8 + i * sizeof(struct fat_arch));
            uint32_t ct = (uint32_t)a->cputype;
            uint32_t st = (uint32_t)a->cpusubtype & 0x00ffffff;
            if (ct == CPU_TYPE_ARM64) {
                [slices addObject:(st == CPU_SUBTYPE_ARM64E) ? @"arm64e" : @"arm64"];
            } else {
                [slices addObject:[NSString stringWithFormat:@"cputype=%u", ct]];
            }
        }
        return [NSString stringWithFormat:@"✗✗ fat（%@）— fat tweak 会崩 SpringBoard，必须单 slice arm64",
                [slices componentsJoinedByString:@" + "]];
    }

    if (magic == MH_MAGIC_64) {
        const struct mach_header_64 *h = (const struct mach_header_64 *)p;
        uint32_t st = (uint32_t)h->cpusubtype & 0x00ffffff;
        if (h->cputype == CPU_TYPE_ARM64) {
            if (st == CPU_SUBTYPE_ARM64E) {
                return [NSString stringWithFormat:
                        @"✓ arm64e thin (cpusubtype=%u) — 正确", st];
            }
            return [NSString stringWithFormat:
                    @"✗ arm64 (cpusubtype=%u) — arm64e 进程的注入器不会加载 arm64 slice，"
                    @"装了也白装", st];
        }
        return [NSString stringWithFormat:@"Mach-O cputype=%d（不是 arm64）", h->cputype];
    }
    if (magic == MH_MAGIC) return @"Mach-O 32 位（装错包了）";
    return @"不是 Mach-O，文件可能损坏";
}

/// 有没有 LC_CODE_SIGNATURE —— 没签名的 dylib 在开 amfi 校验的环境里会被拒
static BOOL ARCodeSigned(NSData *d) {
    if (d.length < 32) return NO;
    const uint8_t *base = d.bytes;
    const struct mach_header_64 *h = (const struct mach_header_64 *)base;
    if (h->magic != MH_MAGIC_64) return NO;

    uint32_t off = sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < h->ncmds && off + 8 <= d.length; i++) {
        const struct load_command *lc = (const struct load_command *)(base + off);
        if (lc->cmdsize < 8 || off + lc->cmdsize > d.length) break;
        if (lc->cmd == LC_CODE_SIGNATURE) return YES;
        off += lc->cmdsize;
    }
    return NO;
}

/// 列出 LC_LOAD_DYLIB。系统库统一标"必然可解析"，不再谎报缺失。
static NSArray<NSString *> *ARDependencies(NSData *d) {
    NSMutableArray *out = [NSMutableArray array];
    if (d.length < 32) return out;

    const uint8_t *base = d.bytes;
    const struct mach_header_64 *h = (const struct mach_header_64 *)base;
    if (h->magic != MH_MAGIC_64) return out;

    uint32_t off = sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < h->ncmds && off + 8 <= d.length; i++) {
        const struct load_command *lc = (const struct load_command *)(base + off);
        if (lc->cmdsize < 8 || off + lc->cmdsize > d.length) break;

        if (lc->cmd == LC_LOAD_DYLIB || lc->cmd == LC_LOAD_WEAK_DYLIB ||
            lc->cmd == LC_REEXPORT_DYLIB) {
            const struct dylib_command *dc = (const struct dylib_command *)lc;
            uint32_t so = dc->dylib.name.offset;
            if (so < lc->cmdsize) {
                const char *name = (const char *)(base + off + so);
                NSString *s = [NSString stringWithUTF8String:name] ?: @"?";

                /*
                 * 关键：这里是 App 进程在查。
                 * roothide 把根重定向到 jbroot，/usr/lib 和 /System 在这层视图里
                 * 根本不存在 —— access() 一定失败，但这跟 dyld 在 SpringBoard 里
                 * 能不能解出来毫无关系。所以系统库一律不判存在性，
                 * 只有非系统绝对路径才真正去查。
                 */
                NSString *mark;
                if ([s hasPrefix:@"/usr/lib/"] || [s hasPrefix:@"/System/"]) {
                    mark = @"（系统库，必然可解析）";
                } else if ([s hasPrefix:@"@rpath"] || [s hasPrefix:@"@loader_path"] ||
                           [s hasPrefix:@"@executable_path"]) {
                    mark = @"（相对路径，运行时解析）";
                } else if (s.length && [s characterAtIndex:0] == '/') {
                    mark = (access(s.UTF8String, F_OK) == 0) ? @"✓" : @"✗ 找不到";
                } else {
                    mark = @"?";
                }
                [out addObject:[NSString stringWithFormat:@"  %@  %@", s, mark]];
            }
        }
        off += lc->cmdsize;
    }
    return out;
}

/// 注入器本体在不在（不在的话 plist 写得再对也没人读）
static NSArray<NSString *> *ARInjectorPaths(NSArray<NSString *> *roots) {
    NSArray *rels = @[
        @"usr/lib/libellekit.dylib",
        @"usr/lib/libhooker.dylib",
        @"usr/lib/libsubstrate.dylib",
        @"Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate",
        @"usr/lib/TweakInject.dylib",
    ];
    NSMutableArray *hit = [NSMutableArray array];
    for (NSString *root in roots) {
        for (NSString *rel in rels) {
            NSString *p = [root stringByAppendingPathComponent:rel];
            if (access(p.UTF8String, F_OK) == 0) [hit addObject:p];
        }
    }
    return hit;
}

/// 注入目录里还有别的 tweak 吗 —— 有的话说明注入器本身是工作的
static NSArray<NSString *> *ARListInjectDir(NSString *root) {
    NSString *dir = [root stringByAppendingPathComponent:
                     @"Library/MobileSubstrate/DynamicLibraries"];
    NSArray *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir
                                                                        error:nil];
    NSMutableArray *names = [NSMutableArray array];
    for (NSString *n in items) {
        if ([n hasSuffix:@".dylib"] || [n hasSuffix:@".plist"]) {
            [names addObject:n];
        }
    }
    return [names sortedArrayUsingSelector:@selector(compare:)];
}

#pragma mark - plist 与加载测试

static NSString *ARFormatName(NSPropertyListFormat f) {
    switch (f) {
        case NSPropertyListBinaryFormat_v1_0: return @"二进制";
        case NSPropertyListXMLFormat_v1_0:    return @"XML";
        default:                              return @"未知";
    }
}

/*
 * 人类可读地总结一份 tweak plist。
 * 除了 Filter 内容，还要报格式 —— 注入器读 plist 走的是 libplist，
 * 对 XML 的支持在各家越狱里参差不齐，二进制才是通行做法。
 */
static NSString *ARPlistDigest(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:nil];
    if (!data) return @"✗ 读不到文件";

    NSPropertyListFormat fmt = 0;
    NSError *e = nil;
    NSDictionary *d = [NSPropertyListSerialization propertyListWithData:data
                                                               options:NSPropertyListImmutable
                                                                format:&fmt
                                                                 error:&e];
    if (!d) {
        return [NSString stringWithFormat:@"✗ 解析不出来（%@）：%@",
                ARFormatName(fmt), e.localizedDescription ?: @"未知错误"];
    }

    id filter = d[@"Filter"];
    if (![filter isKindOfClass:[NSDictionary class]]) {
        return [NSString stringWithFormat:@"✗ %@，但没有 Filter 字典（只有：%@）",
                ARFormatName(fmt), [[d allKeys] componentsJoinedByString:@", "]];
    }
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *k in [[filter allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        id v = filter[k];
        if ([v isKindOfClass:[NSArray class]]) {
            [parts addObject:[NSString stringWithFormat:@"%@=[%@]", k,
                              [v componentsJoinedByString:@", "]]];
        } else {
            [parts addObject:[NSString stringWithFormat:@"%@=%@", k, v]];
        }
    }
    // 二进制是 ElleKit 的硬要求，XML 会被静默跳过
    BOOL isBin = (fmt == NSPropertyListBinaryFormat_v1_0);
    return [NSString stringWithFormat:@"%@ %@  %@", isBin ? @"✓" : @"✗", ARFormatName(fmt),
            [parts componentsJoinedByString:@"  "]];
}

/// 从注入目录里挑一个"确实在正常工作"的 tweak 的 plist 做对照
static NSString *ARPeerPlist(NSString *dir) {
    NSArray *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
    for (NSString *n in @[@"Crane.plist", @"CCSupport.plist", @"CarBridge.plist",
                          @"PreferenceLoader.plist", @"SingleMute.plist"]) {
        if ([items containsObject:n]) return [dir stringByAppendingPathComponent:n];
    }
    for (NSString *n in items) {
        if ([n hasSuffix:@".plist"] && ![n isEqualToString:@"AirPlayRemote.plist"]) {
            return [dir stringByAppendingPathComponent:n];
        }
    }
    return nil;
}

/*
 * 静态检查 dylib 能不能被加载。
 *
 * 【重要】这里绝不能真的 dlopen。
 *
 * dlopen 会执行 dylib 里的 __attribute__((constructor))。构造函数里会
 * 摸 SpringBoard 私有类、装 hook —— 在 App 进程里跑那些东西就是自杀，
 * 表现是"点一下诊断页，App 就闪退"。
 *
 * 之前用 AR_PROBE 环境变量挡了一下，但那只覆盖了构造函数的前半段，
 * 后面照样会走到装 hook 的路径。现在构造函数里加了进程身份判断
 * （不在 SpringBoard 就只落标记），双保险。
 *
 * 静态检查能做到的事：确认 Mach-O 头合法、架构对、依赖路径正常、
 * 签名段存在。这些恰好覆盖"文件损坏 / 架构不对 / 依赖缺失"三类真问题。
 */
static NSString *ARLoadTest(NSString *path) {
    NSData *d = [NSData dataWithContentsOfFile:path options:0 error:nil];
    if (d.length < 32) {
        return [NSString stringWithFormat:@"✗ 文件太小或读不出来（%lu 字节）",
                (unsigned long)d.length];
    }

    const uint8_t *p = d.bytes;
    uint32_t magic = *(const uint32_t *)p;

    if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        return @"✗ fat 二进制 —— roothide 加载 fat tweak 会崩 SpringBoard（进安全模式）";
    }
    if (magic != MH_MAGIC_64) {
        return @"✗ 不是 64 位 Mach-O";
    }

    const struct mach_header_64 *h = (const struct mach_header_64 *)p;
    if (h->cputype != CPU_TYPE_ARM64) {
        return [NSString stringWithFormat:@"✗ cputype=%d（不是 arm64）", h->cputype];
    }
    uint32_t st = (uint32_t)h->cpusubtype & 0x00ffffff;
    if (st != CPU_SUBTYPE_ARM64E) {
        return [NSString stringWithFormat:
                @"✗ cpusubtype=%u（是 arm64 不是 arm64e，注入器不会加载）", st];
    }

    // 依赖的库：非标准路径才可能是问题（系统路径在设备上必然存在）
    NSMutableArray<NSString *> *odd = [NSMutableArray array];
    uint32_t off = sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < h->ncmds && off + 8 <= d.length; i++) {
        const struct load_command *lc = (const struct load_command *)(p + off);
        if (lc->cmdsize < 8 || off + lc->cmdsize > d.length) break;
        if (lc->cmd == LC_LOAD_DYLIB) {
            const struct dylib_command *dc = (const struct dylib_command *)lc;
            const char *nm = (const char *)(p + dc->dylib.name.offset);
            if (nm[0] == '/' && strncmp(nm, "/usr/lib/", 8) != 0 &&
                strncmp(nm, "/System/", 8) != 0) {
                [odd addObject:[NSString stringWithUTF8String:nm]];
            }
        }
        off += lc->cmdsize;
    }
    if (odd.count) {
        return [NSString stringWithFormat:@"✗ 依赖了非标准路径的库：%@",
                [odd componentsJoinedByString:@", "]];
    }

    // 变量名不能叫 signed —— 那是 C++ 关键字
    BOOL hasSignature = ARCodeSigned(d);
    return [NSString stringWithFormat:@"✓ 结构合法 · arm64e ✓ · 签名 %@"
            @"（不实际 dlopen，避免构造函数在 App 里跑）",
            hasSignature ? @"✓" : @"✗"];
}

#pragma mark -

@implementation ARDiag

+ (NSArray<NSString *> *)run {
    NSMutableArray<NSString *> *L = [NSMutableArray array];

    UIDevice *dev = [UIDevice currentDevice];
    [L addObject:[NSString stringWithFormat:@"== 设备 ==\n%@ · iOS %@ · pid %d · 开机 %@",
                  dev.model, dev.systemVersion, getpid(), ARDateText(ARBootTime())]];

    // ── 越狱根目录 ──────────────────────────────────────────────
    [L addObject:@"\n== 越狱根 ==\n"];
    struct stat st;
    if (lstat("/var/jb", &st) != 0) {
        [L addObject:[NSString stringWithFormat:@"/var/jb  不存在 · %@", ARErrnoText(errno)]];
    } else if (S_ISLNK(st.st_mode)) {
        [L addObject:[NSString stringWithFormat:@"/var/jb  → %@", ARReadLink(@"/var/jb") ?: @"(读不到)"]];
    } else {
        [L addObject:@"/var/jb  真实目录"];
    }

    // roothide 的 jbroot 是随机目录，App 有机会从这里看到真实内容
    NSMutableArray<NSString *> *roots = [[ARBuiltin jailbreakRoots] mutableCopy];
    [roots addObject:@"/"];
    [L addObject:[NSString stringWithFormat:@"候选根 %lu 个（含 .jbroot-* %lu 个）",
                  (unsigned long)roots.count,
                  (unsigned long)([ARBuiltin jailbreakRoots].count - 1)]];

    // ── 注入器 ──────────────────────────────────────────────────
    [L addObject:@"\n== 注入器 ==\n"];
    NSArray *injectors = ARInjectorPaths(roots);
    if (injectors.count) {
        [L addObject:[injectors componentsJoinedByString:@"\n"]];
    } else {
        [L addObject:@"ElleKit / Substrate / libhooker 一个都没找到\n"
                 "→ 越狱没装注入器，dylib 永远不会被加载"];
    }

    // 注入目录里有没有别的 tweak（判断是"注入器坏了"还是"只有我没加载"）
    NSMutableArray *dirReport = [NSMutableArray array];
    for (NSString *root in roots) {
        NSArray *names = ARListInjectDir(root);
        if (names.count == 0) continue;
        [dirReport addObject:[NSString stringWithFormat:@"%@\n  %@",
                              [root stringByAppendingPathComponent:
                               @"Library/MobileSubstrate/DynamicLibraries"],
                              [names componentsJoinedByString:@"  "]]];
    }
    if (dirReport.count) {
        [L addObject:@"\n注入目录内容："];
        [L addObjectsFromArray:dirReport];
    }

    // ── dylib ───────────────────────────────────────────────────
    /*
     * 构建标记：deb 里放了一份 AirPlayRemote.build，
     * 写着版本、架构、编译时间。装完直接读它，
     * 就不用靠文件大小猜"装的是哪一版"了。
     */
    for (NSString *root in roots) {
        for (NSString *rel in @[@"usr/share/airplayremote/AirPlayRemote.build",
                                @"var/jb/usr/share/airplayremote/AirPlayRemote.build"]) {
            NSString *bp = [root stringByAppendingPathComponent:rel];
            NSString *txt = [NSString stringWithContentsOfFile:bp
                                                       encoding:NSUTF8StringEncoding
                                                          error:nil];
            if (txt.length) {
                [L addObject:[NSString stringWithFormat:@"\n== 构建标记 ==\n%@\n%@",
                              bp, txt]];
                break;
            }
        }
    }

    [L addObject:@"\n== 插件 dylib ==\n"];
    BOOL found = NO;
    NSString *dylibPath = nil;
    NSString *dylibDir = nil;
    NSMutableArray *plistLines = [NSMutableArray array];

    for (NSString *root in roots) {
        NSString *p = [root stringByAppendingPathComponent:
                       [NSString stringWithUTF8String:kDylibRel]];

        struct stat ds;
        if (stat(p.UTF8String, &ds) != 0) {
            [L addObject:[NSString stringWithFormat:@"%@\n  %@", p, ARErrnoText(errno)]];
            continue;
        }
        found = YES;
        if (!dylibPath) {
            dylibPath = p;
            dylibDir = [p stringByDeletingLastPathComponent];
        }
        NSData *d = [NSData dataWithContentsOfFile:p options:0 error:nil];
        /*
         * 权限必须能看到：ElleKit 加载 tweak 前会检查执行位，
         * 644 的 dylib 会被静默跳过 —— 表现就是"文件都在、就是不加载"。
         */
        mode_t m = ds.st_mode & 07777;
        BOOL exec = (m & 0111) != 0;
        [L addObject:[NSString stringWithFormat:@"%@\n  %llu 字节 · %@ · 签名 %@ · 权限 %04o %@",
                      p, (unsigned long long)ds.st_size,
                      d ? ARMachOType(d) : @"读不出来",
                      d ? (ARCodeSigned(d) ? @"✓" : @"✗ 没有签名段") : @"—",
                      (unsigned)m,
                      exec ? @"✓" : @"✗ 没有执行位"]];
        if (d) {
            NSArray *deps = ARDependencies(d);
            if (deps.count) {
                [L addObject:@"  依赖："];
                [L addObjectsFromArray:deps];
            }
        }

        // 同目录的 plist —— 注入器认的是「同名 .plist + .dylib」
        NSString *pl = [root stringByAppendingPathComponent:
                        [NSString stringWithUTF8String:kPlistRel]];
        if (access(pl.UTF8String, F_OK) == 0) {
            [plistLines addObject:[NSString stringWithFormat:@"%@  ✓", pl]];
        } else {
            [plistLines addObject:[NSString stringWithFormat:@"%@  ✗ 缺失", pl]];
        }
    }
    if (!found) {
        [L addObject:@"\n→ 一个都没找到。deb 没装上，或者装到了别的目录。"];
    } else if (plistLines.count) {
        [L addObject:@"\n同名 plist："];
        [L addObjectsFromArray:plistLines];
    }

    // ── 加载标记 ────────────────────────────────────────────────
    [L addObject:@"\n== 加载标记 ==\n"];
    NSDictionary *marker = [ARBuiltin loadedMarker];
    if (!marker) {
        [L addObject:@"文件不存在\n→ SpringBoard 从来没加载过这个 dylib（注入失败）"];
    } else {
        NSTimeInterval t = [marker[@"time"] doubleValue];
        BOOL stale = (ARBootTime() > 0 && t > 0 && t < ARBootTime() - 5);
        [L addObject:[NSString stringWithFormat:@"%@\n  stage=%@  pid=%@  ver=%@  时间=%@%@",
                      marker[@"path"], marker[@"stage"] ?: @"?",
                      marker[@"pid"] ?: @"?", marker[@"ver"] ?: @"?",
                      ARDateText(t),
                      stale ? @"（早于本次开机，是上次的残留）" : @""]];
        [L addObject:stale ? @"→ 本次开机后没重新加载过"
                           : @"→ dylib 被加载过，注入是通的"];
    }

    // ── plist 内容 ──────────────────────────────────────────────
    if (found && dylibPath) {
        [L addObject:@"\n== 我的 plist ==\n"];
        NSString *mine = [dylibDir stringByAppendingPathComponent:@"AirPlayRemote.plist"];
        [L addObject:[NSString stringWithFormat:@"%@\n  %@", mine, ARPlistDigest(mine)]];

        // 拿一个确实在跑的同门做对照 —— 格式差在哪一目了然
        NSString *peer = ARPeerPlist(dylibDir);
        if (peer) {
            [L addObject:@"\n== 对照（同目录里正在工作的 tweak）==\n"];
            [L addObject:[NSString stringWithFormat:@"%@\n  %@", peer, ARPlistDigest(peer)]];
        }

        // ── 让 dyld 亲自试一次 ───────────────────────────────────
        [L addObject:@"\n== 加载测试 ==\n"];
        [L addObject:ARLoadTest(dylibPath)];

        // 顺带说明一下标记文件的语义，省得看的人以为是残留
        NSDictionary *after = [ARBuiltin loadedMarker];
        if (after[@"stage"]) {
            NSString *st = after[@"stage"];
            NSString *explain;
            if ([st isEqualToString:@"up"]) {
                explain = @"ctor+up = dylib 进了 SpringBoard 并且服务起来了";
            } else if ([st isEqualToString:@"ctor"]) {
                explain = @"ctor = dylib 进了 SpringBoard，但主队列那步没跑完";
            } else if ([st isEqualToString:@"foreign"]) {
                explain = @"foreign = dylib 被别的进程加载了（不是 SpringBoard），"
                          @"已安全退出 —— 这是正常的";
            } else {
                explain = @"未知状态";
            }
            [L addObject:[NSString stringWithFormat:@"标记 stage=%@（%@）", st, explain]];
        }
    }

    // ── 端口 ────────────────────────────────────────────────────
    uint16_t port = ARDefaultPort;
    NSInteger pv = [[ARPrefs shared] integerForKey:ARKeyPort];
    if (pv >= 1024 && pv <= 65535) port = (uint16_t)pv;

    /*
     * daemon 只绑一个端口，就是设置页里「反控端口」这个值。
     * 所以诊断只探这一个 —— 显示出来的端口和车机端要填的一定是同一个数，
     * 不会再出现"看起来通了其实通在另一个端口"的情况。
     */
    NSString *handshake = ARHandshake(port);
    [L addObject:[NSString stringWithFormat:@"\n== 端口 %u（车机端填这个）==\n%@",
                  port, handshake]];

    // 从握手回包里抠出 source，决定下面怎么说
    NSString *source = nil;
    for (NSString *k in @[@"daemon", @"springboard", @"app"]) {
        NSString *needle = [NSString stringWithFormat:@"\"source\":\"%@\"", k];
        if ([handshake rangeOfString:needle].location != NSNotFound) { source = k; break; }
    }

    /*
     * 配置端口没人应答时，顺手看 6100 / 6000 有没有人。
     * 只报个信，不改任何东西 —— 典型场景是旧配置还写着 6000，
     * daemon 老实绑在 6000 上，而车机填的是 6100。
     */
    if (!source) {
        NSMutableArray<NSString *> *alts = [NSMutableArray array];
        for (NSNumber *n in @[@6100, @6000]) {
            if (n.unsignedShortValue == port) continue;
            NSString *h = ARHandshake(n.unsignedShortValue);
            if ([h rangeOfString:@"有响应"].location != NSNotFound) {
                [alts addObject:n.stringValue];
            }
        }
        if (alts.count) {
            [L addObject:[NSString stringWithFormat:
                          @"  ⚠️ %u 没人应答，但 %@ 上有服务 —— daemon 绑在了别的端口。\n"
                          @"  两个办法：车机端「反控端口」改成 %@，或者在这里把端口改回 %u 再重启服务。",
                          port, [alts componentsJoinedByString:@" / "],
                          alts.firstObject, port]];
        }
    }

    // ── 独立服务（daemon）───────────────────────────────────────
    //
    // 这才是现在的正路：不依赖注入，root 进程，launchd 看护。
    // 插件那条线留着只是万一，所以诊断里把 daemon 放前面判。
    [L addObject:@"\n== 独立服务（daemon）==\n"];

    NSString *binPath = nil;
    for (NSString *root in [ARBuiltin jailbreakRoots]) {
        NSString *p2 = [root stringByAppendingPathComponent:@"usr/bin/airplayremoted"];
        if (access(p2.UTF8String, F_OK) == 0) { binPath = p2; break; }
    }
    if (binPath) {
        NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:binPath error:nil];
        [L addObject:[NSString stringWithFormat:@"%@\n  %llu 字节 %@ 可执行",
                      binPath, [attr[NSFileSize] unsignedLongLongValue],
                      ([attr[NSFilePosixPermissions] intValue] & 0111) ? @"✓" : @"✗ 缺少执行位"]];
    } else {
        [L addObject:@"✗ 找不到 usr/bin/airplayremoted（deb 可能没装完）"];
    }

    /*
     * LaunchDaemons 的 plist：launchd 只有读到这个文件才会拉起 daemon。
     *
     * 这台机器上 dpkg 解包目录和 launchd 读取目录不是同一层，同一个 label
     * 可能有好几份 plist，内容还不一样（旧版写错的 Program 会留在原地）。
     * 所以这里把所有候选都列出来，带修改时间和 Program，一眼看出哪份是新的。
     */
    NSMutableArray<NSString *> *ldCandidates = [NSMutableArray array];
    for (NSString *root in [ARBuiltin jailbreakRoots]) {
        for (NSString *rel in @[@"Library/LaunchDaemons", @"var/jb/Library/LaunchDaemons"]) {
            NSString *p2 = [[root stringByAppendingPathComponent:rel]
                            stringByAppendingPathComponent:@"com.cola.airplayremote.daemon.plist"];
            if (![ldCandidates containsObject:p2]) [ldCandidates addObject:p2];
        }
    }

    NSDateFormatter *df = [NSDateFormatter new];
    df.dateFormat = @"MM-dd HH:mm:ss";

    BOOL anyLD = NO;
    for (NSString *p2 in ldCandidates) {
        if (access(p2.UTF8String, F_OK) != 0) continue;
        anyLD = YES;
        NSDictionary *pl = [NSDictionary dictionaryWithContentsOfFile:p2];
        NSArray *args = pl[@"ProgramArguments"];
        NSString *prog = [args isKindOfClass:[NSArray class]] ? args.firstObject : nil;
        BOOL progOk = prog && access(prog.UTF8String, X_OK) == 0;
        NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:p2 error:nil];
        [L addObject:[NSString stringWithFormat:@"%@\n  Program = %@ %@\n  改动于 %@",
                      p2, prog ?: @"(读不到)",
                      progOk ? @"✓" : @"✗ 文件不存在或没执行位",
                      attr ? [df stringFromDate:attr[NSFileModificationDate]] : @"?"]];
    }
    if (!anyLD) {
        [L addObject:@"✗ 一个 LaunchDaemons plist 都没找到 —— launchd 不会拉起 daemon"];
    }

    // boot.marker 是 daemon 里第一行 C 代码写的，先落盘再碰任何 ObjC 运行时。
    //   没有它 → launchd 根本没 exec 到这个二进制（plist 没读到 / 路径错 / 没重启）
    //   有它没 daemon.log → 起来了但在进 main 之前就死了（dyld 缺库 / amfi 拒签）
    NSString *bootPath = @"/var/mobile/Library/Logs/AirPlayRemote/boot.marker";
    NSString *boot = [NSString stringWithContentsOfFile:bootPath
                                               encoding:NSUTF8StringEncoding
                                                  error:nil];
    if (boot.length) {
        NSArray<NSString *> *bl2 = [boot componentsSeparatedByString:@"\n"];
        NSMutableArray<NSString *> *keep = [NSMutableArray array];
        for (NSString *l in bl2) if (l.length) [keep addObject:l];
        NSUInteger take = MIN((NSUInteger)4, keep.count);
        [L addObject:[NSString stringWithFormat:@"\n启动标记 %@：\n%@",
                      bootPath,
                      [[keep subarrayWithRange:NSMakeRange(keep.count - take, take)]
                       componentsJoinedByString:@"\n"]]];
    } else {
        [L addObject:[NSString stringWithFormat:
                      @"\n✗ 没有 %@\n  → launchd 从来没 exec 过 airplayremoted。"
                      @"先确认装完是否重启过手机（关机再开），"
                      @"以及上面 Program 那一行是不是 ✓", bootPath]];
    }

    // postinst 把 launchctl 的返回码写在这里，比猜有用。
    // 三份日志，哪份在就用哪份（Filza / Sileo 装的写权限不一样）。
    NSString *installLog = nil;
    for (NSString *c in @[@"/var/mobile/Library/Logs/AirPlayRemote/install.log",
                          @"/var/jb/var/mobile/Library/Logs/AirPlayRemote/install.log",
                          @"/tmp/airplayremote-install.log"]) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:c]) { installLog = c; break; }
    }
    if (installLog) {
        NSString *ins = [NSString stringWithContentsOfFile:installLog
                                                  encoding:NSUTF8StringEncoding
                                                     error:nil];
        NSArray<NSString *> *ls = [ins componentsSeparatedByString:@"\n"];
        NSUInteger take = MIN((NSUInteger)30, ls.count);
        [L addObject:[NSString stringWithFormat:@"\n安装脚本输出（%@）：\n%@",
                      installLog,
                      [[ls subarrayWithRange:NSMakeRange(ls.count - take, take)]
                       componentsJoinedByString:@"\n"]]];
    } else {
        [L addObject:@"\n✗ 三个位置都读不到 install.log —— postinst 根本没执行"
                 @"（不是 dpkg 装的，或者脚本没跑起来）"];
    }

    // launchd 的日志能直接说明它是起来了还是反复退出
    NSString *logPath = @"/var/mobile/Library/Logs/AirPlayRemote/daemon.log";
    NSString *logText = [NSString stringWithContentsOfFile:logPath
                                                  encoding:NSUTF8StringEncoding
                                                     error:nil];
    if (logText.length) {
        NSArray<NSString *> *lines = [logText componentsSeparatedByString:@"\n"];
        NSUInteger take = MIN((NSUInteger)12, lines.count);
        NSArray<NSString *> *tail = [lines subarrayWithRange:NSMakeRange(lines.count - take, take)];
        [L addObject:[NSString stringWithFormat:@"\n最后 %lu 行 %@：\n%@",
                      (unsigned long)take, logPath,
                      [tail componentsJoinedByString:@"\n"]]];
    } else {
        [L addObject:[NSString stringWithFormat:@"\n读不到 %@（daemon 可能还没跑过）", logPath]];
    }

    // ── 对 App 自身能力的检查 ───────────────────────────────────
    [L addObject:@"\n== App ==\n"];
    [L addObject:[NSString stringWithFormat:@"内嵌服务：%@",
                  [ARBuiltin shared].running ? @"运行中（端口被它占着）" : @"未启动"]];
    const char *bl = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCreateWithType");
    [L addObject:[NSString stringWithFormat:@"IOHID 符号：%@（App 里只能看，发不出事件——缺 entitlement）",
                  bl ? @"可见" : @"不可见"]];

    // ── 结论 ────────────────────────────────────────────────────
    [L addObject:@"\n== 结论 ==\n"];
    NSString *src = source;
    if ([src isEqualToString:@"daemon"]) {
        [L addObject:@"服务跑在独立 daemon 里，这是最可靠的形态：\n"
                 "· 开机自启，App 退到后台也不影响\n"
                 "· root 身份，触摸注入有权限\n"
                 "· 想重启就 `launchctl kickstart -k system/com.cola.airplayremote.daemon`"];
    } else if ([src isEqualToString:@"springboard"]) {
        [L addObject:@"服务跑在 SpringBoard 注入的插件里（意外之喜，说明 plist 这次被认了）。\n"
                 "功能一样，但注入这条路在 roothide 上不稳，daemon 在的话会更省心。"];
    } else if ([src isEqualToString:@"app"]) {
        [L addObject:@"服务跑在 App 进程里。能验证，但不适合长期用：\n"
                 "· App 退后台会被挂起（除非开「后台常驻」）\n"
                 "· 沙盒没有 hid 权限，触摸注入发不出去\n"
                 "→ 看上面「独立服务」那段，daemon 没起来才是问题所在"];
    } else if (!binPath) {
        [L addObject:@"找不到 daemon 可执行文件 → deb 没装全，重装一次。"];
    } else {
        [L addObject:@"daemon 文件在，但端口没应答。看上面日志尾部：\n"
                 "· 反复出现「端口绑定失败」→ 有别的进程占着这个端口\n"
                 "· 只有启动没有后续 → launchd 没拉到它，检查 LaunchDaemons 里的 plist"];
    }

    return L;
}

@end
