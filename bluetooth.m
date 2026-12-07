#import "bluetooth.h"
#import "netmon.h"

#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import <CoreBluetooth/CoreBluetooth.h>
#import <IOKit/IOKitLib.h>
#import <objc/message.h>
#import <pthread.h>
#import <signal.h>
#import <spawn.h>
#import <sys/time.h>
#import <sys/wait.h>
#import <string.h>
#import <strings.h>
#import <stdlib.h>
#import <stdio.h>
#import <fcntl.h>
#import <unistd.h>

extern char **environ;

#define CLR_RESET       "\033[0m"
#define CLR_BORDER      "\033[38;5;240m"
#define CLR_BOLD_WHITE  "\033[1;37m"
#define CLR_DIM_WHITE   "\033[0;37m"
#define CLR_GREEN       "\033[1;32m"
#define CLR_YELLOW      "\033[1;33m"
#define CLR_RED         "\033[1;91m"
#define CLR_CYAN        "\033[1;36m"
#define CLR_SEL_BG      "\033[48;5;238m\033[1m"

static pthread_mutex_t g_bt_mutex = PTHREAD_MUTEX_INITIALIZER;
static BtDeviceRecord g_devices[MAX_BT_DEVICES];
static int g_device_count = 0;
static int g_bt_view_idx[MAX_BT_DEVICES];
static int g_bt_view_count = 0;
static char g_bt_filter[128] = {0};
static bool g_bt_sparkline = true;
static bool g_bt_fade_enabled = true;
static double g_bt_start_time = 0.0;
static int g_selected_index = 0;
static BtSortColumn g_sort_by = BT_SORT_STATUS;
static bool g_sort_descending = true;
static bool g_powered_on = true;

static pthread_t g_worker_thread;
static volatile bool g_worker_running = false;
static pthread_t g_logstream_thread;
static bool g_logstream_started = false;
static pid_t g_logstream_pid = -1;
static int   g_logstream_fd = -1;
static volatile sig_atomic_t g_bt_dirty = 0;

@interface BtScannerDelegate : NSObject <IOBluetoothDeviceInquiryDelegate>
@end

@interface CbRssiMonitor : NSObject <CBCentralManagerDelegate, CBPeripheralDelegate>
@property (strong) CBCentralManager *cm;
@property (strong) NSMutableArray<CBPeripheral *> *tracked;
@property (assign) BOOL scanning;
- (void)pollConnectedAndScan:(BOOL)shouldScan;
- (void)shutdown;
@end

static BtScannerDelegate *g_scanner_del = nil;
static IOBluetoothDeviceInquiry *g_inquiry = nil;
static CbRssiMonitor *g_cb_monitor = nil;
static dispatch_queue_t g_cb_queue = nil;

typedef struct {
    unsigned int handle;
    unsigned int vid;
    unsigned int pid;
    bool valid;
} BtClassicHandleMap;

#include <sys/stat.h>
static BtClassicHandleMap g_classic_handles[16];
static int g_classic_handle_count = 0;
static double g_oslog_last_backfill = 0.0;
static volatile bool g_handle_resolve_busy = false;
static bool g_bt_bg_enabled = true;
static bool g_worker_started = false;

typedef struct {
    char uuid[40];
    char addr[32];
    double ts;
    bool valid;
} CbUuidAddrCache;

static CbUuidAddrCache g_cb_uuid_cache[64];
static int g_cb_uuid_cache_count = 0;

static double get_now_sec(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (double)tv.tv_sec + (double)tv.tv_usec / 1000000.0;
}

