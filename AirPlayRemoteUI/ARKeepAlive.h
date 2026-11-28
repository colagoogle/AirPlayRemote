//
//  ARKeepAlive.h
//  AirPlayRemoteUI
//
//  App 进程里的兜底服务有个天生短板：App 一退到后台，系统几秒内就把进程挂起，
//  端口跟着消失，车机再也连不上。
//
//  这里用最老实的办法 —— 循环播放一段全零 PCM，并在 Info.plist 里声明
//  UIBackgroundModes=audio。系统认为你在放音频，就不会挂起进程。
//  数据本身是静音的，不会出声，也不会打断用户正在放的音乐
//  （session 用了 MixWithOthers）。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface ARKeepAlive : NSObject

+ (instancetype)shared;

/// 开启后台保活。可重复调用。
- (void)start;
- (void)stop;

@property (nonatomic, readonly) BOOL running;

/// 用户偏好（存在 App 自己的 preferences 里，默认开）
+ (BOOL)preferred;
+ (void)setPreferred:(BOOL)on;

@end

NS_ASSUME_NONNULL_END
