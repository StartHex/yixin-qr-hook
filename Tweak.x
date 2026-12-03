#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/message.h>

static NSString *lastQR = nil;
static NSTimeInterval lastQRTS = 0;
static BOOL gSwizzled = NO;
static IMP gOrigOpenURLIMP = NULL;
static BOOL gSignResultOK = NO;

static UIViewController *rootViewController(void) {
    UIWindowScene *scene = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)s; break; }
    }
    return scene.windows.firstObject.rootViewController;
}

// ===== 轻量 HUD：顶部浮条，自动消失，不挡易信自己的弹窗 =====

static void showHUD(NSString *msg, NSTimeInterval dur) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = nil;
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *w in ((UIWindowScene *)s).windows) {
                    if (w.isKeyWindow) { window = w; break; }
                }
            }
            if (window) break;
        }
        if (!window) return;
        CGFloat cw = window.bounds.size.width - 40;
        UILabel *lbl = [[UILabel alloc] init];
        lbl.text = msg;
        lbl.textColor = UIColor.whiteColor;
        lbl.font = [UIFont systemFontOfSize:13];
        lbl.numberOfLines = 5;
        [lbl sizeToFit];
        CGSize ls = lbl.frame.size;
        lbl.frame = CGRectMake(14, 9, MIN(ls.width, cw - 28), ls.height);

        UIView *container = [[UIView alloc] initWithFrame:CGRectMake(20, 60, cw, ls.height + 18)];
        container.backgroundColor = [UIColor colorWithWhite:0.1 alpha:0.88];
        container.layer.cornerRadius = 12;
        [container addSubview:lbl];
        container.alpha = 0;
        [window addSubview:container];
        [UIView animateWithDuration:0.25 animations:^{ container.alpha = 1; }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(dur * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [UIView animateWithDuration:0.3 animations:^{ container.alpha = 0; }
                completion:^(BOOL f) { [container removeFromSuperview]; }];
        });
    });
}

// 需要用户阅读/操作的失败提示仍用 alert
static void showTopAlert(NSString *title, NSString *msg) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *top = rootViewController();
        while (top.presentedViewController) top = top.presentedViewController;
        if (!top || [top isKindOfClass:UIAlertController.class]) return;
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
            message:msg preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [top presentViewController:ac animated:YES completion:nil];
    });
}

// ===== 诊断：callOncon://diag =====

static void collectVCTree(UIViewController *vc, int depth, NSMutableString *out) {
    for (int i = 0; i < depth; i++) [out appendFormat:@"  "];
    [out appendFormat:@"%@\n", NSStringFromClass(vc.class)];
    if ([vc isKindOfClass:[UINavigationController class]]) {
        for (UIViewController *c in [(UINavigationController *)vc viewControllers]) {
            collectVCTree(c, depth + 1, out);
        }
    } else {
        for (UIViewController *c in vc.childViewControllers) {
            collectVCTree(c, depth + 1, out);
        }
    }
}

static void collectPresented(UIViewController *vc, NSMutableString *out) {
    UIViewController *p = vc.presentedViewController;
    while (p) {
        [out appendFormat:@"[presented] %@\n", NSStringFromClass(p.class)];
        collectVCTree(p, 1, out);
        collectPresented(p, out);
        p = p.presentedViewController;
        if ([out length] > 8000) return;
    }
}

static UITabBarController *findTabBarController(void) {
    UIViewController *root = rootViewController();
    if (!root) return nil;
    if ([root isKindOfClass:[UITabBarController class]]) return (UITabBarController *)root;
    for (UIViewController *c in root.childViewControllers) {
        if ([c isKindOfClass:[UITabBarController class]]) return (UITabBarController *)c;
    }
    return nil;
}

