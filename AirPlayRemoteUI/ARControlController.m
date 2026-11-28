//
//  ARControlController.m
//  AirPlayRemoteUI
//
//  状态 + 开关 + 设置 + 测试。整体分 5 个 section，行数固定，直接按 indexPath 分支。
//  行数少，不做 cell 复用，省掉"复用后开关状态错位"这类坑。
//

#import <UIKit/UIKit.h>
#import "ARControlController.h"
#import "ARLink.h"
#import "ARProtocol.h"
#import "ARPrefs.h"
#import "ARBuiltin.h"
#import "ARDiagController.h"
#import "ARKeepAlive.h"

@implementation ARControlController {
    NSDictionary *_info;
    BOOL _reachable;
    BOOL _busy;
    NSTimer *_timer;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"反控";
    // 表格由 initWithStyle:UITableViewStyleInsetGrouped 创建，这里只调外观
    self.tableView.backgroundColor = [UIColor systemGroupedBackgroundColor];

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                             target:self action:@selector(refreshNow)];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onActive)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [[ARLink shared] reloadPort];
    [self refreshNow];
    _timer = [NSTimer scheduledTimerWithTimeInterval:2.0 target:self selector:@selector(refreshNow)
                                            userInfo:nil repeats:YES];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [_timer invalidate];
    _timer = nil;
}

- (void)onActive {
    [[ARLink shared] reset];
    [[ARBuiltin shared] reset];
    [self refreshNow];
}

- (void)refreshNow {
    if (_busy) return;
    _busy = YES;
    __weak typeof(self) weakSelf = self;
    [[ARLink shared] request:@{@"op": @"info"} reply:^(NSDictionary *resp, NSError *err) {
        typeof(self) self_ = weakSelf;
        if (!self_) return;
        self_->_reachable = (resp != nil);
        if (resp) self_->_info = resp;
        if (resp) {
            self_->_busy = NO;

            /*
             * 独立 daemon 在服务的时候，App 自己的静音保活就是纯耗电：
             * 端口由 launchd 看护着，和我们这个进程活不活没关系。
             */
            NSString *src = resp[@"source"];
            if ([src isKindOfClass:[NSString class]] && ![src isEqualToString:@"app"]) {
                if ([ARKeepAlive preferred] && [ARKeepAlive shared].running) {
                    [[ARKeepAlive shared] stop];
                }
            }

            // 手指正按着表格时别 reload，否则滚动会被打断
            if (!self_.tableView.isTracking) [self_.tableView reloadData];
            return;
        }

        /*
         * 连不上插件：在 App 进程里起个兜底服务再试一次。
         * 这样即使 dylib 没被注入，也能验证服务端和触摸注入本身是通的，
         * 同时把"到底卡在哪"直接摆在界面上。
         */
        [[ARBuiltin shared] ensureStarted:^(BOOL started) {
            typeof(self) self2 = weakSelf;
            if (!self2) return;
            self2->_busy = NO;
            if (started) {
                [self2 refreshNow];
            } else if (!self2.tableView.isTracking) {
                [self2.tableView reloadData];
            }
        }];
    }];
}

#pragma mark - 取值助手

- (BOOL)flag:(NSString *)key {
    return [_info[key] boolValue];
}

- (NSInteger)num:(NSString *)key fallback:(NSInteger)fb {
    id v = _info[key];
    return [v respondsToSelector:@selector(integerValue)] ? [v integerValue] : fb;
}

- (NSString *)screenText {
    NSDictionary *s = _info[@"screen"];
    if (![s isKindOfClass:[NSDictionary class]]) return @"未知";
    if (![s[@"known"] boolValue]) return @"状态未知";
    BOOL on = [s[@"on"] boolValue];
    BOOL locked = [s[@"locked"] boolValue];
    if (!on) return @"熄屏";
    return locked ? @"亮 · 锁屏" : @"亮";
}

