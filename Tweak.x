#import <UIKit/UIKit.h>

static NSString *lastQR = nil;
static NSTimeInterval lastQRTS = 0;
static NSString *gSchemes = nil;
static NSMutableArray<NSString *> *gRecentVCs;  // 最近出现的 VC 类名

static UIViewController *rootViewController(void) {
    UIWindowScene *scene = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)s; break; }
    }
    return scene.windows.firstObject.rootViewController;
}

// 递归抓完整 VC 树（导航栈 + 子 VC）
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

static void showQRAlert(NSString *url) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *root = rootViewController();
        NSMutableString *tree = [NSMutableString string];
        if (root) collectVCTree(root, 0, tree);

        NSString *recent = [gRecentVCs componentsJoinedByString:@" -> "];
        NSString *msg = [NSString stringWithFormat:
            @"QR: %@\n\n--- 诊断信息 ---\nURL schemes: %@\n\n最近出现的VC:\n%@\n\n完整VC树:\n%@",
            url, gSchemes ?: @"无", recent ?: @"(无)", tree];

        // 整段诊断信息复制到剪贴板
        [[UIPasteboard generalPasteboard] setString:msg];

        UIViewController *top = root;
        while (top.presentedViewController) top = top.presentedViewController;
        if (!top) return;

        UIAlertController *ac = [UIAlertController
            alertControllerWithTitle:@"QRHook 已捕获扫码结果"
            message:[NSString stringWithFormat:@"%@\n\n(诊断信息已复制到剪贴板)", msg]
            preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [top presentViewController:ac animated:YES completion:nil];
    });
}

%hook UIViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if (![self isKindOfClass:UIAlertController.class]) {
        if (!gRecentVCs) gRecentVCs = [NSMutableArray new];
        NSString *name = NSStringFromClass(self.class);
        if (gRecentVCs.lastObject != name) {
            [gRecentVCs addObject:name];
            if (gRecentVCs.count > 15) [gRecentVCs removeObjectAtIndex:0];
        }
    }
}
%end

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

%ctor {
    @autoreleasepool {
        NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
        NSMutableString *dump = [NSMutableString string];
        for (NSDictionary *t in info[@"CFBundleURLTypes"] ?: @[]) {
            [dump appendFormat:@"%@ ", [t[@"CFBundleURLSchemes"] componentsJoinedByString:@","]];
        }
        gSchemes = dump.length ? [dump copy] : @"(未注册)";
        gRecentVCs = [NSMutableArray new];
    }
}