static const char *classify_device_type(IOBluetoothDevice *dev) {
    NSString *name = [dev nameOrAddress];
    if (!name) name = @"";
    if ([name rangeOfString:@"Keyboard" options:NSCaseInsensitiveSearch].location != NSNotFound) return "KEYBOARD";
    if ([name rangeOfString:@"Trackpad" options:NSCaseInsensitiveSearch].location != NSNotFound) return "TRACKPAD";
    if ([name rangeOfString:@"Mouse" options:NSCaseInsensitiveSearch].location != NSNotFound) return "MOUSE";
    if ([name rangeOfString:@"Pods" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [name rangeOfString:@"Head" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [name rangeOfString:@"Audio" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [name rangeOfString:@"Speaker" options:NSCaseInsensitiveSearch].location != NSNotFound) return "AUDIO";
    if ([name rangeOfString:@"Watch" options:NSCaseInsensitiveSearch].location != NSNotFound) return "WATCH";
    if ([name rangeOfString:@"Phone" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [name rangeOfString:@"iPhone" options:NSCaseInsensitiveSearch].location != NSNotFound) return "PHONE";
    if ([name rangeOfString:@"TV" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [name rangeOfString:@"Display" options:NSCaseInsensitiveSearch].location != NSNotFound) return "DISPLAY";
    if ([name rangeOfString:@"Controller" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [name rangeOfString:@"DUALSHOCK" options:NSCaseInsensitiveSearch].location != NSNotFound) return "GAMEPAD";

    unsigned int cod = [dev classOfDevice];
    unsigned int major = (cod >> 8) & 0x1F;
    unsigned int minor = (cod >> 2) & 0x3F;

    if (major == 1) return "COMPUTER";
    if (major == 2) return "PHONE";
    if (major == 4) return "AUDIO";
    if (major == 5) {
        if (minor & 0x10) return "KEYBOARD";
        if (minor & 0x20) return "POINTER";
        return "PERIPHERAL";
    }
    if (major == 7) return "WEARABLE";
    return "DEVICE";
}

static void record_bt_rssi(BtDeviceRecord *rec, int r) {
    if (!rec || r >= 0 || r < -127) return;
    rec->rssi = r;
    if (rec->rssi_hist_count == 0) {
        rec->rssi_min = r;
        rec->rssi_max = r;
    } else {
        if (r < rec->rssi_min) rec->rssi_min = r;
        if (r > rec->rssi_max) rec->rssi_max = r;
    }
    if (rec->rssi_hist_count < BT_RSSI_HIST_LEN) {
        rec->rssi_hist[rec->rssi_hist_count++] = r;
    } else {
        memmove(&rec->rssi_hist[0], &rec->rssi_hist[1], sizeof(int) * (BT_RSSI_HIST_LEN - 1));
        rec->rssi_hist[BT_RSSI_HIST_LEN - 1] = r;
    }
}

static void populate_bt_device_meta(BtDeviceRecord *rec, IOBluetoothDevice *dev) {
    if (!rec || !dev) return;
    rec->class_of_device = (unsigned int)[dev classOfDevice];
    rec->is_paired = [dev isPaired] ? true : false;
    NSArray *svcs = [dev services];
    if (svcs && [svcs count] > 0) {
        char buf[256] = {0};
        size_t off = 0;
        for (IOBluetoothSDPServiceRecord *sr in svcs) {
            NSString *sn = [sr getServiceName];
            if (sn && [sn length] > 0) {
                const char *s = [sn UTF8String];
                if (s && s[0] && strstr(buf, s) == NULL) {
                    if (off > 0 && off < sizeof(buf) - 3) {
                        off += (size_t)snprintf(buf + off, sizeof(buf) - off, ", ");
                    }
                    if (off < sizeof(buf) - 2) {
                        off += (size_t)snprintf(buf + off, sizeof(buf) - off, "%s", s);
                    }
                }
            }
        }
        if (buf[0]) {
            snprintf(rec->services, sizeof(rec->services), "%s", buf);
        }
    }
}

static void populate_bt_device_battery(BtDeviceRecord *rec, IOBluetoothDevice *dev) {
    if (!rec || !dev) return;
    if (![dev isConnected]) {
        rec->battery_left = -1;
        rec->battery_right = -1;
        rec->battery_case = -1;
        return;
    }

    typedef uint8_t (*U8MsgSend)(id, SEL);
    typedef NSInteger (*IntMsgSend)(id, SEL);

    struct { const char *sel; int *dst; } u8_fields[] = {
        { "batteryPercentLeft",  &rec->battery_left },
        { "batteryPercentRight", &rec->battery_right },
        { "batteryPercentCase",  &rec->battery_case },
    };
    for (size_t i = 0; i < sizeof(u8_fields) / sizeof(u8_fields[0]); i++) {
        SEL s = NSSelectorFromString([NSString stringWithUTF8String:u8_fields[i].sel]);
        if ([dev respondsToSelector:s]) {
            int val = (int)((U8MsgSend)objc_msgSend)(dev, s);
            if (val > 0 && val <= 100) *u8_fields[i].dst = val;
        }
    }

    const char *single_sels[] = { "batteryPercentSingle", "batteryPercentCombined" };
    for (size_t i = 0; i < sizeof(single_sels) / sizeof(single_sels[0]); i++) {
        SEL s = NSSelectorFromString([NSString stringWithUTF8String:single_sels[i]]);
        if ([dev respondsToSelector:s]) {
            int val = (int)((U8MsgSend)objc_msgSend)(dev, s);
            if (val > 0 && val <= 100) {
                rec->battery_percent = val;
                return;
            }
        }
    }

    SEL hs = NSSelectorFromString(@"headsetBattery");
    if ([dev respondsToSelector:hs]) {
        NSInteger val = ((IntMsgSend)objc_msgSend)(dev, hs);
        if (val > 0 && val <= 100) {
            rec->battery_percent = (int)val;
            return;
        }
    }

    if (rec->battery_left >= 0 || rec->battery_right >= 0) {
        if (rec->battery_left >= 0 && rec->battery_right >= 0) {
            rec->battery_percent = (rec->battery_left < rec->battery_right) ? rec->battery_left : rec->battery_right;
        } else {
            rec->battery_percent = (rec->battery_left >= 0) ? rec->battery_left : rec->battery_right;
        }
    }
}

static void poll_bt_hid_batteries(void) {
    io_iterator_t it = 0;
    CFMutableDictionaryRef match = IOServiceMatching("AppleDeviceManagementHIDEventService");
    if (!match) return;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) != KERN_SUCCESS) return;

    io_object_t obj;
    while ((obj = IOIteratorNext(it)) != 0) {
        CFTypeRef addrRef = IORegistryEntryCreateCFProperty(obj, CFSTR("DeviceAddress"), kCFAllocatorDefault, 0);
        CFTypeRef batRef  = IORegistryEntryCreateCFProperty(obj, CFSTR("BatteryPercent"), kCFAllocatorDefault, 0);
        CFTypeRef vidRef  = IORegistryEntryCreateCFProperty(obj, CFSTR("VendorID"), kCFAllocatorDefault, 0);
        CFTypeRef pidRef  = IORegistryEntryCreateCFProperty(obj, CFSTR("ProductID"), kCFAllocatorDefault, 0);
        if (addrRef && CFGetTypeID(addrRef) == CFStringGetTypeID()) {
            char addrBuf[64] = {0};
            if (CFStringGetCString((CFStringRef)addrRef, addrBuf, sizeof(addrBuf), kCFStringEncodingUTF8)) {
                for (char *p = addrBuf; *p; p++) {
                    if (*p == ':') *p = '-';
                }
                int bat = -1, vid = 0, pid = 0;
                bool has_bat = (batRef && CFGetTypeID(batRef) == CFNumberGetTypeID() &&
                                CFNumberGetValue((CFNumberRef)batRef, kCFNumberIntType, &bat));
                bool has_vid = (vidRef && CFGetTypeID(vidRef) == CFNumberGetTypeID() &&
                                CFNumberGetValue((CFNumberRef)vidRef, kCFNumberIntType, &vid));
                bool has_pid = (pidRef && CFGetTypeID(pidRef) == CFNumberGetTypeID() &&
                                CFNumberGetValue((CFNumberRef)pidRef, kCFNumberIntType, &pid));
                for (int i = 0; i < g_device_count; i++) {
                    if (strcasecmp(g_devices[i].address, addrBuf) == 0) {
                        if (has_bat) g_devices[i].battery_percent = bat;
                        if (has_vid && vid > 0) g_devices[i].vendor_id = (unsigned int)vid;
                        if (has_pid && pid > 0) g_devices[i].product_id = (unsigned int)pid;
                        break;
                    }
                }
            }
        }
        if (addrRef) CFRelease(addrRef);
        if (batRef) CFRelease(batRef);
        if (vidRef) CFRelease(vidRef);
        if (pidRef) CFRelease(pidRef);
        IOObjectRelease(obj);
    }
    IOObjectRelease(it);
}

static BtDeviceRecord *find_or_create_device(const char *addr_str) {
    for (int i = 0; i < g_device_count; i++) {
        if (strcasecmp(g_devices[i].address, addr_str) == 0) {
            return &g_devices[i];
        }
    }
    if (g_device_count >= MAX_BT_DEVICES) return NULL;
    BtDeviceRecord *rec = &g_devices[g_device_count++];
    memset(rec, 0, sizeof(*rec));
    rec->battery_percent = -1;
    rec->battery_left = -1;
    rec->battery_right = -1;
    rec->battery_case = -1;
    rec->first_seen = get_now_sec();
    snprintf(rec->address, sizeof(rec->address), "%s", addr_str);
    return rec;
}

static int bt_effective_rssi(int rssi) {
    return (rssi < 0) ? rssi : -999;
}

static int compare_bt_devices(const void *a, const void *b) {
    const BtDeviceRecord *da = (const BtDeviceRecord *)a;
    const BtDeviceRecord *db = (const BtDeviceRecord *)b;
    int score_a = da->connected ? 3 : (da->in_range ? 2 : 1);
    int score_b = db->connected ? 3 : (db->in_range ? 2 : 1);
    int res = 0;

    switch (g_sort_by) {
        case BT_SORT_STATUS:
            if (score_a != score_b) {
                res = score_a - score_b;
            } else {
                int ra = bt_effective_rssi(da->rssi);
                int rb = bt_effective_rssi(db->rssi);
                res = (ra != rb) ? (ra - rb) : strcasecmp(db->name, da->name);
            }
            break;
        case BT_SORT_NAME:
            res = strcasecmp(da->name, db->name);
            break;
        case BT_SORT_TYPE:
            res = strcasecmp(da->type, db->type);
            break;
        case BT_SORT_RSSI: {
            bool has_a = (da->rssi < 0);
            bool has_b = (db->rssi < 0);
            if (has_a != has_b) return has_a ? -1 : 1; // No-signal ('---') always below active RSSI
            if (has_a && da->rssi != db->rssi) {
                res = da->rssi - db->rssi;
                break;
            }
            if (score_a != score_b) return score_b - score_a;
            return strcasecmp(da->name, db->name);
        }
        case BT_SORT_ADDR:
            res = strcasecmp(da->address, db->address);
            break;
        case BT_SORT_BATTERY: {
            bool has_a = (da->battery_percent >= 0);
            bool has_b = (db->battery_percent >= 0);
            if (has_a != has_b) return has_a ? -1 : 1; // Unknown ('---') always below known battery
            if (has_a && da->battery_percent != db->battery_percent) {
                res = da->battery_percent - db->battery_percent;
                break;
            }
            if (score_a != score_b) return score_b - score_a;
            return strcasecmp(da->name, db->name);
        }
        default:
            break;
    }
    return g_sort_descending ? -res : res;
}

static void rebuild_bt_view(void);
static void bt_sort_and_rebuild(void);

@implementation BtScannerDelegate
- (void)deviceInquiryDeviceFound:(IOBluetoothDeviceInquiry *)sender device:(IOBluetoothDevice *)device {
    (void)sender;
    if (!device) return;
    pthread_mutex_lock(&g_bt_mutex);

    const char *addr = [[device addressString] UTF8String];
    if (addr) {
        BtDeviceRecord *rec = find_or_create_device(addr);
        if (rec) {
            NSString *dname = [device nameOrAddress];
            if (dname && [dname length] > 0) {
                snprintf(rec->name, sizeof(rec->name), "%s", [dname UTF8String]);
            }
            snprintf(rec->type, sizeof(rec->type), "%s", classify_device_type(device));
            rec->connected = [device isConnected];
            populate_bt_device_meta(rec, device);
            populate_bt_device_battery(rec, device);
            int r = (int)[device RSSI];
            if (r != 0 && r != 127) record_bt_rssi(rec, r);
            double now = get_now_sec();
            if (!rec->in_range) rec->first_seen = now;
            rec->in_range = true;
            rec->last_seen = now;
            rebuild_bt_view();
            g_bt_dirty = 1;
        }
    }
    pthread_mutex_unlock(&g_bt_mutex);
}

- (void)deviceInquiryComplete:(IOBluetoothDeviceInquiry *)sender error:(IOReturn)error aborted:(BOOL)aborted {
    (void)sender;
    (void)error;
    (void)aborted;
}
@end

static BtDeviceRecord *match_bt_device_locked(CBCentralManager *central, CBPeripheral *peripheral, NSString *advName) {
    char addrBuf[32] = {0};
    double now = get_now_sec();
    char uuidStr[40] = {0};
    if (peripheral && peripheral.identifier) {
        snprintf(uuidStr, sizeof(uuidStr), "%s", [[peripheral.identifier UUIDString] UTF8String]);
    }

    int cache_idx = -1;
    if (uuidStr[0]) {
        for (int i = 0; i < g_cb_uuid_cache_count; i++) {
            if (g_cb_uuid_cache[i].valid && strcmp(g_cb_uuid_cache[i].uuid, uuidStr) == 0) {
                cache_idx = i;
                break;
            }
        }
    }

    if (cache_idx >= 0 && (now - g_cb_uuid_cache[cache_idx].ts) < 120.0) {
        snprintf(addrBuf, sizeof(addrBuf), "%s", g_cb_uuid_cache[cache_idx].addr);
    } else {
        SEL sAddr = NSSelectorFromString(@"retrieveAddressForPeripheral:");
        if (central && peripheral && [central respondsToSelector:sAddr]) {
            id addrObj = ((id (*)(id, SEL, id))objc_msgSend)(central, sAddr, peripheral);
            if ([addrObj isKindOfClass:[NSData class]] && [(NSData *)addrObj length] == 6) {
                const uint8_t *b = (const uint8_t *)[(NSData *)addrObj bytes];
                snprintf(addrBuf, sizeof(addrBuf), "%02x-%02x-%02x-%02x-%02x-%02x",
                         b[0], b[1], b[2], b[3], b[4], b[5]);
            }
        }
        if (uuidStr[0]) {
            if (cache_idx < 0) {
                if (g_cb_uuid_cache_count < 64) {
                    cache_idx = g_cb_uuid_cache_count++;
                } else {
                    int oldest = 0;
                    for (int i = 1; i < 64; i++) {
                        if (g_cb_uuid_cache[i].ts < g_cb_uuid_cache[oldest].ts) oldest = i;
                    }
                    cache_idx = oldest;
                }
            }
            snprintf(g_cb_uuid_cache[cache_idx].uuid, sizeof(g_cb_uuid_cache[cache_idx].uuid), "%s", uuidStr);
            snprintf(g_cb_uuid_cache[cache_idx].addr, sizeof(g_cb_uuid_cache[cache_idx].addr), "%s", addrBuf);
            g_cb_uuid_cache[cache_idx].ts = now;
            g_cb_uuid_cache[cache_idx].valid = true;
        }
    }

    const char *pName = (peripheral.name && [peripheral.name length] > 0) ? [peripheral.name UTF8String] : NULL;
    const char *aName = (advName && [advName length] > 0) ? [advName UTF8String] : NULL;
    const char *matchName = pName ? pName : aName;

    if (addrBuf[0]) {
        for (int i = 0; i < g_device_count; i++) {
            if (strcasecmp(g_devices[i].address, addrBuf) == 0) {
                return &g_devices[i];
            }
        }
    }
    if (matchName) {
        for (int i = 0; i < g_device_count; i++) {
            if (strcasecmp(g_devices[i].name, matchName) == 0) {
                return &g_devices[i];
            }
        }
    }
    return NULL;
}

static void apply_cb_rssi_update(CBCentralManager *central, CBPeripheral *peripheral, NSString *advName, int rssiVal) {
    if (rssiVal >= 0 || rssiVal < -127) return;
    double now = get_now_sec();
    pthread_mutex_lock(&g_bt_mutex);
    BtDeviceRecord *target = match_bt_device_locked(central, peripheral, advName);
    if (target) {
        record_bt_rssi(target, rssiVal);
        target->in_range = true;
        target->last_seen = now;
        g_bt_dirty = 1;
    }
    pthread_mutex_unlock(&g_bt_mutex);
}

static void apply_cb_battery_update(CBCentralManager *central, CBPeripheral *peripheral, int batPct) {
    if (batPct < 0 || batPct > 100) return;
    pthread_mutex_lock(&g_bt_mutex);
    BtDeviceRecord *target = match_bt_device_locked(central, peripheral, nil);
    if (target) {
        target->battery_percent = batPct;
        g_bt_dirty = 1;
    }
    pthread_mutex_unlock(&g_bt_mutex);
}

@implementation CbRssiMonitor
- (void)pollBatteryForPeripheral:(CBPeripheral *)peripheral {
    if (!peripheral || peripheral.state != CBPeripheralStateConnected) return;
    CBUUID *batSvcUUID = [CBUUID UUIDWithString:@"180F"];
    CBUUID *batChrUUID = [CBUUID UUIDWithString:@"2A19"];
    for (CBService *svc in peripheral.services) {
        if ([svc.UUID isEqual:batSvcUUID]) {
            for (CBCharacteristic *chr in svc.characteristics) {
                if ([chr.UUID isEqual:batChrUUID]) {
                    [peripheral readValueForCharacteristic:chr];
                    return;
                }
            }
            [peripheral discoverCharacteristics:@[batChrUUID] forService:svc];
            return;
        }
    }
    [peripheral discoverServices:@[batSvcUUID]];
}

- (void)pollConnectedAndScan:(BOOL)shouldScan {
    if (!self.cm || self.cm.state != CBManagerStatePoweredOn) return;
    NSArray<CBUUID *> *uuids = @[
        [CBUUID UUIDWithString:@"1800"],
        [CBUUID UUIDWithString:@"1801"],
        [CBUUID UUIDWithString:@"180A"],
        [CBUUID UUIDWithString:@"180F"],
        [CBUUID UUIDWithString:@"1812"],
        [CBUUID UUIDWithString:@"1813"],
        [CBUUID UUIDWithString:@"1843"],
        [CBUUID UUIDWithString:@"1844"]
    ];
    NSArray<CBPeripheral *> *conn = [self.cm retrieveConnectedPeripheralsWithServices:uuids];
    self.tracked = [NSMutableArray arrayWithArray:conn];
    for (CBPeripheral *p in conn) {
        p.delegate = self;
        if (p.state == CBPeripheralStateConnected) {
            [p readRSSI];
            [self pollBatteryForPeripheral:p];
        } else {
            [self.cm connectPeripheral:p options:nil];
        }
    }
    if (shouldScan && !self.scanning) {
        [self.cm scanForPeripheralsWithServices:nil options:@{CBCentralManagerScanOptionAllowDuplicatesKey: @NO}];
        self.scanning = YES;
    } else if (!shouldScan && self.scanning) {
        [self.cm stopScan];
        self.scanning = NO;
    }
}

- (void)shutdown {
    if (self.cm && self.scanning) {
        [self.cm stopScan];
        self.scanning = NO;
    }
    for (CBPeripheral *p in self.tracked) {
        p.delegate = nil;
    }
    [self.tracked removeAllObjects];
    self.cm.delegate = nil;
    self.cm = nil;
}

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    if (central.state == CBManagerStatePoweredOn && g_worker_running) {
        [self pollConnectedAndScan:YES];
    }
}

- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)peripheral {
    (void)central;
    peripheral.delegate = self;
    [peripheral readRSSI];
    [self pollBatteryForPeripheral:peripheral];
}

- (void)peripheral:(CBPeripheral *)peripheral didReadRSSI:(NSNumber *)RSSI error:(NSError *)error {
    if (error || !RSSI) return;
    apply_cb_rssi_update(self.cm, peripheral, nil, [RSSI intValue]);
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverServices:(NSError *)error {
    if (error) return;
    CBUUID *batSvcUUID = [CBUUID UUIDWithString:@"180F"];
    CBUUID *batChrUUID = [CBUUID UUIDWithString:@"2A19"];
    for (CBService *svc in peripheral.services) {
        if ([svc.UUID isEqual:batSvcUUID]) {
            [peripheral discoverCharacteristics:@[batChrUUID] forService:svc];
        }
    }
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverCharacteristicsForService:(CBService *)service error:(NSError *)error {
    if (error) return;
    CBUUID *batChrUUID = [CBUUID UUIDWithString:@"2A19"];
    for (CBCharacteristic *chr in service.characteristics) {
        if ([chr.UUID isEqual:batChrUUID]) {
            [peripheral readValueForCharacteristic:chr];
        }
    }
}

- (void)peripheral:(CBPeripheral *)peripheral didUpdateValueForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
    if (error || !characteristic.value) return;
    if ([characteristic.UUID isEqual:[CBUUID UUIDWithString:@"2A19"]] && [characteristic.value length] >= 1) {
        uint8_t raw = ((const uint8_t *)[characteristic.value bytes])[0];
        if (raw <= 100) {
            apply_cb_battery_update(self.cm, peripheral, (int)raw);
        }
    }
}

- (void)centralManager:(CBCentralManager *)central didDiscoverPeripheral:(CBPeripheral *)peripheral
     advertisementData:(NSDictionary<NSString *, id> *)advertisementData RSSI:(NSNumber *)RSSI {
    if (!RSSI) return;
    NSString *advName = [advertisementData objectForKey:CBAdvertisementDataLocalNameKey];
    apply_cb_rssi_update(central, peripheral, advName, [RSSI intValue]);
}
@end

static void internal_poll_paired(void) {
    @autoreleasepool {
        IOBluetoothHostController *hc = [IOBluetoothHostController defaultController];
        g_powered_on = (hc && [hc powerState] == 1);

        NSArray *paired = [IOBluetoothDevice pairedDevices];
        double now = get_now_sec();

        pthread_mutex_lock(&g_bt_mutex);
        for (IOBluetoothDevice *dev in paired) {
            const char *addr = [[dev addressString] UTF8String];
            if (!addr) continue;

            BtDeviceRecord *rec = find_or_create_device(addr);
            if (!rec) continue;

            NSString *dname = [dev nameOrAddress];
            if (dname && [dname length] > 0) {
                snprintf(rec->name, sizeof(rec->name), "%s", [dname UTF8String]);
            }
            snprintf(rec->type, sizeof(rec->type), "%s", classify_device_type(dev));
            rec->connected = [dev isConnected];
            populate_bt_device_meta(rec, dev);
            populate_bt_device_battery(rec, dev);
            int r = (int)[dev RSSI];
            if (r != 0 && r != 127) record_bt_rssi(rec, r);
            if (rec->connected) {
                rec->in_range = true;
                rec->last_seen = now;
            } else {
                rec->battery_percent = -1;
                rec->hci_handle = 0;
                if (now - rec->last_seen > 12.0) {
                    rec->in_range = false;
                }
            }
        }

        poll_bt_hid_batteries();
        bt_sort_and_rebuild();
        g_bt_dirty = 1;
        pthread_mutex_unlock(&g_bt_mutex);
    }
}

static int find_mapped_handle(const BtClassicHandleMap *maps, int map_cnt, unsigned int vid, unsigned int pid) {
    for (int i = 0; i < map_cnt; i++) {
        if (maps[i].valid && maps[i].vid == vid && maps[i].pid == pid) {
            return (int)maps[i].handle;
        }
    }
    return -1;
}

static void upsert_handle_map(BtClassicHandleMap *maps, int *map_cnt, int max_maps,
                              unsigned int handle, unsigned int vid, unsigned int pid) {
    for (int i = 0; i < *map_cnt; i++) {
        if (maps[i].valid && (maps[i].handle == handle || (maps[i].vid == vid && maps[i].pid == pid))) {
            return;
        }
    }
    if (*map_cnt < max_maps) {
        maps[*map_cnt].handle = handle;
        maps[*map_cnt].vid = vid;
        maps[*map_cnt].pid = pid;
        maps[*map_cnt].valid = true;
        (*map_cnt)++;
    }
}

static void load_classic_handle_cache_locked(void) {
    const char *home = getenv("HOME");
    if (!home || !home[0]) return;
    char path[512];
    snprintf(path, sizeof(path), "%s/.config/xnutop/bt_handles.cache", home);
    FILE *fp = fopen(path, "r");
    if (!fp) return;
    unsigned int vid = 0, pid = 0, hdl = 0;
    while (fscanf(fp, "%x %x %x", &vid, &pid, &hdl) == 3) {
        if (vid > 0 && pid > 0 && hdl > 0) {
            upsert_handle_map(g_classic_handles, &g_classic_handle_count, 16, hdl, vid, pid);
        }
    }
    fclose(fp);
}

static void save_classic_handle_cache_locked(void) {
    const char *home = getenv("HOME");
    if (!home || !home[0]) return;
    char dir1[512], dir2[512], path[512];
    snprintf(dir1, sizeof(dir1), "%s/.config", home);
    snprintf(dir2, sizeof(dir2), "%s/.config/xnutop", home);
    mkdir(dir1, 0755);
    mkdir(dir2, 0755);
    snprintf(path, sizeof(path), "%s/bt_handles.cache", dir2);
    FILE *fp = fopen(path, "w");
    if (!fp) return;
    for (int i = 0; i < g_classic_handle_count; i++) {
        if (g_classic_handles[i].valid && g_classic_handles[i].vid > 0 && g_classic_handles[i].pid > 0) {
            fprintf(fp, "%x %x %x\n", g_classic_handles[i].vid, g_classic_handles[i].pid, g_classic_handles[i].handle);
        }
    }
    fclose(fp);
}

static void apply_classic_handle_rssis_locked(const BtClassicHandleMap *maps, int map_cnt,
                                            const unsigned int *hdls, const int *rssis, int cnt) {
    bool map_added = false;
    for (int m = 0; m < map_cnt; m++) {
        if (!maps[m].valid) continue;
        int prev_cnt = g_classic_handle_count;
        upsert_handle_map(g_classic_handles, &g_classic_handle_count, 16,
                          maps[m].handle, maps[m].vid, maps[m].pid);
        if (g_classic_handle_count != prev_cnt) map_added = true;
    }
    if (map_added) save_classic_handle_cache_locked();
    double upd_now = get_now_sec();
    for (int i = 0; i < g_device_count; i++) {
        BtDeviceRecord *rec = &g_devices[i];
        if (!rec->connected || rec->vendor_id == 0 || rec->product_id == 0) continue;
        int h = find_mapped_handle(g_classic_handles, g_classic_handle_count, rec->vendor_id, rec->product_id);
        if (h < 0) continue;
        rec->hci_handle = (unsigned int)h;
        for (int f = 0; f < cnt; f++) {
            if ((int)hdls[f] == h && rssis[f] < 0 && rssis[f] >= -127) {
                record_bt_rssi(rec, rssis[f]);
                rec->in_range = true;
                rec->last_seen = upd_now;
                g_bt_dirty = 1;
                break;
            }
        }
    }
}

static void parse_classic_log_line(const char *msg, BtClassicHandleMap *maps, int *map_cnt,
                                   unsigned int *hdls, int *rssis, int *rssi_cnt, int max_items) {
    if (!msg) return;
    const char *cp = strstr(msg, "Classic [0x");
    if (cp) {
        unsigned int hdl = 0;
        int rval = 0;
        const char *rp = strstr(cp, "rssi ");
        if (rp && sscanf(cp, "Classic [0x%x]:", &hdl) == 1 &&
            sscanf(rp, "rssi %d", &rval) == 1 && rval < 0 && rval >= -127) {
            if (*rssi_cnt < max_items) {
                hdls[*rssi_cnt] = hdl;
                rssis[*rssi_cnt] = rval;
                (*rssi_cnt)++;
            }
        }
        return;
    }
    const char *hp = strstr(msg, "connection handle 0x");
    if (hp) {
        unsigned int hdl = 0, vid = 0, pid = 0;
        if (sscanf(hp, "connection handle 0x%x, vid = %*u (0x%x), pid = %*u (0x%x)", &hdl, &vid, &pid) == 3) {
            upsert_handle_map(maps, map_cnt, max_items, hdl, vid, pid);
        }
    }
}

// One-shot child `log show` resolver runs ONLY when a connected Classic device lacks a cached handle,
// so tracev3 files are mapped and freed inside the short-lived child process instead of xnutop's RSS.
static void resolve_classic_handles_oneshot(void) {
    struct { unsigned int vid; unsigned int pid; } targets[16];
    int target_cnt = 0;

    pthread_mutex_lock(&g_bt_mutex);
    for (int i = 0; i < g_device_count && target_cnt < 16; i++) {
        if (g_devices[i].connected && g_devices[i].vendor_id > 0 && g_devices[i].product_id > 0) {
            targets[target_cnt].vid = g_devices[i].vendor_id;
            targets[target_cnt].pid = g_devices[i].product_id;
            target_cnt++;
        }
    }
    for (int m = 0; m < g_classic_handle_count; m++) {
        bool still_conn = false;
        for (int t = 0; t < target_cnt; t++) {
            if (g_classic_handles[m].vid == targets[t].vid && g_classic_handles[m].pid == targets[t].pid) {
                still_conn = true;
                break;
            }
        }
        if (!still_conn) g_classic_handles[m].valid = false;
    }
    bool any_unmapped = false;
    for (int t = 0; t < target_cnt; t++) {
        if (find_mapped_handle(g_classic_handles, g_classic_handle_count, targets[t].vid, targets[t].pid) < 0) {
            any_unmapped = true;
            break;
        }
    }
    pthread_mutex_unlock(&g_bt_mutex);

    if (target_cnt == 0 || !any_unmapped) return;

    double now = get_now_sec();
    if (g_oslog_last_backfill > 0.0 && (now - g_oslog_last_backfill) < 60.0) return;
    g_oslog_last_backfill = now;

    FILE *fp = popen(
        "/usr/bin/log show --last 6h --style compact --predicate "
        "'subsystem == \"com.apple.bluetooth\" AND category == \"Server.Core\" "
        "AND (composedMessage CONTAINS \"connection handle 0x\" OR composedMessage CONTAINS \"Classic [\")' "
        "2>/dev/null", "r");
    if (!fp) return;

    BtClassicHandleMap scan_maps[16];
    int scan_map_cnt = 0;
    unsigned int hdls[32];
    int rssis[32];
    int rssi_cnt = 0;

    char line[1024];
    while (g_worker_running && fgets(line, sizeof(line), fp)) {
        // Keep newest RSSI per handle by overwriting matching slot when possible
        BtClassicHandleMap one_map[2];
        int one_mc = 0;
        unsigned int oh = 0;
        int orssi = 0;
        int oc = 0;
        parse_classic_log_line(line, one_map, &one_mc, &oh, &orssi, &oc, 1);
        for (int m = 0; m < one_mc; m++) {
            upsert_handle_map(scan_maps, &scan_map_cnt, 16, one_map[m].handle, one_map[m].vid, one_map[m].pid);
        }
        if (oc == 1) {
            int updated = -1;
            for (int f = 0; f < rssi_cnt; f++) {
                if (hdls[f] == oh) { updated = f; break; }
            }
            if (updated >= 0) rssis[updated] = orssi;
            else if (rssi_cnt < 32) { hdls[rssi_cnt] = oh; rssis[rssi_cnt] = orssi; rssi_cnt++; }
        }
    }
    pclose(fp);

    pthread_mutex_lock(&g_bt_mutex);
    apply_classic_handle_rssis_locked(scan_maps, scan_map_cnt, hdls, rssis, rssi_cnt);
    pthread_mutex_unlock(&g_bt_mutex);
}

static void schedule_classic_handle_resolve_async(void) {
    if (!g_worker_running || g_handle_resolve_busy) return;
    // Quick unlocked check to avoid spawning utility block if already mapped
    bool any_unmapped = false;
    pthread_mutex_lock(&g_bt_mutex);
    for (int i = 0; i < g_device_count; i++) {
        if (g_devices[i].connected && g_devices[i].vendor_id > 0 && g_devices[i].product_id > 0) {
            if (find_mapped_handle(g_classic_handles, g_classic_handle_count,
                                   g_devices[i].vendor_id, g_devices[i].product_id) < 0) {
                any_unmapped = true;
                break;
            }
        }
    }
    pthread_mutex_unlock(&g_bt_mutex);
    if (!any_unmapped) return;

    double now = get_now_sec();
    if (g_oslog_last_backfill > 0.0 && (now - g_oslog_last_backfill) < 60.0) return;
    g_handle_resolve_busy = true;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        resolve_classic_handles_oneshot();
        g_handle_resolve_busy = false;
    });
}

// Passive filtered `log stream` reader: zero .tracev3 chunk mmaps, zero OSLogCaptureInflightBuffers, ~0% CPU
static void *bt_logstream_worker(void *arg) {
    (void)arg;
    // Small startup delay so `--once` exits cleanly without spawning log stream
    for (int i = 0; i < 3 && g_worker_running; i++) usleep(80000);
    if (!g_worker_running) return NULL;

    // Resolve any missing handles asynchronously so live `log stream` starts with zero delay
    schedule_classic_handle_resolve_async();

    int pipefd[2];
    if (pipe(pipefd) != 0) return NULL;

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, pipefd[1], STDOUT_FILENO);
    posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addclose(&fa, pipefd[0]);
    posix_spawn_file_actions_addclose(&fa, pipefd[1]);

    char *const argv[] = {
        "log", "stream", "--style", "compact", "--predicate",
        "subsystem == \"com.apple.bluetooth\" AND category == \"Server.Core\" "
        "AND (composedMessage CONTAINS \"Classic [\" OR composedMessage CONTAINS \"connection handle 0x\")",
        NULL
    };
    pid_t pid = -1;
    int rc = posix_spawn(&pid, "/usr/bin/log", &fa, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    close(pipefd[1]);
    if (rc != 0 || pid <= 0) {
        close(pipefd[0]);
        return NULL;
    }

    g_logstream_pid = pid;
    g_logstream_fd = pipefd[0];
    FILE *fp = fdopen(pipefd[0], "r");
    if (!fp) {
        close(pipefd[0]);
        g_logstream_fd = -1;
        kill(pid, SIGTERM);
        waitpid(pid, NULL, 0);
        g_logstream_pid = -1;
        return NULL;
    }

    char line[1024];
    while (g_worker_running && fgets(line, sizeof(line), fp)) {
        BtClassicHandleMap maps[2];
        int mcnt = 0;
        unsigned int hdl = 0;
        int rssi = 0;
        int rcnt = 0;
        parse_classic_log_line(line, maps, &mcnt, &hdl, &rssi, &rcnt, 1);
        if (mcnt > 0 || rcnt > 0) {
            pthread_mutex_lock(&g_bt_mutex);
            apply_classic_handle_rssis_locked(maps, mcnt, &hdl, &rssi, rcnt);
            pthread_mutex_unlock(&g_bt_mutex);
        }
    }

    fclose(fp);
    g_logstream_fd = -1;
    if (g_logstream_pid > 0) {
        kill(g_logstream_pid, SIGTERM);
        waitpid(g_logstream_pid, NULL, 0);
        g_logstream_pid = -1;
    }
    return NULL;
}

static void *bt_background_worker(void *arg) {
    (void)arg;
    @autoreleasepool {
        int old_stderr = dup(STDERR_FILENO);
        int dev_null = open("/dev/null", O_WRONLY);
        if (dev_null >= 0) {
            dup2(dev_null, STDERR_FILENO);
            close(dev_null);
        }
        g_scanner_del = [[BtScannerDelegate alloc] init];
        g_inquiry = [IOBluetoothDeviceInquiry inquiryWithDelegate:g_scanner_del];
        [g_inquiry setSearchType:kIOBluetoothDeviceSearchClassic];
        [g_inquiry setInquiryLength:3];
        [g_inquiry setUpdateNewDeviceNames:YES];
        g_cb_queue = dispatch_queue_create("xnutop.cb.rssi", DISPATCH_QUEUE_SERIAL);
        g_cb_monitor = [[CbRssiMonitor alloc] init];
        g_cb_monitor.tracked = [NSMutableArray array];
        g_cb_monitor.cm = [[CBCentralManager alloc] initWithDelegate:g_cb_monitor
                                                               queue:g_cb_queue
                                                             options:@{CBCentralManagerOptionShowPowerAlertKey: @NO}];
        if (old_stderr >= 0) {
            dup2(old_stderr, STDERR_FILENO);
            close(old_stderr);
        }

        if (g_worker_running) {
            g_logstream_started = (pthread_create(&g_logstream_thread, NULL, bt_logstream_worker, NULL) == 0);
        }

        int cycle = 0;
        while (g_worker_running) {
            internal_poll_paired();

            if (g_cb_monitor && g_cb_queue) {
                BOOL do_scan = (g_powered_on && (cycle == 0 || (cycle % 3) == 0)) ? YES : NO;
                dispatch_async(g_cb_queue, ^{
                    @autoreleasepool {
                        [g_cb_monitor pollConnectedAndScan:do_scan];
                    }
                });
            }

            if (g_powered_on && (cycle == 0 || (cycle % 3) == 0)) {
                [g_inquiry start];
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 3.0, false);
                [g_inquiry stop];
                if (g_worker_running && cycle > 0) {
                    schedule_classic_handle_resolve_async();
                }
            }

            // Sleep 5s in interruptible 100ms slices
            for (int i = 0; i < 50 && g_worker_running; i++) {
                usleep(100000);
            }
            cycle++;
        }
    }
    return NULL;
}

