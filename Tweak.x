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
// v0.0.18：实测 _action KVC 可能读不到（诊断显示 YXAppSignInViewController.?），
// target 能读到时兜底探测已知 action（tapOPAction:），并把 recognizer 作为 sender
// ——真实点击时应用收到的 sender 就是这个 recognizer。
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
            if (!action.length && target) {
                @try { action = [ta valueForKey:@"action"]; } @catch (NSException *e) {}
            }
            if (target && action.length) {
                SEL sel = NSSelectorFromString(action);
                if ([target respondsToSelector:sel]) {
                    void (*msg)(id, SEL, id) = (void (*)(id, SEL, id))objc_msgSend;
                    msg(target, sel, g);
                    fired = YES;
                }
            } else if (target) {
                // action 名读不出来：探测签到页已知 action
                SEL sel = @selector(tapOPAction:);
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

static BOOL navigateToSignPage(NSString *want, NSString **errOut) {
    // v0.0.18：优先走应用真实入口——pop 回工作台后点「签到/签退」入口，
    // 这样新签到页的 op_string 由应用自己正确初始化（裸 init 的 VC op=0，
    // tapOPAction: 内部按 op 分支会直接空转，这是 v0.0.16/17 没反应的另一根因）。
    // 找不到入口才兜底裸建 VC push。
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
        UINavigationController *weakNav = nav;
        NSString *weakWant = [want copy];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            // 1) 找工作台里「签到/签退」真实入口
            BOOL tapped = NO;
            UIViewController *wb = findExistingVC(wbClass);
            if (wb && wb.isViewLoaded && wb.view) {
                UIControl *btn = findSignControl(wb.view, weakWant, NO);
                if (btn) {
                    [(UIControl *)btn sendActionsForControlEvents:UIControlEventTouchUpInside];
                    tapped = YES;
                } else {
                    // 入口可能是 UIView+手势+UILabel 结构：从 label 向上找手势
                    UIView *lbl = findLabelMatching(wb.view, weakWant, NO);
                    UIView *cur = lbl;
                    for (int hop = 0; cur && hop < 6 && !tapped; hop++) {
                        if (fireTapGestures(cur)) tapped = YES;
                        cur = cur.superview;
                    }
                    if (!tapped && lbl && [lbl isKindOfClass:[UIControl class]]) {
                        [(UIControl *)lbl sendActionsForControlEvents:UIControlEventTouchUpInside];
                        tapped = YES;
                    }
                }
            }
            // 2) 兜底：裸建 VC push（op 可能为 0，不完美但可试）
            if (!tapped) {
                UIViewController *sign = [[signClass alloc] init];
                [weakNav pushViewController:sign animated:NO];
            }
        });
        return YES;
    }

    if (errOut) *errOut = @"所有 tab 都没找到工作台 (YXWorkbenchMainViewController)";
    return NO;
}

// ===== 签到/签退 v0.0.15：止血版 =====
// v0.0.14 闪退根因：hook sendRequestByType:IP: 里对未知类型的 IP: 参数发了
// isKindOfClass: 消息（若为整数即野指针 → EXC_BAD_ACCESS，@catch 抓不住），
// 进入签到页后页面自动请求即触发该 hook → 闪退。
// v0.0.15：移除该危险 hook + 移除 KVC setValue:op_string（类型不符会抛异常），
// 触发全程 @try 包裹，任何异常转成提示，不再闪退。
// 成功检测仅依赖 signInOrOutSuccessResult: hook（参数确为对象，安全）。

static BOOL vcIsLoadingSign(UIViewController *vc) {
    if (!vc) return NO;
    BOOL loading = NO;
    @try {
        id n = [vc valueForKey:@"signIsLoading"];
        if ([n isKindOfClass:[NSNumber class]]) loading = [(NSNumber *)n boolValue];
    } @catch (NSException *e) {}
    return loading;
}

// 找到签到 VC：优先取导航栈顶部的实例（避免拿到被 pop 的旧实例）
static UIViewController *topSignVC(void) {
    Class signCls = NSClassFromString(@"YXAppSignInViewController");
    UITabBarController *tab = findTabBarController();
    if (tab) {
        for (UIViewController *tvc in tab.viewControllers) {
            if (![tvc isKindOfClass:[UINavigationController class]]) continue;
            UINavigationController *nav = (UINavigationController *)tvc;
            NSArray *stack = nav.viewControllers;
            for (UIViewController *vc in [stack reverseObjectEnumerator]) {
                if ([vc isKindOfClass:signCls]) return vc;
            }
        }
    }
    UIViewController *root = rootViewController();
    while (root && root.presentedViewController) root = root.presentedViewController;
    return root;
}

