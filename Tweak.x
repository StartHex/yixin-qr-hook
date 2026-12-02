#import <UIKit/UIKit.h>

static NSString *lastQR = nil;
static NSTimeInterval lastQRTS = 0;

static void appendLog(NSString *line) {
    NSString *path = @"/var/mobile/Documents/yixin_qr_log.txt";
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
        [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        return;
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) return;
    [fh seekToEndOfFile];
    [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    [fh closeFile];
}

static UIViewController *rootViewController(void) {
    UIWindowScene *scene = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)s; break; }
    }
    UIViewController *root = scene.windows.firstObject.rootViewController;
    return root;
}

static void showQRAlert(NSString *url) {
    dispatch_async(dispatch_get_main_queue(), ^{
        appendLog([NSString stringWithFormat:@"[%@] QR: %@\n", [NSDate date], url]);
        [[UIPasteboard generalPasteboard] setString:url];

        // 记录扫码时可见的视图控制器链，用于定位扫码页类名
        UIWindowScene *scene = nil;
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)s; break; }
        }
        UIViewController *root = scene.windows.firstObject.rootViewController;
        NSMutableString *chain = [NSMutableString string];
        for (UIViewController *vc = root; vc; vc = vc.presentedViewController) {
            [chain appendFormat:@"%@ > ", NSStringFromClass(vc.class)];
        }
        appendLog([NSString stringWithFormat:@"[%@] VC-CHAIN: %@\n", [NSDate date], chain]);

        UIViewController *top = root;
        while (top.presentedViewController) top = top.presentedViewController;
        if (!top) return;

        UIAlertController *ac = [UIAlertController
            alertControllerWithTitle:@"QRHook 已捕获扫码结果"
            message:[NSString stringWithFormat:@"%@\n\n(已复制，日志: Documents/yixin_qr_log.txt)", url]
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
        // 启动时把 App 注册的 URL scheme 全部记到日志，供锁屏跳转分析
        NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
        NSMutableString *dump = [NSMutableString stringWithFormat:
            @"=== launch %@ (%@) ===\n",
            info[@"CFBundleIdentifier"],
            [NSDate date]];
        for (NSDictionary *t in info[@"CFBundleURLTypes"] ?: @[]) {
            [dump appendFormat:@"  scheme: %@\n", t[@"CFBundleURLSchemes"]];
        }
        appendLog(dump);
        // 同时记录根 VC 类名
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            appendLog([NSString stringWithFormat:@"[rootVC] %@\n", rootViewController() ?: @"nil"]);
        });
    }
}
