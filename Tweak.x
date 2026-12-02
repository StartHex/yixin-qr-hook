#import <UIKit/UIKit.h>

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

// ===== 锁屏跳转：callOncon://qr → 自动导航到扫码页 =====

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

// delegate 的 application:openURL:options: 替换实现
static BOOL myOpenURL(id self, SEL _cmd, UIApplication *application, NSURL *url, NSDictionary *options) {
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
