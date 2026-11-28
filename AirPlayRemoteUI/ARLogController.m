//
//  ARLogController.m
//  AirPlayRemoteUI
//
//  插件在 SpringBoard 里维护 600 条环形日志，这里每秒拉一次增量。
//  只在自己滚动到底部时自动跟随，手往上翻就停住，方便看历史。
//

#import <UIKit/UIKit.h>
#import "ARLogController.h"
#import "ARLink.h"
#import "ARProtocol.h"
#import "ARLog.h"

@interface ARLogController () <UITextViewDelegate>
@end

@implementation ARLogController {
    UITextView *_tv;
    UILabel *_status;
    uint64_t _cursor;
    NSUInteger _total;
    NSUInteger _lines;
    BOOL _paused;
    BOOL _busy;
    BOOL _follow;
    NSTimer *_timer;
    NSDateFormatter *_fmt;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"日志";
    self.view.backgroundColor = [UIColor blackColor];
    _follow = YES;

    _fmt = [[NSDateFormatter alloc] init];
    _fmt.dateFormat = @"HH:mm:ss.SSS";

    _tv = [[UITextView alloc] initWithFrame:CGRectZero];
    _tv.translatesAutoresizingMaskIntoConstraints = NO;
    _tv.editable = NO;
    _tv.selectable = YES;
    _tv.backgroundColor = [UIColor colorWithWhite:0.07 alpha:1.0];
    _tv.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    _tv.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    _tv.textContainerInset = UIEdgeInsetsMake(12, 12, 24, 12);
    _tv.delegate = self;
    [self.view addSubview:_tv];

    _status = [[UILabel alloc] initWithFrame:CGRectZero];
    _status.translatesAutoresizingMaskIntoConstraints = NO;
    _status.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightRegular];
    _status.textColor = [UIColor colorWithWhite:0.55 alpha:1.0];
    _status.backgroundColor = [UIColor colorWithWhite:0.12 alpha:1.0];
    _status.textAlignment = NSTextAlignmentCenter;
    _status.text = @"等待插件…";
    [self.view addSubview:_status];

    [NSLayoutConstraint activateConstraints:@[
        [_tv.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [_tv.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_tv.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_tv.bottomAnchor constraintEqualToAnchor:_status.topAnchor],

        [_status.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_status.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_status.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor],
        [_status.heightAnchor constraintEqualToConstant:24],
    ]];

    [self rebuildButtons];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onActive)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];
}

- (void)rebuildButtons {
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"清空" style:UIBarButtonItemStylePlain target:self action:@selector(clearTapped)];

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:(_paused ? UIBarButtonSystemItemPlay : UIBarButtonSystemItemPause)
                             target:self action:@selector(pauseTapped)];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self poll];
    _timer = [NSTimer scheduledTimerWithTimeInterval:0.8 target:self selector:@selector(poll)
                                            userInfo:nil repeats:YES];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [_timer invalidate];
    _timer = nil;
}

- (void)onActive {
    [[ARLink shared] reset];
    _follow = YES;
    [self poll];
}

#pragma mark - 拉取

- (void)poll {
    if (_busy || _paused) return;
    _busy = YES;

    NSDictionary *req = @{@"op": @"log", @"since": @(_cursor), @"limit": @600};
    __weak typeof(self) weakSelf = self;
    [[ARLink shared] request:req reply:^(NSDictionary *resp, NSError *err) {
        typeof(self) self_ = weakSelf;
        if (!self_) return;
        self_->_busy = NO;

        if (!resp) {
            /*
             * 连不上插件。但 App 自己也可能跑着兜底服务（ARBuiltin），
             * 那份日志就在本进程里 —— 直接读，别让"连不上"把日志也一起挡掉。
             */
            NSArray<ARLogEntry *> *local = ARLogSince(self_->_cursor, 600);
            if (local.count) {
                NSMutableArray *arr = [NSMutableArray arrayWithCapacity:local.count];
                for (ARLogEntry *e in local) [arr addObject:[e dictionary]];
                [self_ appendEntries:arr];
                self_->_total = ARLogCount();
            }
            NSString *why = err.localizedDescription ?: @"超时";
            self_->_status.text = [NSString stringWithFormat:@"%@（%@）· 已显示 %lu 行",
                                   local.count ? @"插件未连接，下面是本机日志" : @"插件未连接",
                                   why, (unsigned long)self_->_lines];
            return;
        }

        NSArray *entries = resp[@"entries"];
        if ([entries isKindOfClass:[NSArray class]] && entries.count > 0) {
            [self_ appendEntries:entries];
        }
        self_->_total = [resp[@"count"] unsignedIntegerValue];
        [self_ updateStatus];
    }];
}

