#import <UIKit/UIKit.h>

static NSString *lastQR = nil;
static NSTimeInterval lastQRTS = 0;

static void appendLog(NSString *url) {
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], url];
    NSString *path = @"/var/mobile/Documents/yixin_qr_log.txt";
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
        [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    } else {
        [fh seekToEndOfFile];
        [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    }
}

static void showQRAlert(NSString *url) {
    dispatch_async(dispatch_get_main_queue(), ^{
        appendLog(url);
        [[UIPasteboard generalPasteboard] setString:url];

        UIWindowScene *scene = nil;
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)s; break; }
        }
        UIViewController *root = scene.windows.firstObject.rootViewController;
        while (root.presentedViewController) root = root.presentedViewController;
        if (!root) return;

        UIAlertController *ac = [UIAlertController
            alertControllerWithTitle:@"QRHook 已捕获扫码结果"
            message:[NSString stringWithFormat:@"%@\n\n(已自动复制到剪贴板，日志: Documents/yixin_qr_log.txt)", url]
            preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [root presentViewController:ac animated:YES completion:nil];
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
