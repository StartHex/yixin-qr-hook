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

// ===== 诊断：callOncon://diag → 抓当前页面的 VC 树 + 所有按钮 + WebView =====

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
        [out appendFormat:@"%@ [WKWebView url=%@]\n", cls, wv.URL ?: @"(无)"];
    } else {
        [out appendFormat:@"%@\n", cls];
    }
    for (UIView *s in v.subviews) walkViews(s, depth + 1, out);
}

static void runDiagnostics(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIViewController *root = rootViewController();
        NSMutableString *msg = [NSMutableString stringWithFormat:@"=== DIAG %@ ===\n", [NSDate date]];
        NSMutableString *tree = [NSMutableString string];
        if (root) collectVCTree(root, 0, tree);
        [msg appendFormat:@"VC树:\n%@\n\n视图按钮/文本/WebView:\n", tree];
        gWalkCount = 0;
        UIWindow *window = root.view.window;
        if (window) walkViews(window, 0, msg);
        if (gWalkCount >= 500) [msg appendString:@"\n...(视图过多，已截断)"];
        [[UIPasteboard generalPasteboard] setString:msg];
        showTopAlert(@"QRHook 诊断完成", [NSString stringWithFormat:@"已复制 %u 个视图信息到剪贴板\n\nVC树:\n%@", gWalkCount, tree]);
    });
}


static BOOL isQRRoute(NSURL *url) {
    if (!url) return NO;
    if ([url.scheme caseInsensitiveCompare:@"callOncon"] != NSOrderedSame) return NO;
    NSString *h = url.host ?: @"";
    NSString *p = url.path ?: @"";
    return [h caseInsensitiveCompare:@"qr"] == NSOrderedSame || [p hasPrefix:@"/qr"];
}

static BOOL navigateToScanPage(NSString **errOut) {
    UIViewController *root = rootViewController();
    if (!root) { if (errOut) *errOut = @"root VC 不存在"; return NO; }

    UITabBarController *tab = nil;
    if ([root isKindOfClass:[UITabBarController class]]) {
        tab = (UITabBarController *)root;
    } else {
        for (UIViewController *c in root.childViewControllers) {
            if ([c isKindOfClass:[UITabBarController class]]) { tab = (UITabBarController *)c; break; }
        }
    }
    if (!tab) { if (errOut) *errOut = @"未找到 UITabBarController"; return NO; }

    Class scanClass = NSClassFromString(@"YXQRCodeMainViewController");
    if (!scanClass) { if (errOut) *errOut = @"找不到 YXQRCodeMainViewController 类"; return NO; }

    // 1) 若导航栈里已有扫码页实例，直接切过去
    for (UIViewController *tvc in tab.viewControllers) {
        if (![tvc isKindOfClass:[UINavigationController class]]) continue;
        UINavigationController *nav = (UINavigationController *)tvc;
        for (UIViewController *vc in nav.viewControllers) {
            if ([vc isKindOfClass:scanClass]) {
                tab.selectedIndex = [tab.viewControllers indexOfObject:tvc];
                [nav popToViewController:vc animated:NO];
                return YES;
            }
        }
    }

    // 2) 没有 → 找 IMDialogListViewController 所在的 tab，push 新实例
    Class listClass = NSClassFromString(@"IMDialogListViewController");
    for (UIViewController *tvc in tab.viewControllers) {
        if (![tvc isKindOfClass:[UINavigationController class]]) continue;
        UINavigationController *nav = (UINavigationController *)tvc;
        BOOL hasList = NO;
        for (UIViewController *vc in nav.viewControllers) {
            if (listClass && [vc isKindOfClass:listClass]) { hasList = YES; break; }
        }
        if (!hasList) continue;
        tab.selectedIndex = [tab.viewControllers indexOfObject:tvc];
        [nav popToRootViewControllerAnimated:NO];
        UIViewController *scan = [[scanClass alloc] init];
        if (!scan) { if (errOut) *errOut = @"实例化扫码页失败"; return NO; }
        UINavigationController *weakNav = nav;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakNav pushViewController:scan animated:NO];
        });
        return YES;
    }

    if (errOut) *errOut = @"所有 tab 都没找到 IMDialogListViewController";
    return NO;
}