- (void)appendEntries:(NSArray *)entries {
    // 直接往 textStorage 里追加，省掉"整段复制 → 再赋值"的开销
    NSMutableAttributedString *store = [_tv textStorage];
    [store beginEditing];

    UIFont *mono = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    for (NSDictionary *e in entries) {
        uint64_t seq = [e[@"seq"] unsignedLongLongValue];
        if (seq <= _cursor) continue;
        _cursor = seq;

        NSTimeInterval t = [e[@"t"] doubleValue];
        NSString *time = [_fmt stringFromDate:[NSDate dateWithTimeIntervalSince1970:t]];
        NSString *lvl = e[@"l"];
        NSString *msg = e[@"m"] ?: @"";

        UIColor *color = [UIColor colorWithWhite:0.92 alpha:1.0];
        if ([lvl isEqualToString:@"W"]) color = [UIColor systemYellowColor];
        else if ([lvl isEqualToString:@"E"]) color = [UIColor systemRedColor];

        NSString *line = [NSString stringWithFormat:@"%@ %@ %@\n", time,
                          ([lvl isEqualToString:@"W"] ? @"⚠" : ([lvl isEqualToString:@"E"] ? @"✖" : @"·")),
                          msg];

        NSAttributedString *as = [[NSAttributedString alloc] initWithString:line attributes:@{
            NSFontAttributeName: mono,
            NSForegroundColorAttributeName: color,
        }];
        [store appendAttributedString:as];
        _lines++;
    }

    // 只留最近 1200 行，否则一直开着会吃内存
    if (store.length > 260000) {
        NSString *plain = store.string;
        NSUInteger cut = plain.length / 3;
        NSRange nl = [plain rangeOfString:@"\n" options:0 range:NSMakeRange(cut, plain.length - cut)];
        if (nl.location != NSNotFound) {
            [store deleteCharactersInRange:NSMakeRange(0, nl.location + 1)];
        }
    }

    [store endEditing];
    if (_follow) [self scrollToBottom];
}

- (void)scrollToBottom {
    if (_tv.text.length == 0) return;
    // 追加后 contentSize 不一定立刻更新，按字符位置滚更可靠
    [_tv scrollRangeToVisible:NSMakeRange(_tv.text.length - 1, 1)];
}

- (void)updateStatus {
    NSString *lock = _paused ? @"已暂停" : (_follow ? @"跟随中" : @"已停住");
    _status.text = [NSString stringWithFormat:@"缓冲 %lu 条 · 累计 %lu 行 · %@",
                    (unsigned long)_total, (unsigned long)_lines, lock];
}

#pragma mark - 交互

- (void)pauseTapped {
    _paused = !_paused;
    [self rebuildButtons];
    [self updateStatus];
    if (!_paused) [self poll];
}

- (void)clearTapped {
    __weak typeof(self) weakSelf = self;
    [[ARLink shared] request:@{@"op": @"logclear"} reply:^(NSDictionary *resp, NSError *err) {
        typeof(self) self_ = weakSelf;
        if (!self_) return;
        if (!resp) { self_->_status.text = @"插件未连接，清不掉"; return; }
        self_->_cursor = [resp[@"last"] unsignedLongLongValue];
        self_->_lines = 0;
        self_->_total = 0;
        self_->_tv.text = @"";
        self_->_follow = YES;
        [self_ updateStatus];
    }];
}

#pragma mark - 跟随判定

- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView {
    _follow = NO;
    [self updateStatus];
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if (decelerate) return;
    [self checkFollow:scrollView];
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    [self checkFollow:scrollView];
}

- (void)checkFollow:(UIScrollView *)sv {
    CGFloat gap = sv.contentSize.height - sv.contentOffset.y - sv.bounds.size.height;
    BOOL atBottom = gap < 40;
    if (atBottom != _follow) {
        _follow = atBottom;
        [self updateStatus];
        if (_follow) [self scrollToBottom];
    }
}

@end
