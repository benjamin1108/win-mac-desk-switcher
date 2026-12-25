// Simulate the DPCD transport. No IOService, HID, or hardware calls.
#define main samsung_helper_main
#import "../tools/samsung-cec.m"
#undef main
#include <assert.h>

static uint8_t recorded[4], count, irq;
static int fakeRead(CFTypeRef d, uint32_t reg, void *bytes, uint32_t n) {
    assert(!d && n == 1);
    *(uint8_t *)bytes = reg == 0x3004 ? irq : 0;
    return 0;
}
static int fakeWrite(CFTypeRef d, uint32_t reg, void *bytes, uint32_t n) {
    assert(!d);
    if (reg == 0x3020) {
        assert(n <= 4);
        memcpy(recorded, bytes, n);
        count = n;
    } else if (reg == 0x3004) {
        assert(n == 1 && *(uint8_t *)bytes == 0xf0);
    } else {
        assert(reg == 0x3003 && n == 1 && *(uint8_t *)bytes == (0x90 | (count-1)));
    }
    return 0;
}
static void fixChecksum(uint8_t *p) {
    p[127] = 0;
    for (int i = 0; i < 127; i++) p[127] -= p[i];
}
int main(void) {
    @autoreleasepool {
        uint8_t p[256] = {0};
        p[8]=0x4c; p[9]=0x2d; p[57]=0xfc; p[126]=1;
        memcpy(p+59, "Odyssey G80SD", 13);
        const uint8_t extension[] = {2,3,10,0,0x65,3,12,0,0x20,0};
        memcpy(p+128,extension,sizeof(extension));
        fixChecksum(p); fixChecksum(p+128);
        NSData *edid=[NSData dataWithBytesNoCopy:p length:sizeof(p) freeWhenDone:NO];
        assert(samsungHDMI(edid)==0x20);
        p[136]=0x10; assert(!samsungHDMI(edid));
        fixChecksum(p+128); assert(samsungHDMI(edid)==0x10);
        p[136]=0x30; fixChecksum(p+128); assert(!samsungHDMI(edid));
        p[136]=0x20; p[130]=9; fixChecksum(p+128); assert(!samsungHDMI(edid));
        p[130]=10; fixChecksum(p+128); p[59]='X'; fixChecksum(p); assert(!samsungHDMI(edid));
        assert(!samsungHDMI([NSData data]));
        readDPCD=fakeRead; writeDPCD=fakeWrite;
        uint8_t active[]={0x4f,0x82,0x20,0};
        irq=0x10; assert(transmit(active,4)); assert(count==4 && !memcmp(recorded,active,4));
        irq=0x20; assert(!transmit(active,4));
        puts("PASS: Samsung EDID, HDMI port checks, CEC transmission and failure");
    }
}