static bool bt_device_matches_filter(const BtDeviceRecord *d) {
    if (g_bt_filter[0] == '\0') return true;
    const char *st = d->connected ? "CONNECTED" : (d->in_range ? "NEARBY" : "PAIRED");
    return (strcasestr(d->name, g_bt_filter) != NULL ||
            strcasestr(d->type, g_bt_filter) != NULL ||
            strcasestr(d->address, g_bt_filter) != NULL ||
            strcasestr(st, g_bt_filter) != NULL);
}

static void rebuild_bt_view(void) {
    g_bt_view_count = 0;
    for (int i = 0; i < g_device_count && g_bt_view_count < MAX_BT_DEVICES; i++) {
        if (bt_device_matches_filter(&g_devices[i])) {
            g_bt_view_idx[g_bt_view_count++] = i;
        }
    }
    if (g_bt_view_count == 0) {
        g_selected_index = 0;
    } else if (g_selected_index >= g_bt_view_count) {
        g_selected_index = g_bt_view_count - 1;
    } else if (g_selected_index < 0) {
        g_selected_index = 0;
    }
}

static void bt_sort_and_rebuild(void) {
    qsort(g_devices, (size_t)g_device_count, sizeof(BtDeviceRecord), compare_bt_devices);
    rebuild_bt_view();
}

