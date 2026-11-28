//
//  main.m
//  AirPlayRemoteUI
//
//  手机端的控制界面。健康状态下它只是个瘦客户端：状态、开关、日志全走
//  127.0.0.1 的插件端口，不自己持有配置，避免和 SpringBoard 里那份对不上。
//
//  插件没被注入时，ARBuiltin 会在本进程起兜底服务，ARKeepAlive 负责让这个进程
//  别被系统挂起 —— 两者配合起来，即使注入一直失败，车机也能连上。
//

#import <UIKit/UIKit.h>
#import "ARControlController.h"
#import "ARLogController.h"
#import "ARDiagController.h"
#import "ARBuiltin.h"
#import "ARKeepAlive.h"

@interface ARAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation ARAppDelegate

- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];

    ARControlController *ctrl = [[ARControlController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    UINavigationController *nav1 = [[UINavigationController alloc] initWithRootViewController:ctrl];
    nav1.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"控制"
                                                    image:[UIImage systemImageNamed:@"slider.horizontal.3"]
                                                      tag:0];

    ARLogController *log = [[ARLogController alloc] init];
    UINavigationController *nav2 = [[UINavigationController alloc] initWithRootViewController:log];
    nav2.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"日志"
                                                    image:[UIImage systemImageNamed:@"text.alignleft"]
                                                      tag:1];

    // 诊断页：daemon 到底在不在、launchd 有没有拉到、日志尾部是什么
    ARDiagController *diag = [[ARDiagController alloc] init];
    UINavigationController *nav3 = [[UINavigationController alloc] initWithRootViewController:diag];
    nav3.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"诊断"
                                                    image:[UIImage systemImageNamed:@"stethoscope"]
                                                      tag:2];

    UITabBarController *tab = [[UITabBarController alloc] init];
    tab.viewControllers = @[nav1, nav2, nav3];
    self.window.rootViewController = tab;
    [self.window makeKeyAndVisible];

    // 插件没在跑的话，把本进程的服务拉起来，并保住后台运行
    if ([ARKeepAlive preferred]) [[ARKeepAlive shared] start];
    [[ARBuiltin shared] ensureStarted:nil];

    return YES;
}

- (void)applicationDidBecomeActive:(UIApplication *)app {
    // 系统可能抹掉过 audio session，回前台补一次
    if ([ARKeepAlive preferred] && ![ARKeepAlive shared].running) {
        [[ARKeepAlive shared] start];
    }
    [[ARBuiltin shared] reset];
    [[ARBuiltin shared] ensureStarted:nil];
}

- (void)applicationWillTerminate:(UIApplication *)app {
    [[ARKeepAlive shared] stop];
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([ARAppDelegate class]));
    }
}