static UIViewController *findExistingVC(Class cls) {
    if (!cls) return nil;
    UITabBarController *tab = findTabBarController();
    if (!tab) return nil;
    for (UIViewController *tvc in tab.viewControllers) {
        if ([tvc isKindOfClass:cls]) return tvc;
        if (![tvc isKindOfClass:[UINavigationController class]]) continue;
        for (UIViewController *vc in [(UINavigationController *)tvc viewControllers]) {
            if ([vc isKindOfClass:cls]) return vc;
            for (UIViewController *c in vc.childViewControllers) {
                if ([c isKindOfClass:cls]) return c;
            }
        }
        UIViewController *p = [(UINavigationController *)tvc presentedViewController];
        if (p && [p isKindOfClass:cls]) return p;
    }
    return nil;
}

static int gWalkCount = 0;

static void walkViews(UIView *v, int depth, NSMutableString *out) {
    if (gWalkCount > 500) return;
    gWalkCount++;
    for (int i = 0; i < depth; i++) [out appendFormat:@"  "];
    NSString *cls = NSStringFromClass(v.class);
    if ([v isKindOfClass:[UIControl class]]) {
        UIControl *c = (UIControl *)v;
        NSString *t = @"";
        if ([c isKindOfClass:[UIButton class]]) {
            t = [(UIButton *)c titleForState:UIControlStateNormal] ?: @"";
        }
        if (!t.length) t = c.accessibilityLabel ?: @"";
        NSMutableString *acts = [NSMutableString string];
        for (id tg in c.allTargets) {
            for (NSString *a in [c actionsForTarget:tg forControlEvent:UIControlEventTouchUpInside]) {
                [acts appendFormat:@"%@(%@) ", a, NSStringFromClass([tg class])];
            }
        }
        [out appendFormat:@"%@ [UIControl '%@' -> %@]\n", cls, t, acts];
    } else if ([v isKindOfClass:[UILabel class]]) {
        NSString *txt = ((UILabel *)v).text ?: @"";
        if (txt.length > 30) txt = [txt substringToIndex:30];
        [out appendFormat:@"%@ [文本 '%@']\n", cls, txt];
    } else if ([v isKindOfClass:[WKWebView class]]) {
        WKWebView *wv = (WKWebView *)v;
        NSString *wurl = @"(无)";
        if (wv.URL) { wurl = wv.URL.absoluteString; }
        [out appendFormat:@"%@ WKWebView url=%@ \n", cls, wurl];
    } else {
        [out appendFormat:@"%@\n", cls];
    }
    for (UIView *s in v.subviews) walkViews(s, depth + 1, out);
}

static void walkBarButtons(UIViewController *vc, int depth, NSMutableString *out) {
    for (int i = 0; i < depth; i++) [out appendFormat:@"  "];
    [out appendFormat:@"%@:\n", NSStringFromClass(vc.class)];
    UINavigationItem *ni = vc.navigationItem;
    if (ni) {
        for (UIBarButtonItem *bi in ni.leftBarButtonItems)
            [out appendFormat:@"  [左导航按钮] title=%@ action=%@\n", bi.title ?: @"(无)", bi.action ? NSStringFromSelector(bi.action) : @"(无)"];
        for (UIBarButtonItem *bi in ni.rightBarButtonItems)
            [out appendFormat:@"  [右导航按钮] title=%@ action=%@\n", bi.title ?: @"(无)", bi.action ? NSStringFromSelector(bi.action) : @"(无)"];
        if (ni.backBarButtonItem)
            [out appendFormat:@"  [返回按钮] title=%@ action=%@\n", ni.backBarButtonItem.title ?: @"(无)", ni.backBarButtonItem.action ? NSStringFromSelector(ni.backBarButtonItem.action) : @"(无)"];
    }
    for (UIViewController *c in vc.childViewControllers) walkBarButtons(c, depth + 1, out);
    if ([vc isKindOfClass:[UINavigationController class]]) {
        for (UIViewController *c in [(UINavigationController *)vc viewControllers]) walkBarButtons(c, depth + 1, out);
    }
}