void bluetooth_init(void) {
    pthread_mutex_lock(&g_bt_mutex);
    memset(g_devices, 0, sizeof(g_devices));
    memset(g_classic_handles, 0, sizeof(g_classic_handles));
    g_classic_handle_count = 0;
    load_classic_handle_cache_locked();
    g_cb_uuid_cache_count = 0;
    g_oslog_last_backfill = 0.0;
    g_logstream_started = false;
    g_logstream_pid = -1;
    g_logstream_fd = -1;
    g_bt_dirty = 0;
    g_device_count = 0;
    g_bt_view_count = 0;
    g_selected_index = 0;
    g_sort_by = BT_SORT_STATUS;
    g_sort_descending = true;
    g_bt_start_time = get_now_sec();
    pthread_mutex_unlock(&g_bt_mutex);

    internal_poll_paired();

    if (g_bt_bg_enabled) {
        g_worker_running = true;
        g_worker_started = (pthread_create(&g_worker_thread, NULL, bt_background_worker, NULL) == 0);
    } else {
        g_worker_running = false;
        g_worker_started = false;
    }
}

void bluetooth_set_background(bool enabled) {
    g_bt_bg_enabled = enabled;
}

bool bluetooth_consume_dirty(void) {
    if (g_bt_dirty) {
        g_bt_dirty = 0;
        return true;
    }
    return false;
}