// 最顶层被 present 的 VC（用于检测/清理残留弹窗）
static UIViewController *topPresentedVC(void) {
    UIViewController *r = rootViewController();
    while (r && r.presentedViewController) r = r.presentedViewController;
    return r;
}

// ===== v0.0.20：viewDidLoad 捕获 + 回放真实参数 =====
// v0.0.19 教训：hook setOp_string: 捕获不到（op 可能在 initWithView 时直接赋值，
// 绕过 setter）。改为 hook viewDidLoad（页面加载完成瞬间），用 KVC 读
// op_string / enter_code / isBack 的真实值（KVC 读标量自动装箱成 NSNumber，
// 存下原始对象，回放时 setValue: 类型绝对正确）。
// 回放映射：isBack=NO → 签到位；isBack=YES → 签退位；按捕获顺序兜底。
static id gCapOpSignIn = nil;
static id gCapOpSignOut = nil;
static id gCapEnterCode = nil;
static NSInteger gLastFiredAddr = 0;   // 同一签到页实例只触发一次

static NSString *capOpsString(void) {
    return [NSString stringWithFormat:@"signin=%@ signout=%@ enter_code=%@",
        gCapOpSignIn ?: @"(空)", gCapOpSignOut ?: @"(空)", gCapEnterCode ?: @"(空)"];
}

static id opObjectForWant(NSString *want) {
    if ([want isEqualToString:@"签退"] && gCapOpSignOut) return gCapOpSignOut;
    if (gCapOpSignIn) return gCapOpSignIn;
    return nil;
}

static void trySetOpObject(UIViewController *vc, id obj) {
    if (!obj || !vc) return;
    @try { [(id)vc setValue:obj forKey:@"op_string"]; } @catch (NSException *e) {}
}

// v0.0.17：彻底放弃直接调 tapOPAction:。
// 用户反馈 v0.0.16 触发后"关闭弹窗就点不动签到按钮，重启应用才恢复"，
// 推断：tapOPAction: 内部会弹框/改内部状态，与我们 3 秒后弹的结果 alert
// 打架，留下隐形弹窗挡住页面。改为：
//   1. 走真实点击路径：从 signImageView 沿祖先链逐层找 UITapGestureRecognizer 触发；
//   2. 兜底 UIControl 事件；
//   3. 都没有就把手势链诊断信息写剪贴板。
static NSString *dumpGestureChain(UIView *v) {
    NSMutableString *out = [NSMutableString string];
    UIView *cur = v;
    int depth = 0;
    while (cur && depth < 8) {
        NSArray *grs = cur.gestureRecognizers;
        for (UIGestureRecognizer *g in grs) {
            [out appendFormat:@"%@@%@ → ", NSStringFromClass([g class]), NSStringFromClass([cur class])];
            NSArray *targets = nil;
            @try { targets = [g valueForKey:@"_targets"]; } @catch (NSException *e) {}
            for (id ta in targets) {
                id t = nil; NSString *a = nil;
                @try { t = [ta valueForKey:@"_target"]; a = [ta valueForKey:@"_action"]; }
                @catch (NSException *e) {}
                if (t) [out appendFormat:@"%@.%@ ", NSStringFromClass([t class]), a ?: @"?"];
            }
            [out appendString:@"| "];
        }
        cur = cur.superview;
        depth++;
    }
    return out.length ? out : @"(整条祖先链都无手势)";
}

static NSString *fireSignSafely(void) {
    UIViewController *vc = topSignVC();
    if (!vc) return @"未找到签到页 VC";
    NSString *how = @"";
    @try {
        id signImg = nil;
        @try { signImg = [vc valueForKey:@"signImageView"]; } @catch (NSException *e) {}
        if (![signImg isKindOfClass:[UIView class]]) signImg = vc.view;

        // 1) 祖先链逐层找 Tap 手势（真实点击路径）
        UIView *cur = (UIView *)signImg;
        for (int hop = 0; cur && hop < 8; hop++) {
            if (fireTapGestures(cur)) {
                how = [NSString stringWithFormat:@"手势触发(hop=%d,%@)", hop, NSStringFromClass([cur class])];
                break;
            }
            cur = cur.superview;
        }
        // 2) 兜底：祖先链上的 UIControl 事件
        if (!how.length) {
            cur = (UIView *)signImg;
            for (int hop = 0; cur && hop < 8; hop++) {
                if ([cur isKindOfClass:[UIControl class]]) {
                    [(UIControl *)cur sendActionsForControlEvents:UIControlEventTouchUpInside];
                    how = [NSString stringWithFormat:@"UIControl事件(hop=%d,%@)", hop, NSStringFromClass([cur class])];
                    break;
                }
                cur = cur.superview;
            }
        }
        // 3) 都失败：记录手势链诊断
        if (!how.length) {
            how = [NSString stringWithFormat:@"无手势/控件可触发：%@", dumpGestureChain((UIView *)signImg)];
        }
    } @catch (NSException *e) {
        how = [NSString stringWithFormat:@"异常: %@", e.reason ?: @"未知"];
    }
    // 状态写剪贴板（覆盖式）
    NSString *state = [NSString stringWithFormat:
        @"[QRHook signin] how=%@ loading=%@ op=%@ capturedOps=%@\n",
        how, [vc valueForKey:@"signIsLoading"] ?: @"nil",
        ([vc valueForKey:@"op_string"] ?: @"nil"), capOpsString()];
    [[UIPasteboard generalPasteboard] setString:state];
    return how;
}