// dump 类的实例方法列表（用于定位签到按钮的 action 方法名）
static void dumpMethods(Class cls, NSMutableString *out) {
    if (!cls) return;
    unsigned int count = 0;
    Method *ms = class_copyMethodList(cls, &count);
    [out appendFormat:@"\n--- %@ 实例方法(%u个) ---\n", NSStringFromClass(cls), count];
    for (unsigned int i = 0; i < count; i++) {
        [out appendFormat:@"%@  ", NSStringFromSelector(method_getName(ms[i]))];
        if ((i + 1) % 5 == 0) [out appendFormat:@"\n"];
    }
    [out appendFormat:@"\n"];
    free(ms);
}

static void runDiagnostics(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIViewController *root = rootViewController();
        NSMutableString *msg = [NSMutableString stringWithFormat:@"=== DIAG %@ ===\n", [NSDate date]];
        NSMutableString *tree = [NSMutableString string];
        if (root) collectVCTree(root, 0, tree);
        collectPresented(root, tree);
        [msg appendFormat:@"VC树:\n%@\n", tree];
        // 签到相关类的方法列表（定位签到 action 用）
        dumpMethods(NSClassFromString(@"YXAppSignInViewController"), msg);
        dumpMethods(NSClassFromString(@"YXWorkbenchMainViewController"), msg);
        UITabBarController *tab = findTabBarController();
        if (tab) {
            NSMutableString *bb = [NSMutableString string];
            for (UIViewController *tvc in tab.viewControllers) walkBarButtons(tvc, 0, bb);
            [msg appendFormat:@"导航栏按钮:\n%@\n", bb];
        }
        [msg appendString:@"\n视图控件/文本/WebView:\n"];
        gWalkCount = 0;
        UIWindow *window = root.view.window;
        if (window) walkViews(window, 0, msg);
        if (gWalkCount >= 500) [msg appendString:@"\n...(视图过多，已截断)"];
        [[UIPasteboard generalPasteboard] setString:msg];
        showHUD([NSString stringWithFormat:@"诊断完成，已复制 %u 项（剪贴板）", gWalkCount], 3.0);
    });
}

// ===== 扫码跳转：callOncon://qr =====

static BOOL isQRRoute(NSURL *url) {
    if (!url) return NO;
    if ([url.scheme caseInsensitiveCompare:@"callOncon"] != NSOrderedSame) return NO;
    NSString *h = url.host ?: @"";
    NSString *p = url.path ?: @"";
    return [h caseInsensitiveCompare:@"qr"] == NSOrderedSame || [p hasPrefix:@"/qr"];
}

static BOOL topIsScanPage(void) {
    UIViewController *vc = findExistingVC(NSClassFromString(@"YXQRCodeMainViewController"));
    return vc != nil;
}

static void tryNavigateScan(int remaining);

static void tryNavigateScan(int remaining) {
    UIViewController *existing = findExistingVC(NSClassFromString(@"YXQRCodeMainViewController"));
    if (existing) {
        UITabBarController *tab = findTabBarController();
        UINavigationController *nav = existing.navigationController;
        if (tab && nav) {
            NSUInteger idx = [tab.viewControllers indexOfObject:nav];
            if (idx != NSNotFound) tab.selectedIndex = idx;
            [nav popToViewController:existing animated:NO];
        }
        showHUD(@"已跳转扫码页", 2.0);
        return;
    }

    Class scanClass = NSClassFromString(@"YXQRCodeMainViewController");
    Class listClass = NSClassFromString(@"IMDialogListViewController");
    UITabBarController *tab = findTabBarController();
    BOOL pushed = NO;
    if (tab && scanClass) {
        for (UIViewController *tvc in tab.viewControllers) {
            if (![tvc isKindOfClass:[UINavigationController class]]) continue;
            UINavigationController *nav = (UINavigationController *)tvc;
            BOOL hasList = NO;
            if (listClass) {
                for (UIViewController *vc in nav.viewControllers) {
                    if ([vc isKindOfClass:listClass]) { hasList = YES; break; }
                }
            } else {
                hasList = YES;
            }
            if (!hasList) continue;
            NSUInteger idx = [tab.viewControllers indexOfObject:tvc];
            if (idx != NSNotFound) tab.selectedIndex = idx;
            [nav popToRootViewControllerAnimated:NO];
            UIViewController *scan = [[scanClass alloc] init];
            UINavigationController *weakNav = nav;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [weakNav pushViewController:scan animated:NO];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (topIsScanPage()) {
                        showHUD(@"已跳转扫码页", 2.0);
                    } else {
                        if (remaining > 0) {
                            tryNavigateScan(remaining - 1);
                        } else {
                            showTopAlert(@"QRHook 跳转失败",
                                @"裸实例化 YXQRCodeMainViewController 后页面未生效。\n"
                                "请手动点开一次扫一扫，然后 Safari 输入 callOncon://diag，"
                                "把剪贴板内容发我。");
                        }
                    }
                });
            });
            pushed = YES;
            break;
        }
    }
    if (!pushed) {
        showTopAlert(@"QRHook 跳转失败", @"未找到消息列表 tab，无法定位扫码页入口");
    }
}

