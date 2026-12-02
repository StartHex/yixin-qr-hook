#import <UIKit/UIKit.h>

static NSString *lastQR = nil;
static NSTimeInterval lastQRTS = 0;
static NSString *gSchemes = nil;  // 启动时收集的 URL scheme 列表

static NSString *logPath(void) {
    static NSString *p = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        p = [dirs.firstObject stringByAppendingPathComponent:@"yixin_qr_log.txt"];
    });
    return p;
}

static void appendLog(NSString *line) {
    NSString *path = logPath();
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
    return scene.windows.firstObject.rootViewController;
}

static void showQRAlert(NSString *url) {
    dispatch_async(dispatch_get_main_queue(), ^{
        // 记录扫码时可见的视图控制器链，用于定位扫码页类名
        UIViewController *root = rootViewController();
        NSMutableString *chain = [NSMutableString string];
        for (UIViewController *vc = root; vc; vc = vc.presentedViewController) {
            [chain appendFormat:@"%@ > ", NSStringFromClass(vc.class)];
        }
        appendLog([NSString stringWithFormat:@"[%@] QR: %@\n[%@] VC-CHAIN: %@\n",
                   [NSDate date], url, [NSDate date], chain]);
        [[UIPasteboard generalPasteboard] setString:url];

        UIViewController *top = root;
        while (top.presentedViewController) top = top.presentedViewController;
        if (!top) return;

        NSString *msg = [NSString stringWithFormat:
            @"QR: %@\n\n--- 诊断信息 ---\nURL schemes: %@\nVC链: %@\n\n(已复制URL；日志在 易信沙盒 Documents/yixin_qr_log.txt)",
            url, gSchemes ?: @"无", chain];
        UIAlertController *ac = [UIAlertController
            alertControllerWithTitle:@"QRHook 已捕获扫码结果"
            message:msg
            preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [ac addAction:[UIAlertAction actionWithTitle:@"复制诊断信息" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [[UIPasteboard generalPasteboard] setString:msg];
        }]];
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
        appendLog([NSString stringWithFormat:@"=== launch %@ ===\nschemes: %@\n",
                   [NSDate date], gSchemes]);
    }
}