// 轮询结果页是否出现（成功页 YXAppSignResultViewController），作为成功判据
static BOOL signResultPageAppeared(void) {
    return findExistingVC(NSClassFromString(@"YXAppSignResultViewController")) != nil;
}

// 触发后的结果轮询：
//  - 捕获成功回调 / 结果页 → 成功；
//  - 若应用自己弹了 UIAlertController（选择框等），自动点里面匹配的按钮；
//  - 超时也只用 HUD + 剪贴板报告，绝不弹自己的 alert（避免与应用弹窗打架，
//    v0.0.16 的"隐形弹窗挡按钮"就是这个原因）。
static void pollSignAfterFire(NSString *want, NSString *how, int remaining) {
    if (gSignResultOK) {
        showHUD(@"签到/签退请求已被应用接受", 2.5);
        return;
    }
    if (signResultPageAppeared()) {
        showHUD(@"已进入签到结果页", 2.5);
        return;
    }
    // 应用自己弹的对话框：在它的视图里找匹配按钮并点击
    UIViewController *pres = topPresentedVC();
    if ([pres isKindOfClass:[UIAlertController class]]) {
        UIAlertController *ac = (UIAlertController *)pres;
        UIControl *btn = findSignControl(ac.view, want, NO);
        if (btn) {
            [(UIControl *)btn sendActionsForControlEvents:UIControlEventTouchUpInside];
            showHUD([NSString stringWithFormat:@"已自动点击应用弹窗里的「%@」", want], 2.0);
        } else if (!ac.preferredAction) {
            // 不是匹配弹窗且无默认动作——可能是残留弹窗，记下来但不强关（等下一轮）
            [ac dismissViewControllerAnimated:NO completion:nil];
        }
    }
    if (remaining > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ pollSignAfterFire(want, how, remaining - 1); });
        return;
    }
    // 超时：HUD + 剪贴板（不弹 alert）
    UIViewController *vc = topSignVC();
    NSString *state = [NSString stringWithFormat:
        @"[QRHook signin超时] want=%@ how=%@ loading=%@ op=%@ capturedOps=%@ 残留弹窗=%@\n",
        want, how,
        vc ? ([vc valueForKey:@"signIsLoading"] ?: @"nil") : @"(vc无)",
        vc ? ([vc valueForKey:@"op_string"] ?: @"nil") : @"",
        capOpsString(),
        NSStringFromClass([topPresentedVC() class])];
    [[UIPasteboard generalPasteboard] setString:state];
    showHUD(@"未捕获结果，状态已复制到剪贴板，请发我", 3.5);
}