// ===== 签到/签退：通用控件查找（支持自定义控件） =====

static NSString *norm(NSString *s) {
    return [(s ?: @"") stringByReplacingOccurrencesOfString:@" " withString:@""];
}

static NSString *controlTitle(UIControl *c) {
    if ([c isKindOfClass:[UIButton class]]) {
        NSString *t = [(UIButton *)c titleForState:UIControlStateNormal] ?: @"";
        if (t.length) return t;
    }
    return c.accessibilityLabel ?: @"";
}

// 第一优先：UIControl 自身的 title / accessibilityLabel 匹配
static BOOL textMatch(NSString *t, NSString *kw, BOOL exact) {
    if (!t.length) return NO;
    if (exact) return [norm(t) isEqualToString:kw];
    return [norm(t) containsString:kw];
}

static UIControl *findControlSelfMatch(UIView *v, NSString *kw, BOOL exact) {
    if ([v isKindOfClass:[UIControl class]]) {
        NSString *t = controlTitle((UIControl *)v);
        if (textMatch(t, kw, exact)) return (UIControl *)v;
    }
    for (UIView *s in v.subviews) {
        UIControl *r = findControlSelfMatch(s, kw, exact);
        if (r) return r;
    }
    return nil;
}

// 第二优先：UILabel 文字匹配 → 沿 superview 向上找最近的 UIControl（自定义按钮场景）
static UIControl *findControlViaLabel(UIView *v, NSString *kw, BOOL exact) {
    if ([v isKindOfClass:[UILabel class]]) {
        NSString *t = ((UILabel *)v).text ?: @"";
        if (textMatch(t, kw, exact)) {
            UIView *p = v.superview;
            for (int i = 0; i < 8 && p; i++) {
                if ([p isKindOfClass:[UIControl class]]) return (UIControl *)p;
                p = p.superview;
            }
        }
    }
    for (UIView *s in v.subviews) {
        UIControl *r = findControlViaLabel(s, kw, exact);
        if (r) return r;
    }
    return nil;
}

static UIControl *findSignControl(UIView *root, NSString *kw, BOOL exact) {
    UIControl *c = findControlSelfMatch(root, kw, exact);
    if (c) return c;
    return findControlViaLabel(root, kw, exact);
}

// ===== 第三阶段：UIView + Tap 手势结构（易信签到按钮就是这种） =====

static BOOL hasTapGesture(UIView *v) {
    for (UIGestureRecognizer *g in v.gestureRecognizers) {
        if ([g isKindOfClass:[UITapGestureRecognizer class]]) return YES;
    }
    return NO;
}

// 通过私有 _targets 触发手势的所有 target-action
static BOOL fireTapGestures(UIView *v) {
    BOOL fired = NO;
    for (UIGestureRecognizer *g in [v.gestureRecognizers copy]) {
        if (![g isKindOfClass:[UITapGestureRecognizer class]]) continue;
        NSArray *targets = nil;
        @try { targets = [g valueForKey:@"_targets"]; } @catch (NSException *e) {}
        if (!targets.count) continue;
        for (id ta in targets) {
            id target = nil;
            NSString *action = nil;
            @try {
                target = [ta valueForKey:@"_target"];
                action = [ta valueForKey:@"_action"];
            } @catch (NSException *e) {}
            if (target && action.length) {
                SEL sel = NSSelectorFromString(action);
                if ([target respondsToSelector:sel]) {
                    void (*msg)(id, SEL, id) = (void (*)(id, SEL, id))objc_msgSend;
                    msg(target, sel, g);
                    fired = YES;
                }
            }
        }
    }
    return fired;
}

