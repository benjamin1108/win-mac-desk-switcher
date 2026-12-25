// One-shot return via Samsung local source control, with HDMI-CEC as a backup.
// The DPCD CEC transport follows VESA CEC tunneling and MacTV (MIT, see
// docs/MacTV-LICENSE). Never change the logical address mask owned by macOS.
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <dlfcn.h>
#import <sys/file.h>
#import <unistd.h>

typedef CFTypeRef (*CreateService)(CFAllocatorRef, io_service_t);
typedef int (*CopyEDID)(CFTypeRef, CFDataRef *);
typedef int (*RegisterIO)(CFTypeRef, uint32_t, void *, uint32_t);
static RegisterIO readDPCD, writeDPCD;
static CFTypeRef bridge;
static uint8_t source, hdmi;

static CFTypeRef singleService(const char *type, CreateService create) {
    io_iterator_t it;
    if (!create || IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(type), &it)) return NULL;
    io_service_t device = IOIteratorNext(it), extra = IOIteratorNext(it);
    CFTypeRef result = device && !extra ? create(kCFAllocatorDefault, device) : NULL;
    if (device) IOObjectRelease(device);
    if (extra) IOObjectRelease(extra);
    IOObjectRelease(it);
    return result;
}

static BOOL checksumOK(const uint8_t *block) {
    uint8_t sum = 0;
    for (int i = 0; i < 128; ++i) sum += block[i];
    return !sum;
}

// Only a directly attached G80SD with a single HDMI route is eligible.
static uint8_t samsungHDMI(NSData *data) {
    const uint8_t *p = data.bytes;
    if (data.length < 256 || !checksumOK(p) || p[8] != 0x4c || p[9] != 0x2d) return 0;
    BOOL model = NO;
    for (int off = 54; off <= 108; off += 18)
        if (p[off+3] == 0xfc && !memcmp(p+off+5, "Odyssey G80SD", 13)) model = YES;
    if (!model) return 0;
    for (int b = 1; b <= p[126] && (b+1)*128u <= data.length; b++) {
        const uint8_t *cta = p + b*128;
        if (cta[0] != 2 || !checksumOK(cta) || cta[2] > 127) continue;
        for (int off = 4; off < cta[2];) {
            int size = cta[off] & 31;
            if (off + size + 1 > cta[2]) return 0;
            if (cta[off] >> 5 == 3 && size >= 5 && cta[off+1] == 3 &&
                cta[off+2] == 12 && cta[off+3] == 0 && cta[off+5] == 0 &&
                (cta[off+4] == 0x10 || cta[off+4] == 0x20)) return cta[off+4];
            off += size + 1;
        }
    }
    return 0;
}

static BOOL connectDisplay(void) {
    CopyEDID copy = dlsym(RTLD_DEFAULT, "IOAVServiceCopyEDID");
    readDPCD = dlsym(RTLD_DEFAULT, "IODPDeviceReadDPCD");
    writeDPCD = dlsym(RTLD_DEFAULT, "IODPDeviceWriteDPCD");
    if (!copy || !readDPCD || !writeDPCD) return NO;
    CFTypeRef av = singleService("DCPAVServiceProxy", dlsym(RTLD_DEFAULT, "IOAVServiceCreateWithService"));
    if (!av) return NO;
    CFDataRef data = NULL;
    int error = copy(av, &data);
    CFRelease(av);
    if (error || !data) return NO;
    hdmi = samsungHDMI(CFBridgingRelease(data));
    if (!hdmi) return NO;
    bridge = singleService("DCPDPDeviceProxy", dlsym(RTLD_DEFAULT, "IODPDeviceCreateWithService"));
    uint8_t cap = 0, control = 0, mask[2] = {0};
    if (!bridge || readDPCD(bridge, 0x3000, &cap, 1) || !(cap & 1) ||
        readDPCD(bridge, 0x3001, &control, 1) || !(control & 1) ||
        readDPCD(bridge, 0x300e, mask, 2)) return NO;
    int logical = mask[0] | (mask[1] << 8);
    source = (logical & (1 << 4)) ? 4 : (logical & (1 << 8)) ? 8 : (logical & (1 << 11)) ? 11 : 0;
    return source != 0;
}

static BOOL transmit(uint8_t *frame, uint32_t length) {
    uint8_t tx, flags = 0xf0;
    for (int i = 0; ; i++) {
        if (i == 100 || readDPCD(bridge, 0x3003, &tx, 1)) return NO;
        if (!(tx & 0x80)) break;
        usleep(10000);
    }
    tx = 0x90 | (length-1);
    if (writeDPCD(bridge, 0x3004, &flags, 1) || writeDPCD(bridge, 0x3020, frame, length) ||
        writeDPCD(bridge, 0x3003, &tx, 1)) return NO;
    for (int i = 0; i < 1000; i++) {
        if (readDPCD(bridge, 0x3004, &flags, 1) || flags & 0xe0) return NO;
        if (flags & 0x10) return YES;
        if (readDPCD(bridge, 0x3003, &tx, 1)) return NO;
        if (tx == (0x10 | (length-1))) return YES; // macOS may have consumed the IRQ.
        usleep(1000);
    }
    return NO;
}

