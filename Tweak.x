#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>

static NSString *lastQR = nil;
static NSTimeInterval lastQRTS = 0;
static BOOL gSwizzled = NO;
static IMP gOrigOpenURLIMP = NULL;

static UIViewController *rootViewController(void) {
    UIWindowScene *scene = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)s; break; }
    }
    return scene.windows.firstObject.rootViewController;
}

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

// ===== 诊断：callOncon://diag → 抓当前页面的 VC 树 + 所有按钮(含导航栏按钮) + WebView =====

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

// 递归查所有 presented VC（弹窗、模态）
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

// 在所有 window / 所有 VC 树中搜索指定类的现成实例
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
        // 也检查导航栈顶当前 presented 的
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
    if ([v isKindOfClass:[UIButton class]]) {
        UIButton *b = (UIButton *)v;
        NSString *title = [b titleForState:UIControlStateNormal] ?: b.currentTitle ?: @"";
        NSMutableString *acts = [NSMutableString string];
        for (id t in b.allTargets) {
            for (NSString *a in [b actionsForTarget:t forControlEvent:UIControlEventTouchUpInside]) {
                [acts appendFormat:@"%@(%@) ", a, NSStringFromClass([t class])];
            }
        }
        [out appendFormat:@"%@ [按钮 '%@' -> %@]\n", cls, title, acts];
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

// 抓导航栏 UIBarButtonItem（diag 之前漏了这类按钮！）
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

static void runDiagnostics(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIViewController *root = rootViewController();
        NSMutableString *msg = [NSMutableString stringWithFormat:@"=== DIAG %@ ===\n", [NSDate date]];
        NSMutableString *tree = [NSMutableString string];
        if (root) collectVCTree(root, 0, tree);
        collectPresented(root, tree);
        [msg appendFormat:@"VC树:\n%@\n", tree];
        UITabBarController *tab = findTabBarController();
        if (tab) {
            NSMutableString *bb = [NSMutableString string];
            for (UIViewController *tvc in tab.viewControllers) walkBarButtons(tvc, 0, bb);
            [msg appendFormat:@"导航栏按钮:\n%@\n", bb];
        }
        [msg appendString:@"\n视图按钮/文本/WebView:\n"];
        gWalkCount = 0;
        UIWindow *window = root.view.window;
        if (window) walkViews(window, 0, msg);
        if (gWalkCount >= 500) [msg appendString:@"\n...(视图过多，已截断)"];
        [[UIPasteboard generalPasteboard] setString:msg];
        showTopAlert(@"QRHook 诊断完成", [NSString stringWithFormat:@"已复制 %u 个视图信息到剪贴板\n\n当前顶层: %@", gWalkCount, tree]);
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

// 验证当前顶层是否是扫码页
static BOOL topIsScanPage(void) {
    UIViewController *vc = findExistingVC(NSClassFromString(@"YXQRCodeMainViewController"));
    return vc != nil;
}

static void tryNavigateScan(int remaining);

static void tryNavigateScan(int remaining) {
    UIViewController *existing = findExistingVC(NSClassFromString(@"YXQRCodeMainViewController"));
    if (existing) {
        // 已有现成实例：切到它所在 tab，pop 到它
        UITabBarController *tab = findTabBarController();
        UINavigationController *nav = existing.navigationController;
        if (tab && nav) {
            NSUInteger idx = [tab.viewControllers indexOfObject:nav];
            if (idx != NSNotFound) tab.selectedIndex = idx;
            [nav popToViewController:existing animated:NO];
        }
        showTopAlert(@"QRHook 已跳转扫码页", @"callOncon://qr");
        return;
    }

    // 没有现成实例 → 找消息列表所在 tab，裸 push 新实例，然后验证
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
                hasList = YES; // 找不到列表类就取第一个 tab 兜底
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
                // push 后 1.5 秒验证是否真的到了扫码页
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (topIsScanPage()) {
                        showTopAlert(@"QRHook 已跳转扫码页", @"callOncon://qr");
                    } else {
                        // 失败重试（裸 init 可能无效，需要确认扫码页的创建方式）
                        if (remaining > 0) {
                            tryNavigateScan(remaining - 1);
                        } else {
                            showTopAlert(@"QRHook 跳转失败",
                                @"裸实例化 YXQRCodeMainViewController 后页面未生效。\n"
                                "请手动点开一次扫一扫，然后 Safari 输入 callOncon://diag，"
                                "把剪贴板内容发我（新版 diag 已包含导航栏按钮）。");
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

// ===== 签到/签退：轮询重试版 =====

static UIButton *findButtonTitled(UIView *v, NSString *kw) {
    if ([v isKindOfClass:[UIButton class]]) {
        NSString *t = [(UIButton *)v titleForState:UIControlStateNormal] ?: @"";
        if ([t containsString:kw]) return (UIButton *)v;
    }
    for (UIView *s in v.subviews) {
        UIButton *r = findButtonTitled(s, kw);
        if (r) return r;
    }
    return nil;
}

// 收集页面上所有按钮标题（失败诊断用）
static void collectButtonTitles(UIView *v, NSMutableString *out) {
    if ([v isKindOfClass:[UIButton class]]) {
        NSString *t = [(UIButton *)v titleForState:UIControlStateNormal] ?: @"";
        if (t.length) [out appendFormat:@"'%@' ", t];
    }
    for (UIView *s in v.subviews) collectButtonTitles(s, out);
}

static void pollAndClickButton(NSString *want, int remaining) {
    UIViewController *root = rootViewController();
    if (!root || !root.view.window) {
        if (remaining > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ pollAndClickButton(want, remaining - 1); });
        }
        return;
    }
    UIButton *btn = findButtonTitled(root.view.window, want);
    if (btn) {
        [btn sendActionsForControlEvents:UIControlEventTouchUpInside];
        showTopAlert(@"QRHook 已自动点击", [NSString stringWithFormat:@"「%@」按钮", want]);
    } else if (remaining > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ pollAndClickButton(want, remaining - 1); });
    } else {
        NSMutableString *found = [NSMutableString string];
        collectButtonTitles(root.view.window, found);
        showTopAlert(@"QRHook 未找到按钮",
            [NSString stringWithFormat:@"重试 10 次(约7秒)仍未找到「%@」按钮。\n页面上现有按钮: %@\n若列表为空，说明按钮是自定义控件不是 UIButton，请停在签到页后 Safari 输入 callOncon://diag 发我结果。", want, found.length ? found : @"(无)"]);
    }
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
    // 签到/签退路由
    NSString *want = nil;
    if ([host isEqualToString:@"signin"] || [host isEqualToString:@"checkin"] || [host isEqualToString:@"qiandao"]) {
        want = @"签到";
    } else if ([host isEqualToString:@"signout"] || [host isEqualToString:@"checkout"] || [host isEqualToString:@"qiantui"]) {
        want = @"签退";
    }
    if (want) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NSString *e = nil;
            BOOL ok = navigateToSignPage(&e);
            if (ok) {
                // 轮询重试：每0.6秒找一次，最多10次（覆盖页面2秒+加载时间）
                pollAndClickButton(want, 10);
            } else {
                showTopAlert(@"QRHook 跳转失败", e);
            }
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
            tryNavigateScan(2); // 最多重试 2 轮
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

// ===== 扫码捕获（保留） =====

static void showQRAlert(NSString *url) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[UIPasteboard generalPasteboard] setString:url];
        UIViewController *top = rootViewController();
        while (top.presentedViewController) top = top.presentedViewController;
        if (!top) return;
        UIAlertController *ac = [UIAlertController
            alertControllerWithTitle:@"QRHook 已捕获扫码结果"
            message:[NSString stringWithFormat:@"%@\n\n(URL 已复制到剪贴板)", url]
            preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [top presentViewController:ac animated:YES completion:nil];
    });
}

%hook AVMetadataMachineReadableCodeObject
- (NSString *)stringValue {
    NSString *v = %orig;
    if (v.length > 0) {
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if (![v isEqualToString:lastQR] || (now - lastQRTS) > 3.0) {
            lastQR = v;
            lastQRTS = now;
            showQRAlert(v);
        }
    }
    return v;
}
%end
