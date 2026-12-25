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

// An automatic DP switch depends on the Samsung seeing a new signal.
// Don't put a modal prompt on a Mac that no longer has the keyboard.
static void showDPHint(void) {
    [NSApplication sharedApplication];
    NSPanel *panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 418, 90)
        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
        backing:NSBackingStoreBuffered defer:NO];
    panel.level = NSFloatingWindowLevel;
    panel.ignoresMouseEvents = YES;
    panel.opaque = NO;
    panel.backgroundColor = NSColor.clearColor;
    NSVisualEffectView *view = [[NSVisualEffectView alloc] initWithFrame:panel.contentView.bounds];
    view.material = NSVisualEffectMaterialHUDWindow;
    view.state = NSVisualEffectStateActive;
    view.appearance = [NSAppearance appearanceNamed:NSAppearanceNameVibrantDark];
    view.wantsLayer = YES;
    view.layer.cornerRadius = 16;
    view.layer.masksToBounds = YES;
    panel.contentView = view;
    NSTextField *title = [NSTextField labelWithString:@"三星 G80SD  ·  Windows 在 DisplayPort"];
    title.font = [NSFont systemFontOfSize:16 weight:NSFontWeightSemibold];
    title.frame = NSMakeRect(0, 48, 418, 22);
    NSTextField *tip = [NSTextField labelWithString:@"若画面仍在 Mac，请用遥控器选择 DisplayPort。"];
    tip.font = [NSFont systemFontOfSize:13];
    tip.frame = NSMakeRect(0, 20, 418, 20);
    for (NSTextField *label in @[title, tip]) {
        label.alignment = NSTextAlignmentCenter;
        label.textColor = NSColor.whiteColor;
        [view addSubview:label];
    }
    [panel center];
    [panel orderFrontRegardless];
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:3.0]];
    [panel orderOut:nil];
}

static BOOL hasLogitechApp(void) {
    return [NSFileManager.defaultManager fileExistsAtPath:
            [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Contents/Helpers/Logitech.app"]];
}

static void reportFailure(void) {
    [NSApplication sharedApplication];
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"切到 Windows 失败";
    alert.informativeText = @"请唤醒键盘和鼠标，确认两者都已连接到 Mac，再检查显示器连接。";
    if (!hasLogitechApp() && IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted) {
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
        if (!args.count) setenv("DESK_SWITCHER_GUI", "1", 1);
        int result = run(root, @"scripts/switch-to-windows-now.sh", args);
        if (result == 10 && !args.count) { showDPHint(); return 0; }
        if (result && ![args containsObject:@"--dry-run"] &&
            !(getenv("DRY_RUN") && !strcmp(getenv("DRY_RUN"), "1"))) reportFailure();
        return result;
    }
}
