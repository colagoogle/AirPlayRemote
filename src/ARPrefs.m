//
//  ARPrefs.m
//  AirPlayRemote
//

#import "ARPrefs.h"
#import <sys/stat.h>
#import <unistd.h>

/*
 * 配置一律走这个文件，不用 NSUserDefaults。
 *
 * 原因：跑在不同进程里的三方必须看到同一份配置。
 *   - App            有 no-container entitlement，NSUserDefaults(suite)
 *                    落在 /var/mobile/Library/Preferences/<suite>.plist
 *   - SpringBoard 插件  它有自己独立的沙盒容器，NSUserDefaults(suite)
 *                    落到另一个路径 —— App 改端口插件看不见，就是这么来的
 *   - root daemon      NSUserDefaults 落 /var/root/Library/Preferences，
 *                    又是第三份
 *
 * 直接读写固定路径，三方看到的是同一个文件。
 * 不做缓存：配置改动频率极低，读盘成本可以忽略，
 * 换来的是"App 一改，其它进程下一次读就是新的"。
 */
static NSString *ARPrefsPath(void) {
    return @"/var/mobile/Library/Preferences/com.cola.airplayremote.plist";
}

@implementation ARPrefs

+ (instancetype)shared {
    static ARPrefs *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [ARPrefs new]; });
    return inst;
}

#pragma mark - 读

- (NSMutableDictionary *)snapshot {
    NSData *d = [NSData dataWithContentsOfFile:ARPrefsPath()];
    if (d.length == 0) return [NSMutableDictionary dictionary];
    id obj = [NSPropertyListSerialization propertyListWithData:d
                                                       options:NSPropertyListMutableContainers
                                                        format:NULL
                                                         error:NULL];
    if ([obj isKindOfClass:[NSMutableDictionary class]]) return obj;
    if ([obj isKindOfClass:[NSDictionary class]]) return [obj mutableCopy];
    return [NSMutableDictionary dictionary];
}

- (id)objectForKey:(NSString *)key {
    if (!key) return nil;
    return [self snapshot][key];
}

- (BOOL)boolForKey:(NSString *)key {
    id v = [self objectForKey:key];
    if (!v) return NO;
    if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    return NO;
}

- (NSInteger)integerForKey:(NSString *)key {
    id v = [self objectForKey:key];
    if (!v) return 0;
    if ([v isKindOfClass:[NSNumber class]]) return [v integerValue];
    if ([v isKindOfClass:[NSString class]]) return [v integerValue];
    return 0;
}

- (NSString *)stringForKey:(NSString *)key {
    id v = [self objectForKey:key];
    if (!v) return nil;
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v isKindOfClass:[NSNumber class]]) return [v stringValue];
    return nil;
}

#pragma mark - 写

- (void)setObject:(id)value forKey:(NSString *)key {
    if (!key) return;
    NSMutableDictionary *d = [self snapshot];
    if (value) d[key] = value;
    else [d removeObjectForKey:key];

    NSString *path = ARPrefsPath();
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    NSData *out = [NSPropertyListSerialization dataWithPropertyList:d
                                                             format:NSPropertyListBinaryFormat_v1_0
                                                            options:0
                                                              error:NULL];
    if (out) {
        if (![out writeToFile:path atomically:YES]) {
            [out writeToFile:path atomically:NO];
        }
        // mobile 要能读，root 要能写
        chmod(path.UTF8String, 0644);
        chown(path.UTF8String, 501, 501);
    }
}

- (void)setBool:(BOOL)value forKey:(NSString *)key {
    [self setObject:@(value) forKey:key];
}

- (void)setInteger:(NSInteger)value forKey:(NSString *)key {
    [self setObject:@(value) forKey:key];
}

- (void)synchronize {
    NSString *path = ARPrefsPath();
    NSDictionary *all = [self snapshot];
    NSData *out = [NSPropertyListSerialization dataWithPropertyList:all
                                                             format:NSPropertyListBinaryFormat_v1_0
                                                            options:0
                                                              error:NULL];
    if (!out) return;
    // 目录可能不存在（App 第一次跑）
    [[NSFileManager defaultManager] createDirectoryAtPath:@"/var/mobile/Library/Preferences"
                             withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:NULL];
    if (![out writeToFile:path atomically:YES]) {
        // 原子写失败（文件被占用等）就退回直接写
        [out writeToFile:path atomically:NO];
    }
    // mobile 要能读，root 要能写
    chmod(path.UTF8String, 0644);
    chown(path.UTF8String, 501, 501);
}

@end