void bluetooth_poll(void) {
    internal_poll_paired();
}

void bluetooth_cleanup(void) {
    g_worker_running = false;
    if (g_logstream_pid > 0) {
        kill(g_logstream_pid, SIGTERM);
    }
    if (g_logstream_fd >= 0) {
        close(g_logstream_fd);
        g_logstream_fd = -1;
    }
    int old_stderr = dup(STDERR_FILENO);
    int dev_null = open("/dev/null", O_WRONLY);
    if (dev_null >= 0) {
        dup2(dev_null, STDERR_FILENO);
        close(dev_null);
    }
    if (g_inquiry) {
        [g_inquiry stop];
        g_inquiry = nil;
    }
    if (g_worker_started) {
        pthread_join(g_worker_thread, NULL);
        g_worker_started = false;
    }
    if (g_logstream_started) {
        pthread_join(g_logstream_thread, NULL);
        g_logstream_started = false;
    }
    if (g_cb_monitor && g_cb_queue) {
        dispatch_sync(g_cb_queue, ^{
            [g_cb_monitor shutdown];
        });
        g_cb_monitor = nil;
    }
    if (old_stderr >= 0) {
        dup2(old_stderr, STDERR_FILENO);
        close(old_stderr);
    }
}

int bluetooth_get_count(void) {
    return g_bt_view_count;
}