#pragma mark - 表格

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 5; }

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 7;   // 状态
        case 1: return 3;   // 开关（含本地后台保活）
        case 2: return 2;   // 设置
        case 3: return 2;   // 测试
        default: return 3;  // 维护
    }
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"状态";
        case 1: return @"开关";
        case 2: return @"设置";
        case 3: return @"测试";
        default: return @"维护";
    }
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)section {
    if (section == 0 && !_reachable) {
        if (![ARBuiltin installedDylibPath]) {
            return @"系统里找不到插件文件（AirPlayRemote.dylib）。deb 可能没装成，或者装到了另一套越狱的目录下 —— 重装一次 deb，再注销 SpringBoard。";
        }
        if (![ARBuiltin loadedMarker]) {
            return @"dylib 在盘上，但 SpringBoard 从没加载过它（没有加载标记）。先注销一次 SpringBoard；还不行点下面「运行诊断」，看注入器和注入目录那两段。";
        }
        return @"dylib 加载过但端口没响应，可能正在启动，或者端口被占了 —— 跑一次诊断看端口那行。";
    }
    if (section == 0 && [ARBuiltin shared].running) {
        return @"当前是 App 进程内的兜底服务。沙盒没有 HID entitlement，触摸事件建得出来但会被内核丢掉 —— 这一栏只能看状态和改设置，点屏幕不会有反应。\n解决办法只有一个：让独立服务（airplayremoted）跑起来。打开「诊断」页，看「独立服务」那段里 daemon 可执行文件、LaunchDaemons 和安装日志。";
    }
    if (section == 1) {
        return @"「触摸注入」关掉后，车机发来的点击和滑动会被拒绝，只保留按键类操作。\n「自动保持常亮」只要有反控客户端在线就不会自动锁屏，客户端全断开后 3 秒内恢复系统行为。\n「后台常驻」只影响这个 App：靠循环播放静音音频骗过系统，让兜底服务不被挂起，会有轻微耗电。";
    }
    if (section == 2) {
        return @"端口改完要注销 SpringBoard 才生效。token 留空表示不认证。";
    }
    return nil;
}

- (UITableViewCell *)valueCell:(NSString *)title value:(NSString *)value color:(UIColor *)color {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    c.textLabel.text = title;
    c.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    c.detailTextLabel.text = value;
    c.detailTextLabel.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightRegular];
    c.detailTextLabel.textColor = color ?: [UIColor secondaryLabelColor];
    return c;
}

- (UITableViewCell *)switchCell:(NSString *)title on:(BOOL)on tag:(NSInteger)tag {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    c.textLabel.text = title;
    c.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];

    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = on;
    sw.tag = tag;
    [sw addTarget:self action:@selector(switchChanged:) forControlEvents:UIControlEventValueChanged];
    c.accessoryView = sw;
    return c;
}

- (UITableViewCell *)actionCell:(NSString *)title color:(UIColor *)color {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    c.textLabel.text = title;
    c.textLabel.textAlignment = NSTextAlignmentCenter;
    c.textLabel.textColor = color ?: self.view.tintColor;
    c.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    return c;
}

