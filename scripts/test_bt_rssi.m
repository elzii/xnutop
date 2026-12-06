// cc -x objective-c -framework Foundation -framework CoreBluetooth -framework IOBluetooth test_bt_rssi.m -o test_bt_rssi

#import <Foundation/Foundation.h>
#import <CoreBluetooth/CoreBluetooth.h>
#import <objc/runtime.h>

@interface CBTest : NSObject <CBCentralManagerDelegate, CBPeripheralDelegate>
@property (strong) CBCentralManager *cm;
@property (strong) NSMutableArray *periphs;
@property int done;
@end

@implementation CBTest
- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    NSLog(@"CB state=%ld", (long)central.state);
    if (central.state == CBManagerStatePoweredOn) {
        // HID service UUID 1812, Device Info 180A, Battery 180F, Generic Access 1800, Generic Attribute 1801
        NSArray *svcs = @[
            [CBUUID UUIDWithString:@"1812"],
            [CBUUID UUIDWithString:@"180A"],
            [CBUUID UUIDWithString:@"180F"],
            [CBUUID UUIDWithString:@"1800"]
        ];
        NSArray *conn = [central retrieveConnectedPeripheralsWithServices:svcs];
        NSLog(@"Connected peripherals count=%lu", (unsigned long)conn.count);
        self.periphs = [NSMutableArray arrayWithArray:conn];
        for (CBPeripheral *p in conn) {
            p.delegate = self;
            NSLog(@"  periph name=%@ id=%@ state=%ld", p.name, p.identifier, (long)p.state);
            [p readRSSI];
            [central connectPeripheral:p options:nil];
        }
        [central scanForPeripheralsWithServices:nil options:@{CBCentralManagerScanOptionAllowDuplicatesKey: @YES}];
    }
}
- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)p {
    NSLog(@"didConnect %@, reading RSSI", p.name);
    [p readRSSI];
}
- (void)peripheral:(CBPeripheral *)p didReadRSSI:(NSNumber *)RSSI error:(NSError *)error {
    NSLog(@"didReadRSSI %@ -> %@ (err=%@)", p.name, RSSI, error);
}
- (void)centralManager:(CBCentralManager *)central didDiscoverPeripheral:(CBPeripheral *)p
advertisementData:(NSDictionary *)adv RSSI:(NSNumber *)RSSI {
    if (p.name) NSLog(@"discovered name=%@ RSSI=%@ adv=%@", p.name, RSSI, adv[@"kCBAdvDataLocalName"]);
}
@end

int main(void) {
    @autoreleasepool {
        // Check IOBluetoothDevice / HC methods for rssi
        unsigned int mc = 0;
        Method *ms = class_copyMethodList(NSClassFromString(@"IOBluetoothHostController"), &mc);
        for (unsigned int i = 0; i < mc; i++) {
            SEL s = method_getName(ms[i]);
            NSString *sn = NSStringFromSelector(s);
            if ([sn rangeOfString:@"RSSI" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [sn rangeOfString:@"read" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                NSLog(@"HC method: %@", sn);
            }
        }
        free(ms);

        CBTest *t = [[CBTest alloc] init];
        t.cm = [[CBCentralManager alloc] initWithDelegate:t queue:nil];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:3.0]];
    }
    return 0;
}
