//
//  ARProtocol.h
//  AirPlayRemoteUI
//
//  App 和插件共享的协议常量。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 插件配置的偏好域（和插件里的 NSUserDefaults suite 一致）
static NSString *const ARPrefsSuite   = @"com.cola.airplayremote";
static NSString *const ARKeyPort      = @"port";
static NSString *const ARKeyToken     = @"token";
static NSString *const ARKeyAutoKeep  = @"autoKeepAwake";
static NSString *const ARKeyTouch     = @"touchEnabled";

static const uint16_t ARDefaultPort   = 6100;

/// resp 为 nil 时 err 一定有值
typedef void (^ARReplyBlock)(NSDictionary *_Nullable resp, NSError *_Nullable err);

NS_ASSUME_NONNULL_END
