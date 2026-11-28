//
//  ARLog.m
//  AirPlayRemote
//

#import "ARLog.h"
#import <pthread.h>
#import <sys/stat.h>
#import <stdio.h>
#import <time.h>

/// 容量小一点也无所谓：App 每秒拉一次增量，正常不会追不上
static const NSUInteger kARLogCapacity = 600;

#pragma mark - Entry

@interface ARLogEntry ()
@property (nonatomic, readwrite) uint64_t seq;
@property (nonatomic, readwrite) NSTimeInterval time;
@property (nonatomic, readwrite) ARLogLevel level;
@property (nonatomic, copy, readwrite) NSString *message;
@end

@implementation ARLogEntry

- (NSDictionary *)dictionary {
    NSString *l = @"I";
    if (_level == ARLogLevelWarn) l = @"W";
    else if (_level == ARLogLevelError) l = @"E";
    return @{
        @"seq": @(_seq),
        @"t":   @(_time),
        @"l":   l,
        @"m":   _message ?: @"",
    };
}

@end

#pragma mark - 缓冲

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableArray<ARLogEntry *> *gEntries = nil;
static uint64_t gSeq = 0;

static void AREnsureInit(void) {
    if (gEntries) return;
    gEntries = [NSMutableArray arrayWithCapacity:kARLogCapacity];
}

#if AR_DAEMON
/*
 * daemon 自己写日志文件。
 *
 * 之前依赖 LaunchDaemons plist 的 StandardErrorPath，结果是
 * daemon 明明在跑（boot.marker 有 pid、uid=0），daemon.log 却是空的 ——
 * launchd 打不开目标文件时不会报错，直接把输出丢掉。
 * 自己 fopen 写，成不成至少日志里会有痕迹。
 */
static void ARAppendToFile(NSString *msg) {
    static NSString *const kPath = @"/var/mobile/Library/Logs/AirPlayRemote/daemon.log";
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        mkdir("/var/mobile/Library", 0755);
        mkdir("/var/mobile/Library/Logs", 0755);
        mkdir("/var/mobile/Library/Logs/AirPlayRemote", 0755);
    });

    // 超过 2MB 直接清掉，root 进程没人替它轮转
    struct stat st;
    if (stat(kPath.UTF8String, &st) == 0 && st.st_size > 2 * 1024 * 1024) {
        unlink(kPath.UTF8String);
    }

    FILE *fp = fopen(kPath.UTF8String, "a");
    if (!fp) return;
    time_t now = time(NULL);
    struct tm tmv;
    localtime_r(&now, &tmv);
    char ts[32];
    strftime(ts, sizeof(ts), "%m-%d %H:%M:%S", &tmv);
    fprintf(fp, "%s %s\n", ts, msg.UTF8String);
    fclose(fp);
}
#endif

void ARLogv(ARLogLevel level, NSString *fmt, ...) {
    if (![fmt isKindOfClass:[NSString class]]) return;

    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    if (!msg) return;

    // 同时进系统日志：log stream / Console 一样看得到
    NSLog(@"[AirPlayRemote] %@", msg);

#if AR_DAEMON
    ARAppendToFile(msg);
#endif

    ARLogEntry *e = [ARLogEntry new];
    e.time = [[NSDate date] timeIntervalSince1970];
    e.level = level;
    e.message = msg;

    pthread_mutex_lock(&gLock);
    AREnsureInit();
    e.seq = ++gSeq;
    [gEntries addObject:e];
    if (gEntries.count > kARLogCapacity) {
        [gEntries removeObjectsInRange:NSMakeRange(0, gEntries.count - kARLogCapacity)];
    }
    pthread_mutex_unlock(&gLock);
}

NSArray<ARLogEntry *> *ARLogSince(uint64_t since, NSUInteger limit) {
    if (limit == 0 || limit > kARLogCapacity) limit = kARLogCapacity;

    pthread_mutex_lock(&gLock);
    AREnsureInit();
    // 从后往前找第一条 seq > since 的，省得每次都线性扫全表
    NSUInteger start = gEntries.count;
    for (NSUInteger i = gEntries.count; i > 0; i--) {
        if (gEntries[i - 1].seq <= since) break;
        start = i - 1;
    }
    NSUInteger end = gEntries.count;
    if (end - start > limit) start = end - limit;
    NSArray *out = [gEntries subarrayWithRange:NSMakeRange(start, end - start)];
    pthread_mutex_unlock(&gLock);

    return out;
}

uint64_t ARLogLatestSeq(void) {
    pthread_mutex_lock(&gLock);
    uint64_t s = gSeq;
    pthread_mutex_unlock(&gLock);
    return s;
}

NSUInteger ARLogCount(void) {
    pthread_mutex_lock(&gLock);
    AREnsureInit();
    NSUInteger n = gEntries.count;
    pthread_mutex_unlock(&gLock);
    return n;
}

void ARLogClearBuffer(void) {
    pthread_mutex_lock(&gLock);
    AREnsureInit();
    [gEntries removeAllObjects];
    pthread_mutex_unlock(&gLock);
}