static UIView *findLabelMatching(UIView *v, NSString *kw, BOOL exact) {
    if ([v isKindOfClass:[UILabel class]]) {
        NSString *t = ((UILabel *)v).text ?: @"";
        if (textMatch(t, kw, exact)) return v;
    }
    for (UIView *s in v.subviews) {
        UIView *r = findLabelMatching(s, kw, exact);
        if (r) return r;
    }
    return nil;
}

// 失败诊断：列出页面上的 UIControl 和 UILabel 文本
static void collectControlInfo(UIView *v, NSMutableString *out) {
    if ([v isKindOfClass:[UIControl class]]) {
        NSString *t = controlTitle((UIControl *)v);
        [out appendFormat:@"[控件:%@ '%@'] ", NSStringFromClass(v.class), t];
    } else if ([v isKindOfClass:[UILabel class]]) {
        NSString *t = ((UILabel *)v).text ?: @"";
        if (t.length) [out appendFormat:@"[文本:'%@'] ", t];
    }
    for (UIView *s in v.subviews) collectControlInfo(s, out);
}

static void pollAndClickControl(NSString *want, BOOL exact, int remaining) {
    UIViewController *root = rootViewController();
    if (!root || !root.view.window) {
        if (remaining > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ pollAndClickControl(want, exact, remaining - 1); });
        }
        return;
    }
    UIView *windowView = root.view.window;

    // 阶段 1+2：UIControl 自身匹配 / UILabel 向上找 UIControl
    UIControl *btn = findSignControl(windowView, want, exact);
    if (btn) {
        [btn sendActionsForControlEvents:UIControlEventTouchUpInside];
        showHUD([NSString stringWithFormat:@"已自动点击「%@」(UIControl)", want], 2.5);
        return;
    }

    // 阶段 3：找到匹配的 UILabel，向上找带 Tap 手势的祖先视图
    UIView *lbl = findLabelMatching(windowView, want, exact);
    if (lbl) {
        UIView *p = lbl.superview;
        UIView *tapView = nil;
        UIView *classView = nil;
        NSMutableString *chain = [NSMutableString string];
        for (int i = 0; i < 15 && p; i++) {
            if (i > 0) [chain appendFormat:@" > "];
            [chain appendFormat:@"%@", NSStringFromClass(p.class)];
            if (!tapView && hasTapGesture(p)) tapView = p;
            if (!classView) {
                NSString *cn = NSStringFromClass(p.class);
                if ([cn containsString:@"utton"] || [cn containsString:@"ontrol"]) classView = p;
            }
            p = p.superview;
        }
        if (tapView && fireTapGestures(tapView)) {
            showHUD([NSString stringWithFormat:@"已自动点击「%@」(手势)", want], 2.5);
            return;
        }
        // 阶段 4：类名含 Button/Control 的视图，用 accessibilityActivate 模拟激活
        if (classView && [classView respondsToSelector:@selector(accessibilityActivate)]) {
            BOOL ok = [classView accessibilityActivate];
            if (ok) {
                showHUD([NSString stringWithFormat:@"已自动点击「%@」(模拟激活)", want], 2.5);
                return;
            }
        }
        // label 自身带手势的情况（少见）
        if (hasTapGesture(lbl) && fireTapGestures(lbl)) {
            showHUD([NSString stringWithFormat:@"已自动点击「%@」(label手势)", want], 2.5);
            return;
        }
        // 全部失败 → 给出祖先链，用于精确定位
        if (remaining > 0) {
            // 先记录一次失败信息，重试中页面可能还在加载
            static NSString *lastChain = nil;
            lastChain = chain;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ pollAndClickControl(want, exact, remaining - 1); });
            return;
        }
        NSMutableString *found = [NSMutableString string];
        collectControlInfo(windowView, found);
        showTopAlert(@"QRHook 未找到按钮",
            [NSString stringWithFormat:@"「%@」label 的祖先链: %@\n均未找到可点击目标(UIControl/手势/Button类)。\n请把此截图发我。", want, chain]);
        return;
    }

    if (remaining > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ pollAndClickControl(want, exact, remaining - 1); });
        return;
    }
    NSMutableString *found = [NSMutableString string];
    collectControlInfo(windowView, found);
    showTopAlert(@"QRHook 未找到按钮",
        [NSString stringWithFormat:@"重试 30 次(约18秒)仍未找到「%@」。\n页面上现有控件/文本: %@\n请把 callOncon://diag 的剪贴板内容发我（新版已含签到类方法列表）。", want, found.length ? found : @"(无)"]);
}