// ===== 签到/签退：callOncon://signin / callOncon://signout → 跳页 + 自动点击 =====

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

static void clickSignButtonAfter(NSString *want, NSTimeInterval delay) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIViewController *root = rootViewController();
        UIWindow *window = root.view.window;
        if (!window) { showTopAlert(@"QRHook", @"找不到 window，无法点击按钮"); return; }
        UIButton *btn = findButtonTitled(window, want);
        if (btn) {
            [btn sendActionsForControlEvents:UIControlEventTouchUpInside];
            showTopAlert(@"QRHook 已自动点击", [NSString stringWithFormat:@"「%@」按钮", want]);
        } else {
            showTopAlert(@"QRHook 未找到按钮", [NSString stringWithFormat:@"页面上没有标题含「%@」的按钮", want]);
        }
    });
}

static BOOL navigateToSignPage(NSString *want, NSString **errOut) {
    UIViewController *root = rootViewController();
    if (!root) { if (errOut) *errOut = @"root VC 不存在"; return NO; }

    UITabBarController *tab = nil;
    if ([root isKindOfClass:[UITabBarController class]]) {
        tab = (UITabBarController *)root;
    } else {
        for (UIViewController *c in root.childViewControllers) {
            if ([c isKindOfClass:[UITabBarController class]]) { tab = (UITabBarController *)c; break; }
        }
    }
    if (!tab) { if (errOut) *errOut = @"未找到 UITabBarController"; return NO; }

    Class signClass = NSClassFromString(@"YXAppSignInViewController");
    if (!signClass) { if (errOut) *errOut = @"找不到 YXAppSignInViewController 类"; return NO; }

    // 1) 栈里已有签到页实例 → 直接切过去
    for (UIViewController *tvc in tab.viewControllers) {
        if (![tvc isKindOfClass:[UINavigationController class]]) continue;
        UINavigationController *nav = (UINavigationController *)tvc;
        for (UIViewController *vc in nav.viewControllers) {
            if ([vc isKindOfClass:signClass]) {
                tab.selectedIndex = [tab.viewControllers indexOfObject:tvc];
                [nav popToViewController:vc animated:NO];
                return YES;
            }
        }
    }

    // 2) 没有 → 找工作台 tab（YXWorkbenchMainViewController），push 新签到页
    Class wbClass = NSClassFromString(@"YXWorkbenchMainViewController");
    for (UIViewController *tvc in tab.viewControllers) {
        if (![tvc isKindOfClass:[UINavigationController class]]) continue;
        UINavigationController *nav = (UINavigationController *)tvc;
        BOOL hasWB = NO;
        for (UIViewController *vc in nav.viewControllers) {
            if (wbClass && [vc isKindOfClass:wbClass]) { hasWB = YES; break; }
        }
        if (!hasWB) continue;
        tab.selectedIndex = [tab.viewControllers indexOfObject:tvc];
        [nav popToRootViewControllerAnimated:NO];
        UIViewController *sign = [[signClass alloc] init];
        if (!sign) { if (errOut) *errOut = @"实例化 YXAppSignInViewController 失败"; return NO; }
        UINavigationController *weakNav = nav;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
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
            BOOL ok = navigateToSignPage(want, &e);
            if (ok) {
                clickSignButtonAfter(want, 1.5);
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
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NSString *e = nil;
            BOOL ok = navigateToScanPage(&e);
            showTopAlert(ok ? @"QRHook 已跳转扫码页" : @"QRHook 跳转失败",
                         ok ? @"callOncon://qr" : e);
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