// 等待页面就绪 + 定位完成后触发，最多 30 次 ×0.6s ≈ 18 秒
static void waitThenFire(NSString *want, int remaining) {
    UIViewController *vc = topSignVC();
    if (!vc) {
        if (remaining > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ waitThenFire(want, remaining - 1); });
        }
        return;
    }
    // 先清掉可能残留的弹窗（v0.0.16 的"隐形弹窗挡按钮"残留）
    UIViewController *pres = topPresentedVC();
    if ([pres isKindOfClass:[UIAlertController class]]) {
        [pres dismissViewControllerAnimated:NO completion:nil];
    }
    // v0.0.20：必须等到真正的签到 VC（topSignVC 找不到时会兜底返回根 VC，
    // 对根 VC 操作无意义），且页面出现后至少稳定约 2.4 秒再触发（防过早点击
    // 卡住页面——用户实测反馈），同一实例只触发一次
    if (![vc isKindOfClass:NSClassFromString(@"YXAppSignInViewController")]) {
        if (remaining > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ waitThenFire(want, remaining - 1); });
        }
        return;
    }
    if (remaining > 26) {   // 前 4 次（≈2.4s）只等待
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ waitThenFire(want, remaining - 1); });
        return;
    }
    if ((NSInteger)(__bridge void *)vc == gLastFiredAddr) return;  // 该实例已触发过
    // 等 signImageView 就绪，且定位加载完成
    id signImg = nil;
    @try { signImg = [vc valueForKey:@"signImageView"]; } @catch (NSException *e) {}
    BOOL viewReady = (signImg != nil);
    if ((!viewReady || vcIsLoadingSign(vc)) && remaining > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ waitThenFire(want, remaining - 1); });
        return;
    }
    gLastFiredAddr = (NSInteger)(__bridge void *)vc;
    // v0.0.20：op 为 0/nil 时回放捕获到的真实参数对象（类型与捕获时完全一致）
    id curOp = nil;
    @try { curOp = [vc valueForKey:@"op_string"]; } @catch (NSException *e) {}
    BOOL opEmpty = (curOp == nil ||
                    ([curOp isKindOfClass:[NSNumber class]] && [(NSNumber *)curOp integerValue] == 0) ||
                    ([curOp isKindOfClass:[NSString class]] && [(NSString *)curOp integerValue] == 0));
    if (opEmpty) trySetOpObject(vc, opObjectForWant(want));
    NSString *how = fireSignSafely();
    showHUD([NSString stringWithFormat:@"已触发「%@」打卡 %@", want, how], 3.0);
    pollSignAfterFire(want, how, 16);
}

static void startSignFlow(NSString *want, int remaining) {
    NSString *e = nil;
    BOOL ok = navigateToSignPage(want, &e);
    if (!ok) {
        if (remaining > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ startSignFlow(want, remaining - 1); });
        } else {
            showTopAlert(@"QRHook 跳转失败", e);
        }
        return;
    }
    // 入口点击/兜底 push 在 0.6s 后进行，签到页加载也要时间，放宽到 1.5s 后开始轮询
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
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

// ===== 签到结果 hook：仅参数确为对象的方法，安全 =====
// 注意：绝不 hook sendRequestByType:IP: —— 其 IP: 参数类型未知，
// 对非对象参数发 isKindOfClass: 会 EXC_BAD_ACCESS 闪退（v0.0.14 教训）。
%hook YXAppSignInViewController
- (void)viewDidLoad {
    %orig;
    // v0.0.20 捕获：应用手动进入时此刻 op_string/enter_code/isBack 已就绪
    //（无论 setter 还是 init 参数赋值，KVC 都能读到）。存原始对象，回放零风险。
    @try {
        id selfId = (id)self;
        id op = [selfId valueForKey:@"op_string"];
        id ec = [selfId valueForKey:@"enter_code"];
        id ib = [selfId valueForKey:@"isBack"];
        BOOL back = NO;
        if ([ib isKindOfClass:[NSNumber class]]) back = [(NSNumber *)ib boolValue];
        BOOL opMeaningful = op && !([op isKindOfClass:[NSNumber class]] && [(NSNumber *)op integerValue] == 0)
                               && !([op isKindOfClass:[NSString class]] && [(NSString *)op integerValue] == 0);
        if (opMeaningful) {
            if (back) {
                if (!gCapOpSignOut || ![op isEqual:gCapOpSignOut]) gCapOpSignOut = op;
            } else {
                if (!gCapOpSignIn || ![op isEqual:gCapOpSignIn]) {
                    if (gCapOpSignIn && !gCapOpSignOut) gCapOpSignOut = gCapOpSignIn;
                    gCapOpSignIn = op;
                }
            }
        }
        if ([ec isKindOfClass:[NSString class]] && [(NSString *)ec length]) gCapEnterCode = ec;
        NSString *info = [NSString stringWithFormat:
            @"[QRHook捕获] op=%@ isBack=%d enter_code=%@ | signin位=%@ signout位=%@\n",
            op ?: @"nil", back,
            ([ec isKindOfClass:[NSString class]] ? ec : @"(非文本)"),
            gCapOpSignIn ?: @"(空)", gCapOpSignOut ?: @"(空)"];
        [[UIPasteboard generalPasteboard] setString:info];
        showHUD(@"QRHook 已捕获签到页参数（见剪贴板）", 2.0);
    } @catch (NSException *e) {}
}

- (void)signInOrOutSuccessResult:(id)result {
    gSignResultOK = YES;
    showHUD(@"签到/签退成功", 3.0);
    %orig;
}
%end
