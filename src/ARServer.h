//
//  ARServer.h
//  AirPlayRemote
//
//  行分隔的 JSON over TCP。车机端起一个客户端连上来，发指令、读状态。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface ARServer : NSObject

+ (instancetype)shared;

/// 开始监听。端口从配置读（默认 6100），可在 start 之前用 overridePort 改。
- (BOOL)start;

/// 覆盖端口（命令行 --port 用）。必须在 start 之前调用。
- (void)overridePort:(uint16_t)p;

- (void)stop;

@property (nonatomic, readonly) BOOL running;
@property (nonatomic, readonly) uint16_t port;
@property (nonatomic, readonly) NSInteger clientCount;

@end

NS_ASSUME_NONNULL_END