- (UITableViewCell *)disclosureCell:(NSString *)title value:(NSString *)value {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    c.textLabel.text = title;
    c.detailTextLabel.text = value;
    c.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    c.detailTextLabel.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightRegular];
    c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return c;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UIColor *green = [UIColor systemGreenColor];
    UIColor *red   = [UIColor systemRedColor];
    UIColor *orange = [UIColor systemOrangeColor];

    if (ip.section == 0) {
        switch (ip.row) {
            case 0:
                return [self valueCell:@"服务连接"
                                 value:(_reachable ? @"已连接" : @"未连接")
                                 color:(_reachable ? green : red)];
            case 1: {
                /*
                 * 服务端自己会报 source：
                 *   daemon      独立进程（launchd 拉起，root，最可靠）
                 *   springboard 插件注入进了 SpringBoard
                 *   app         App 进程内兜底（退后台会被挂起）
                 */
                NSString *src = _info[@"source"];
                if (_reachable && [src isKindOfClass:[NSString class]] && src.length) {
                    /*
                     * 只有跑在 SpringBoard 里的插件才有 HID 权限。
                     * daemon 是独立进程，没有 platform 签名，
                     * com.apple.private.hid.client.event-dispatch 不生效 ——
                     * 它能应答、能查状态，但发出去的触摸事件会被内核丢掉。
                     * 所以这里必须标清楚，不能一律显示绿色。
                     */
                    if ([src isEqualToString:@"daemon"]) {
                        return [self valueCell:@"服务来源"
                                         value:@"备胎 daemon · 触摸无效"
                                         color:orange];
                    }
                    if ([src isEqualToString:@"springboard"]) {
                        return [self valueCell:@"服务来源"
                                         value:@"插件（SpringBoard）"
                                         color:green];
                    }
                    if ([src isEqualToString:@"app"]) {
                        return [self valueCell:@"服务来源" value:@"应用内兜底 · 触摸无效" color:red];
                    }
                }

                if (!_reachable) {
                    // 没连上时只能靠磁盘上的痕迹推测卡在哪
                    BOOL injected = ([ARBuiltin loadedMarker] != nil);
                    NSString *why = injected ? @"已注入，正在启动"
                                   : ([ARBuiltin installedDylibPath] ? @"dylib 在，但从未加载"
                                                                     : @"服务没起来");
                    return [self valueCell:@"服务来源" value:why color:orange];
                }
                return [self valueCell:@"服务来源" value:@"未知" color:orange];
            }
            case 2: {
                NSString *t;
                UIColor *c = green;
                if (!_reachable) { t = @"—"; c = nil; }
                else if (![self flag:@"touchEnabled"]) { t = @"已关闭"; c = orange; }
                else if (![self flag:@"hidReady"]) { t = @"IOKit 符号缺失"; c = red; }
                else if (![self flag:@"touch"]) { t = @"等一次真实触摸"; c = orange; }
                else { t = @"可用"; }
                return [self valueCell:@"触摸注入" value:t color:c];
            }
            case 3: {
                unsigned long long sid = [_info[@"senderID"] unsignedLongLongValue];
                return [self valueCell:@"senderID"
                                 value:(sid ? [NSString stringWithFormat:@"%llu", sid] : @"未捕获")
                                 color:(sid ? nil : orange)];
            }
            case 4:
                return [self valueCell:@"屏幕"
                                 value:(_reachable ? [self screenText] : @"—")
                                 color:nil];
            case 5:
                return [self valueCell:@"保持常亮"
                                 value:([self flag:@"keepAwake"] ? @"开" : @"关")
                                 color:([self flag:@"keepAwake"] ? green : nil)];
            default: {
                NSString *ver = _info[@"ver"] ?: @"—";
                NSInteger clients = [self num:@"clients" fallback:0];
                return [self valueCell:@"插件版本"
                                 value:[NSString stringWithFormat:@"%@ · %ld 个客户端",
                                        ver, (long)clients]
                                 color:nil];
            }
        }
    }

    if (ip.section == 1) {
        if (ip.row == 0) {
            return [self switchCell:@"触摸注入" on:[self flag:@"touchEnabled"] tag:100];
        }
        if (ip.row == 1) {
            return [self switchCell:@"自动保持常亮" on:[self flag:@"autoKeepAwake"] tag:101];
        }
        // 本地开关，不走插件协议：它管的是"这个 App 别被系统挂起"
        return [self switchCell:@"后台常驻（保活）"
                             on:[ARKeepAlive preferred]
                            tag:102];
    }

    if (ip.section == 2) {
        if (ip.row == 0) {
            return [self disclosureCell:@"端口" value:[NSString stringWithFormat:@"%u", [[ARLink shared] port]]];
        }
        NSString *token = [[ARPrefs shared] stringForKey:ARKeyToken];
        BOOL has = [token isKindOfClass:[NSString class]] && token.length > 0;
        return [self disclosureCell:@"认证 token" value:(has ? @"已设置" : @"未设置")];
    }

    if (ip.section == 3) {
        if (ip.row == 0) return [self actionCell:@"点亮屏幕" color:nil];
        return [self actionCell:@"在屏幕中心点一下" color:nil];
    }

    if (ip.row == 0) return [self actionCell:@"重新连接" color:nil];
    if (ip.row == 1) return [self actionCell:@"重启内置服务" color:nil];
    return [self actionCell:@"运行诊断（连不上时看这个）" color:nil];
}

#pragma mark - 交互

