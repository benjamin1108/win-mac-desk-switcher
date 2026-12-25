#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/hid/IOHIDDevice.h>
#include <IOKit/hid/IOHIDKeys.h>
#include <IOKit/hid/IOHIDManager.h>

#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static void usage(const char *argv0) {
    fprintf(stderr,
        "Usage:\n"
        "  %s --list\n"
        "  %s --vidpid 046D:B034 --usage-page 0xff43 --usage 0x0202 --send 0x11,...\n"
        "  %s --receiver-change-host --device 3 --target-host-index 0\n"
        "  %s --receiver-ping --device 3\n"
        "\n"
        "Options:\n"
        "  --list                  List HID devices.\n"
        "  --vidpid VID:PID         Hex vendor/product id.\n"
        "  --usage-page VALUE       Hex or decimal usage page.\n"
        "  --usage VALUE            Hex or decimal usage.\n"
        "  --product TEXT           Product substring filter.\n"
        "  --send BYTES             Comma-separated bytes, including report id.\n"
        "  --recv [MS]              Accepted for compatibility; ignored.\n"
        "  --receiver-change-host   Send Logitech receiver HID++ CHANGE_HOST.\n"
        "  --receiver-ping          Send a harmless Logitech receiver HID++ ping.\n"
        "  --receiver-info          Read device name, CHANGE_HOST and HOSTS_INFO.\n"
        "  --bluetooth-info         Query a direct Bluetooth HID++ device (requires --vidpid and --expect-name).\n"
        "  --bluetooth-change-host  Verify a direct Bluetooth device and switch hosts.\n"
        "  --expect-name TEXT       Require this exact paired device name.\n"
        "  --device N               Receiver HID++ device/slot number.\n"
        "  --target-host-index N     Zero-based target host index.\n"
        "  --timeout-ms N           HID++ reply timeout. Default: 1500.\n",
        argv0, argv0, argv0, argv0);
}

static int parse_int(const char *text, unsigned int *value) {
    char *end = NULL;
    int base = 10;
    if (text[0] == '0' && (text[1] == 'x' || text[1] == 'X')) {
        base = 16;
    }
    errno = 0;
    unsigned long parsed = strtoul(text, &end, base);
    if (!text[0] || text[0] == '-' || errno || parsed > UINT_MAX || (end && *end)) {
        return 0;
    }
    *value = (unsigned int)parsed;
    return 1;
}

static int parse_vidpid(const char *text, unsigned short *vid, unsigned short *pid) {
    const char *colon = strchr(text, ':');
    if (!colon) return 0;
    char left[16];
    char right[16];
    size_t left_len = (size_t)(colon - text);
    if (left_len == 0 || left_len >= sizeof(left) || strlen(colon + 1) >= sizeof(right)) return 0;
    memcpy(left, text, left_len);
    left[left_len] = '\0';
    strcpy(right, colon + 1);
    char *end = NULL;
    unsigned long v = strtoul(left, &end, 16);
    if (!left[0] || v > 0xffff || (end && *end)) return 0;
    end = NULL;
    unsigned long p = strtoul(right, &end, 16);
    if (!right[0] || p > 0xffff || (end && *end)) return 0;
    *vid = (unsigned short)v;
    *pid = (unsigned short)p;
    return 1;
}

static int parse_bytes(char *text, unsigned char *bytes, size_t *length) {
    size_t count = 0;
    char *token = strtok(text, ",");
    while (token) {
        if (count >= *length) return 0;
        while (*token == ' ' || *token == '\t') token++;
        unsigned int value = 0;
        if (!parse_int(token, &value) || value > 0xff) return 0;
        bytes[count++] = (unsigned char)value;
        token = strtok(NULL, ",");
    }
    *length = count;
    return count > 0;
}

static long get_int_property(IOHIDDeviceRef device, CFStringRef key) {
    CFTypeRef value = IOHIDDeviceGetProperty(device, key);
    if (!value || CFGetTypeID(value) != CFNumberGetTypeID()) return 0;
    long result = 0;
    CFNumberGetValue((CFNumberRef)value, kCFNumberLongType, &result);
    return result;
}

static void copy_string_property(IOHIDDeviceRef device, CFStringRef key, char *buffer, size_t buffer_len) {
    if (buffer_len == 0) return;
    buffer[0] = '\0';
    CFTypeRef value = IOHIDDeviceGetProperty(device, key);
    if (!value || CFGetTypeID(value) != CFStringGetTypeID()) return;
    if (!CFStringGetCString((CFStringRef)value, buffer, buffer_len, kCFStringEncodingUTF8)) {
        snprintf(buffer, buffer_len, "<unprintable>");
    }
}

