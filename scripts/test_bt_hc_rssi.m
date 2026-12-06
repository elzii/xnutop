// cc -x objective-c -framework Foundation -framework CoreBluetooth -framework IOBluetooth test_bt_hc_rssi.m -o test_bt_hc_rssi
#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import <objc/runtime.h>
#import <objc/message.h>

int main(void) {
    @autoreleasepool {
        unsigned int mc = 0;
        Method *ms = class_copyMethodList(NSClassFromString(@"IOBluetoothDevice"), &mc);
        for (unsigned int i = 0; i < mc; i++) {
            NSString *sn = NSStringFromSelector(method_getName(ms[i]));
            if ([sn rangeOfString:@"RSSI" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                NSLog(@"Dev method: %@", sn);
            }
        }
        free(ms);

        IOBluetoothHostController *hc = [IOBluetoothHostController defaultController];
        for (IOBluetoothDevice *d in [IOBluetoothDevice pairedDevices]) {
            if ([d isConnected]) {
                SEL s1 = NSSelectorFromString(@"readRawRSSIForDevice:");
                BluetoothHCIRSSIValue rawRet = -128;
                IOReturn kr = -1;
                if ([hc respondsToSelector:s1]) {
                    rawRet = ((BluetoothHCIRSSIValue (*)(id, SEL, id))objc_msgSend)(hc, s1, d);
                }
                SEL s2 = NSSelectorFromString(@"BluetoothHCIReadRSSI:outResults:");
                SEL s3 = NSSelectorFromString(@"readRSSIForDevice:");
                NSLog(@"conn dev=%@ handle=0x%x RSSI=%d rawRSSI=%d hcReadRaw=%d (has s2=%d s3=%d kr=%d)",
                      [d nameOrAddress], (unsigned)[d connectionHandle],
                      (int)[d RSSI], (int)[d rawRSSI], (int)rawRet,
                      [hc respondsToSelector:s2], [hc respondsToSelector:s3], kr);
            }
        }
    }
    return 0;
}
