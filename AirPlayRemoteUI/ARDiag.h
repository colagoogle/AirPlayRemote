//
//  ARDiag.h
//  AirPlayRemoteUI
//
//  环境自检。装完插件连不上时，靠它把"卡在哪一环"一次性说清楚：
//  文件在不在、依赖能不能解析、端口有没有人听、握手通不通。
//

#import <Foundation/Foundation.h>

@interface ARDiag : NSObject

/// 逐行文本，直接丢给界面显示 / 复制
+ (NSArray<NSString *> *)run;

@end