static BOOL navigateToSignPage(NSString **errOut) {
    UIViewController *existing = findExistingVC(NSClassFromString(@"YXAppSignInViewController"));
    if (existing) {
        UITabBarController *tab = findTabBarController();
        UINavigationController *nav = existing.navigationController;
        if (tab && nav) {
            NSUInteger idx = [tab.viewControllers indexOfObject:nav];
            if (idx != NSNotFound) tab.selectedIndex = idx;
            [nav popToViewController:existing animated:NO];
        }
        return YES;
    }

    Class signClass = NSClassFromString(@"YXAppSignInViewController");
    Class wbClass = NSClassFromString(@"YXWorkbenchMainViewController");
    if (!signClass) { if (errOut) *errOut = @"找不到 YXAppSignInViewController 类"; return NO; }

    UITabBarController *tab = findTabBarController();
    if (!tab) { if (errOut) *errOut = @"未找到 UITabBarController"; return NO; }

    for (UIViewController *tvc in tab.viewControllers) {
        if (![tvc isKindOfClass:[UINavigationController class]]) continue;
        UINavigationController *nav = (UINavigationController *)tvc;
        BOOL hasWB = NO;
        if (wbClass) {
            for (UIViewController *vc in nav.viewControllers) {
                if ([vc isKindOfClass:wbClass]) { hasWB = YES; break; }
            }
        } else {
            hasWB = YES;
        }
        if (!hasWB) continue;
        NSUInteger idx = [tab.viewControllers indexOfObject:tvc];
        if (idx != NSNotFound) tab.selectedIndex = idx;
        [nav popToRootViewControllerAnimated:NO];
        UIViewController *sign = [[signClass alloc] init];
        UINavigationController *weakNav = nav;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakNav pushViewController:sign animated:NO];
        });
        return YES;
    }

    if (errOut) *errOut = @"所有 tab 都没找到工作台 (YXWorkbenchMainViewController)";
    return NO;
}

// ===== 签到/签退 v0.0.14：直接调用 VC 的真实按钮 action =====
// 诊断结论：
//   - 签到页没有任何标题含"签到"的按钮，唯一的"签到"是导航栏标题（UILabel），
//     所以之前 findControl/pollAndClick 永远找不到 —— 这是根因。
//   - YXAppSignInViewController 有 tapOPAction: 和 signImageView，
//     这正是打卡按钮的真实点击 action；应用内部会自行处理定位/type/IP。
//   - signIsLoading 在定位期间为 YES，需等它变 NO 再点。
// 策略：进入签到页 → 等定位完成 → 直接调 tapOPAction: 模拟点打卡按钮。
//       同时 hook sendRequestByType:IP: / signInOrOutSuccessResult: 记录参数与结果，
//       若首次失败，剪贴板里会带上实际 type 供下一版精确复现。

static NSInteger gLastTypeValue = -999;   // hook 捕获到的真实 type（整数位模式）
static NSString *gLastOp = nil;           // op_string（"签到"/"签退"）

