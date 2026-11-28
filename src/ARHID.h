//
//  ARHID.h
//  AirPlayRemote
//
//  直接向 backboardd 注入 digitizer 事件（触摸）和 Consumer 电源键。
//  这条路径和 ZXTouch 完全一致，但省掉了 TCP 中转和它的队列抽帧。
//

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(uint8_t, ARTouchPhase) {
    ARTouchPhaseDown = 0,
    ARTouchPhaseMove = 1,
    ARTouchPhaseUp = 2,
    ARTouchPhaseCancel = 3,
};

@interface ARHID : NSObject

+ (instancetype)shared;

/// 建立注入 client，并开始旁听真实触摸以捕获 senderID。可重复调用。
- (BOOL)start;
- (void)stop;

/// 注入通道可用（IOKit 符号都解析到了）
@property (nonatomic, readonly) BOOL ready;
/// 已经捕获到真实屏幕的 senderID；没有它 iOS 会丢弃注入事件
@property (nonatomic, readonly) BOOL hasSenderID;
@property (nonatomic, readonly) uint64_t senderID;
/// 屏幕物理像素尺寸（nativeBounds.size），每次实时取
@property (nonatomic, readonly) CGSize screenPixels;

/**
 * 单个手指的触摸事件。x / y 用物理像素，内部归一化到 0..1。
 * 多指时按 finger 区分（0 开始），每个手指要自己维护 down -> move -> up 的序列。
 */
- (BOOL)touch:(uint32_t)finger phase:(ARTouchPhase)phase x:(double)x y:(double)y;

/**
 * 外部指定屏幕像素尺寸。
 * daemon 进程里 UIScreen 拿不到值时，靠它把归一化坐标算对。
 * 传 {0,0} 表示取消覆盖。
 */
+ (void)setScreenOverride:(CGSize)size;
+ (CGSize)screenOverride;

/// 模拟一次电源键（按下 + 抬起，间隔 50ms）。锁屏时按 = 亮屏，亮屏时按 = 息屏。
- (BOOL)sendPowerKey;

/// 一次性释放所有还按着的手指，避免手势被打断后残留
- (void)releaseAll;

@end

NS_ASSUME_NONNULL_END