int bluetooth_get_selected_index(void) {
    return g_selected_index;
}

bool bluetooth_is_powered_on(void) {
    return g_powered_on;
}

bool bluetooth_get_selected_device(BtDeviceRecord *out) {
    if (!out) return false;
    pthread_mutex_lock(&g_bt_mutex);
    if (g_bt_view_count == 0 || g_selected_index < 0 || g_selected_index >= g_bt_view_count) {
        pthread_mutex_unlock(&g_bt_mutex);
        return false;
    }
    *out = g_devices[g_bt_view_idx[g_selected_index]];
    pthread_mutex_unlock(&g_bt_mutex);
    return true;
}

bool bluetooth_get_device_by_addr(const char *addr, BtDeviceRecord *out) {
    if (!addr || !out) return false;
    pthread_mutex_lock(&g_bt_mutex);
    for (int i = 0; i < g_device_count; i++) {
        if (strcasecmp(g_devices[i].address, addr) == 0) {
            *out = g_devices[i];
            pthread_mutex_unlock(&g_bt_mutex);
            return true;
        }
    }
    pthread_mutex_unlock(&g_bt_mutex);
    return false;
}

void bluetooth_select_prev(void) {
    pthread_mutex_lock(&g_bt_mutex);
    if (g_selected_index > 0) g_selected_index--;
    pthread_mutex_unlock(&g_bt_mutex);
}

void bluetooth_select_next(void) {
    pthread_mutex_lock(&g_bt_mutex);
    if (g_selected_index < g_bt_view_count - 1) g_selected_index++;
    pthread_mutex_unlock(&g_bt_mutex);
}

void bluetooth_select_index(int idx) {
    pthread_mutex_lock(&g_bt_mutex);
    if (idx >= 0 && idx < g_bt_view_count) g_selected_index = idx;
    pthread_mutex_unlock(&g_bt_mutex);
}

void bluetooth_cycle_sort(void) {
    pthread_mutex_lock(&g_bt_mutex);
    g_sort_by = (BtSortColumn)((g_sort_by + 1) % BT_SORT_COUNT);
    bt_sort_and_rebuild();
    pthread_mutex_unlock(&g_bt_mutex);
}

void bluetooth_set_sort(BtSortColumn col) {
    pthread_mutex_lock(&g_bt_mutex);
    if (g_sort_by == col) {
        g_sort_descending = !g_sort_descending;
    } else {
        g_sort_by = col;
        g_sort_descending = true;
    }
    bt_sort_and_rebuild();
    pthread_mutex_unlock(&g_bt_mutex);
}

void bluetooth_set_sort_state(BtSortColumn col, bool desc) {
    if (col < 0 || col >= BT_SORT_COUNT) return;
    pthread_mutex_lock(&g_bt_mutex);
    g_sort_by = col;
    g_sort_descending = desc;
    bt_sort_and_rebuild();
    pthread_mutex_unlock(&g_bt_mutex);
}

void bluetooth_toggle_sort_dir(void) {
    pthread_mutex_lock(&g_bt_mutex);
    g_sort_descending = !g_sort_descending;
    bt_sort_and_rebuild();
    pthread_mutex_unlock(&g_bt_mutex);
}

BtSortColumn bluetooth_get_sort_col(void) { return g_sort_by; }
bool bluetooth_get_sort_desc(void) { return g_sort_descending; }

void bluetooth_set_filter(const char *query) {
    pthread_mutex_lock(&g_bt_mutex);
    if (query) {
        snprintf(g_bt_filter, sizeof(g_bt_filter), "%s", query);
    } else {
        g_bt_filter[0] = '\0';
    }
    g_selected_index = 0;
    rebuild_bt_view();
    pthread_mutex_unlock(&g_bt_mutex);
}