static BOOL vcIsLoadingSign(UIViewController *vc) {
    if (!vc) return NO;
    NSNumber *n = nil;
    @try { n = [vc valueForKey:@"signIsLoading"]; } @catch (NSException *e) {}
    return n ? n.boolValue : NO;
}

// 找到签到 VC（导航栈里）
static UIViewController *topSignVC(void) {
    UIViewController *root = rootViewController();
    while (root && root.presentedViewController) root = root.presentedViewController;
    UIViewController *found = findExistingVC(NSClassFromString(@"YXAppSignInViewController"));
    return found ?: root;
}

// 直接调用打卡按钮 action tapOPAction:，sender 用 signImageView（更贴近真实点击）
static BOOL fireTapOPAction(void) {
    UIViewController *vc = topSignVC();
    if (!vc) return NO;
    SEL sel = @selector(tapOPAction:);
    if (![vc respondsToSelector:sel]) return NO;
    id sender = nil;
    @try { sender = [vc valueForKey:@"signImageView"]; } @catch (NSException *e) {}
    if (!sender) sender = vc.view;
    gSignResultOK = NO;
    ((void (*)(id, SEL, id))objc_msgSend)(vc, sel, sender);
    return YES;
}

// 尝试设置操作类型（签到/签退），用 KVC，属性不存在也不崩
static void trySetOp(NSString *want) {
    UIViewController *vc = topSignVC();
    if (!vc) return;
    NSString *op = [want isEqualToString:@"签退"] ? @"签退" : @"签到";
    @try { [vc setValue:op forKey:@"op_string"]; } @catch (NSException *e) {}
}

// 等待定位加载完成后触发，最多 30 次 ×0.6s ≈ 18 秒
static void waitThenFire(NSString *want, int remaining) {
    UIViewController *vc = topSignVC();
    BOOL loading = vcIsLoadingSign(vc);
    if (loading && remaining > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ waitThenFire(want, remaining - 1); });
        return;
    }
    trySetOp(want);
    BOOL ok = fireTapOPAction();
    if (ok) {
        showHUD([NSString stringWithFormat:@"已触发「%@」打卡，等待结果…", want], 3.0);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!gSignResultOK) {
                NSString *cap = [NSString stringWithFormat:
                    @"已调用 tapOPAction: 但未捕获成功回调。\n"
                    "捕获到的 type=%ld op=%@\n"
                    "请先手动完成一次「%@」，让 tweak 抓到真实参数；"
                    "若手动能成功，把 callOncon://diag 剪贴板发我。",
                    (long)gLastTypeValue, gLastOp ?: @"(无)", want];
                showTopAlert(@"QRHook 结果待确认", cap);
            }
        });
    } else {
        showTopAlert(@"QRHook 触发失败",
            @"签到页没有 tapOPAction: 方法。请确认已进入签到页，并把 callOncon://diag 结果发我。");
    }
}

static void startSignFlow(NSString *want, int remaining) {
    NSString *e = nil;
    BOOL ok = navigateToSignPage(&e);
    if (!ok) {
        if (remaining > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ startSignFlow(want, remaining - 1); });
        } else {
            showTopAlert(@"QRHook 跳转失败", e);
        }
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        waitThenFire(want, 30);
    });
}

