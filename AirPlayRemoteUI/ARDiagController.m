//
//  ARDiagController.m
//  AirPlayRemoteUI
//

#import "ARDiagController.h"
#import "ARDiag.h"
#import "ARLink.h"

@implementation ARDiagController {
    UITextView *_tv;
}

- (instancetype)init {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        self.title = @"诊断";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.view.backgroundColor = [UIColor systemBackgroundColor];

    _tv = [[UITextView alloc] initWithFrame:CGRectZero];
    _tv.translatesAutoresizingMaskIntoConstraints = NO;
    _tv.editable = NO;
    _tv.selectable = YES;
    _tv.alwaysBounceVertical = YES;
    _tv.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightRegular];
    _tv.textContainerInset = UIEdgeInsetsMake(14, 12, 30, 12);
    _tv.backgroundColor = [UIColor secondarySystemBackgroundColor];
    [self.view addSubview:_tv];

    [NSLayoutConstraint activateConstraints:@[
        [_tv.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [_tv.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_tv.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_tv.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self action:@selector(close)];
    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithTitle:@"复制"
                                         style:UIBarButtonItemStylePlain
                                        target:self action:@selector(copyAll)],
        /*
         * 点屏测试：让 daemon 在屏幕正中心点一下。
         * 这一下能立刻分清"注入不行"还是"车机链路不行"，不用连车机试。
         */
        [[UIBarButtonItem alloc] initWithTitle:@"点屏测试"
                                         style:UIBarButtonItemStylePlain
                                        target:self action:@selector(selfTouch)],
    ];

    _tv.text = @"自检中…";
    __weak typeof(self) weakSelf = self;
    // 放到下一轮 runloop：先把界面画出来，再做文件/端口检查（会阻塞几百毫秒）
    dispatch_async(dispatch_get_main_queue(), ^{
        typeof(self) self_ = weakSelf;
        if (!self_) return;
        NSArray<NSString *> *lines = [ARDiag run];
        self_->_tv.text = [lines componentsJoinedByString:@"\n"];
    });
}

- (void)close {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)selfTouch {
    [[ARLink shared] reloadPort];
    _tv.text = [_tv.text stringByAppendingString:@"\n\n== 点屏测试 ==\n正在发送…"];
    __weak typeof(self) weakSelf = self;
    [[ARLink shared] request:@{@"op": @"selftouch"} reply:^(NSDictionary *resp, NSError *err) {
        typeof(self) self_ = weakSelf;
        if (!self_) return;
        NSString *msg;
        if (err) {
            msg = [NSString stringWithFormat:
                   @"失败：%@\n端口上没有独立服务在应答 —— 看上面「独立服务」那段",
                   err.localizedDescription];
        } else if ([resp[@"ok"] boolValue]) {
            msg = [NSString stringWithFormat:
                   @"已发出，屏幕中心应该有一次点击（(%@,%@)）\n"
                   @"senderID=%@  hid=%@  touchEnabled=%@\n"
                   @"屏幕没反应 = 注入被内核丢了；屏幕有反应 = 车机那边的问题",
                   resp[@"x"] ?: @"?", resp[@"y"] ?: @"?",
                   resp[@"senderID"] ?: @"?", resp[@"hid"] ?: @"?",
                   resp[@"touchEnabled"] ?: @"?"];
        } else {
            msg = [NSString stringWithFormat:
                   @"没发出去\ndown=%@ up=%@ senderID=%@ hid=%@ touchEnabled=%@\n"
                   @"senderID=0 → 回桌面用手指点一下屏幕再来一次",
                   resp[@"down"] ?: @"?", resp[@"up"] ?: @"?",
                   resp[@"senderID"] ?: @"?", resp[@"hid"] ?: @"?",
                   resp[@"touchEnabled"] ?: @"?"];
        }
        self_->_tv.text = [self_->_tv.text stringByAppendingFormat:@"\n%@", msg];
    }];
}

- (void)copyAll {
    UIPasteboard.generalPasteboard.string = _tv.text ?: @"";
    self.navigationItem.rightBarButtonItem.enabled = NO;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        self.navigationItem.rightBarButtonItem.enabled = YES;
    });
}

@end