static int product_matches(IOHIDDeviceRef device, const char *needle) {
    if (!needle || !needle[0]) return 1;
    char product[512];
    copy_string_property(device, CFSTR(kIOHIDProductKey), product, sizeof(product));
    return strstr(product, needle) != NULL;
}

static IOHIDManagerRef create_manager(void) {
    IOHIDManagerRef manager = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
    if (!manager) return NULL;
    IOHIDManagerSetDeviceMatching(manager, NULL);
    // Enumerate without opening every keyboard on the system. Only open the
    // selected HID++ interface after matching its VID/PID and usage below.
    return manager;
}

static void print_device(IOHIDDeviceRef device) {
    long vid = get_int_property(device, CFSTR(kIOHIDVendorIDKey));
    long pid = get_int_property(device, CFSTR(kIOHIDProductIDKey));
    long usage_page = get_int_property(device, CFSTR(kIOHIDPrimaryUsagePageKey));
    long usage = get_int_property(device, CFSTR(kIOHIDPrimaryUsageKey));
    char product[512];
    copy_string_property(device, CFSTR(kIOHIDProductKey), product, sizeof(product));
    char transport[64];
    copy_string_property(device, CFSTR(kIOHIDTransportKey), transport, sizeof(transport));
    printf("VID=%04lX PID=%04lX usagePage=0x%04lX usage=0x%04lX transport=%s product=%s\n",
        vid, pid, usage_page, usage, transport, product);
}

struct hid_reply_context {
    unsigned char report[256];
    CFIndex report_len;
    unsigned char device, feature, function;
    int status;
};

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1000000.0;
}

static void input_report_callback(void *context, IOReturn result, void *sender, IOHIDReportType type,
                                  uint32_t report_id, uint8_t *report, CFIndex report_length) {
    (void)sender;
    (void)type;
    (void)report_id;
    struct hid_reply_context *ctx = (struct hid_reply_context *)context;
    // Mouse motion and HID++ notifications share the same Bluetooth interface.
    // Keep only the first matching response, even if IOKit delivers a batch.
    if (!ctx || ctx->status || result != kIOReturnSuccess || report_length < 4) return;
    if (report[0] != 0x10 && report[0] != 0x11) return;
    if (report[1] != ctx->device && report[1] != (unsigned char)(ctx->device ^ 0xFF)) return;
    if (report[2] == ctx->feature && report[3] == ctx->function) {
        ctx->status = 1;
    } else if (report_length >= 6 && (report[2] == 0x8F || report[2] == 0xFF) &&
               report[3] == ctx->feature && report[4] == ctx->function) {
        ctx->status = -1;
    } else {
        return;
    }
    CFIndex copy_len = report_length;
    if (copy_len > (CFIndex)sizeof(ctx->report)) copy_len = (CFIndex)sizeof(ctx->report);
    memcpy(ctx->report, report, (size_t)copy_len);
    ctx->report_len = copy_len;
    CFRunLoopStop(CFRunLoopGetCurrent());
}

static void print_hex_to(FILE *stream, const unsigned char *bytes, size_t length) {
    for (size_t i = 0; i < length; i++) {
        fprintf(stream, "%s%02X", i == 0 ? "" : " ", bytes[i]);
    }
}

static void print_hex(const unsigned char *bytes, size_t length) {
    print_hex_to(stdout, bytes, length);
}

static void stop_reports(IOHIDDeviceRef device) {
    IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
}