// delegate 的 application:openURL:options: 替换实现
static BOOL myOpenURL(id self, SEL _cmd, UIApplication *application, NSURL *url, NSDictionary *options) {
    NSString *host = (url.host ?: @"").lowercaseString;
    if ([host isEqualToString:@"diag"]) {
        runDiagnostics();
        if (gOrigOpenURLIMP) {
            return ((BOOL(*)(id, SEL, UIApplication *, NSURL *, NSDictionary *))gOrigOpenURLIMP)
                (self, _cmd, application, url, options);
        }
        return YES;
    }
    // PC 登录确认：callOncon://confirm → 当前页面找「登录」按钮自动点击
    if ([host isEqualToString:@"confirm"] || [host isEqualToString:@"login"]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            pollAndClickControl(@"登录", YES, 10);
        });
        if (gOrigOpenURLIMP) {
            return ((BOOL(*)(id, SEL, UIApplication *, NSURL *, NSDictionary *))gOrigOpenURLIMP)
                (self, _cmd, application, url, options);
        }
        return YES;
    }
    NSString *want = nil;
    if ([host isEqualToString:@"signin"] || [host isEqualToString:@"checkin"] || [host isEqualToString:@"qiandao"]) {
        want = @"签到";
    } else if ([host isEqualToString:@"signout"] || [host isEqualToString:@"checkout"] || [host isEqualToString:@"qiantui"]) {
        want = @"签退";
    }
    if (want) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            startSignFlow(want, 3);
        });
        if (gOrigOpenURLIMP) {
            return ((BOOL(*)(id, SEL, UIApplication *, NSURL *, NSDictionary *))gOrigOpenURLIMP)
                (self, _cmd, application, url, options);
        }
        return YES;
    }
    if (isQRRoute(url)) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            tryNavigateScan(2);
        });
        if (gOrigOpenURLIMP) {
            return ((BOOL(*)(id, SEL, UIApplication *, NSURL *, NSDictionary *))gOrigOpenURLIMP)
                (self, _cmd, application, url, options);
        }
        return YES;
    }
    if (gOrigOpenURLIMP) {
        return ((BOOL(*)(id, SEL, UIApplication *, NSURL *, NSDictionary *))gOrigOpenURLIMP)
            (self, _cmd, application, url, options);
    }
    return YES;
}

%hook UIApplication
- (void)setDelegate:(id)delegate {
    %orig;
    if (!delegate || gSwizzled) return;
    Class c = [delegate class];
    SEL sel = @selector(application:openURL:options:);
    Method m = class_getInstanceMethod(c, sel);
    if (m) {
        gOrigOpenURLIMP = method_setImplementation(m, (IMP)myOpenURL);
        gSwizzled = YES;
    }
}
%end

// ===== 扫码捕获：只复制 + 顶部轻提示，不挡易信自己的确认弹窗 =====

%hook AVMetadataMachineReadableCodeObject
- (NSString *)stringValue {
    NSString *v = %orig;
    if (v.length > 0) {
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if (![v isEqualToString:lastQR] || (now - lastQRTS) > 3.0) {
            lastQR = v;
            lastQRTS = now;
            dispatch_async(dispatch_get_main_queue(), ^{
                [[UIPasteboard generalPasteboard] setString:v];
            });
            showHUD(@"已捕获扫码结果（剪贴板已复制）", 2.5);
            // 自动确认 PC 登录：轮询等确认页出现（最多15秒），「登录」按钮出现即点
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                pollAndClickControl(@"登录", YES, 25);
            });
        }
    }
    return v;
}
%end

// ===== 签到/签退方法 hook：捕获真实参数 + 结果回写 =====
// 参数类型不确定，type 用 NSInteger 接收（ARM64 上整数/指针同为 64 位，
// 只按位记录、不做对象消息，%orig 原样透传，安全）。
%hook YXAppSignInViewController

- (void)sendRequestByType:(NSInteger)type IP:(id)ip {
    gLastTypeValue = (NSInteger)type;
    NSString *op = nil;
    @try { op = [(id)self valueForKey:@"op_string"]; } @catch (NSException *e) {}
    if (op.length) gLastOp = [op copy];
    NSString *ipStr = ([ip isKindOfClass:[NSString class]] && ((NSString *)ip).length) ? ip : @"(nil)";
    NSString *cap = [NSString stringWithFormat:@"[QRHook] sendRequestByType type=%ld op=%@ IP=%@\n",
                     (long)type, op ?: @"(nil)", ipStr];
    NSString *prev = [[UIPasteboard generalPasteboard] string] ?: @"";
    if (prev.length < 6000) {
        [[UIPasteboard generalPasteboard] setString:[prev stringByAppendingString:cap]];
    }
    %orig;
}

- (void)signInOrOutSuccessResult:(id)result {
    gSignResultOK = YES;
    showHUD(@"签到/签退成功", 3.0);
    %orig;
}

%end