- (void)switchChanged:(UISwitch *)sw {
    if (sw.tag == 102) {
        [ARKeepAlive setPreferred:sw.isOn];
        if (sw.isOn) [[ARKeepAlive shared] start];
        else [[ARKeepAlive shared] stop];
        [self.tableView reloadData];
        return;
    }

    NSString *key = (sw.tag == 100) ? ARKeyTouch : ARKeyAutoKeep;
    __weak typeof(self) weakSelf = self;
    [[ARLink shared] request:@{@"op": @"set", @"key": key, @"value": @(sw.isOn)}
                       reply:^(NSDictionary *resp, NSError *err) {
        typeof(self) self_ = weakSelf;
        if (!self_) return;
        if (![resp[@"ok"] boolValue]) {
            sw.on = !sw.isOn;   // 改失败就弹回去
            [self_ toast:(resp[@"err"] ?: err.localizedDescription ?: @"设置失败")];
        }
        [self_ refreshNow];
    }];
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];

    if (ip.section == 2 && ip.row == 0) { [self editPort]; return; }
    if (ip.section == 2 && ip.row == 1) { [self editToken]; return; }

    if (ip.section == 3) {
        if (ip.row == 0) {
            [self call:@{@"op": @"wake"} okText:@"已下发点亮"];
        } else {
            NSInteger w = [self num:@"width" fallback:0];
            NSInteger h = [self num:@"height" fallback:0];
            if (w <= 0 || h <= 0) { [self toast:@"拿不到屏幕尺寸，插件可能没连上"]; return; }
            [self call:@{@"op": @"tap", @"x": @(w / 2), @"y": @(h / 2), @"ms": @60}
               okText:@"已点击屏幕中心"];
        }
        return;
    }

    if (ip.section == 4) {
        if (ip.row == 0) {
            [[ARLink shared] reset];
            [self refreshNow];
            [self toast:@"正在重连"];
        } else if (ip.row == 1) {
            [self toast:@"正在重启内置服务"];
            __weak typeof(self) weakSelf = self;
            [[ARBuiltin shared] restart:^(BOOL started) {
                typeof(self) self_ = weakSelf;
                if (!self_) return;
                [self_ toast:started ? @"内置服务已启动" : @"内置服务没起来，跑一下诊断"];
                [[ARLink shared] reset];
                [self_ refreshNow];
            }];
        } else {
            [self showDiag];
        }
    }
}

- (void)showDiag {
    ARDiagController *d = [[ARDiagController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:d];
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)call:(NSDictionary *)req okText:(NSString *)okText {
    __weak typeof(self) weakSelf = self;
    [[ARLink shared] request:req reply:^(NSDictionary *resp, NSError *err) {
        typeof(self) self_ = weakSelf;
        if (!self_) return;
        if ([resp[@"ok"] boolValue]) [self_ toast:okText];
        else [self_ toast:(resp[@"err"] ?: err.localizedDescription ?: @"失败")];
        [self_ refreshNow];
    }];
}

- (void)editPort {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"端口"
                                                              message:@"1024–65535，改完要注销 SpringBoard"
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.keyboardType = UIKeyboardTypeNumberPad;
        tf.text = [NSString stringWithFormat:@"%u", [[ARLink shared] port]];
    }];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
        NSString *t = a.textFields.firstObject.text;
        NSInteger p = [t integerValue];
        if (p < 1024 || p > 65535) { [weakSelf toast:@"端口要在 1024–65535"]; return; }
        [[ARLink shared] request:@{@"op": @"set", @"key": ARKeyPort, @"value": @(p)}
                           reply:^(NSDictionary *resp, NSError *err) {
            typeof(self) self_ = weakSelf;
            if (!self_) return;
            if ([resp[@"ok"] boolValue]) {
                // 故意不切本地端口：插件仍在旧端口上监听，注销重启后 App 会从
                // preferences 读新端口，那时才生效
                [self_ toast:@"已保存，注销 SpringBoard 后生效"];
            } else {
                [self_ toast:(resp[@"err"] ?: @"保存失败")];
            }
        }];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)editToken {
    NSString *cur = [[ARPrefs shared] stringForKey:ARKeyToken];

    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"认证 token"
                                                              message:@"留空表示不认证"
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = [cur isKindOfClass:[NSString class]] ? cur : @"";
        tf.placeholder = @"可选";
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
        NSString *t = a.textFields.firstObject.text ?: @"";
        [[ARLink shared] request:@{@"op": @"set", @"key": ARKeyToken, @"value": t}
                           reply:^(NSDictionary *resp, NSError *err) {
            typeof(self) self_ = weakSelf;
            if (!self_) return;
            if ([resp[@"ok"] boolValue]) {
                [[ARLink shared] reset];
                [self_ toast:t.length ? @"已设置，重连中" : @"已清除"];
            } else {
                [self_ toast:(resp[@"err"] ?: @"保存失败")];
            }
            [self_ refreshNow];
        }];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)toast:(NSString *)text {
    if (!text.length) return;
    NSLog(@"[AirPlayRemoteUI] %@", text);
    UIAlertController *a = [UIAlertController alertControllerWithTitle:nil
                                                              message:text
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:a animated:YES completion:^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.4 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [a dismissViewControllerAnimated:YES completion:nil]; });
    }];
}

@end
