//
//  ARBuiltin.h
//  AirPlayRemoteUI
//
//  App 内的兜底服务。
//
//  正常情况服务跑在 SpringBoard 里（由 deb 的 dylib 提供）。但只要 dylib 没被
//  注入（越狱环境不匹配、注入器没扫到、SpringBoard 没重启……），用户看到的就是
//  "插件连接：未连接"，而且完全不知道卡在哪一环。
//
//  这里在 App 进程里起同样的服务：探测 127.0.0.1:端口，没人监听就在本进程起一个。
//  好处是 —— 能立刻验证「服务端 + 触摸注入」这套逻辑本身是通的，把问题范围
//  从"整个插件"缩到"dylib 有没有加载"。
//

#import <Foundation/Foundation.h>

@interface ARBuiltin : NSObject

+ (instancetype)shared;

/// 本进程内是否已经起了服务
@property (nonatomic, readonly) BOOL running;

/// 探测端口；没人在听就在本进程启动服务（异步，回调在主线程）
- (void)ensureStarted:(void (^)(BOOL started))completion;

/// 关掉再起一次。端口卡在"连上了但不回包"时用这个自救
- (void)restart:(void (^)(BOOL started))completion;

/// 从后台回到前台时清一下状态，让下一轮重新探测
- (void)reset;

/// 候选越狱根目录：/var/jb、roothide 的 .jbroot-*、以及 "/"（rootful）
+ (NSArray<NSString *> *)jailbreakRoots;

/// 磁盘上是否存在插件 dylib；返回实际命中的绝对路径（没有则 nil）
+ (NSString *)installedDylibPath;

/// 插件 dylib 的加载标记。
/// dylib 的 constructor 一跑就会写这个文件，所以它存在 = SpringBoard 真的加载过；
/// 返回 nil = 从来没被注入。字段：stage(ctor/up) / pid / time / ver。
+ (NSDictionary<NSString *, NSString *> *)loadedMarker;

/// 标记文件路径（调试用）
+ (NSString *)loadedMarkerPath;

@end
