//
//  ARLog.h
//  AirPlayRemote
//
//  SpringBoard 里的进程没法被 App 直接读日志，所以自己维护一个环形缓冲，
//  App 通过 TCP 的 {"op":"log"} 增量拉取。
//  每一条同时也走 NSLog，adb / log stream 照样能看。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(uint8_t, ARLogLevel) {
    ARLogLevelInfo = 0,
    ARLogLevelWarn = 1,
    ARLogLevelError = 2,
};

@interface ARLogEntry : NSObject
@property (nonatomic, readonly) uint64_t seq;
@property (nonatomic, readonly) NSTimeInterval time;
@property (nonatomic, readonly) ARLogLevel level;
@property (nonatomic, copy, readonly) NSString *message;

/// 转成协议用的字典 {seq, t, l, m}
- (NSDictionary *)dictionary;
@end

/// 写一条日志。level 用于 App 着色，fmt 只接受 NSString 格式化串。
void ARLogv(ARLogLevel level, NSString *fmt, ...) NS_FORMAT_FUNCTION(2, 3);

/// seq 严格递增，从 1 开始；环形覆盖后旧条目会被挤掉。
NSArray<ARLogEntry *> *ARLogSince(uint64_t since, NSUInteger limit);
uint64_t ARLogLatestSeq(void);
NSUInteger ARLogCount(void);
void ARLogClearBuffer(void);

#define ARLogI(fmt, ...) ARLogv(ARLogLevelInfo,  fmt, ##__VA_ARGS__)
#define ARLogW(fmt, ...) ARLogv(ARLogLevelWarn,  fmt, ##__VA_ARGS__)
#define ARLogE(fmt, ...) ARLogv(ARLogLevelError, fmt, ##__VA_ARGS__)
/// 兼容旧代码
#define ARLog(fmt, ...)  ARLogI(fmt, ##__VA_ARGS__)

NS_ASSUME_NONNULL_END