static NSMutableDictionary *mouseMatch(void) {
    NSMutableDictionary *match = CFBridgingRelease(IOServiceMatching("IOHIDDevice"));
    match[@kIOPropertyMatchKey] = @{@"VendorID": @0x046d, @"ProductID": @0xb042,
                                   @"Product": @"MX Master 4", @"Transport": @"Bluetooth Low Energy"};
    return match;
}

static BOOL mousePresent(void) {
    io_service_t mouse = IOServiceGetMatchingService(kIOMainPortDefault, CFBridgingRetain(mouseMatch()));
    if (!mouse) return NO;
    IOObjectRelease(mouse);
    return YES;
}

static void arrived(void *context, io_iterator_t it) {
    io_service_t info;
    while ((info = IOIteratorNext(it))) {
        IOObjectRelease(info);
        *(BOOL *)context = YES;
    }
}

static BOOL waitForReturn(void) {
    // A failed host change must never pull the screen back immediately.
    for (int i = 0; i < 24 && mousePresent(); i++) usleep(250000);
    if (mousePresent()) return NO;
    IONotificationPortRef port = IONotificationPortCreate(kIOMainPortDefault);
    if (!port) return NO;
    BOOL found = NO;
    io_iterator_t it = 0;
    CFRunLoopSourceRef events = IONotificationPortGetRunLoopSource(port);
    CFRunLoopAddSource(CFRunLoopGetCurrent(), events, kCFRunLoopDefaultMode);
    if (!IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, CFBridgingRetain(mouseMatch()),
                                          arrived, &found, &it)) {
        arrived(&found, it);
        CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + 12*3600;
        while (!found && CFAbsoluteTimeGetCurrent() < end)
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, MAX(0, end-CFAbsoluteTimeGetCurrent()), true);
        IOObjectRelease(it);
    }
    CFRunLoopRemoveSource(CFRunLoopGetCurrent(), events, kCFRunLoopDefaultMode);
    IONotificationPortDestroy(port);
    return found && mousePresent();
}

static BOOL keyboardBack(NSString *executable) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:[executable.stringByDeletingLastPathComponent
                                                   stringByAppendingPathComponent:@"hid-send"]];
    task.arguments = @[@"--receiver-info", @"--vidpid", @"046D:C548", @"--usage-page", @"0xff00",
                       @"--usage", @"0x0001", @"--device", @"2", @"--product", @"USB Receiver",
                       @"--expect-name", @"Alto Keys K98M", @"--timeout-ms", @"900"];
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:nil]) return NO;
    NSData *result = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    NSString *info = [[NSString alloc] initWithData:result encoding:NSUTF8StringEncoding];
    return !task.terminationStatus && [info containsString:@"physicalChannel=2"];
}

static int returnToMac(NSString *executable) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:[executable.stringByDeletingLastPathComponent
                                                   stringByAppendingPathComponent:@"samsung-input"]];
    task.arguments = @[@"--mac"];
    if ([task launchAndReturnError:nil]) {
        [task waitUntilExit];
        if (!task.terminationStatus) return 0;
    }
    puts("Local return unconfirmed. Trying the Mac HDMI-CEC route.");
    if (!connectDisplay()) { puts("No matching G80SD HDMI connection on return."); return 1; }
    uint8_t on[] = {source << 4, 0x04};
    uint8_t active[] = {(source << 4) | 15, 0x82, hdmi, 0};
    if (!transmit(on, sizeof(on)) || !transmit(active, sizeof(active))) {
        puts("CEC return transmission failed."); return 1;
    }
    printf("CEC requested Mac HDMI %d. Screen selection unverified.\n", hdmi >> 4);
    return 0;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 2) return 2;
        NSString *exe = [NSString stringWithUTF8String:argv[0]];
        if (!strcmp(argv[1], "--check")) {
            if (!connectDisplay()) { puts("No unique CEC-enabled Samsung HDMI port."); return 1; }
            printf("G80SD HDMI %d, CEC logical address %d, MX Master 4 BLE=%s\n",
                   hdmi >> 4, source, mousePresent() ? "connected" : "absent");
            return 0;
        }
        if (!strcmp(argv[1], "--restore-mac")) return returnToMac(exe);
        if (strcmp(argv[1], "--watch-return")) return 2;
        int lock = open(exe.fileSystemRepresentation, O_RDONLY);
        if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB)) return 1;
        if (!waitForReturn()) { puts("CEC return cancelled or expired."); return 0; }
        // The Bluetooth mouse can arrive well before the Bolt keyboard.
        // Leave the screen alone until both are really on this Mac.
        fprintf(stdout, "Mouse reconnected; waiting up to 60 s for Bolt keyboard on channel 2.\n");
        fflush(stdout);
        CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 60;
        for (int i = 0; CFAbsoluteTimeGetCurrent() < deadline; ++i) {
            sleep(i < 4 ? 1 : 3);
            if (mousePresent() && keyboardBack(exe) && mousePresent()) {
                return returnToMac(exe);
            }
        }
        puts("Skipped CEC return. Could not verify both Logitech devices.");
        return 1;
    }
}
