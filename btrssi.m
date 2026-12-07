// Build:
//   clang -fobjc-arc -Wall -o btrssi btrssi.m \
//     -framework Foundation -framework IOBluetooth \
//     -sectcreate __TEXT __info_plist Info.plist
// Usage:
//   ./btrssi            -> one JSON array, then exit
//   ./btrssi --watch 1  -> one JSON array per line every 1s

#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>

static const int kRSSIUnavailable = 127;

static id numOrNull(int v) {
    return (v == kRSSIUnavailable || v == 0) ? (id)[NSNull null] : @(v);
}

static NSString *typeFor(IOBluetoothDevice *d) {
    BluetoothDeviceClassMajor major = d.deviceClassMajor;
    BluetoothDeviceClassMinor minor = d.deviceClassMinor;
    if (major == kBluetoothDeviceClassMajorPeripheral) {
        if (minor & 0x10) return @"keyboard";
        if (minor & 0x20) return @"pointing";   // mouse/trackpad
        return @"peripheral";
    }
    if (major == kBluetoothDeviceClassMajorAudio) return @"audio";
    if (major == kBluetoothDeviceClassMajorPhone) return @"phone";
    return @"other";
}

static NSArray *snapshot(void) {
    NSMutableArray *out = [NSMutableArray array];
    for (IOBluetoothDevice *d in [IOBluetoothDevice pairedDevices]) {
        BOOL connected = [d isConnected];
        int rssi = 127, raw = 127;
        if (connected) {
            rssi = (int)[d RSSI];        // 127 = not available
            raw  = (int)[d rawRSSI];     // controller-reported value
        }
        [out addObject:@{
            @"name": d.name ?: [NSNull null],
            @"address": d.addressString ?: [NSNull null],
            @"type": typeFor(d),
            @"connected": @(connected),
            @"rssi": numOrNull(rssi),
            @"rawRssi": numOrNull(raw),
            @"ts": @((long long)[[NSDate date] timeIntervalSince1970])
        }];
    }
    return out;
}

static void emit(void) {
    NSData *j = [NSJSONSerialization dataWithJSONObject:snapshot()
                                                options:0 error:nil];
    fwrite(j.bytes, 1, j.length, stdout);
    fputc('\n', stdout);
    fflush(stdout);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        double interval = 0;
        for (int i = 1; i < argc; i++)
            if (!strcmp(argv[i], "--watch") && i + 1 < argc)
                interval = atof(argv[++i]);
        if (interval <= 0) { emit(); return 0; }
        for (;;) {
            @autoreleasepool { emit(); }
            [NSThread sleepForTimeInterval:interval];
        }
    }
}
