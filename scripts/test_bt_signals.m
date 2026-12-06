// cc -x objective-c -framework Foundation -framework IOBluetooth -framework CoreBluetooth test_bt_signals.m -o test_bt_signals
#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import <CoreBluetooth/CoreBluetooth.h>

int main(void) {
    @autoreleasepool {
        NSArray *paired = [IOBluetoothDevice pairedDevices];
        for (IOBluetoothDevice *d in paired) {
            if ([d isConnected] || [d rawRSSI] != 127 || [d RSSI] != 127) {
                NSLog(@"name=%@ addr=%@ conn=%d RSSI=%d rawRSSI=%d connHandle=0x%x",
                      [d nameOrAddress], [d addressString], [d isConnected],
                      (int)[d RSSI], (int)[d rawRSSI], (unsigned int)[d connectionHandle]);
            }
        }
        // Try readRSSI selector if present on IOBluetoothHostController or IOBluetoothDevice
        IOBluetoothHostController *hc = [IOBluetoothHostController defaultController];
        NSLog(@"hc=%@ power=%d", hc, (int)[hc powerState]);
    }
    return 0;
}