// 1 = reply, 0 = report sent but reply timed out, -1 = write/protocol error.
static int send_hidpp_request(IOHIDDeviceRef device, const unsigned char *output, size_t output_len,
                              int reply_dev, int feature_index, int function_id, int timeout_ms,
                              unsigned char *reply, size_t *reply_len) {
    // IOKit can deliver queued reports after a request has been unscheduled.
    // This CLI uses one device on one thread; keep its callback storage alive
    // until process exit, including when CHANGE_HOST disconnects a device.
    static struct hid_reply_context ctx;
    static unsigned char input_buffer[256];
    size_t reply_capacity = *reply_len;
    memset(&ctx, 0, sizeof(ctx));
    ctx.device = (unsigned char)reply_dev;
    ctx.feature = (unsigned char)feature_index;
    ctx.function = (unsigned char)((function_id & 0xF0) | 0x02);
    memset(input_buffer, 0, sizeof(input_buffer));
    *reply_len = 0;

    IOHIDDeviceRegisterInputReportCallback(device, input_buffer, (CFIndex)sizeof(input_buffer),
                                           input_report_callback, &ctx);
    IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);

    IOReturn send_result = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, output[0], output, (CFIndex)output_len);
    if (send_result != kIOReturnSuccess) {
        stop_reports(device);
        fprintf(stderr, "IOHIDDeviceSetReport failed: 0x%08X\n", send_result);
        return -1;
    }

    double deadline = now_ms() + (double)timeout_ms;
    while (!ctx.status && now_ms() < deadline) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
    }

    stop_reports(device);
    size_t copy_len = (size_t)ctx.report_len;
    if (copy_len > reply_capacity) copy_len = reply_capacity;
    memcpy(reply, ctx.report, copy_len);
    *reply_len = copy_len;
    return ctx.status;
}

static int hidpp_feature_request(IOHIDDeviceRef device, int devnumber, int feature_index, int function_id,
                                 const unsigned char *params, size_t params_len, int timeout_ms,
                                 unsigned char *reply, size_t *reply_len) {
    unsigned char output[20];
    memset(output, 0, sizeof(output));
    output[0] = 0x11;
    output[1] = (unsigned char)devnumber;
    output[2] = (unsigned char)(feature_index & 0xFF);
    output[3] = (unsigned char)((function_id & 0xF0) | 0x02);
    if (params && params_len > 0) {
        if (params_len > sizeof(output) - 4) params_len = sizeof(output) - 4;
        memcpy(output + 4, params, params_len);
    }
    return send_hidpp_request(device, output, sizeof(output), devnumber, feature_index, function_id,
                              timeout_ms, reply, reply_len);
}

static int lookup_feature_index(IOHIDDeviceRef device, int devnumber, int feature_id, int timeout_ms) {
    unsigned char params[2] = {
        (unsigned char)((feature_id >> 8) & 0xFF),
        (unsigned char)(feature_id & 0xFF)
    };
    unsigned char reply[256];
    size_t reply_len = sizeof(reply);
    if (hidpp_feature_request(device, devnumber, 0x00, 0x00, params, sizeof(params), timeout_ms, reply, &reply_len) != 1) {
        fprintf(stderr, "Feature lookup 0x%04X failed or timed out for device %d", feature_id, devnumber);
        if (reply_len > 0) {
            fprintf(stderr, "; reply=");
            print_hex_to(stderr, reply, reply_len);
        }
        fprintf(stderr, "\n");
        return -1;
    }
    if (reply_len < 5) {
        fprintf(stderr, "Feature lookup 0x%04X returned short reply\n", feature_id);
        return -1;
    }
    if (reply[4] == 0) {
        fprintf(stderr, "Device %d does not support feature 0x%04X\n", devnumber, feature_id);
        return -1;
    }
    return reply[4];
}

static int receiver_ping(IOHIDDeviceRef device, int devnumber, int timeout_ms) {
    unsigned char reply[256];
    size_t reply_len = sizeof(reply);
    unsigned char mark = (unsigned char)(time(NULL) & 0xFF);
    unsigned char output[7] = { 0x10, (unsigned char)devnumber, 0x00, 0x12, 0x00, 0x00, mark };
    int success = send_hidpp_request(device, output, sizeof(output), devnumber, 0x00, 0x10,
                                     timeout_ms, reply, &reply_len);
    if (success == 1 && reply_len >= 7 && reply[6] == mark) {
        printf("PING device=%d online HID++ %d.%d reply=", devnumber, reply[4], reply[5]);
        print_hex(reply, reply_len);
        printf("\n");
        return 0;
    }
    printf("PING device=%d failed", devnumber);
    if (reply_len > 0) {
        printf(" reply=");
        print_hex(reply, reply_len);
    }
    printf("\n");
    return 1;
}