const char *bluetooth_get_filter(void) {
    return g_bt_filter;
}

void bluetooth_toggle_sparkline(void) {
    pthread_mutex_lock(&g_bt_mutex);
    g_bt_sparkline = !g_bt_sparkline;
    pthread_mutex_unlock(&g_bt_mutex);
}

void bluetooth_set_sparkline(bool enabled) {
    pthread_mutex_lock(&g_bt_mutex);
    g_bt_sparkline = enabled;
    pthread_mutex_unlock(&g_bt_mutex);
}

bool bluetooth_is_sparkline(void) {
    return g_bt_sparkline;
}

void bluetooth_set_fade_enabled(bool enabled) {
    pthread_mutex_lock(&g_bt_mutex);
    g_bt_fade_enabled = enabled;
    pthread_mutex_unlock(&g_bt_mutex);
}

bool bluetooth_is_fade_enabled(void) {
    return g_bt_fade_enabled;
}

static const char *color_for_type(const char *t) {
    if (strcmp(t, "KEYBOARD") == 0 || strcmp(t, "TRACKPAD") == 0 || strcmp(t, "MOUSE") == 0) return "\033[38;5;117m";
    if (strcmp(t, "AUDIO") == 0) return "\033[38;5;141m";
    if (strcmp(t, "WATCH") == 0 || strcmp(t, "PHONE") == 0) return "\033[38;5;215m";
    if (strcmp(t, "DISPLAY") == 0) return "\033[38;5;75m";
    if (strcmp(t, "GAMEPAD") == 0) return "\033[38;5;204m";
    return "\033[38;5;248m";
}

static void format_bt_col_hdr(char *out, size_t out_len, const char *title, bool is_sorted, const char *ind, int width, bool align_right, bool is_active) {
    char raw[256];
    if (is_sorted) {
        snprintf(raw, sizeof(raw), "%s %s", title, ind);
    } else {
        snprintf(raw, sizeof(raw), "%s", title);
    }
    int d_len = term_display_width(raw);
    int pad = width - d_len;
    if (pad < 0) pad = 0;

    const char *clr = is_sorted ? (is_active ? "\033[1;36m" : "\033[1;33m") : (is_active ? "\033[1;37m" : "\033[0;37m");

    int off = 0;
    off += snprintf(out + off, out_len - off, "%s", clr);
    if (align_right) {
        for (int i = 0; i < pad && off < (int)out_len - 1; i++) out[off++] = ' ';
        out[off] = '\0';
        off += snprintf(out + off, out_len - off, "%s", raw);
    } else {
        off += snprintf(out + off, out_len - off, "%s", raw);
        for (int i = 0; i < pad && off < (int)out_len - 1; i++) out[off++] = ' ';
        out[off] = '\0';
    }
    off += snprintf(out + off, out_len - off, "\033[0m");
}

static void format_display_str(char *out, size_t out_len, const char *src, int target_w) {
    char buf[512];
    int w = 0;
    size_t in_i = 0, out_i = 0;
    while (src[in_i] && out_i < sizeof(buf) - 8) {
        int char_len = 1, char_w = 1;
        utf8_char_step(&src[in_i], &char_len, &char_w);
        if (w + char_w > target_w) break;
        for (int k = 0; k < char_len && src[in_i + k]; k++) {
            buf[out_i++] = src[in_i + k];
        }
        in_i += (size_t)char_len;
        w += char_w;
    }
    while (w < target_w && out_i < sizeof(buf) - 1) {
        buf[out_i++] = ' ';
        w++;
    }
    buf[out_i] = '\0';
    snprintf(out, out_len, "%s", buf);
}

static void bt_pad_to_width(char *line, size_t maxlen, int target_w) {
    int cur = term_display_width(line);
    if (cur < target_w) {
        int off = (int)strlen(line);
        int needed = target_w - cur;
        for (int i = 0; i < needed && off < (int)maxlen - 1; i++) {
            line[off++] = ' ';
        }
        line[off] = '\0';
    }
}

static void bt_compute_col_widths(int width, int *out_name_w, int *out_type_w,
                                  int *out_stat_w, int *out_bat_w, int *out_sig_w, int *out_addr_w) {
    int type_w = 9;
    int stat_w = 10;
    int bat_w  = 5;
    int sig_w  = 14;
    int addr_w = 17;
    int fixed  = 2 + 1 + type_w + 1 + stat_w + 1 + bat_w + 1 + sig_w + 1 + addr_w + 2;
    int name_w = width - fixed;
    if (name_w < 16) name_w = 16;
    if (out_name_w) *out_name_w = name_w;
    if (out_type_w) *out_type_w = type_w;
    if (out_stat_w) *out_stat_w = stat_w;
    if (out_bat_w)  *out_bat_w  = bat_w;
    if (out_sig_w)  *out_sig_w  = sig_w;
    if (out_addr_w) *out_addr_w = addr_w;
}

bool bluetooth_sort_col_at_x(int width, int px, BtSortColumn *out_col) {
    if (!out_col || px < 2) return false;
    int name_w, type_w, stat_w, bat_w, sig_w, addr_w;
    bt_compute_col_widths(width, &name_w, &type_w, &stat_w, &bat_w, &sig_w, &addr_w);

    int b_name_end = 2 + name_w;
    int b_type_end = b_name_end + 1 + type_w;
    int b_stat_end = b_type_end + 1 + stat_w;
    int b_bat_end  = b_stat_end + 1 + bat_w;
    int b_sig_end  = b_bat_end  + 1 + sig_w;
    int b_addr_end = b_sig_end  + 1 + addr_w;

    if (px <= b_name_end) { *out_col = BT_SORT_NAME; return true; }
    if (px <= b_type_end) { *out_col = BT_SORT_TYPE; return true; }
    if (px <= b_stat_end) { *out_col = BT_SORT_STATUS; return true; }
    if (px <= b_bat_end)  { *out_col = BT_SORT_BATTERY; return true; }
    if (px <= b_sig_end)  { *out_col = BT_SORT_RSSI; return true; }
    if (px <= b_addr_end) { *out_col = BT_SORT_ADDR; return true; }
    return false;
}

