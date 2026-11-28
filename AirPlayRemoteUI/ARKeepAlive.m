//
//  ARKeepAlive.m
//  AirPlayRemoteUI
//

#import "ARKeepAlive.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>

/// App 自己的偏好，和插件的 com.cola.airplayremote 分开存
static NSString *const kARKeyKeepAlive = @"backgroundKeepAlive";

/// 8 kHz / 单声道 / 16 bit / 1 秒全零，44 字节 WAV 头 + 16000 字节采样
static NSData *ARSilentWav(void) {
    const uint32_t sampleRate = 8000;
    const uint16_t channels   = 1;
    const uint16_t bits       = 16;
    const uint32_t frames     = sampleRate;
    const uint32_t dataBytes  = frames * channels * bits / 8;

    NSMutableData *d = [NSMutableData dataWithCapacity:44 + dataBytes];

    #define AR_APPEND(v) do { __typeof__(v) _tmp = (v); [d appendBytes:&_tmp length:sizeof(_tmp)]; } while (0)

    [d appendBytes:"RIFF" length:4];
    AR_APPEND((uint32_t)(36 + dataBytes));
    [d appendBytes:"WAVEfmt " length:8];
    AR_APPEND((uint32_t)16);                                   // fmt chunk 大小
    AR_APPEND((uint16_t)1);                                    // PCM
    AR_APPEND(channels);
    AR_APPEND(sampleRate);
    AR_APPEND((uint32_t)(sampleRate * channels * bits / 8));    // byte rate
    AR_APPEND((uint16_t)(channels * bits / 8));                 // block align
    AR_APPEND(bits);
    [d appendBytes:"data" length:4];
    AR_APPEND(dataBytes);

    #undef AR_APPEND

    // 采样区补 0
    [d increaseLengthBy:dataBytes];
    return d;
}

@implementation ARKeepAlive {
    AVAudioPlayer *_player;
    BOOL _running;
}

+ (instancetype)shared {
    static ARKeepAlive *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [ARKeepAlive new]; });
    return inst;
}

+ (NSUserDefaults *)prefs {
    /*
     * 用普通的 standardUserDefaults，不再用 initWithSuiteName。
     *
     * 之前用 suite 是为了让 App 的偏好和插件共享 —— 现在 ARPrefs 已经
     * 直接读写固定路径 /var/mobile/Library/Preferences/com.cola.airplayremote.plist，
     * 共享配置不靠 NSUserDefaults 了。
     *
     * 而且 no-container entitlement 已经去掉，带 suite 的 App 在 iOS 16 上
     * 启动时会被拒（表现就是点开闪退）。
     */
    return [NSUserDefaults standardUserDefaults];
}

+ (BOOL)preferred {
    NSUserDefaults *d = [self prefs];
    // 没设过默认开：不保活的话兜底服务等于没用
    if ([d objectForKey:kARKeyKeepAlive] == nil) return YES;
    return [d boolForKey:kARKeyKeepAlive];
}

+ (void)setPreferred:(BOOL)on {
    NSUserDefaults *d = [self prefs];
    [d setBool:on forKey:kARKeyKeepAlive];
    [d synchronize];
}

- (BOOL)running { return _running; }

- (void)start {
    if (_player.isPlaying) { _running = YES; return; }

    NSError *err = nil;
    AVAudioSession *s = [AVAudioSession sharedInstance];

    // MixWithOthers：别抢用户正在放的音乐，也别触发"正在播放"的错觉
    if (![s setCategory:AVAudioSessionCategoryPlayback
            withOptions:AVAudioSessionCategoryOptionMixWithOthers
                  error:&err]) {
        NSLog(@"[AirPlayRemoteUI] audio session 设置失败：%@", err.localizedDescription);
    }
    [s setActive:YES withOptions:0 error:&err];

    NSData *wav = ARSilentWav();
    _player = [[AVAudioPlayer alloc] initWithData:wav error:&err];
    if (!_player) {
        NSLog(@"[AirPlayRemoteUI] 静音播放器创建失败：%@", err.localizedDescription);
        _running = NO;
        return;
    }
    _player.numberOfLoops = -1;   // 无限循环
    _player.volume = 1.0;         // 数据本身是 0，音量不影响
    BOOL ok = [_player play];
    _running = ok;
    NSLog(@"[AirPlayRemoteUI] 后台保活 %@", ok ? @"已开启" : @"启动失败");
}

- (void)stop {
    [_player stop];
    _player = nil;
    _running = NO;
    [[AVAudioSession sharedInstance] setActive:NO
                                   withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                         error:nil];
    NSLog(@"[AirPlayRemoteUI] 后台保活已关闭");
}

@end
