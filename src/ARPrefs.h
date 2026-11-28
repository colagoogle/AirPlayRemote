//
//  ARPrefs.h
//  AirPlayRemote
//
//  统一配置层。
//
//  为什么需要它：插件跑在 SpringBoard（mobile），daemon 跑在 root。
//  NSUserDefaults 是按进程用户分域的，root 进程读的是 /var/root 下那份，
//  和 App 写的 /var/mobile 那份完全不是同一个文件 —— 直接用它会出现
//  "App 里改了端口，daemon 毫不知情"这种鬼问题。
//
//  所以：
//    - daemon 模式（AR_DAEMON）直接用 NSPropertyListSerialization 读写
//      /var/mobile/Library/Preferences/com.cola.airplayremote.plist，
//      也就是 App 的 NSUserDefaults 落盘的那个文件；
//    - 其它模式（插件 / App 内兜底）还是走 NSUserDefaults suite。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface ARPrefs : NSObject

+ (instancetype)shared;

- (nullable id)objectForKey:(NSString *)key;
- (BOOL)boolForKey:(NSString *)key;
- (NSInteger)integerForKey:(NSString *)key;
- (nullable NSString *)stringForKey:(NSString *)key;

- (void)setObject:(nullable id)value forKey:(NSString *)key;
- (void)setBool:(BOOL)value forKey:(NSString *)key;
- (void)setInteger:(NSInteger)value forKey:(NSString *)key;

/// 强制落盘
- (void)synchronize;

@end

NS_ASSUME_NONNULL_END