int bluetooth_render_lines(char lines[][1024], int max_lines, int width, int scroll_offset, bool is_active) {
    pthread_mutex_lock(&g_bt_mutex);

    int line_idx = 0;
    const char *ind = g_sort_descending ? "▼" : "▲";

    int name_w, type_w, stat_w, bat_w, sig_w, addr_w;
    bt_compute_col_widths(width, &name_w, &type_w, &stat_w, &bat_w, &sig_w, &addr_w);

    char h_name[512], h_type[128], h_stat[128], h_bat[128], h_sig[128], h_addr[128];
    format_bt_col_hdr(h_name, sizeof(h_name), "DEVICE NAME", g_sort_by == BT_SORT_NAME, ind, name_w, false, is_active);
    format_bt_col_hdr(h_type, sizeof(h_type), "TYPE", g_sort_by == BT_SORT_TYPE, ind, type_w, false, is_active);
    format_bt_col_hdr(h_stat, sizeof(h_stat), "STATUS", g_sort_by == BT_SORT_STATUS, ind, stat_w, false, is_active);
    format_bt_col_hdr(h_bat,  sizeof(h_bat),  "BAT", g_sort_by == BT_SORT_BATTERY, ind, bat_w, false, is_active);
    format_bt_col_hdr(h_sig,  sizeof(h_sig),  "SIGNAL/RSSI", g_sort_by == BT_SORT_RSSI, ind, sig_w, false, is_active);
    format_bt_col_hdr(h_addr, sizeof(h_addr), "ADDRESS", g_sort_by == BT_SORT_ADDR, ind, addr_w, false, is_active);

    // Header row
    snprintf(lines[line_idx++], 1024,
             "  %-*s %-*s %-*s %-*s %-*s %-*s",
             name_w, h_name,
             type_w, h_type,
             stat_w, h_stat,
             bat_w,  h_bat,
             sig_w,  h_sig,
             addr_w, h_addr);

    // Separator line matching width (before scrollbar)
    char sep[512] = {0};
    int soff = snprintf(sep, sizeof(sep), "  ");
    for (int i = 2; i < width - 2 && soff < (int)sizeof(sep) - 4; i++) {
        soff += snprintf(sep + soff, sizeof(sep) - soff, "─");
    }
    snprintf(lines[line_idx++], 1024, "%s%s\033[0m", is_active ? "\033[1;36m" : "\033[0;37m", sep);

    if (!g_powered_on) {
        snprintf(lines[line_idx++], 1024, "  \033[1;33m⚠️  Bluetooth is Powered Off\033[0m");
    } else if (g_bt_view_count == 0) {
        snprintf(lines[line_idx++], 1024, "  \033[38;5;245m%s\033[0m",
                 g_bt_filter[0] ? "No matching Bluetooth devices" : "Scanning for Bluetooth devices...");
    } else {
        int visible = max_lines - 2;
        if (visible < 1) visible = 1;

        int thumb_top = -1, thumb_bot = -1;
        if (g_bt_view_count > 0) {
            if (g_bt_view_count <= visible) {
                thumb_top = 0;
                thumb_bot = visible - 1;
            } else {
                int thumb_h = (visible * visible) / g_bt_view_count;
                if (thumb_h < 1) thumb_h = 1;
                if (thumb_h > visible) thumb_h = visible;
                int max_scroll = g_bt_view_count - visible;
                int s = scroll_offset;
                if (s < 0) s = 0;
                if (s > max_scroll) s = max_scroll;
                thumb_top = (max_scroll > 0) ? (s * (visible - thumb_h) + max_scroll / 2) / max_scroll : 0;
                if (thumb_top < 0) thumb_top = 0;
                if (thumb_top > visible - thumb_h) thumb_top = visible - thumb_h;
                thumb_bot = thumb_top + thumb_h - 1;
            }
        }

        double now_sec = get_now_sec();
        bool warmup_done = (g_bt_start_time > 0.0 && (now_sec - g_bt_start_time) > 4.0);
        bool filtering = (g_bt_filter[0] != '\0');
        static const char *kSparkBlocks[8] = { "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" };

        for (int i = 0; i < visible; i++) {
            int idx = scroll_offset + i;
            int row_l = line_idx++;
            if (idx < g_bt_view_count) {
                BtDeviceRecord *d = &g_devices[g_bt_view_idx[idx]];
                bool is_sel = (idx == g_selected_index && is_active);
                bool is_new_pulse = (warmup_done && d->first_seen > 0.0 && (now_sec - d->first_seen) <= 2.5);

                const char *bg = is_sel ? CLR_SEL_BG : "";
                const char *rst = is_sel ? ("\033[0m" CLR_SEL_BG) : "\033[0m";

                char disp_name[256];
                format_display_str(disp_name, sizeof(disp_name), d->name, name_w);

                // Status formatting (exact 10 display columns)
                char stat_str[128];
                if (d->connected) {
                    snprintf(stat_str, sizeof(stat_str), "%s%-*s%s", CLR_GREEN, stat_w, "CONNECTED", rst);
                } else if (d->in_range) {
                    snprintf(stat_str, sizeof(stat_str), "%s%-*s%s", CLR_YELLOW, stat_w, "NEARBY", rst);
                } else {
                    snprintf(stat_str, sizeof(stat_str), "\033[38;5;244m%-*s%s", stat_w, "PAIRED", rst);
                }

                // Signal meter / sparkline formatting (exact 14 display columns)
                char sig_str[256];
                if (d->rssi < 0) {
                    if (g_bt_sparkline && d->rssi_hist_count >= 2) {
                        char spark[128] = {0};
                        int soff2 = 0;
                        int n = (d->rssi_hist_count < 4) ? d->rssi_hist_count : 4;
                        int pad = 4 - n;
                        for (int p = 0; p < pad; p++) {
                            soff2 += snprintf(spark + soff2, sizeof(spark) - (size_t)soff2, " ");
                        }
                        int start = d->rssi_hist_count - n;
                        for (int s_i = start; s_i < d->rssi_hist_count; s_i++) {
                            int rv = d->rssi_hist[s_i];
                            const char *sclr = (rv >= -70) ? CLR_GREEN : ((rv >= -82) ? CLR_YELLOW : CLR_RED);
                            int lvl = (int)((((double)(rv + 96)) / 50.0) * 7.0);
                            if (lvl < 0) lvl = 0;
                            if (lvl > 7) lvl = 7;
                            soff2 += snprintf(spark + soff2, sizeof(spark) - (size_t)soff2, "%s%s", sclr, kSparkBlocks[lvl]);
                        }
                        snprintf(sig_str, sizeof(sig_str), "%s%s \033[38;5;245m%4ddBm  %s",
                                 spark, rst, d->rssi, rst);
                    } else {
                        const char *bar_clr = CLR_RED;
                        int filled = 1;
                        if (d->rssi >= -55) { bar_clr = CLR_GREEN; filled = 4; }
                        else if (d->rssi >= -70) { bar_clr = CLR_GREEN; filled = 3; }
                        else if (d->rssi >= -82) { bar_clr = CLR_YELLOW; filled = 2; }

                        char bars[64];
                        int boff = snprintf(bars, sizeof(bars), "%s", bar_clr);
                        for (int b = 0; b < filled && boff < (int)sizeof(bars) - 4; b++) {
                            boff += snprintf(bars + boff, sizeof(bars) - (size_t)boff, "█");
                        }
                        if (filled < 4) {
                            boff += snprintf(bars + boff, sizeof(bars) - (size_t)boff, "\033[38;5;240m");
                            for (int b = filled; b < 4 && boff < (int)sizeof(bars) - 4; b++) {
                                boff += snprintf(bars + boff, sizeof(bars) - (size_t)boff, "░");
                            }
                        }
                        snprintf(sig_str, sizeof(sig_str), "%s%s \033[38;5;245m%4ddBm  %s",
                                 bars, rst, d->rssi, rst);
                    }
                } else {
                    snprintf(sig_str, sizeof(sig_str), "\033[38;5;240m░░░░  ---     %s", rst);
                }

                // Battery formatting (exact 5 display columns)
                char bat_str[128];
                if (d->battery_percent >= 0) {
                    const char *bclr = (d->battery_percent >= 50) ? CLR_GREEN : (d->battery_percent >= 20 ? CLR_YELLOW : CLR_RED);
                    char braw[16];
                    snprintf(braw, sizeof(braw), "%d%%", d->battery_percent);
                    snprintf(bat_str, sizeof(bat_str), "%s%-*s%s", bclr, bat_w, braw, rst);
                } else {
                    snprintf(bat_str, sizeof(bat_str), "\033[38;5;240m%-*s%s", bat_w, "---", rst);
                }

                // Device Name color
                const char *name_clr = filtering ? "\033[1;31m"
                                     : (is_new_pulse ? "\033[1;32m"
                                     : (is_sel ? "\033[1;37m"
                                     : (d->connected ? "\033[1;37m"
                                     : (d->in_range ? "\033[38;5;255m" : "\033[38;5;246m"))));

                snprintf(lines[row_l], 1024,
                         "  %s%s%s%s %s%-*s%s %s %s %s \033[38;5;244m%-*s\033[0m",
                         bg,
                         name_clr, disp_name, rst,
                         color_for_type(d->type), type_w, d->type, rst,
                         stat_str,
                         bat_str,
                         sig_str,
                         addr_w, d->address);
                if (g_bt_fade_enabled && !is_sel && !filtering && !is_new_pulse) {
                    int fstep = ansi_table_fade_step(i, visible, scroll_offset, g_bt_view_count);
                    if (fstep >= 0) {
                        ansi_apply_vertical_fade(lines[row_l], 1024, fstep, true);
                    }
                }
            } else {
                snprintf(lines[row_l], 1024, "  \033[38;5;240m--\033[0m");
            }
            bt_pad_to_width(lines[row_l], 1024, width - 2);
            bool has_thumb = (thumb_top >= 0 && i >= thumb_top && i <= thumb_bot);
            size_t cur_len = strlen(lines[row_l]);
            snprintf(lines[row_l] + cur_len, 1024 - cur_len, "%s",
                     has_thumb ? " \033[38;5;248m▐\033[0m" : "  ");
        }
    }

    // No bottom separator line for bluetooth: extends to height of window!

    pthread_mutex_unlock(&g_bt_mutex);
    return line_idx;
}