static int read_device_name(IOHIDDeviceRef device, int devnumber, int timeout_ms,
                            char *name, size_t capacity) {
    int feature = lookup_feature_index(device, devnumber, 0x0005, timeout_ms);
    if (feature < 0) return 1;
    unsigned char reply[256];
    size_t length = sizeof(reply);
    if (hidpp_feature_request(device, devnumber, feature, 0x00, NULL, 0,
                              timeout_ms, reply, &length) != 1 || length < 5) return 1;
    size_t name_length = reply[4];
    if (name_length == 0 || name_length >= capacity) return 1;
    for (size_t offset = 0; offset < name_length;) {
        unsigned char start = (unsigned char)offset;
        length = sizeof(reply);
        if (hidpp_feature_request(device, devnumber, feature, 0x10, &start, 1,
                                  timeout_ms, reply, &length) != 1 || length <= 4) return 1;
        size_t chunk = length - 4;
        if (chunk > name_length - offset) chunk = name_length - offset;
        memcpy(name + offset, reply + 4, chunk);
        offset += chunk;
    }
    name[name_length] = '\0';
    return 0;
}

static int check_device_name(IOHIDDeviceRef device, int devnumber, int timeout_ms,
                             const char *expected_name) {
    char name[256];
    if (read_device_name(device, devnumber, timeout_ms, name, sizeof(name))) {
        fprintf(stderr, "Could not read paired device name for slot %d\n", devnumber);
        return 1;
    }
    printf("DEVICE device=%d name=%s\n", devnumber, name);
    if (expected_name && strcmp(name, expected_name) != 0) {
        fprintf(stderr, "Device mismatch: slot %d is %s; expected %s\n", devnumber, name, expected_name);
        return 1;
    }
    return 0;
}

static int receiver_info(IOHIDDeviceRef device, int devnumber, int timeout_ms,
                         const char *expected_name) {
    if (check_device_name(device, devnumber, timeout_ms, expected_name)) return 1;
    int change_feature = lookup_feature_index(device, devnumber, 0x1814, timeout_ms);
    int hosts_feature = lookup_feature_index(device, devnumber, 0x1815, timeout_ms);
    if (change_feature < 0 || hosts_feature < 0) return 1;
    unsigned char reply[256];
    size_t length = sizeof(reply);
    if (hidpp_feature_request(device, devnumber, hosts_feature, 0x00, NULL, 0,
                              timeout_ms, reply, &length) != 1 || length < 8) return 1;
    printf("INFO device=%d changeHostIndex=0x%02X hostsInfoIndex=0x%02X hostCount=%d currentHostIndex=%d physicalChannel=%d\n",
           devnumber, change_feature, hosts_feature, reply[6], reply[7], reply[7] + 1);
    return 0;
}

static int receiver_change_host(IOHIDDeviceRef device, int devnumber, int target_host_index, int timeout_ms) {
    int feature_index = lookup_feature_index(device, devnumber, 0x1814, timeout_ms);
    if (feature_index < 0) return 1;

    unsigned char params[1] = { (unsigned char)target_host_index };
    unsigned char reply[256];
    size_t reply_len = sizeof(reply);
    int success = hidpp_feature_request(device, devnumber, feature_index, 0x10, params, sizeof(params),
                                        timeout_ms, reply, &reply_len);
    if (success == 1) {
        printf("Sent CHANGE_HOST device=%d featureIndex=0x%02X targetHostIndex=%d physicalChannel=%d reply=",
               devnumber, feature_index, target_host_index, target_host_index + 1);
        print_hex(reply, reply_len);
        printf("\n");
        return 0;
    }

    if (success < 0) {
        fprintf(stderr, "CHANGE_HOST failed for device=%d reply=", devnumber);
        print_hex_to(stderr, reply, reply_len);
        fprintf(stderr, "\n");
        return 1;
    }
    printf("Sent CHANGE_HOST device=%d featureIndex=0x%02X targetHostIndex=%d physicalChannel=%d; reply timed out, physical switch unconfirmed",
           devnumber, feature_index, target_host_index, target_host_index + 1);
    if (reply_len > 0) {
        printf(" reply=");
        print_hex(reply, reply_len);
    }
    printf("\n");
    return 0;
}

