#import <UIKit/UIKit.h>

static NSString *lastQR = nil;
static NSTimeInterval lastQRTS = 0;
static NSString *gSchemes = nil;  // 启动时收集的 URL scheme 列表

static UIViewController *rootViewController(void) {
    UIWindowScene *scene = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)s; break; }
    }
    return scene.windows.firstObject.rootViewController;
}

static void showQRAlert(NSString *url) {
    dispatch_async(dispatch_get_main_queue(), ^{
        // 扫码时可见的视图控制器链，用于定位扫码页类名
        UIViewController *root = rootViewController();
        NSMutableString *chain = [NSMutableString string];
        for (UIViewController *vc = root; vc; vc = vc.presentedViewController) {
            [chain appendFormat:@"%@ > ", NSStringFromClass(vc.class)];
        }

        NSString *msg = [NSString stringWithFormat:
            @"QR: %@\n\n--- 诊断信息 ---\nURL schemes: %@\nVC链: %@",
            url, gSchemes ?: @"无", chain];

        // 整段诊断信息直接复制到剪贴板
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
    }
}
