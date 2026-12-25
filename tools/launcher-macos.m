// Keep a native app as the responsible process while its bundled HID tool
// runs, so macOS can present the app's name in Input Monitoring settings.
#import <AppKit/AppKit.h>
#import <IOKit/hidsystem/IOHIDLib.h>

static int run(NSURL *root, NSString *tool, NSArray<NSString *> *args) {
    NSTask *task = [NSTask new];
    task.executableURL = [root URLByAppendingPathComponent:tool];
    task.currentDirectoryURL = root;
    task.arguments = args;
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
        fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
        return 1;
    }
    [task waitUntilExit];
    return task.terminationStatus;
}

static BOOL hasLogitechApp(void) {
    return [NSFileManager.defaultManager fileExistsAtPath:
            [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Contents/Helpers/Logitech.app"]];
}

static void reportFailure(int result) {
    [NSApplication sharedApplication];
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"切到 Windows 失败";
    alert.informativeText = @"请唤醒键盘和鼠标，确认两者都已连接到 Mac，再检查显示器连接。";
    if (result == 20 || result == 21) {
        alert.messageText = @"显示器未确认切到 DisplayPort，键鼠留在 Mac";
        alert.informativeText = result == 20
            ? @"请检查三星显示器与 Mac 是否在同一局域网、DisplayPort 是否已连接，并允许本应用访问本地网络。"
            : @"已请求恢复 HDMI 2。若画面没有回来，请用三星遥控器选择 HDMI 2。";
    }
    if (result != 20 && result != 21 && !hasLogitechApp() && IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted) {
        alert.informativeText = @"若使用蓝牙键鼠，请在「隐私与安全性 → 输入监控」中允许「切到Windows」，然后重新打开应用。使用 Bolt 时，请确认键盘和鼠标均已唤醒。";
        [alert addButtonWithTitle:@"打开输入监控"];
        [alert addButtonWithTitle:@"取消"];
        if ([alert runModal] == NSAlertFirstButtonReturn) {
            IOHIDRequestAccess(kIOHIDRequestTypeListenEvent);
            [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:
                @"x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"]];
        }
    } else {
        [alert addButtonWithTitle:@"好"];
        [alert addButtonWithTitle:@"查看日志"];
        if ([alert runModal] == NSAlertSecondButtonReturn) {
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:
                [NSString stringWithUTF8String:getenv("LOG_PATH")]]];
        }
    }
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSURL *root = NSBundle.mainBundle.resourceURL;
        if (!root) return 1;
        NSString *path = [root.path stringByAppendingString:
            @"/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"];
        setenv("PATH", path.fileSystemRepresentation, 1);
        setenv("LC_CTYPE", "UTF-8", 1);
        NSString *logPath = [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Logs/win-mac-desk-switcher/switch-to-windows-now.log"];
        setenv("LOG_PATH", logPath.fileSystemRepresentation, 1);
        NSMutableArray<NSString *> *args = [NSMutableArray array];
        for (int i = 1; i < argc; i++) [args addObject:[NSString stringWithUTF8String:argv[i]]];
        if ([args containsObject:@"--check"]) {
            if (hasLogitechApp()) {
                puts("Logitech component 1.2.0:");
            } else {
                IOHIDAccessType access = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent);
                printf("Input Monitoring: %s\n", access == kIOHIDAccessTypeGranted ? "granted" :
                       access == kIOHIDAccessTypeDenied ? "denied" : "unknown");
            }
            fflush(stdout);
            int hid = run(root, @"scripts/switch-logitech-to-windows-macos.sh", @[@"--check"]);
            int monitor = run(root, @"scripts/switch-to-windows-now.sh", @[@"--check-display"]);
            return hid ? hid : monitor;
        }
        if ([args containsObject:@"--request-input-monitoring"]) {
            return IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) ? 0 : 1;
        }
        int result = run(root, @"scripts/switch-to-windows-now.sh", args);
        if (result && !args.count &&
            !(getenv("DRY_RUN") && !strcmp(getenv("DRY_RUN"), "1"))) reportFailure(result);
        return result;
    }
}