int main(int argc, char **argv) {
    int list = 0;
    unsigned short vid = 0;
    unsigned short pid = 0;
    int have_vidpid = 0;
    unsigned int usage_page = 0;
    unsigned int usage_id = 0;
    int have_usage_page = 0;
    int have_usage = 0;
    const char *product_filter = NULL;
    char *send_text = NULL;
    int change_host_mode = 0, info_mode = 0, receiver_ping_mode = 0;
    int bluetooth = 0, receiver = 0;
    const char *expected_name = NULL;
    int device_number = -1;
    int target_host_index = -1;
    int timeout_ms = 1500;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--list") == 0) {
            list = 1;
        } else if (strcmp(argv[i], "--vidpid") == 0 && i + 1 < argc) {
            if (!parse_vidpid(argv[++i], &vid, &pid)) {
                fprintf(stderr, "Invalid --vidpid\n");
                return 2;
            }
            have_vidpid = 1;
        } else if (strcmp(argv[i], "--usage-page") == 0 && i + 1 < argc) {
            if (!parse_int(argv[++i], &usage_page)) {
                fprintf(stderr, "Invalid --usage-page\n");
                return 2;
            }
            have_usage_page = 1;
        } else if (strcmp(argv[i], "--usage") == 0 && i + 1 < argc) {
            if (!parse_int(argv[++i], &usage_id)) {
                fprintf(stderr, "Invalid --usage\n");
                return 2;
            }
            have_usage = 1;
        } else if (strcmp(argv[i], "--product") == 0 && i + 1 < argc) {
            product_filter = argv[++i];
        } else if (strcmp(argv[i], "--send") == 0 && i + 1 < argc) {
            send_text = argv[++i];
        } else if (strcmp(argv[i], "--recv") == 0) {
            if (i + 1 < argc && argv[i + 1][0] != '-') i++;
        } else if (strcmp(argv[i], "--receiver-change-host") == 0) {
            receiver = change_host_mode = 1;
        } else if (strcmp(argv[i], "--receiver-info") == 0) {
            receiver = info_mode = 1;
        } else if (strcmp(argv[i], "--receiver-ping") == 0) {
            receiver = receiver_ping_mode = 1;
        } else if (strcmp(argv[i], "--bluetooth-info") == 0) {
            bluetooth = info_mode = 1;
        } else if (strcmp(argv[i], "--bluetooth-change-host") == 0) {
            bluetooth = change_host_mode = 1;
        } else if (strcmp(argv[i], "--expect-name") == 0 && i + 1 < argc) {
            expected_name = argv[++i];
        } else if (strcmp(argv[i], "--device") == 0 && i + 1 < argc) {
            unsigned int value = 0;
            if (!parse_int(argv[++i], &value) || value < 1 || value > 6) {
                fprintf(stderr, "Invalid --device\n");
                return 2;
            }
            device_number = (int)value;
        } else if (strcmp(argv[i], "--target-host-index") == 0 && i + 1 < argc) {
            unsigned int value = 0;
            if (!parse_int(argv[++i], &value) || value > 2) {
                fprintf(stderr, "Invalid --target-host-index\n");
                return 2;
            }
            target_host_index = (int)value;
        } else if (strcmp(argv[i], "--timeout-ms") == 0 && i + 1 < argc) {
            unsigned int value = 0;
            if (!parse_int(argv[++i], &value) || value < 1 || value > 60000) {
                fprintf(stderr, "Invalid --timeout-ms\n");
                return 2;
            }
            timeout_ms = (int)value;
        } else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
            usage(argv[0]);
            return 0;
        } else {
            usage(argv[0]);
            return 2;
        }
    }

    if (list + change_host_mode + receiver_ping_mode + info_mode + (send_text != NULL) != 1 ||
        (receiver && (bluetooth || device_number < 1)) ||
        (bluetooth && (!have_vidpid || vid != 0x046D || !expected_name || !*expected_name ||
                       device_number != -1 || have_usage_page || have_usage)) ||
        (change_host_mode && target_host_index < 0) || (send_text && !have_vidpid)) {
        usage(argv[0]);
        return 2;
    }
    if (receiver) {
        if (!have_vidpid) { vid = 0x046D; pid = 0xC548; }
        if (!have_usage_page) usage_page = 0xFF00;
        if (!have_usage) usage_id = 0x0001;
        have_usage_page = have_usage = 1;
        if (!product_filter) product_filter = "USB Receiver";
    }
    if (bluetooth) {
        // Direct devices use address 0 instead of a Bolt slot.
        device_number = 0;
        product_filter = expected_name;
    }
    IOHIDManagerRef manager = create_manager();
    if (!manager) {
        fprintf(stderr, "IOHIDManagerCreate failed\n");
        return 1;
    }

    CFSetRef devices = IOHIDManagerCopyDevices(manager);
    if (!devices) {
        fprintf(stderr, "No HID devices found\n");
        CFRelease(manager);
        return 1;
    }

    CFIndex count = CFSetGetCount(devices);
    IOHIDDeviceRef *device_list = calloc((size_t)count, sizeof(IOHIDDeviceRef));
    if (!device_list) {
        CFRelease(devices);
        CFRelease(manager);
        return 1;
    }
    CFSetGetValues(devices, (const void **)device_list);

    if (list) {
        for (CFIndex i = 0; i < count; i++) {
            print_device(device_list[i]);
        }
        free(device_list);
        CFRelease(devices);
        CFRelease(manager);
        return 0;
    }

    unsigned char bytes[256];
    size_t byte_count = 0;
    if (send_text) {
        byte_count = sizeof(bytes);
        char *send_copy = strdup(send_text);
        if (!send_copy || !parse_bytes(send_copy, bytes, &byte_count)) {
            fprintf(stderr, "Invalid --send bytes\n");
            free(send_copy);
            free(device_list);
            CFRelease(devices);
            CFRelease(manager);
            return 2;
        }
        free(send_copy);
    }

    IOHIDDeviceRef match = NULL;
    for (CFIndex i = 0; i < count; i++) {
        IOHIDDeviceRef device = device_list[i];
        if ((unsigned short)get_int_property(device, CFSTR(kIOHIDVendorIDKey)) != vid) continue;
        if ((unsigned short)get_int_property(device, CFSTR(kIOHIDProductIDKey)) != pid) continue;
        if (have_usage_page && (unsigned int)get_int_property(device, CFSTR(kIOHIDPrimaryUsagePageKey)) != usage_page) continue;
        if (have_usage && (unsigned int)get_int_property(device, CFSTR(kIOHIDPrimaryUsageKey)) != usage_id) continue;
        if (!product_matches(device, product_filter)) continue;
        if (bluetooth) {
            char transport[64];
            copy_string_property(device, CFSTR(kIOHIDTransportKey), transport, sizeof(transport));
            if (strcmp(transport, "Bluetooth Low Energy") && strcmp(transport, "Bluetooth")) continue;
            // MX Master 4 advertises a mouse as its primary usage. HID++ is
            // a second collection in the same report descriptor.
            if (!IOHIDDeviceConformsTo(device, 0xFF43, 0x0202)) continue;
            if (match) {
                fprintf(stderr, "Multiple Bluetooth devices match %s\n", expected_name);
                match = NULL;
                break;
            }
        }
        match = device;
        if (!bluetooth) break;
    }

    if (!match) {
        fprintf(stderr, "No matching HID device found\n");
        free(device_list);
        CFRelease(devices);
        CFRelease(manager);
        return 1;
    }

    printf("Opening ");
    print_device(match);

    IOReturn open_result = IOHIDDeviceOpen(match, kIOHIDOptionsTypeNone);
    if (open_result != kIOReturnSuccess) {
        fprintf(stderr, "IOHIDDeviceOpen failed: 0x%08X\n", open_result);
        free(device_list);
        CFRelease(devices);
        CFRelease(manager);
        return 1;
    }

    if (info_mode || (change_host_mode && expected_name)) {
        int result = info_mode
            ? receiver_info(match, device_number, timeout_ms, expected_name)
            : check_device_name(match, device_number, timeout_ms, expected_name);
        if (info_mode || result != 0) {
            IOHIDDeviceClose(match, kIOHIDOptionsTypeNone);
            free(device_list);
            CFRelease(devices);
            CFRelease(manager);
            return result;
        }
    }

    if (receiver_ping_mode) {
        int result = receiver_ping(match, device_number, timeout_ms);
        IOHIDDeviceClose(match, kIOHIDOptionsTypeNone);
        free(device_list);
        CFRelease(devices);
        CFRelease(manager);
        return result;
    }

    if (change_host_mode) {
        int result = receiver_change_host(match, device_number, target_host_index, timeout_ms);
        IOHIDDeviceClose(match, kIOHIDOptionsTypeNone);
        free(device_list);
        CFRelease(devices);
        CFRelease(manager);
        return result;
    }

    CFIndex report_len = (CFIndex)byte_count;
    IOReturn send_result = IOHIDDeviceSetReport(match, kIOHIDReportTypeOutput, bytes[0], bytes, report_len);
    IOHIDDeviceClose(match, kIOHIDOptionsTypeNone);

    if (send_result != kIOReturnSuccess) {
        fprintf(stderr, "IOHIDDeviceSetReport failed: 0x%08X\n", send_result);
        free(device_list);
        CFRelease(devices);
        CFRelease(manager);
        return 1;
    }

    printf("Wrote %zu bytes\n", byte_count);

    free(device_list);
    CFRelease(devices);
    CFRelease(manager);
    return 0;
}
