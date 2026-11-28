//
//  ARPower.h
//  AirPlayRemote
//
//  两点能力：
//   1) 反控连着的时候禁用自动锁屏（keepAwake）—— 从源头避免 iOS 因息屏断开投屏
//   2) 已经黑了/锁了，点亮屏幕（wake）
//
//  注意：iOS 的 passcode 校验在 SEP 里，没有任何越狱 API 能绕过。
//  有密码的机器只能做到"亮屏 + 停在锁屏"，解锁要人自己划。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface ARPower : NSObject

+ (instancetype)shared;

/// 安装 idle timer / backlight 的 hook。可重复调用。
- (void)installHooks;

/// 当前屏幕状态。拿不到时 known = NO。
- (NSDictionary *)screenState;

/// 点亮屏幕。返回 YES 表示已经下发（不代表一定亮）。
/// 屏幕状态拿不到时会拒绝按电源键，避免把亮着的屏按熄。
- (BOOL)wake;
/// 无视状态判断，直接按电源键（可能把亮屏按熄）
- (BOOL)forceWake;

/// 开/关"保持常亮"。开启后自动锁屏不会触发。
- (void)setKeepAwake:(BOOL)on;
@property (nonatomic, readonly) BOOL keepAwake;

/// 实际挂上的 hook 类名，用于 /info 与日志
@property (nonatomic, copy, readonly) NSArray<NSString *> *installedHooks;

@end

NS_ASSUME_NONNULL_END
