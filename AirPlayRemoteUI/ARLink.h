//
//  ARLink.h
//  AirPlayRemoteUI
//
//  连本机 127.0.0.1 上的插件端口。
//
//  必须保持长连接：插件是按"在线客户端数"决定要不要禁自动锁屏的，
//  每次请求新建连接会让 clientCount 在 0/1 之间抖，常亮反复开关。
//  App 连接时会先发 {"op":"hello","role":"ui"}，插件统计反控客户端时会把它排除掉。
//

#import <Foundation/Foundation.h>
#import "ARProtocol.h"

NS_ASSUME_NONNULL_BEGIN

@interface ARLink : NSObject

+ (instancetype)shared;

/// 当前是否连得上（最近一次请求成功）
@property (nonatomic, readonly) BOOL connected;
@property (nonatomic, readonly) uint16_t port;

/// 连接状态变化时回调（主线程）
@property (nonatomic, copy, nullable) void (^onStateChange)(BOOL connected);

/// 读配置里的端口，不主动重连
- (void)reloadPort;
- (void)setPort:(uint16_t)port;

/// 发一条请求并等响应。内部串行，可以随便并发调用。
- (void)request:(NSDictionary *)req reply:(ARReplyBlock)reply;

/// 断开后下次请求自动重连
- (void)reset;

@end

NS_ASSUME_NONNULL_END
