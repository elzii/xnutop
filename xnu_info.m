// clang -Wall -O2 -framework Foundation -framework SystemConfiguration -framework Metal -framework IOKit -framework CoreGraphics -framework CoreAudio -o xnu_info xnu_info.m
#import <Foundation/Foundation.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <Metal/Metal.h>
#import <IOKit/IOKitLib.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreAudio/CoreAudio.h>
#import <mach/mach.h>
#import <sys/sysctl.h>
#import <sys/mount.h>
#include <ifaddrs.h>
#include <arpa/inet.h>
#include <net/if_dl.h>
#include <net/if.h>

#include "xnu_info.h"

#import <stdarg.h>

static void xinfo_emit(NSMutableString *out, const char *fmt, ...) __attribute__((format(printf, 2, 3)));
static void xinfo_emit(NSMutableString *out, const char *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    if (out) {
        char *cstr = NULL;
        if (vasprintf(&cstr, fmt, args) >= 0 && cstr) {
            NSString *s = [NSString stringWithUTF8String:cstr];
            if (s) [out appendString:s];
            free(cstr);
        }
    } else {
        vprintf(fmt, args);
    }
    va_end(args);
}

// --- Helper: Byte Formatter ---
static void display_bytes(NSMutableString *out, uint64_t bytes, const char* label) {
    double gb = (double)bytes / (1024.0 * 1024.0 * 1024.0);
    if (gb >= 1.0) {
        xinfo_emit(out, "%-20s: %.2f GB\n", label, gb);
    } else {
        double mb = (double)bytes / (1024.0 * 1024.0);
        xinfo_emit(out, "%-20s: %.2f MB\n", label, mb);
    }
}

// --- 1. RAM Statistics ---
void printRAMStats_to(NSMutableString *out) {
    // 60 visual columns: 1 space + 💾 (2) + 1 space + "RAM" (3) + 53 spaces
    xinfo_emit(out, "\n\x1b[48;5;105m\x1b[1m\x1b[30m 💾 RAM                                                      \x1b[0m\n");
    
    uint64_t total_memory = [[NSProcessInfo processInfo] physicalMemory];

    vm_size_t page_size;
    mach_port_t mach_port = mach_host_self();
    host_page_size(mach_port, &page_size);

    vm_statistics64_data_t vm_stats;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    
    kern_return_t kr = host_statistics64(mach_port, HOST_VM_INFO64, (host_info64_t)&vm_stats, &count);

    if (kr != KERN_SUCCESS) {
        xinfo_emit(out, "Error retrieving host memory information.\n");
        return;
    }

    // Extract raw page counts and convert to bytes
    uint64_t free_memory       = (uint64_t)vm_stats.free_count * page_size;
    uint64_t wired_memory      = (uint64_t)vm_stats.wire_count * page_size;
    uint64_t compressed_memory = (uint64_t)vm_stats.compressor_page_count * page_size;
    uint64_t purgeable_memory  = (uint64_t)vm_stats.purgeable_count * page_size;
    uint64_t external_memory   = (uint64_t)vm_stats.external_page_count * page_size;
    uint64_t internal_memory   = (uint64_t)vm_stats.internal_page_count * page_size;

    // Derived Statistics (Mirroring macOS Activity Monitor logic)
    
    // Cached Files = External pages (file-backed) + Purgeable pages
    uint64_t cached_memory = external_memory + purgeable_memory;

    // App Memory = Internal pages (anonymous) - Purgeable
    uint64_t app_memory = internal_memory - purgeable_memory;

    // Used Memory = App Memory + Wired + Compressed
    uint64_t used_memory = app_memory + wired_memory + compressed_memory;

    // Available Memory = Total - Used
    // (Memory the OS can give to apps without writing to swap)
    uint64_t available_memory = total_memory > used_memory ? (total_memory - used_memory) : 0;

    display_bytes(out, total_memory, "Total RAM");
    display_bytes(out, used_memory, "Used RAM");
    display_bytes(out, available_memory, "Available RAM");
    display_bytes(out, cached_memory, "Cached RAM");
    display_bytes(out, free_memory, "Free (Strict) RAM");
    
    // Optional: Uncomment these if you want an even deeper breakdown
    display_bytes(out, wired_memory, "Wired RAM");
    display_bytes(out, compressed_memory, "Compressed RAM");
    display_bytes(out, app_memory, "App Memory");
}

void printRAMStats(void) {
    printRAMStats_to(nil);
}

// --- 2. GPU & VRAM Statistics ---
void printGPUStats_to(NSMutableString *out) {
    xinfo_emit(out, "\n\x1b[48;5;135m\x1b[1m\x1b[30m 📟 GPU                                                      \x1b[0m\n");
    
    // 1. Metal API: Hardware Capabilities & Architecture
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (device) {
        xinfo_emit(out, "%-20s: %s\n", "GPU Model", [[device name] UTF8String]);
        xinfo_emit(out, "%-20s: %s\n", "Memory Architecture", [device hasUnifiedMemory] ? "Unified Memory (UMA)" : "Discrete");
        xinfo_emit(out, "%-20s: %s\n", "Form Factor", [device isRemovable] ? "External (eGPU)" : ([device isLowPower] ? "Integrated" : "Discrete"));
        
        // Check Headless State (No display attached)
        xinfo_emit(out, "%-20s: %s\n", "Display State", [device isHeadless] ? "Headless (Compute Only)" : "Driving Display(s)");

        // Check Hardware Ray Tracing (Requires macOS 13.0+)
        if (@available(macOS 13.0, *)) {
            xinfo_emit(out, "%-20s: %s\n", "Hardware Ray Tracing", [device supportsRaytracing] ? "Supported" : "Not Supported");
        }

        // Determine Apple Silicon Generation via Metal Family (Requires macOS 13.0+)
        if (@available(macOS 13.0, *)) {
            NSString *family = @"Legacy / Intel";
            if (@available(macOS 14.0, *)) {
                if ([device supportsFamily:MTLGPUFamilyApple9]) family = @"Apple 9 (M3 Generation)";
                else if ([device supportsFamily:MTLGPUFamilyApple8]) family = @"Apple 8 (M2 Generation)";
                else if ([device supportsFamily:MTLGPUFamilyApple7]) family = @"Apple 7 (M1 Generation)";
            } else {
                if ([device supportsFamily:MTLGPUFamilyApple8]) family = @"Apple 8 (M2 Generation)";
                else if ([device supportsFamily:MTLGPUFamilyApple7]) family = @"Apple 7 (M1 Generation)";
            }
            xinfo_emit(out, "%-20s: %s\n", "Metal Family", [family UTF8String]);
        }

        display_bytes(out, [device recommendedMaxWorkingSetSize], "Max VRAM Limit");
    }

    // ... [The rest of the IOKit AGXAccelerator code remains exactly the same below here] ...
    //
    // 2. IOKit: Get Real-time Allocation and Utilization
    mach_port_t mainPort;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    IOMainPort(MACH_PORT_NULL, &mainPort);
#pragma clang diagnostic pop

    CFMutableDictionaryRef matchDict = IOServiceMatching("AGXAccelerator");
    if (!matchDict) return;

    io_iterator_t iterator;
    kern_return_t kr = IOServiceGetMatchingServices(mainPort, matchDict, &iterator);
    
    if (kr == KERN_SUCCESS && iterator != 0) {
        io_registry_entry_t regEntry = IOIteratorNext(iterator);
        if (regEntry) {
            // Get Core Count (supports both CFNumber on modern macOS and CFData)
            CFTypeRef coreCountProp = IORegistryEntrySearchCFProperty(regEntry, kIOServicePlane, CFSTR("gpu-core-count"), kCFAllocatorDefault, kIORegistryIterateRecursively | kIORegistryIterateParents);
            if (coreCountProp) {
                int gpu_cores = 0;
                if (CFGetTypeID(coreCountProp) == CFNumberGetTypeID()) {
                    CFNumberGetValue((CFNumberRef)coreCountProp, kCFNumberIntType, &gpu_cores);
                } else if (CFGetTypeID(coreCountProp) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)coreCountProp) >= 4) {
                    const uint32_t *pCount = (const uint32_t *)CFDataGetBytePtr((CFDataRef)coreCountProp);
                    gpu_cores = (int)OSSwapLittleToHostInt32(*pCount);
                }
                xinfo_emit(out, "%-20s: %d\n", "GPU Cores", gpu_cores);
                CFRelease(coreCountProp);
            }

            // Get Performance Statistics (VRAM usage & Utilization)
            CFDictionaryRef perfStats = IORegistryEntrySearchCFProperty(regEntry, kIOServicePlane, CFSTR("PerformanceStatistics"), kCFAllocatorDefault, kIORegistryIterateRecursively | kIORegistryIterateParents);
            if (perfStats && CFGetTypeID(perfStats) == CFDictionaryGetTypeID()) {
                uint64_t alloc_vram = 0, in_use_vram = 0;
                int gpu_utilization = 0;
                
                CFNumberRef allocMemRef = CFDictionaryGetValue(perfStats, CFSTR("Alloc system memory"));
                CFNumberRef inUseMemRef = CFDictionaryGetValue(perfStats, CFSTR("In use system memory"));
                CFNumberRef utilRef = CFDictionaryGetValue(perfStats, CFSTR("Device Utilization %"));
                
                if (allocMemRef) CFNumberGetValue(allocMemRef, kCFNumberSInt64Type, &alloc_vram);
                if (inUseMemRef) CFNumberGetValue(inUseMemRef, kCFNumberSInt64Type, &in_use_vram);
                if (utilRef) CFNumberGetValue(utilRef, kCFNumberIntType, &gpu_utilization);
                
                display_bytes(out, alloc_vram, "Allocated VRAM");
                display_bytes(out, in_use_vram, "Active VRAM");
                xinfo_emit(out, "%-20s: %d%%\n", "GPU Utilization", gpu_utilization);
                
                CFRelease(perfStats);
            }
            IOObjectRelease(regEntry);
        }
        IOObjectRelease(iterator);
    }
}

void printGPUStats(void) {
    printGPUStats_to(nil);
}

// Per-core recent utilization trace (populated by printCPUStats_to, consumed by printSystemStats_to)
#define XINFO_MAX_CORES 64
#define XINFO_CORE_SAMPLES 7
static double g_xinfo_core_samples[XINFO_MAX_CORES][XINFO_CORE_SAMPLES];
static int    g_xinfo_core_sample_count = 0;
static int    g_xinfo_core_count = 0;

// --- 3. CPU Core & Load Statistics ---
void printCPUStats_to(NSMutableString *out) {
    xinfo_emit(out, "\n\x1b[48;5;204m\x1b[1m\x1b[30m 🅰️ CPU                                                     \x1b[0m\n");
    
    // 1. Core Topology (P-Cores vs E-Cores)
    int physical_cores = 0, logical_cores = 0;
    int p_cores = 0, e_cores = 0;
    size_t size = sizeof(int);
    
    sysctlbyname("hw.physicalcpu", &physical_cores, &size, NULL, 0);
    sysctlbyname("hw.logicalcpu", &logical_cores, &size, NULL, 0);
    
    // These sysctls are specific to Apple Silicon's asymmetric architecture
    if (sysctlbyname("hw.perflevel0.physicalcpu", &p_cores, &size, NULL, 0) == 0 &&
        sysctlbyname("hw.perflevel1.physicalcpu", &e_cores, &size, NULL, 0) == 0) {
        xinfo_emit(out, "%-20s: %d (%d Performance, %d Efficiency)\n", "Physical Cores", physical_cores, p_cores, e_cores);
    } else {
        xinfo_emit(out, "%-20s: %d\n", "Physical Cores", physical_cores);
    }
    xinfo_emit(out, "%-20s: %d\n", "Logical Cores", logical_cores);

    // 2. Real-time CPU Load Calculation (multi-slice over ~245ms for live per-core sparklines)
    processor_info_array_t snaps[XINFO_CORE_SAMPLES + 1] = {0};
    mach_msg_type_number_t snapCounts[XINFO_CORE_SAMPLES + 1] = {0};
    natural_t numCPUs = 0;

    if (host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &numCPUs, &snaps[0], &snapCounts[0]) != KERN_SUCCESS) {
        return;
    }

    int gotSnaps = 1;
    for (int s = 1; s <= XINFO_CORE_SAMPLES; s++) {
        [NSThread sleepForTimeInterval:0.035];
        natural_t nC = 0;
        if (host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &nC, &snaps[s], &snapCounts[s]) == KERN_SUCCESS && nC == numCPUs) {
            gotSnaps++;
        } else {
            break;
        }
    }

    if (gotSnaps >= 2) {
        int last = gotSnaps - 1;
        g_xinfo_core_count = (int)(numCPUs < XINFO_MAX_CORES ? numCPUs : XINFO_MAX_CORES);
        g_xinfo_core_sample_count = last;

        double total_user = 0, total_sys = 0;
        for (unsigned i = 0; i < numCPUs; i++) {
            integer_t u = snaps[last][(CPU_STATE_MAX * i) + CPU_STATE_USER] - snaps[0][(CPU_STATE_MAX * i) + CPU_STATE_USER];
            integer_t sys = snaps[last][(CPU_STATE_MAX * i) + CPU_STATE_SYSTEM] - snaps[0][(CPU_STATE_MAX * i) + CPU_STATE_SYSTEM];
            integer_t idl = snaps[last][(CPU_STATE_MAX * i) + CPU_STATE_IDLE] - snaps[0][(CPU_STATE_MAX * i) + CPU_STATE_IDLE];
            integer_t nic = snaps[last][(CPU_STATE_MAX * i) + CPU_STATE_NICE] - snaps[0][(CPU_STATE_MAX * i) + CPU_STATE_NICE];
            double tot = (double)(u + sys + idl + nic);
            if (tot > 0) {
                total_user += (double)(u + nic) / tot;
                total_sys  += (double)sys / tot;
            }

            if ((int)i < XINFO_MAX_CORES) {
                for (int s = 0; s < last; s++) {
                    integer_t su = snaps[s + 1][(CPU_STATE_MAX * i) + CPU_STATE_USER] - snaps[s][(CPU_STATE_MAX * i) + CPU_STATE_USER];
                    integer_t ss = snaps[s + 1][(CPU_STATE_MAX * i) + CPU_STATE_SYSTEM] - snaps[s][(CPU_STATE_MAX * i) + CPU_STATE_SYSTEM];
                    integer_t si = snaps[s + 1][(CPU_STATE_MAX * i) + CPU_STATE_IDLE] - snaps[s][(CPU_STATE_MAX * i) + CPU_STATE_IDLE];
                    integer_t sn = snaps[s + 1][(CPU_STATE_MAX * i) + CPU_STATE_NICE] - snaps[s][(CPU_STATE_MAX * i) + CPU_STATE_NICE];
                    double st = (double)(su + ss + si + sn);
                    double pct = (st > 0) ? (((double)(su + sn + ss) / st) * 100.0) : 0.0;
                    if (pct < 0.0) pct = 0.0;
                    if (pct > 100.0) pct = 100.0;
                    g_xinfo_core_samples[i][s] = pct;
                }
            }
        }

        xinfo_emit(out, "%-20s: %.1f%% (User: %.1f%%, Sys: %.1f%%)\n", "Current Load",
               ((total_user + total_sys) / numCPUs) * 100.0,
               (total_user / numCPUs) * 100.0,
               (total_sys / numCPUs) * 100.0);
    }

    for (int s = 0; s < gotSnaps; s++) {
        if (snaps[s]) vm_deallocate(mach_task_self(), (vm_address_t)snaps[s], snapCounts[s] * sizeof(integer_t));
    }
}

void printCPUStats(void) {
    printCPUStats_to(nil);
}

// // --- 4. GPU Core Statistics (IOKit) ---
// void printGPUCores(void) {
//     // 60 visual columns: 1 space + 👾 (2) + 1 space + "GPU" (3) + 53 spaces
//     // Note: Using black text (\x1b[30m) on the green background for better contrast
//     printf("\n\x1b[48;5;122m\x1b[1m\x1b[30m 👾 GPU                                                     \x1b[0m\n");;
    
//     mach_port_t mainPort;
// #pragma clang diagnostic push
// #pragma clang diagnostic ignored "-Wdeprecated-declarations"
//     IOMainPort(MACH_PORT_NULL, &mainPort);
// #pragma clang diagnostic pop

//     CFMutableDictionaryRef matchDict = IOServiceMatching("AGXAccelerator");
//     if (!matchDict) {
//         printf("Could not create IOKit matching dictionary.\n");
//         return;
//     }

//     io_iterator_t iterator;
//     kern_return_t kr = IOServiceGetMatchingServices(mainPort, matchDict, &iterator);
    
//     if (kr != KERN_SUCCESS || iterator == 0) {
//         printf("Could not find AGXAccelerator. GPU core count requires Apple Silicon.\n");
//         return;
//     }

//     io_registry_entry_t regEntry = IOIteratorNext(iterator);
//     if (regEntry) {
//         CFTypeRef coreCountProp = IORegistryEntrySearchCFProperty(
//             regEntry, kIOServicePlane, CFSTR("gpu-core-count"), 
//             kCFAllocatorDefault, kIORegistryIterateRecursively | kIORegistryIterateParents
//         );
        
//         if (coreCountProp) {
//             int gpu_cores = 0;
//             if (CFGetTypeID(coreCountProp) == CFDataGetTypeID()) {
//                 CFDataRef data = (CFDataRef)coreCountProp;
//                 if (CFDataGetLength(data) >= sizeof(uint32_t)) {
//                     const uint32_t *pCount = (const uint32_t *)CFDataGetBytePtr(data);
//                     gpu_cores = *pCount;
//                 }
//             } else if (CFGetTypeID(coreCountProp) == CFNumberGetTypeID()) {
//                 CFNumberGetValue((CFNumberRef)coreCountProp, kCFNumberIntType, &gpu_cores);
//             }
            
//             printf("%-20s: %d\n", "GPU Cores", gpu_cores);
//             CFRelease(coreCountProp);
//         } else {
//             printf("Could not read 'gpu-core-count' property from IORegistry.\n");
//         }
//         IOObjectRelease(regEntry);
//     }
//     IOObjectRelease(iterator);
// }

// --- 5. Network Statistics ---
void printNetworkStats_to(NSMutableString *out, XnuInfoProgressCb cb, void *ctx) {
    // 60 visual columns: 1 space + 🌐 (2) + 1 space + "NETWORK" (7) + 49 spaces
    xinfo_emit(out, "\n\x1b[48;5;214m\x1b[1m\x1b[30m 🌐 NETWORK                                                  \x1b[0m\n");
    
    SCDynamicStoreRef store = SCDynamicStoreCreate(NULL, CFSTR("GetNetworkStats"), NULL, NULL);
    NSString *primaryInterface = nil;
    NSString *gatewayIP = nil;
    NSArray *dnsServers = nil;
    
    // 1. Keep dictionaries alive for the entire function scope to prevent ARC zombies
    CFDictionaryRef globalIPv4 = NULL;
    CFDictionaryRef globalDNS = NULL;
    
    if (store) {
        globalIPv4 = SCDynamicStoreCopyValue(store, CFSTR("State:/Network/Global/IPv4"));
        if (globalIPv4) {
            primaryInterface = (__bridge NSString *)CFDictionaryGetValue(globalIPv4, CFSTR("PrimaryInterface"));
            gatewayIP = (__bridge NSString *)CFDictionaryGetValue(globalIPv4, CFSTR("Router"));
        }
        
        globalDNS = SCDynamicStoreCopyValue(store, CFSTR("State:/Network/Global/DNS"));
        if (globalDNS) {
            dnsServers = (__bridge NSArray *)CFDictionaryGetValue(globalDNS, CFSTR("ServerAddresses"));
        }
        CFRelease(store);
    }

    // 2. Iterate through local hardware interfaces
    NSMutableDictionary *interfaces = [NSMutableDictionary dictionary];
    struct ifaddrs *interfaces_list = NULL;
    struct ifaddrs *temp_addr = NULL;

    if (getifaddrs(&interfaces_list) == 0) {
        temp_addr = interfaces_list;
        while (temp_addr != NULL) {
            if (temp_addr->ifa_addr == NULL) { temp_addr = temp_addr->ifa_next; continue; }
            
            if ((temp_addr->ifa_flags & IFF_UP) == 0) { temp_addr = temp_addr->ifa_next; continue; }
            
            NSString *name = [NSString stringWithUTF8String:temp_addr->ifa_name];
            
            if ([name hasPrefix:@"lo"] || [name hasPrefix:@"llw"] || [name hasPrefix:@"awdl"]) {
                temp_addr = temp_addr->ifa_next; 
                continue; 
            }
            
            NSMutableDictionary *ifInfo = interfaces[name];
            if (!ifInfo) {
                ifInfo = [NSMutableDictionary dictionary];
                interfaces[name] = ifInfo;
            }
            
            if (temp_addr->ifa_addr->sa_family == AF_INET) {
                char ipBuffer[INET_ADDRSTRLEN];
                inet_ntop(AF_INET, &((struct sockaddr_in *)temp_addr->ifa_addr)->sin_addr, ipBuffer, INET_ADDRSTRLEN);
                ifInfo[@"IPv4"] = [NSString stringWithUTF8String:ipBuffer];
            } 
            else if (temp_addr->ifa_addr->sa_family == AF_LINK) {
                struct sockaddr_dl *sdl = (struct sockaddr_dl *)temp_addr->ifa_addr;
                unsigned char *mac = (unsigned char *)LLADDR(sdl);
                ifInfo[@"MAC"] = [NSString stringWithFormat:@"%02x:%02x:%02x:%02x:%02x:%02x", 
                                  mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]];
            }
            
            temp_addr = temp_addr->ifa_next;
        }
        freeifaddrs(interfaces_list);
    }

    // 3. Print Results
    NSArray *sortedIfs = [[interfaces allKeys] sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *interfaceName in sortedIfs) {
        NSDictionary *info = interfaces[interfaceName];
        if (!info[@"IPv4"]) continue;
        
        BOOL isPrimary = [interfaceName isEqualToString:primaryInterface];
        
        xinfo_emit(out, "\n Interface: %s %s\n", [interfaceName UTF8String], isPrimary ? "(Primary Active)" : "");
        xinfo_emit(out, " ├─ %-15s: %s\n", "Local IP", [info[@"IPv4"] UTF8String]);
        xinfo_emit(out, " ├─ %-15s: %s\n", "MAC Address", info[@"MAC"] ? [info[@"MAC"] UTF8String] : "Unknown");
        
        if (isPrimary) {
            xinfo_emit(out, " ├─ %-15s: %s\n", "Gateway", gatewayIP ? [gatewayIP UTF8String] : "None");
            
            // Safely handle DNS type checking and nil string conversion
            NSString *dnsString = @"None";
            if (dnsServers && [dnsServers isKindOfClass:[NSArray class]]) {
                dnsString = [dnsServers componentsJoinedByString:@", "];
            } else if (dnsServers && [dnsServers isKindOfClass:[NSString class]]) {
                dnsString = (NSString *)dnsServers;
            }
            xinfo_emit(out, " ├─ %-15s: %s\n", "DNS", dnsString ? [dnsString UTF8String] : "None");
            
            NSUInteger fetchMark = out ? [out length] : 0;
            if (out) {
                xinfo_emit(out, " └─ %-15s: Fetching...\n", "External IP");
                if (cb) cb([out UTF8String], ctx);
            } else {
                printf(" └─ %-15s: Fetching...\r", "External IP");
                fflush(stdout);
            }
            
            NSURL *url = [NSURL URLWithString:@"https://api.ipify.org"];
            NSURLRequest *req = [NSURLRequest requestWithURL:url
                                                 cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                             timeoutInterval:2.5];
            __block NSString *externalIP = nil;
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req
                                                                         completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
                (void)resp;
                if (data && !err) {
                    externalIP = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                }
                dispatch_semaphore_signal(sem);
            }];
            [task resume];
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)));
            
            // Safe fallback if the HTTP request fails and returns nil
            NSString *extIPString = (externalIP && [externalIP length] > 0) ? [externalIP stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"Lookup Failed";
            
            if (out) {
                [out deleteCharactersInRange:NSMakeRange(fetchMark, [out length] - fetchMark)];
                xinfo_emit(out, " └─ %-15s: %s\n", "External IP", [extIPString UTF8String]);
            } else {
                printf(" └─ %-15s: %s          \n", "External IP", [extIPString UTF8String]);
            }
        } else {
            xinfo_emit(out, " └─ %-15s: N/A (Non-Primary)\n", "Gateway/Ext");
        }
    }

    // 4. Clean up CoreFoundation objects now that we are done printing
    if (globalIPv4) CFRelease(globalIPv4);
    if (globalDNS) CFRelease(globalDNS);
}

void printNetworkStats(void) {
    printNetworkStats_to(nil, NULL, NULL);
}

// ---------------------------------------------------------------------------
// Helpers for Native IOKit Right-Column Collectors (USB, BATTERY, SYSTEM)
// ---------------------------------------------------------------------------
static mach_port_t xinfo_main_port(void) {
    mach_port_t mainPort = MACH_PORT_NULL;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    IOMainPort(MACH_PORT_NULL, &mainPort);
#pragma clang diagnostic pop
    return mainPort;
}

static NSString *xinfo_cf_to_string(CFTypeRef ref) {
    if (!ref) return nil;
    CFTypeID tid = CFGetTypeID(ref);
    if (tid == CFStringGetTypeID()) {
        return [NSString stringWithString:(__bridge NSString *)ref];
    }
    if (tid == CFDataGetTypeID()) {
        CFDataRef data = (CFDataRef)ref;
        CFIndex len = CFDataGetLength(data);
        const UInt8 *bytes = CFDataGetBytePtr(data);
        if (len <= 0 || !bytes) return nil;
        // DeviceTree often stores C-strings (single or NUL-separated string arrays) as CFData
        NSMutableString *acc = [NSMutableString string];
        CFIndex start = 0;
        while (start < len) {
            CFIndex end = start;
            while (end < len && bytes[end] != 0) end++;
            if (end > start) {
                BOOL printable = YES;
                for (CFIndex i = start; i < end; i++) {
                    if (bytes[i] < 0x20 || bytes[i] >= 0x7f) { printable = NO; break; }
                }
                if (printable) {
                    NSString *part = [[NSString alloc] initWithBytes:bytes + start
                                                              length:(NSUInteger)(end - start)
                                                            encoding:NSUTF8StringEncoding];
                    if (part && [part length] > 0) {
                        if ([acc length] > 0) [acc appendString:@", "];
                        [acc appendString:part];
                    }
                    [part release];
                }
            }
            start = end + 1;
        }
        return [acc length] > 0 ? acc : nil;
    }
    return nil;
}

static BOOL xinfo_cf_to_int64(CFTypeRef ref, int64_t *outVal) {
    if (!ref || !outVal) return NO;
    CFTypeID tid = CFGetTypeID(ref);
    if (tid == CFNumberGetTypeID()) {
        return CFNumberGetValue((CFNumberRef)ref, kCFNumberSInt64Type, outVal);
    }
    if (tid == CFBooleanGetTypeID()) {
        *outVal = CFBooleanGetValue((CFBooleanRef)ref) ? 1 : 0;
        return YES;
    }
    if (tid == CFDataGetTypeID()) {
        CFDataRef data = (CFDataRef)ref;
        CFIndex len = CFDataGetLength(data);
        const UInt8 *bytes = CFDataGetBytePtr(data);
        if (len == 4 && bytes) {
            uint32_t v = 0;
            memcpy(&v, bytes, 4);
            *outVal = (int64_t)OSSwapLittleToHostInt32(v);
            return YES;
        }
        if (len == 8 && bytes) {
            uint64_t v = 0;
            memcpy(&v, bytes, 8);
            *outVal = (int64_t)OSSwapLittleToHostInt64(v);
            return YES;
        }
    }
    return NO;
}

static void xinfo_fmt_size(uint64_t bytes, char *buf, size_t len) {
    if (bytes >= (1024ULL * 1024ULL * 1024ULL)) {
        snprintf(buf, len, "%.2f GB", (double)bytes / (1024.0 * 1024.0 * 1024.0));
    } else if (bytes >= (1024ULL * 1024ULL)) {
        snprintf(buf, len, "%.2f MB", (double)bytes / (1024.0 * 1024.0));
    } else {
        snprintf(buf, len, "%.1f KB", (double)bytes / 1024.0);
    }
}

static void xinfo_append_bar(NSMutableString *out, double pct, int width, const char *clr) {
    if (pct < 0.0) pct = 0.0;
    if (pct > 100.0) pct = 100.0;
    int filled = (int)((pct / 100.0) * width + 0.5);
    if (filled > width) filled = width;
    if (clr && clr[0]) xinfo_emit(out, "%s", clr);
    for (int i = 0; i < filled; i++) xinfo_emit(out, "█");
    xinfo_emit(out, "\x1b[38;5;240m");
    for (int i = filled; i < width; i++) xinfo_emit(out, "░");
    xinfo_emit(out, "\x1b[0m");
}

static BOOL xinfo_is_trivial_serial(NSString *sn) {
    if (!sn || [sn length] == 0) return YES;
    for (NSUInteger i = 0; i < [sn length]; i++) {
        unichar ch = [sn characterAtIndex:i];
        if (ch != '0' && ch != ' ') return NO;
    }
    return YES;
}

static const char *xinfo_usb_speed_str(uint64_t linkBps, int64_t usbSpeedCode) {
    if (linkBps >= 20000000000ULL) return "20 Gbps";
    if (linkBps >= 10000000000ULL) return "10 Gbps";
    if (linkBps >= 5000000000ULL)  return "5 Gbps";
    if (linkBps >= 480000000ULL)   return "480 Mbps";
    if (linkBps >= 12000000ULL)    return "12 Mbps";
    if (linkBps >= 1500000ULL)     return "1.5 Mbps";
    switch (usbSpeedCode) {
        case 5: return "10 Gbps";
        case 4: return "5 Gbps";
        case 3: return "480 Mbps";
        case 1: return "12 Mbps";
        case 0: return "1.5 Mbps";
        default: return "Active";
    }
}

// --- 6. USB Connected Devices (Native IOKit IOUSBHostDevice) ---
void printUSBStats_to(NSMutableString *out) {
    // 60 visual columns (cyan header)
    xinfo_emit(out, "\n\x1b[48;5;45m\x1b[1m\x1b[30m ⏏️ USB                                                     \x1b[0m\n");

    mach_port_t mainPort = xinfo_main_port();
    CFMutableDictionaryRef match = IOServiceMatching("IOUSBHostDevice");
    if (!match) {
        xinfo_emit(out, "Unable to query IOUSBHostDevice.\n");
        return;
    }

    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(mainPort, match, &it) != KERN_SUCCESS || it == 0) {
        xinfo_emit(out, "No active USB host devices detected.\n");
        return;
    }

    NSMutableArray *devices = [NSMutableArray array];
    io_registry_entry_t dev = 0;
    while ((dev = IOIteratorNext(it)) != 0) {
        CFMutableDictionaryRef props = NULL;
        if (IORegistryEntryCreateCFProperties(dev, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) {
            NSString *prod = xinfo_cf_to_string(CFDictionaryGetValue(props, CFSTR("USB Product Name")));
            if (!prod) prod = xinfo_cf_to_string(CFDictionaryGetValue(props, CFSTR("kUSBProductString")));
            if (!prod) {
                io_name_t nbuf;
                if (IORegistryEntryGetName(dev, nbuf) == KERN_SUCCESS) {
                    NSString *raw = [NSString stringWithUTF8String:nbuf];
                    NSRange at = [raw rangeOfString:@"@"];
                    prod = (at.location != NSNotFound) ? [raw substringToIndex:at.location] : raw;
                } else {
                    prod = @"USB Device";
                }
            }

            NSString *vendor = xinfo_cf_to_string(CFDictionaryGetValue(props, CFSTR("USB Vendor Name")));
            if (!vendor) vendor = xinfo_cf_to_string(CFDictionaryGetValue(props, CFSTR("kUSBVendorString")));
            if (!vendor) vendor = @"Unknown Vendor";

            NSString *serial = xinfo_cf_to_string(CFDictionaryGetValue(props, CFSTR("USB Serial Number")));
            if (!serial) serial = xinfo_cf_to_string(CFDictionaryGetValue(props, CFSTR("kUSBSerialNumberString")));

            int64_t vid = 0, pid = 0, loc = 0, devClass = 0, linkBps = 0, usbSpd = -1, pwrMa = 0;
            xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("idVendor")), &vid);
            xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("idProduct")), &pid);
            xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("locationID")), &loc);
            xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("bDeviceClass")), &devClass);
            xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("UsbLinkSpeed")), &linkBps);
            xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("USBSpeed")), &usbSpd);
            xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("UsbPowerSinkAllocation")), &pwrMa);

            if (vid != 0 || pid != 0) {
                [devices addObject:@{
                    @"prod": prod,
                    @"vendor": vendor,
                    @"serial": serial ? serial : @"",
                    @"vid": @((unsigned int)(vid & 0xFFFF)),
                    @"pid": @((unsigned int)(pid & 0xFFFF)),
                    @"loc": @((uint32_t)loc),
                    @"isHub": @(devClass == 9),
                    @"speed": [NSString stringWithUTF8String:xinfo_usb_speed_str((uint64_t)(linkBps > 0 ? linkBps : 0), usbSpd)],
                    @"power": @(pwrMa > 0 ? pwrMa : 0),
                }];
            }
            CFRelease(props);
        }
        IOObjectRelease(dev);
    }
    IOObjectRelease(it);

    if ([devices count] == 0) {
        xinfo_emit(out, "No connected external USB devices.\n");
        return;
    }

    [devices sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        uint32_t la = [a[@"loc"] unsignedIntValue];
        uint32_t lb = [b[@"loc"] unsignedIntValue];
        if (la < lb) return NSOrderedAscending;
        if (la > lb) return NSOrderedDescending;
        return [a[@"prod"] compare:b[@"prod"]];
    }];

    int hubs = 0, periphs = 0;
    for (NSDictionary *d in devices) {
        if ([d[@"isHub"] boolValue]) hubs++; else periphs++;
    }
    xinfo_emit(out, "%-20s: %d active (%d peripherals, %d hubs)\n",
               "USB Topology", (int)[devices count], periphs, hubs);

    for (NSDictionary *d in devices) {
        BOOL isHub = [d[@"isHub"] boolValue];
        NSString *prod = d[@"prod"];
        NSString *vendor = d[@"vendor"];
        NSString *serial = d[@"serial"];
        NSString *speed = d[@"speed"];
        unsigned int vid = [d[@"vid"] unsignedIntValue];
        unsigned int pid = [d[@"pid"] unsignedIntValue];
        uint32_t loc = [d[@"loc"] unsignedIntValue];
        long long pwr = [d[@"power"] longLongValue];

        xinfo_emit(out, "\n %s%s\x1b[0m \x1b[38;5;245m(%s · %s)\x1b[0m\n",
                   isHub ? "\x1b[38;5;248m" : "\x1b[1;36m",
                   [prod UTF8String],
                   isHub ? "Hub" : "Device",
                   [speed UTF8String]);
        xinfo_emit(out, " ├─ %-15s: %s (0x%04X:0x%04X)\n",
                   "Vendor / ID", [vendor UTF8String], vid, pid);

        NSMutableString *meta = [NSMutableString stringWithFormat:@"@0x%08X", loc];
        if (pwr > 0) [meta appendFormat:@"  |  %lld mA", pwr];
        if (!xinfo_is_trivial_serial(serial)) [meta appendFormat:@"  |  SN:%@", serial];
        xinfo_emit(out, " └─ %-15s: %s\n", "Port / Meta", [meta UTF8String]);
    }
}

void printUSBStats(void) {
    printUSBStats_to(nil);
}

// --- 7. Battery & Power Delivery (Native IOKit AppleSmartBattery) ---
void printBatteryStats_to(NSMutableString *out) {
    // 60 visual columns (emerald green header)
    xinfo_emit(out, "\n\x1b[48;5;78m\x1b[1m\x1b[30m 🔋 BATTERY                                                  \x1b[0m\n");

    mach_port_t mainPort = xinfo_main_port();
    CFMutableDictionaryRef match = IOServiceMatching("AppleSmartBattery");
    if (!match) {
        xinfo_emit(out, "Unable to query AppleSmartBattery.\n");
        return;
    }

    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(mainPort, match, &it) != KERN_SUCCESS || it == 0) {
        xinfo_emit(out, "No internal battery detected.\n");
        return;
    }

    io_registry_entry_t bat = IOIteratorNext(it);
    if (!bat) {
        xinfo_emit(out, "No internal battery detected.\n");
        IOObjectRelease(it);
        return;
    }

    CFMutableDictionaryRef props = NULL;
    if (IORegistryEntryCreateCFProperties(bat, &props, kCFAllocatorDefault, 0) != KERN_SUCCESS || !props) {
        xinfo_emit(out, "Failed to read AppleSmartBattery properties.\n");
        IOObjectRelease(bat);
        IOObjectRelease(it);
        return;
    }

    int64_t curPct = 0, rawCur = 0, rawMax = 0, nomCap = 0, designCap = 0;
    int64_t cycles = 0, voltageMv = 0, rawVoltMv = 0, amperageMa = 0, instAmpMa = 0;
    int64_t tempRaw = 0, vtempRaw = 0, tte = 65535, ttf = 65535;
    int64_t extConn = 0, chgCapable = 0, isChg = 0, fullChg = 0;

    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("CurrentCapacity")), &curPct);
    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("AppleRawCurrentCapacity")), &rawCur);
    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("AppleRawMaxCapacity")), &rawMax);
    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("NominalChargeCapacity")), &nomCap);
    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("DesignCapacity")), &designCap);
    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("CycleCount")), &cycles);
    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("Voltage")), &voltageMv);
    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("AppleRawBatteryVoltage")), &rawVoltMv);
    if (rawVoltMv > 0) voltageMv = rawVoltMv;
    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("Amperage")), &amperageMa);
    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("InstantAmperage")), &instAmpMa);
    int64_t activeMa = (instAmpMa != 0) ? instAmpMa : amperageMa;
    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("Temperature")), &tempRaw);
    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("VirtualTemperature")), &vtempRaw);
    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("AvgTimeToEmpty")), &tte);
    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("AvgTimeToFull")), &ttf);
    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("ExternalConnected")), &extConn);
    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("ExternalChargeCapable")), &chgCapable);
    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("IsCharging")), &isChg);
    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("FullyCharged")), &fullChg);

    const char *stateStr = "Discharging";
    if (isChg) stateStr = "Charging";
    else if (fullChg && extConn) stateStr = "AC Connected (Full)";
    else if (extConn) stateStr = "AC Connected (On Hold)";

    if (isChg && ttf > 0 && ttf < 65535) {
        xinfo_emit(out, "%-20s: %lldh %02lldm to full\n", "Time Remaining", (long long)(ttf / 60), (long long)(ttf % 60));
    } else if (!extConn && tte > 0 && tte < 65535) {
        xinfo_emit(out, "%-20s: %lldh %02lldm to empty\n", "Time Remaining", (long long)(tte / 60), (long long)(tte % 60));
    } else {
        xinfo_emit(out, "%-20s: AC %s (%s)\n", "Power Source",
                   extConn ? "External Attached" : "On Battery",
                   chgCapable ? "Charge Capable" : "Non-Charging");
    }

    xinfo_emit(out, "%-20s: %lld mAh now | %lld mAh nominal\n",
               "Raw Capacity", (long long)rawCur, (long long)(nomCap > 0 ? nomCap : rawMax));

    double volts = (double)voltageMv / 1000.0;
    double watts = (volts * (double)activeMa) / 1000.0;
    xinfo_emit(out, "%-20s: %.3f V  |  %+lld mA  |  %+.2f W\n",
               "Electricals", volts, (long long)activeMa, watts);

    const char *chgClr = (curPct >= 50) ? "\x1b[38;5;45m" : (curPct >= 20 ? "\x1b[38;5;220m" : "\x1b[38;5;203m");
    xinfo_emit(out, "%-20s: ", "Charge Level");
    xinfo_append_bar(out, (double)curPct, 14, chgClr);
    xinfo_emit(out, " %lld%% (%s)\n", (long long)curPct, stateStr);

    if (designCap > 0 && rawMax > 0) {
        double healthPct = (100.0 * (double)rawMax) / (double)designCap;
        const char *hClr = (healthPct >= 80.0) ? "\x1b[38;5;117m" : (healthPct >= 65.0 ? "\x1b[38;5;220m" : "\x1b[38;5;203m");
        xinfo_emit(out, "%-20s: ", "Battery Health");
        xinfo_append_bar(out, healthPct, 14, hClr);
        xinfo_emit(out, " %.1f%% (%lld / %lld mAh)\n", healthPct, (long long)rawMax, (long long)designCap);
    }

    if (tempRaw > 0) {
        double c = (double)tempRaw / 100.0;
        double f = c * 9.0 / 5.0 + 32.0;
        if (vtempRaw > 0) {
            xinfo_emit(out, "%-20s: %.1f°C (%.1f°F)  |  Virtual: %.1f°C\n",
                       "Temperature", c, f, (double)vtempRaw / 100.0);
        } else {
            xinfo_emit(out, "%-20s: %.1f°C (%.1f°F)\n", "Temperature", c, f);
        }
    }

    // BatteryData sub-dictionary (Cell voltages + gauge SoC + Lifetime min/max)
    CFDictionaryRef bdata = CFDictionaryGetValue(props, CFSTR("BatteryData"));
    if (bdata && CFGetTypeID(bdata) == CFDictionaryGetTypeID()) {
        int64_t gaugeSoc = -1;
        xinfo_cf_to_int64(CFDictionaryGetValue(bdata, CFSTR("StateOfCharge")), &gaugeSoc);

        CFArrayRef cells = CFDictionaryGetValue(bdata, CFSTR("CellVoltage"));
        if (cells && CFGetTypeID(cells) == CFArrayGetTypeID() && CFArrayGetCount(cells) > 0) {
            CFIndex n = CFArrayGetCount(cells);
            NSMutableString *cStr = [NSMutableString string];
            int64_t cMin = INT64_MAX, cMax = INT64_MIN;
            for (CFIndex i = 0; i < n; i++) {
                int64_t mv = 0;
                if (xinfo_cf_to_int64(CFArrayGetValueAtIndex(cells, i), &mv) && mv > 0) {
                    if (mv < cMin) cMin = mv;
                    if (mv > cMax) cMax = mv;
                    if ([cStr length] > 0) [cStr appendString:@" / "];
                    [cStr appendFormat:@"%.3fV", (double)mv / 1000.0];
                }
            }
            if ([cStr length] > 0) {
                xinfo_emit(out, "%-20s: %s (Δ%lld mV)\n", "Cell Voltages",
                           [cStr UTF8String], (long long)(cMax - cMin));
            }
        }

        CFDictionaryRef life = CFDictionaryGetValue(bdata, CFSTR("LifetimeData"));
        int64_t opMins = 0, minV = 0, maxV = 0, minT = 0, maxT = 0, qmaxCyc = 0;
        if (life && CFGetTypeID(life) == CFDictionaryGetTypeID()) {
            xinfo_cf_to_int64(CFDictionaryGetValue(life, CFSTR("TotalOperatingTime")), &opMins);
            xinfo_cf_to_int64(CFDictionaryGetValue(life, CFSTR("MinimumPackVoltage")), &minV);
            xinfo_cf_to_int64(CFDictionaryGetValue(life, CFSTR("MaximumPackVoltage")), &maxV);
            xinfo_cf_to_int64(CFDictionaryGetValue(life, CFSTR("MinimumTemperature")), &minT);
            xinfo_cf_to_int64(CFDictionaryGetValue(life, CFSTR("MaximumTemperature")), &maxT);
            xinfo_cf_to_int64(CFDictionaryGetValue(life, CFSTR("CycleCountLastQmax")), &qmaxCyc);
        }
        xinfo_emit(out, "%-20s: %lld cycles%s%s\n",
                   "Cycles & Gauge", (long long)cycles,
                   (qmaxCyc > 0 ? [[NSString stringWithFormat:@" (Qmax @%lld)", (long long)qmaxCyc] UTF8String] : ""),
                   (gaugeSoc >= 0 ? [[NSString stringWithFormat:@"  |  HW SoC: %lld%%", (long long)gaugeSoc] UTF8String] : ""));

        if (opMins > 0 || maxV > 0) {
            xinfo_emit(out, "%-20s: %.1fh op | %.2f–%.2fV | %lld–%lld°C\n",
                       "Lifetime Range", (double)opMins / 60.0,
                       (double)minV / 1000.0, (double)maxV / 1000.0,
                       (long long)minT, (long long)maxT);
        }
    } else {
        xinfo_emit(out, "%-20s: %lld cycles\n", "Cycle Count", (long long)cycles);
    }

    NSString *devName = xinfo_cf_to_string(CFDictionaryGetValue(props, CFSTR("DeviceName")));
    NSString *batSn = xinfo_cf_to_string(CFDictionaryGetValue(props, CFSTR("Serial")));
    if (devName || batSn) {
        xinfo_emit(out, "%-20s: %s  |  SN: %s\n", "Gauge IC / Serial",
                   devName ? [devName UTF8String] : "SmartBattery",
                   batSn ? [batSn UTF8String] : "Unknown");
    }

    // Charger / USB-C Adapter Details
    CFArrayRef adapters = CFDictionaryGetValue(props, CFSTR("AppleRawAdapterDetails"));
    if (adapters && CFGetTypeID(adapters) == CFArrayGetTypeID() && CFArrayGetCount(adapters) > 0) {
        CFDictionaryRef ad = CFArrayGetValueAtIndex(adapters, 0);
        if (ad && CFGetTypeID(ad) == CFDictionaryGetTypeID()) {
            NSString *adName = xinfo_cf_to_string(CFDictionaryGetValue(ad, CFSTR("Name")));
            NSString *adMfg = xinfo_cf_to_string(CFDictionaryGetValue(ad, CFSTR("Manufacturer")));
            NSString *adFw = xinfo_cf_to_string(CFDictionaryGetValue(ad, CFSTR("FwVersion")));
            NSString *adSn = xinfo_cf_to_string(CFDictionaryGetValue(ad, CFSTR("SerialString")));
            int64_t adW = 0, adV = 0, adI = 0, pdIdx = -1;
            xinfo_cf_to_int64(CFDictionaryGetValue(ad, CFSTR("Watts")), &adW);
            xinfo_cf_to_int64(CFDictionaryGetValue(ad, CFSTR("AdapterVoltage")), &adV);
            xinfo_cf_to_int64(CFDictionaryGetValue(ad, CFSTR("Current")), &adI);
            xinfo_cf_to_int64(CFDictionaryGetValue(ad, CFSTR("UsbHvcHvcIndex")), &pdIdx);

            xinfo_emit(out, "\n Adapter: %s (%s)\n",
                       adName ? [adName UTF8String] : "USB-C Power Adapter",
                       adMfg ? [adMfg UTF8String] : "Apple");
            xinfo_emit(out, " ├─ %-15s: %lldW negotiated @ %.1fV / %.2fA (PD #%lld)\n",
                       "Negotiated", (long long)adW, (double)adV / 1000.0, (double)adI / 1000.0,
                       (long long)(pdIdx >= 0 ? pdIdx : 0));
            if (adFw || adSn) {
                xinfo_emit(out, " └─ %-15s: FW %s  |  SN: %s\n", "Firmware / SN",
                           adFw ? [adFw UTF8String] : "-",
                           adSn ? [adSn UTF8String] : "-");
            }
        }
    }

    // Active downstream USB-C Power Out ports only
    CFArrayRef pout = CFDictionaryGetValue(props, CFSTR("PowerOutDetails"));
    if (pout && CFGetTypeID(pout) == CFArrayGetTypeID()) {
        NSMutableArray *activePorts = [NSMutableArray array];
        CFIndex n = CFArrayGetCount(pout);
        for (CFIndex i = 0; i < n; i++) {
            CFDictionaryRef p = CFArrayGetValueAtIndex(pout, i);
            if (!p || CFGetTypeID(p) != CFDictionaryGetTypeID()) continue;
            int64_t idx = i, mW = 0, cur = 0, av = 0;
            xinfo_cf_to_int64(CFDictionaryGetValue(p, CFSTR("PortIndex")), &idx);
            xinfo_cf_to_int64(CFDictionaryGetValue(p, CFSTR("Watts")), &mW);
            xinfo_cf_to_int64(CFDictionaryGetValue(p, CFSTR("Current")), &cur);
            xinfo_cf_to_int64(CFDictionaryGetValue(p, CFSTR("AdapterVoltage")), &av);
            if (mW > 0 || cur > 0) {
                [activePorts addObject:[NSString stringWithFormat:@"P%lld: %.2fW (%.1fV/%lldmA)",
                                        (long long)idx, (double)mW / 1000.0, (double)av / 1000.0,
                                        (long long)cur]];
            }
        }
        if ([activePorts count] > 0) {
            xinfo_emit(out, "%-20s: %s\n", "USB-C Power Out", [[activePorts componentsJoinedByString:@"; "] UTF8String]);
        }
    }

    CFRelease(props);
    IOObjectRelease(bat);
    IOObjectRelease(it);
}

void printBatteryStats(void) {
    printBatteryStats_to(nil);
}

typedef struct {
    int regionId;
    uint64_t baseAddr;
    uint64_t sizeBytes;
    char label[48];
} CarveoutRegion;

static int cmp_carveout_desc(const void *a, const void *b) {
    const CarveoutRegion *ra = (const CarveoutRegion *)a;
    const CarveoutRegion *rb = (const CarveoutRegion *)b;
    if (ra->sizeBytes < rb->sizeBytes) return 1;
    if (ra->sizeBytes > rb->sizeBytes) return -1;
    return ra->regionId - rb->regionId;
}

typedef struct {
    int cpuId;
    int clusterId;
    char clusterType;
    char arch[24];
    char state[16];
    uint64_t l2Bytes;
    uint64_t clockHz;
} DTCpuCore;

static int cmp_dtcpu_asc(const void *a, const void *b) {
    return ((const DTCpuCore *)a)->cpuId - ((const DTCpuCore *)b)->cpuId;
}

static void xinfo_fmt_freq(uint64_t hz, char *buf, size_t len) {
    if (hz >= 1000000000ULL) {
        snprintf(buf, len, "%.1fGHz", (double)hz / 1e9);
    } else if (hz >= 1000000ULL) {
        snprintf(buf, len, "%.1fMHz", (double)hz / 1e6);
    } else if (hz >= 1000ULL) {
        snprintf(buf, len, "%.1fKHz", (double)hz / 1e3);
    } else {
        snprintf(buf, len, "%.1fhȥ", (double)hz);
    }
}

static BOOL xinfo_pmgr_freq_range(CFDictionaryRef props, CFStringRef key, uint64_t *minHz, uint64_t *maxHz) {
    if (!props || !key) return NO;
    CFTypeRef ref = CFDictionaryGetValue(props, key);
    if (!ref || CFGetTypeID(ref) != CFDataGetTypeID()) return NO;
    CFDataRef d = (CFDataRef)ref;
    CFIndex len = CFDataGetLength(d);
    const UInt8 *bytes = CFDataGetBytePtr(d);
    if (!bytes || len < 8) return NO;

    uint64_t lo = UINT64_MAX, hi = 0;
    for (CFIndex off = 0; off + 8 <= len; off += 8) {
        uint32_t rawFreq = 0;
        memcpy(&rawFreq, bytes + off, 4);
        uint32_t f = OSSwapLittleToHostInt32(rawFreq);
        if (f > 0) {
            if (f < lo) lo = f;
            if (f > hi) hi = f;
        }
    }
    if (hi == 0) return NO;
    if (minHz) *minHz = lo;
    if (maxHz) *maxHz = hi;
    return YES;
}

static NSString *xinfo_extract_ascii_items(CFTypeRef ref, int maxItems) {
    if (!ref || CFGetTypeID(ref) != CFDataGetTypeID()) return nil;
    CFDataRef d = (CFDataRef)ref;
    CFIndex len = CFDataGetLength(d);
    const UInt8 *b = CFDataGetBytePtr(d);
    if (!b || len <= 0) return nil;

    NSMutableArray *items = [NSMutableArray array];
    CFIndex i = 0;
    while (i < len && (int)[items count] < maxItems) {
        while (i < len && (b[i] < 0x20 || b[i] > 0x7E)) i++;
        CFIndex s = i;
        while (i < len && ((b[i] >= 0x20 && b[i] <= 0x7E) || (i + 2 < len && b[i] == 0xE2 && b[i+1] == 0x80 && b[i+2] == 0x99))) {
            if (b[i] == 0xE2) i += 3; else i++;
        }
        if (i - s >= 5) {
            NSString *tok = [[NSString alloc] initWithBytes:b + s length:(NSUInteger)(i - s) encoding:NSUTF8StringEncoding];
            if (tok) {
                NSString *trim = [tok stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                if ([trim length] >= 5 && [trim rangeOfCharacterFromSet:[NSCharacterSet letterCharacterSet]].location != NSNotFound) {
                    if (![items containsObject:trim]) [items addObject:trim];
                }
                [tok release];
            }
        }
        i++;
    }
    return [items count] > 0 ? [items componentsJoinedByString:@", "] : nil;
}

static void xinfo_build_core_spark(int coreIdx, double loadHintPct, char *out, size_t outSz) {
    static const char *const glyphs[7] = { "⣀", "⡠", "⠔", "⠊", "⠑", "⢄", "⠉" };
    int pos = 0;
    bool haveLive = (coreIdx >= 0 && coreIdx < g_xinfo_core_count && g_xinfo_core_sample_count > 0);
    int n = XINFO_CORE_SAMPLES;
    for (int i = 0; i < n && pos < (int)outSz - 5; i++) {
        double v = 0.0;
        if (haveLive) {
            int si = (i < g_xinfo_core_sample_count) ? i : (g_xinfo_core_sample_count - 1);
            v = g_xinfo_core_samples[coreIdx][si];
        } else {
            v = loadHintPct;
        }
        int level = 0;
        if (v >= 75.0) level = 6;
        else if (v >= 55.0) level = 4;
        else if (v >= 35.0) level = 3;
        else if (v >= 18.0) level = 2;
        else if (v >= 5.0)  level = 1;
        else level = 0;
        int w = snprintf(out + pos, outSz - (size_t)pos, "%s", glyphs[level]);
        if (w > 0) pos += w;
    }
    out[pos] = '\0';
}

// --- 8. System, Firmware & DeviceTree Summary (Native IOKit IODeviceTree) ---
void printSystemStats_to(NSMutableString *out) {
    // 60 visual columns (white header)
    xinfo_emit(out, "\n\x1b[48;5;255m\x1b[1m\x1b[30m 💻 SYSTEM                                                   \x1b[0m\n");

    mach_port_t mainPort = xinfo_main_port();
    io_registry_entry_t root = IORegistryGetRootEntry(mainPort);
    io_registry_entry_t dt = IORegistryEntryFromPath(mainPort, "IODeviceTree:/");
    io_registry_entry_t prod = IORegistryEntryFromPath(mainPort, "IODeviceTree:/product");
    io_registry_entry_t chosen = IORegistryEntryFromPath(mainPort, "IODeviceTree:/chosen");
    io_registry_entry_t carve = IORegistryEntryFromPath(mainPort, "IODeviceTree:/chosen/carveout-memory-map");
    io_registry_entry_t cpus = IORegistryEntryFromPath(mainPort, "IODeviceTree:/cpus");
    io_registry_entry_t options = IORegistryEntryFromPath(mainPort, "IODeviceTree:/options");
    io_registry_entry_t iboot = IORegistryEntryFromPath(mainPort, "IODeviceTree:/chosen/iBoot");
    io_registry_entry_t pmgr = IORegistryEntryFromPath(mainPort, "IODeviceTree:/arm-io/pmgr");
    io_registry_entry_t defaults = IORegistryEntryFromPath(mainPort, "IODeviceTree:/defaults");

    // Try alternate path if device-tree is nested one level down on newer Darwin trees
    if (!dt) dt = IORegistryEntryFromPath(mainPort, "IODeviceTree:/device-tree");
    if (!prod) prod = IORegistryEntryFromPath(mainPort, "IODeviceTree:/device-tree/product");
    if (!chosen) chosen = IORegistryEntryFromPath(mainPort, "IODeviceTree:/device-tree/chosen");
    if (!carve) carve = IORegistryEntryFromPath(mainPort, "IODeviceTree:/device-tree/chosen/carveout-memory-map");
    if (!cpus) cpus = IORegistryEntryFromPath(mainPort, "IODeviceTree:/device-tree/cpus");
    if (!options) options = IORegistryEntryFromPath(mainPort, "IODeviceTree:/device-tree/options");
    if (!iboot) iboot = IORegistryEntryFromPath(mainPort, "IODeviceTree:/device-tree/chosen/iBoot");
    if (!pmgr) pmgr = IORegistryEntryFromPath(mainPort, "IODeviceTree:/device-tree/arm-io/pmgr");
    if (!defaults) defaults = IORegistryEntryFromPath(mainPort, "IODeviceTree:/device-tree/defaults");

    CFMutableDictionaryRef rootProps = NULL, dtProps = NULL, prodProps = NULL, chosenProps = NULL;
    CFMutableDictionaryRef cpusProps = NULL, optProps = NULL, ibootProps = NULL, pmgrProps = NULL, defProps = NULL;
    if (root) IORegistryEntryCreateCFProperties(root, &rootProps, kCFAllocatorDefault, 0);
    if (dt) IORegistryEntryCreateCFProperties(dt, &dtProps, kCFAllocatorDefault, 0);
    if (prod) IORegistryEntryCreateCFProperties(prod, &prodProps, kCFAllocatorDefault, 0);
    if (chosen) IORegistryEntryCreateCFProperties(chosen, &chosenProps, kCFAllocatorDefault, 0);
    if (cpus) IORegistryEntryCreateCFProperties(cpus, &cpusProps, kCFAllocatorDefault, 0);
    if (options) IORegistryEntryCreateCFProperties(options, &optProps, kCFAllocatorDefault, 0);
    if (iboot) IORegistryEntryCreateCFProperties(iboot, &ibootProps, kCFAllocatorDefault, 0);
    if (pmgr) IORegistryEntryCreateCFProperties(pmgr, &pmgrProps, kCFAllocatorDefault, 0);
    if (defaults) IORegistryEntryCreateCFProperties(defaults, &defProps, kCFAllocatorDefault, 0);

    NSString *prodDesc = prodProps ? xinfo_cf_to_string(CFDictionaryGetValue(prodProps, CFSTR("product-description"))) : nil;
    if (!prodDesc && prodProps) prodDesc = xinfo_cf_to_string(CFDictionaryGetValue(prodProps, CFSTR("product-name")));
    NSString *modelId = dtProps ? xinfo_cf_to_string(CFDictionaryGetValue(dtProps, CFSTR("model"))) : nil;
    NSString *socName = prodProps ? xinfo_cf_to_string(CFDictionaryGetValue(prodProps, CFSTR("product-soc-name"))) : nil;
    NSString *targetSub = dtProps ? xinfo_cf_to_string(CFDictionaryGetValue(dtProps, CFSTR("target-sub-type"))) : nil;
    NSString *modelNum = dtProps ? xinfo_cf_to_string(CFDictionaryGetValue(dtProps, CFSTR("model-number"))) : nil;
    NSString *regModel = dtProps ? xinfo_cf_to_string(CFDictionaryGetValue(dtProps, CFSTR("regulatory-model-number"))) : nil;
    NSString *serial = dtProps ? xinfo_cf_to_string(CFDictionaryGetValue(dtProps, CFSTR("IOPlatformSerialNumber"))) : nil;
    NSString *uuid = dtProps ? xinfo_cf_to_string(CFDictionaryGetValue(dtProps, CFSTR("IOPlatformUUID"))) : nil;

    xinfo_emit(out, "%-20s: %s%s\n", "Hardware Model",
               prodDesc ? [prodDesc UTF8String] : "Apple Mac",
               modelId ? [[NSString stringWithFormat:@" [%@]", modelId] UTF8String] : "");
    xinfo_emit(out, "%-20s: %s%s\n", "SoC / Board",
               socName ? [socName UTF8String] : "Apple Silicon",
               targetSub ? [[NSString stringWithFormat:@" (%@)", targetSub] UTF8String] : "");
    if (modelNum || regModel) {
        xinfo_emit(out, "%-20s: %s  /  %s\n", "Part / Regulatory",
                   modelNum ? [modelNum UTF8String] : "-",
                   regModel ? [regModel UTF8String] : "-");
    }
    if (serial) xinfo_emit(out, "%-20s: %s\n", "Serial Number", [serial UTF8String]);
    if (uuid)   xinfo_emit(out, "%-20s: %s\n", "Platform UUID", [uuid UTF8String]);

    // Console session from Root IORegistryEntry
    if (rootProps) {
        int64_t locked = 0;
        xinfo_cf_to_int64(CFDictionaryGetValue(rootProps, CFSTR("IOConsoleLocked")), &locked);
        CFArrayRef users = CFDictionaryGetValue(rootProps, CFSTR("IOConsoleUsers"));
        if (users && CFGetTypeID(users) == CFArrayGetTypeID() && CFArrayGetCount(users) > 0) {
            CFDictionaryRef u0 = CFArrayGetValueAtIndex(users, 0);
            if (u0 && CFGetTypeID(u0) == CFDictionaryGetTypeID()) {
                NSString *uname = xinfo_cf_to_string(CFDictionaryGetValue(u0, CFSTR("kCGSSessionUserNameKey")));
                int64_t uid = 0, safeBoot = 0;
                xinfo_cf_to_int64(CFDictionaryGetValue(u0, CFSTR("kCGSSessionUserIDKey")), &uid);
                xinfo_cf_to_int64(CFDictionaryGetValue(u0, CFSTR("kCGSSessionSystemSafeBoot")), &safeBoot);
                xinfo_emit(out, "%-20s: %s (uid %lld) | Lock: %s | SafeBoot: %s\n",
                           "Console Session", uname ? [uname UTF8String] : "-", (long long)uid,
                           locked ? "Yes" : "No", safeBoot ? "Yes" : "No");
            }
        }

        NSString *osBuild = xinfo_cf_to_string(CFDictionaryGetValue(rootProps, CFSTR("OS Build Version")));
        NSString *iokitBuild = xinfo_cf_to_string(CFDictionaryGetValue(rootProps, CFSTR("IOKitBuildVersion")));
        NSString *kernelShort = nil;
        if (iokitBuild) {
            NSRange colon = [iokitBuild rangeOfString:@":"];
            NSRange slash = [iokitBuild rangeOfString:@"/RELEASE_"];
            NSString *ver = (colon.location != NSNotFound) ? [iokitBuild substringToIndex:colon.location] : iokitBuild;
            ver = [ver stringByReplacingOccurrencesOfString:@"Darwin Kernel Version " withString:@"Darwin "];
            if (slash.location != NSNotFound) {
                kernelShort = [NSString stringWithFormat:@"%@ (%@)", ver, [iokitBuild substringFromIndex:slash.location + 1]];
            } else {
                kernelShort = ver;
            }
        }
        xinfo_emit(out, "%-20s: macOS Build %s\n", "OS / Build", osBuild ? [osBuild UTF8String] : "-");
        if (kernelShort) xinfo_emit(out, "%-20s: %s\n", "Kernel Image", [kernelShort UTF8String]);
    }

    // Boot Firmware & DeviceTree Metadata
    NSString *iboot2 = chosenProps ? xinfo_cf_to_string(CFDictionaryGetValue(chosenProps, CFSTR("iboot-stage-two-tag"))) : nil;
    NSString *dtTag = dtProps ? xinfo_cf_to_string(CFDictionaryGetValue(dtProps, CFSTR("device-tree-tag"))) : nil;
    NSString *dtStamp = dtProps ? xinfo_cf_to_string(CFDictionaryGetValue(dtProps, CFSTR("time-stamp"))) : nil;
    if (iboot2)  xinfo_emit(out, "%-20s: %s\n", "iBoot Firmware", [iboot2 UTF8String]);
    if (dtTag)   xinfo_emit(out, "%-20s: %s\n", "DeviceTree Tag", [dtTag UTF8String]);
    if (dtStamp) xinfo_emit(out, "%-20s: %s\n", "Tree Compiled", [dtStamp UTF8String]);

    int64_t secBoot = 0, secDomain = 0, sepLoad = 0, hasVirt = 0, dispScale = 0, nvBanks = 0, nvSz = 0;
    if (chosenProps) {
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("secure-boot")), &secBoot);
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("security-domain")), &secDomain);
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("sepfw-load-at-boot")), &sepLoad);
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("nvram-bank-count")), &nvBanks);
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("nvram-bank-size")), &nvSz);
    }
    NSString *gamut = prodProps ? xinfo_cf_to_string(CFDictionaryGetValue(prodProps, CFSTR("artwork-display-gamut"))) : nil;
    if (prodProps) {
        xinfo_cf_to_int64(CFDictionaryGetValue(prodProps, CFSTR("artwork-scale-factor")), &dispScale);
        xinfo_cf_to_int64(CFDictionaryGetValue(prodProps, CFSTR("has-virtualization")), &hasVirt);
    }
    xinfo_emit(out, "%-20s: %s (Domain %lld) | SEP Boot: %s\n", "Secure Boot",
               secBoot ? "Enabled" : "Disabled", (long long)secDomain, sepLoad ? "Yes" : "No");
    xinfo_emit(out, "%-20s: %s @ %lldx | VMX: %s | NVRAM: %lldx%lldKB\n",
               "Display / Caps", gamut ? [gamut UTF8String] : "-", (long long)(dispScale > 0 ? dispScale : 1),
               hasVirt ? "Supported" : "No", (long long)nvBanks, (long long)(nvSz / 1024));

    // Additional curated DeviceTree:/chosen hardware, memory silicon & trust chain info
    if (chosenProps) {
        int64_t chipId = 0, boardId = 0, chipEpoch = 0, ecid = 0, dramSz = 0, dramBase = 0, dramEcc = 0;
        int64_t apProd = 0, sepProd = 0, apSec = 0, sepSec = 0, ctrr = 0, trusted = 0, nvCur = 0, panicSz = 0;
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("chip-id")), &chipId);
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("board-id")), &boardId);
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("chip-epoch")), &chipEpoch);
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("unique-chip-id")), &ecid);
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("dram-size")), &dramSz);
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("dram-base")), &dramBase);
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("dram-ecc")), &dramEcc);
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("effective-production-status-ap")), &apProd);
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("effective-production-status-sep")), &sepProd);
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("effective-security-mode-ap")), &apSec);
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("effective-security-mode-sep")), &sepSec);
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("kernel-ctrr-to-be-enabled")), &ctrr);
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("system-trusted")), &trusted);
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("nvram-current-bank")), &nvCur);
        xinfo_cf_to_int64(CFDictionaryGetValue(chosenProps, CFSTR("embedded-panic-log-size")), &panicSz);

        NSString *dramVend = xinfo_cf_to_string(CFDictionaryGetValue(chosenProps, CFSTR("dram-vendor")));
        NSString *dramType = xinfo_cf_to_string(CFDictionaryGetValue(chosenProps, CFSTR("dram-type")));
        NSString *bootType = xinfo_cf_to_string(CFDictionaryGetValue(chosenProps, CFSTR("boot-type")));
        NSString *bootUuid = xinfo_cf_to_string(CFDictionaryGetValue(chosenProps, CFSTR("boot-uuid")));
        NSString *rootSnap = xinfo_cf_to_string(CFDictionaryGetValue(chosenProps, CFSTR("root-snapshot-name")));
        NSString *hashMeth = xinfo_cf_to_string(CFDictionaryGetValue(chosenProps, CFSTR("crypto-hash-method")));
        NSString *csPolicy = xinfo_cf_to_string(CFDictionaryGetValue(chosenProps, CFSTR("cs-system-policy")));

        xinfo_emit(out, "%-20s: Chip 0x%llX | Brd 0x%llX | Epoch:%lld | ECID:%016llX\n",
                   "Silicon IDs", (unsigned long long)chipId, (unsigned long long)boardId,
                   (long long)chipEpoch, (unsigned long long)ecid);

        char dszBuf[24] = "-";
        if (dramSz > 0) xinfo_fmt_size((uint64_t)dramSz, dszBuf, sizeof(dszBuf));
        xinfo_emit(out, "%-20s: %s %s %s @0x%llX | ECC:%s\n",
                   "DRAM Silicon",
                   dramVend ? [dramVend UTF8String] : "-",
                   dramType ? [dramType UTF8String] : "-",
                   dszBuf,
                   (unsigned long long)dramBase,
                   dramEcc ? "Yes" : "No");

        if (bootUuid || bootType) {
            xinfo_emit(out, "%-20s: [%s] %s\n", "Boot Vol / Type",
                       bootType ? [bootType UTF8String] : "local",
                       bootUuid ? [bootUuid UTF8String] : "-");
        }
        if (rootSnap) {
            NSString *shortSnap = ([rootSnap length] > 38) ? [[rootSnap substringToIndex:35] stringByAppendingString:@"..."] : rootSnap;
            xinfo_emit(out, "%-20s: %s\n", "Root Snapshot", [shortSnap UTF8String]);
        }
        xinfo_emit(out, "%-20s: AP(%lld/%lld) SEP(%lld/%lld) | CTRR:%s | Trust:%s | %s\n",
                   "Trust / Security",
                   (long long)apProd, (long long)apSec, (long long)sepProd, (long long)sepSec,
                   ctrr ? "Y" : "N", trusted ? "Y" : "N",
                   hashMeth ? [hashMeth UTF8String] : "-");

        // Factory MAC addresses from DeviceTree chosen
        char wifiMac[24] = "-", btMac[24] = "-";
        CFTypeRef wRef = CFDictionaryGetValue(chosenProps, CFSTR("mac-address-wifi0"));
        if (wRef && CFGetTypeID(wRef) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)wRef) == 6) {
            const UInt8 *m = CFDataGetBytePtr((CFDataRef)wRef);
            snprintf(wifiMac, sizeof(wifiMac), "%02x:%02x:%02x:%02x:%02x:%02x", m[0], m[1], m[2], m[3], m[4], m[5]);
        }
        CFTypeRef bRef = CFDictionaryGetValue(chosenProps, CFSTR("mac-address-bluetooth0"));
        if (bRef && CFGetTypeID(bRef) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)bRef) == 6) {
            const UInt8 *m = CFDataGetBytePtr((CFDataRef)bRef);
            snprintf(btMac, sizeof(btMac), "%02x:%02x:%02x:%02x:%02x:%02x", m[0], m[1], m[2], m[3], m[4], m[5]);
        }
        char pBuf[24] = "-";
        if (panicSz > 0) xinfo_fmt_size((uint64_t)panicSz, pBuf, sizeof(pBuf));
        xinfo_emit(out, "%-20s: Bank %lld/%lld | Policy:%s | PanicBuf:%s\n",
                   "NVRAM / Policy", (long long)nvCur, (long long)nvBanks,
                   csPolicy ? [csPolicy UTF8String] : "-", pBuf);
        xinfo_emit(out, "%-20s: WiFi %s | BT %s\n", "Factory MACs", wifiMac, btMac);
    }

    // iBoot stage boot timings in ms (24MHz timebase ticks)
    uint64_t tbHz = 24000000ULL;
    size_t tbSz = sizeof(tbHz);
    sysctlbyname("hw.tbfrequency", &tbHz, &tbSz, NULL, 0);
    if (tbHz == 0) tbHz = 24000000ULL;
    if (ibootProps) {
        int64_t tStart = 0, tKern = 0, tReg = 0;
        xinfo_cf_to_int64(CFDictionaryGetValue(ibootProps, CFSTR("start-time")), &tStart);
        xinfo_cf_to_int64(CFDictionaryGetValue(ibootProps, CFSTR("load-kernel-start")), &tKern);
        xinfo_cf_to_int64(CFDictionaryGetValue(ibootProps, CFSTR("populate-registry-time")), &tReg);
        if (tStart > 0 || tKern > 0 || tReg > 0) {
            double msDiv = (double)tbHz / 1000.0;
            xinfo_emit(out, "%-20s: iBoot %.0fms → Kernel %.0fms → DT %.0fms\n",
                       "Boot Timing", (double)tStart / msDiv, (double)tKern / msDiv, (double)tReg / msDiv);
        }
    }

    // PRAM / VRAM buffers & kernel storage/compressor defaults
    uint64_t pramBytes = 0, vramBytes = 0;
    if (dt) {
        io_iterator_t dtIt = 0;
        if (IORegistryEntryGetChildIterator(dt, "IODeviceTree", &dtIt) == KERN_SUCCESS && dtIt) {
            io_registry_entry_t child = 0;
            while ((child = IOIteratorNext(dtIt)) != 0) {
                CFMutableDictionaryRef chProps = NULL;
                if (IORegistryEntryCreateCFProperties(child, &chProps, kCFAllocatorDefault, 0) == KERN_SUCCESS && chProps) {
                    NSString *dtype = xinfo_cf_to_string(CFDictionaryGetValue(chProps, CFSTR("device_type")));
                    if ([dtype isEqualToString:@"pram"] || [dtype isEqualToString:@"vram"]) {
                        int64_t lenVal = 0;
                        CFArrayRef memArr = CFDictionaryGetValue(chProps, CFSTR("IODeviceMemory"));
                        if (memArr && CFGetTypeID(memArr) == CFArrayGetTypeID() && CFArrayGetCount(memArr) > 0) {
                            CFDictionaryRef m0 = CFArrayGetValueAtIndex(memArr, 0);
                            if (m0 && CFGetTypeID(m0) == CFDictionaryGetTypeID()) {
                                xinfo_cf_to_int64(CFDictionaryGetValue(m0, CFSTR("length")), &lenVal);
                            }
                        }
                        if (lenVal <= 0) {
                            CFTypeRef regRef = CFDictionaryGetValue(chProps, CFSTR("reg"));
                            if (regRef && CFGetTypeID(regRef) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)regRef) >= 16) {
                                uint64_t pair[2] = {0, 0};
                                memcpy(pair, CFDataGetBytePtr((CFDataRef)regRef), 16);
                                lenVal = (int64_t)OSSwapLittleToHostInt64(pair[1]);
                            }
                        }
                        if (lenVal > 0) {
                            if ([dtype isEqualToString:@"vram"]) vramBytes = (uint64_t)lenVal;
                            else pramBytes = (uint64_t)lenVal;
                        }
                    }
                    CFRelease(chProps);
                }
                IOObjectRelease(child);
            }
            IOObjectRelease(dtIt);
        }
    }
    if (vramBytes > 0 || pramBytes > 0) {
        char vb[32], pb[32];
        xinfo_fmt_size(vramBytes, vb, sizeof(vb));
        xinfo_fmt_size(pramBytes, pb, sizeof(pb));
        xinfo_emit(out, "%-20s: VRAM %s  |  PRAM %s\n", "DT Framebuffers",
                   vramBytes > 0 ? vb : "-", pramBytes > 0 ? pb : "-");
    }
    if (defProps) {
        int64_t vmComp = 0, dualNand = 0, trm = 0;
        xinfo_cf_to_int64(CFDictionaryGetValue(defProps, CFSTR("kern.vm_compressor")), &vmComp);
        xinfo_cf_to_int64(CFDictionaryGetValue(defProps, CFSTR("dual-spi-nand")), &dualNand);
        xinfo_cf_to_int64(CFDictionaryGetValue(defProps, CFSTR("trm-enabled")), &trm);
        BOOL hasJournal = (CFDictionaryGetValue(defProps, CFSTR("data-journaling")) != NULL);
        xinfo_emit(out, "%-20s: VMComp v%lld | DualNAND:%s | Journal:%s | TRM:%s\n",
                   "DT Defaults", (long long)vmComp,
                   dualNand ? "Y" : "N", hasJournal ? "Y" : "N", trm ? "Y" : "N");
    }

    // Curated IODTNVRAM options (filter out IDInstallerDataV2 / panicmedic / binary blobs)
    if (optProps) {
        NSString *autoBoot = xinfo_cf_to_string(CFDictionaryGetValue(optProps, CFSTR("auto-boot")));
        NSString *prevLang = xinfo_cf_to_string(CFDictionaryGetValue(optProps, CFSTR("prev-lang:kbd")));
        NSString *otaType  = xinfo_cf_to_string(CFDictionaryGetValue(optProps, CFSTR("ota-updateType")));
        NSString *usbcRes  = xinfo_cf_to_string(CFDictionaryGetValue(optProps, CFSTR("usbcfwflasherResult")));

        CFTypeRef locRef = CFDictionaryGetValue(optProps, CFSTR("LocationServicesEnabled"));
        int locOn = -1;
        if (locRef && CFGetTypeID(locRef) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)locRef) >= 1) {
            locOn = CFDataGetBytePtr((CFDataRef)locRef)[0] ? 1 : 0;
        }
        CFTypeRef volRef = CFDictionaryGetValue(optProps, CFSTR("SystemAudioVolume"));
        NSString *volStr = @"-";
        if (volRef && CFGetTypeID(volRef) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)volRef) >= 1) {
            uint8_t vraw = CFDataGetBytePtr((CFDataRef)volRef)[0];
            if (vraw == 0x80) volStr = @"Muted";
            else volStr = [NSString stringWithFormat:@"%u%%", (unsigned int)(((vraw & 0x7FU) * 100U) / 127U)];
        }

        xinfo_emit(out, "\n NVRAM Options (IODTNVRAM):\n");
        xinfo_emit(out, " ├─ %-15s: auto-boot=%s  lang=%s  OTA=%s\n",
                   "Boot / Locale",
                   autoBoot ? [autoBoot UTF8String] : "-",
                   prevLang ? [prevLang UTF8String] : "-",
                   otaType ? [otaType UTF8String] : "-");
        xinfo_emit(out, " %s %-15s: Location=%s  Vol=%s  USB-C FW=%s\n",
                   "├─",
                   "Policy / FW",
                   locOn < 0 ? "-" : (locOn ? "On" : "Off"),
                   [volStr UTF8String],
                   usbcRes ? [usbcRes UTF8String] : "-");

        NSString *btUhe = xinfo_extract_ascii_items(CFDictionaryGetValue(optProps, CFSTR("BluetoothUHEDevices")), 2);
        if (!btUhe) btUhe = xinfo_extract_ascii_items(CFDictionaryGetValue(optProps, CFSTR("BluetoothInfo")), 2);
        if (btUhe && [btUhe length] > 46) {
            btUhe = [[btUhe substringToIndex:43] stringByAppendingString:@"..."];
        }
        xinfo_emit(out, " └─ %-15s: %s\n", "NVRAM BT Cache",
                   btUhe ? [btUhe UTF8String] : "None");
    }

    // DeviceTree CPU Topology + PMGR DVFS clocks + compact per-core rows
    uint64_t eMinHz = 0, eMaxHz = 0, pMinHz = 0, pMaxHz = 0;
    BOOL haveEDvfs = pmgrProps ? xinfo_pmgr_freq_range(pmgrProps, CFSTR("voltage-states1-sram"), &eMinHz, &eMaxHz) : NO;
    BOOL havePDvfs = pmgrProps ? xinfo_pmgr_freq_range(pmgrProps, CFSTR("voltage-states5-sram"), &pMinHz, &pMaxHz) : NO;

    if (cpus && cpusProps) {
        int64_t maxCpus = 0, clusters = 0, pCnt = 0, eCnt = 0;
        xinfo_cf_to_int64(CFDictionaryGetValue(cpusProps, CFSTR("max_cpus")), &maxCpus);
        xinfo_cf_to_int64(CFDictionaryGetValue(cpusProps, CFSTR("cpu-cluster-count")), &clusters);
        xinfo_cf_to_int64(CFDictionaryGetValue(cpusProps, CFSTR("p-core-count")), &pCnt);
        xinfo_cf_to_int64(CFDictionaryGetValue(cpusProps, CFSTR("e-core-count")), &eCnt);

        xinfo_emit(out, "\n DeviceTree CPUs (%lld max, %lld clusters: %lldE + %lldP):\n",
                   (long long)maxCpus, (long long)clusters, (long long)eCnt, (long long)pCnt);
        if (haveEDvfs || havePDvfs) {
            char eLo[20] = "-", eHi[20] = "-", pLo[20] = "-", pHi[20] = "-";
            if (haveEDvfs) { xinfo_fmt_freq(eMinHz, eLo, sizeof(eLo)); xinfo_fmt_freq(eMaxHz, eHi, sizeof(eHi)); }
            if (havePDvfs) { xinfo_fmt_freq(pMinHz, pLo, sizeof(pLo)); xinfo_fmt_freq(pMaxHz, pHi, sizeof(pHi)); }
            xinfo_emit(out, " DVFS Range        : E %s–%s  |  P %s–%s\n", eLo, eHi, pLo, pHi);
        }

        DTCpuCore coreList[XINFO_MAX_CORES];
        int coreCnt = 0;
        io_iterator_t cpuIt = 0;
        if (IORegistryEntryGetChildIterator(cpus, "IODeviceTree", &cpuIt) == KERN_SUCCESS && cpuIt) {
            io_registry_entry_t cNode = 0;
            while ((cNode = IOIteratorNext(cpuIt)) != 0 && coreCnt < XINFO_MAX_CORES) {
                CFMutableDictionaryRef cProps = NULL;
                if (IORegistryEntryCreateCFProperties(cNode, &cProps, kCFAllocatorDefault, 0) == KERN_SUCCESS && cProps) {
                    NSString *ctype = xinfo_cf_to_string(CFDictionaryGetValue(cProps, CFSTR("device_type")));
                    if ([ctype isEqualToString:@"cpu"]) {
                        DTCpuCore *cc = &coreList[coreCnt];
                        memset(cc, 0, sizeof(*cc));
                        int64_t cid = 0, clid = 0, l2 = 0, clk = 0;
                        xinfo_cf_to_int64(CFDictionaryGetValue(cProps, CFSTR("cpu-id")), &cid);
                        xinfo_cf_to_int64(CFDictionaryGetValue(cProps, CFSTR("cluster-id")), &clid);
                        xinfo_cf_to_int64(CFDictionaryGetValue(cProps, CFSTR("l2-cache-size")), &l2);
                        xinfo_cf_to_int64(CFDictionaryGetValue(cProps, CFSTR("clock-frequency")), &clk);
                        NSString *clType = xinfo_cf_to_string(CFDictionaryGetValue(cProps, CFSTR("cluster-type")));
                        NSString *compat = xinfo_cf_to_string(CFDictionaryGetValue(cProps, CFSTR("compatible")));
                        NSString *st = xinfo_cf_to_string(CFDictionaryGetValue(cProps, CFSTR("state")));

                        cc->cpuId = (int)cid;
                        cc->clusterId = (int)clid;
                        cc->clusterType = (clType && [clType length] > 0) ? [clType UTF8String][0] : '?';
                        cc->l2Bytes = (l2 > 0) ? (uint64_t)l2 : 0;

                        if (cc->clusterType == 'E' && haveEDvfs) cc->clockHz = eMaxHz;
                        else if (cc->clusterType == 'P' && havePDvfs) cc->clockHz = pMaxHz;
                        else if (clk > 0) cc->clockHz = (uint64_t)clk;
                        else cc->clockHz = tbHz;

                        NSString *shortArch = @"-";
                        if (compat) {
                            NSRange comma = [compat rangeOfString:@","];
                            NSRange nextComma = [compat rangeOfString:@"," options:0 range:NSMakeRange(comma.location != NSNotFound ? comma.location + 1 : 0,
                                                       comma.location != NSNotFound ? [compat length] - comma.location - 1 : [compat length])];
                            if (comma.location != NSNotFound) {
                                NSUInteger start = comma.location + 1;
                                NSUInteger end = (nextComma.location != NSNotFound) ? nextComma.location : [compat length];
                                shortArch = [compat substringWithRange:NSMakeRange(start, end - start)];
                            } else {
                                shortArch = compat;
                            }
                        }
                        snprintf(cc->arch, sizeof(cc->arch), "%s", [shortArch UTF8String]);
                        snprintf(cc->state, sizeof(cc->state), "%s", st ? ([st isEqualToString:@"running"] ? "run " : ([st isEqualToString:@"waiting"] ? "wait" : [st UTF8String])) : "-   ");
                        coreCnt++;
                    }
                    CFRelease(cProps);
                }
                IOObjectRelease(cNode);
            }
            IOObjectRelease(cpuIt);
        }

        if (coreCnt > 0) {
            qsort(coreList, (size_t)coreCnt, sizeof(DTCpuCore), cmp_dtcpu_asc);
            for (int i = 0; i < coreCnt; i++) {
                DTCpuCore *cc = &coreList[i];
                char freqBuf[20], l2Buf[20], spark[48];
                xinfo_fmt_freq(cc->clockHz, freqBuf, sizeof(freqBuf));
                if (cc->l2Bytes >= (1024ULL * 1024ULL)) {
                    snprintf(l2Buf, sizeof(l2Buf), "L2:%lluMB", (unsigned long long)(cc->l2Bytes / (1024ULL * 1024ULL)));
                } else {
                    snprintf(l2Buf, sizeof(l2Buf), "L2:%lluKB", (unsigned long long)(cc->l2Bytes / 1024ULL));
                }
                double latestLoad = 0.0;
                if (cc->cpuId >= 0 && cc->cpuId < g_xinfo_core_count && g_xinfo_core_sample_count > 0) {
                    latestLoad = g_xinfo_core_samples[cc->cpuId][g_xinfo_core_sample_count - 1];
                }
                xinfo_build_core_spark(cc->cpuId, latestLoad, spark, sizeof(spark));

                char idStr[12];
                snprintf(idStr, sizeof(idStr), "cpu%d", cc->cpuId);
                const char *typClr = (cc->clusterType == 'P') ? "\x1b[38;5;204m" : "\x1b[38;5;78m";
                const char *stClr  = (strncmp(cc->state, "run", 3) == 0) ? "\x1b[38;5;78m" : "\x1b[38;5;244m";

                // Bold CPU ID is first chars of the line!
                xinfo_emit(out, "\x1b[1;37m%-5s\x1b[0m %s%c\x1b[0m %-9.9s c%d %-6s %-6s %s%-4s\x1b[0m \x1b[38;5;117m%s\x1b[0m %3.0f%%\n",
                           idStr, typClr, cc->clusterType, cc->arch, cc->clusterId,
                           freqBuf, l2Buf, stClr, cc->state, spark, latestLoad);
            }
        }
    }

    // Carveout Memory Map Visualization (decode 16-byte <base, size> pairs, ignore <00> noise)
    if (carve) {
        CFMutableDictionaryRef cProps = NULL;
        if (IORegistryEntryCreateCFProperties(carve, &cProps, kCFAllocatorDefault, 0) == KERN_SUCCESS && cProps) {
            CFIndex count = CFDictionaryGetCount(cProps);
            if (count > 0) {
                const void **keys = (const void **)calloc((size_t)count, sizeof(void *));
                const void **vals = (const void **)calloc((size_t)count, sizeof(void *));
                CarveoutRegion *regs = (CarveoutRegion *)calloc((size_t)count, sizeof(CarveoutRegion));
                int regCount = 0;
                uint64_t totalCarveBytes = 0;

                uint64_t physMem = [[NSProcessInfo processInfo] physicalMemory];
                CarveoutRegion dramSpan = {0};
                bool hasDramSpan = false;

                if (keys && vals && regs) {
                    CFDictionaryGetKeysAndValues(cProps, keys, vals);
                    for (CFIndex i = 0; i < count; i++) {
                        CFTypeRef k = (CFTypeRef)keys[i];
                        CFTypeRef v = (CFTypeRef)vals[i];
                        if (!k || !v || CFGetTypeID(k) != CFStringGetTypeID() || CFGetTypeID(v) != CFDataGetTypeID()) continue;
                        NSString *ks = (__bridge NSString *)k;
                        if (![ks hasPrefix:@"region-id-"]) continue;
                        CFDataRef d = (CFDataRef)v;
                        if (CFDataGetLength(d) != 16) continue;

                        uint64_t pair[2] = {0, 0};
                        memcpy(pair, CFDataGetBytePtr(d), 16);
                        uint64_t base = OSSwapLittleToHostInt64(pair[0]);
                        uint64_t sz = OSSwapLittleToHostInt64(pair[1]);
                        if (sz == 0) continue;

                        int rid = [[ks substringFromIndex:10] intValue];
                        NSString *nameKey = [NSString stringWithFormat:@"region-name-id-%d", rid];
                        NSString *rName = xinfo_cf_to_string(CFDictionaryGetValue(cProps, (__bridge CFStringRef)nameKey));

                        // Exclude the full OS DRAM aperture (>= 50% physical RAM) from hardware carveout sums
                        if (physMem > 0 && sz >= physMem / 2) {
                            hasDramSpan = true;
                            dramSpan.regionId = rid;
                            dramSpan.baseAddr = base;
                            dramSpan.sizeBytes = sz;
                            continue;
                        }

                        regs[regCount].regionId = rid;
                        regs[regCount].baseAddr = base;
                        regs[regCount].sizeBytes = sz;
                        if (rName && [rName length] > 0) {
                            snprintf(regs[regCount].label, sizeof(regs[regCount].label), "#%d (%s)", rid, [rName UTF8String]);
                        } else {
                            snprintf(regs[regCount].label, sizeof(regs[regCount].label), "Region #%d", rid);
                        }
                        regCount++;
                        totalCarveBytes += sz;
                    }
                }

                if (regCount > 0 || hasDramSpan) {
                    if (regCount > 0) qsort(regs, (size_t)regCount, sizeof(CarveoutRegion), cmp_carveout_desc);
                    double carvePct = (physMem > 0 && totalCarveBytes > 0) ? (100.0 * (double)totalCarveBytes / (double)physMem) : 0.0;
                    char totBuf[32], ramBuf[32];
                    xinfo_fmt_size(totalCarveBytes, totBuf, sizeof(totBuf));
                    xinfo_fmt_size(physMem, ramBuf, sizeof(ramBuf));

                    xinfo_emit(out, "\n DeviceTree Memory Carveouts (%d sub-regions):\n", regCount);
                    if (hasDramSpan) {
                        char dBuf[32];
                        xinfo_fmt_size(dramSpan.sizeBytes, dBuf, sizeof(dBuf));
                        xinfo_emit(out, " %-18s: 0x%012llX  (%s, #id %d)\n", "OS DRAM Window",
                                   (unsigned long long)dramSpan.baseAddr, dBuf, dramSpan.regionId);
                    }
                    if (regCount > 0) {
                        xinfo_emit(out, " %-18s: ", "HW/FW Reserved");
                        xinfo_append_bar(out, carvePct, 14, "\x1b[38;5;222m");
                        xinfo_emit(out, " %s / %s (%.1f%%)\n", totBuf, ramBuf, carvePct);

                        int show = regCount < 5 ? regCount : 5;
                        uint64_t maxSingle = regs[0].sizeBytes;
                        for (int i = 0; i < show; i++) {
                            char szBuf[32];
                            xinfo_fmt_size(regs[i].sizeBytes, szBuf, sizeof(szBuf));
                            double relPct = maxSingle > 0 ? (100.0 * (double)regs[i].sizeBytes / (double)maxSingle) : 0.0;
                            xinfo_emit(out, " %s %-15s: 0x%012llX  %-9s ",
                                       (i == show - 1) ? "└─" : "├─",
                                       regs[i].label,
                                       (unsigned long long)regs[i].baseAddr,
                                       szBuf);
                            xinfo_append_bar(out, relPct, 10, "\x1b[38;5;179m");
                            xinfo_emit(out, "\n");
                        }
                    }
                }

                free(keys);
                free(vals);
                free(regs);
            }
            CFRelease(cProps);
        }
    }

    if (rootProps) CFRelease(rootProps);
    if (dtProps) CFRelease(dtProps);
    if (prodProps) CFRelease(prodProps);
    if (chosenProps) CFRelease(chosenProps);
    if (cpusProps) CFRelease(cpusProps);
    if (optProps) CFRelease(optProps);
    if (ibootProps) CFRelease(ibootProps);
    if (pmgrProps) CFRelease(pmgrProps);
    if (defProps) CFRelease(defProps);
    if (root) IOObjectRelease(root);
    if (dt) IOObjectRelease(dt);
    if (prod) IOObjectRelease(prod);
    if (chosen) IOObjectRelease(chosen);
    if (carve) IOObjectRelease(carve);
    if (cpus) IOObjectRelease(cpus);
    if (options) IOObjectRelease(options);
    if (iboot) IOObjectRelease(iboot);
    if (pmgr) IOObjectRelease(pmgr);
    if (defaults) IOObjectRelease(defaults);
}

void printSystemStats(void) {
    printSystemStats_to(nil);
}

// ---------------------------------------------------------------------------
// --- 9. iBoot Early Boot Profiler & Stages (#FE256D Header) ---
// ---------------------------------------------------------------------------
typedef struct {
    char tag[8];
    double startMs;
    double durMs;
} IBootOpenTag;

typedef struct {
    char tag[8];
    double durMs;
    double startMs;
} IBootPhase;

static int cmp_iboot_phase_desc(const void *a, const void *b) {
    const IBootPhase *pa = (const IBootPhase *)a;
    const IBootPhase *pb = (const IBootPhase *)b;
    if (pa->durMs < pb->durMs) return 1;
    if (pa->durMs > pb->durMs) return -1;
    return 0;
}

static void xinfo_extract_breadcrumbs(NSString *raw, NSMutableArray *tags) {
    if (!raw) return;
    NSArray *parts = [raw componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    for (NSString *tok in parts) {
        NSRange lp = [tok rangeOfString:@"("];
        NSRange rp = [tok rangeOfString:@")"];
        if (lp.location != NSNotFound && rp.location != NSNotFound && rp.location > lp.location + 1) {
            NSString *hex = [tok substringWithRange:NSMakeRange(lp.location + 1, rp.location - lp.location - 1)];
            if ([hex length] == 8) {
                char buf[5] = {0};
                BOOL ok = YES;
                for (int i = 0; i < 4; i++) {
                    unsigned int byteVal = 0;
                    if (sscanf([[hex substringWithRange:NSMakeRange((NSUInteger)(i * 2), 2)] UTF8String], "%x", &byteVal) != 1 ||
                        byteVal < 0x20 || byteVal >= 0x7F) {
                        ok = NO; break;
                    }
                    buf[i] = (char)byteVal;
                }
                if (ok) {
                    NSString *t = [NSString stringWithUTF8String:buf];
                    if (t && ![tags containsObject:t]) [tags addObject:t];
                }
            }
        }
    }
}

void printIBootStats_to(NSMutableString *out) {
    // 60 visual columns, 24-bit #FE256D background with bold white text
    xinfo_emit(out, "\n\x1b[48;2;254;37;109m\x1b[1m\x1b[97m 🚀 IBOOT                                                    \x1b[0m\n");

    mach_port_t mainPort = xinfo_main_port();
    io_registry_entry_t chosen = IORegistryEntryFromPath(mainPort, "IODeviceTree:/chosen");
    io_registry_entry_t iboot = IORegistryEntryFromPath(mainPort, "IODeviceTree:/chosen/iBoot");
    if (!chosen) chosen = IORegistryEntryFromPath(mainPort, "IODeviceTree:/device-tree/chosen");
    if (!iboot)  iboot  = IORegistryEntryFromPath(mainPort, "IODeviceTree:/device-tree/chosen/iBoot");

    if (!iboot && !chosen) {
        xinfo_emit(out, "iBoot DeviceTree telemetry unavailable.\n");
        return;
    }

    CFMutableDictionaryRef ibProps = NULL, chProps = NULL;
    if (iboot)  IORegistryEntryCreateCFProperties(iboot, &ibProps, kCFAllocatorDefault, 0);
    if (chosen) IORegistryEntryCreateCFProperties(chosen, &chProps, kCFAllocatorDefault, 0);

    uint64_t tbHz = 24000000ULL;
    size_t tbSz = sizeof(tbHz);
    sysctlbyname("hw.tbfrequency", &tbHz, &tbSz, NULL, 0);
    if (tbHz == 0) tbHz = 24000000ULL;

    NSString *st1Tag = chProps ? xinfo_cf_to_string(CFDictionaryGetValue(chProps, CFSTR("iboot-stage-one-tag"))) : nil;
    NSString *st2Tag = chProps ? xinfo_cf_to_string(CFDictionaryGetValue(chProps, CFSTR("iboot-stage-two-tag"))) : nil;
    int64_t sfrSz = 0, tStart = 0, tDbg = 0, tKern = 0, tReg = 0;
    if (ibProps) {
        xinfo_cf_to_int64(CFDictionaryGetValue(ibProps, CFSTR("sfr-manifest-size")), &sfrSz);
        xinfo_cf_to_int64(CFDictionaryGetValue(ibProps, CFSTR("start-time")), &tStart);
        xinfo_cf_to_int64(CFDictionaryGetValue(ibProps, CFSTR("debug-wait-start")), &tDbg);
        xinfo_cf_to_int64(CFDictionaryGetValue(ibProps, CFSTR("load-kernel-start")), &tKern);
        xinfo_cf_to_int64(CFDictionaryGetValue(ibProps, CFSTR("populate-registry-time")), &tReg);
    }

    xinfo_emit(out, "%-20s: %s\n", "Stage 1 / Stage 2",
               st2Tag ? [st2Tag UTF8String] : (st1Tag ? [st1Tag UTF8String] : "-"));
    if (sfrSz > 0) {
        xinfo_emit(out, "%-20s: %.2f KB (Image4 SFR)\n", "SFR Manifest", (double)sfrSz / 1024.0);
    }

    double msDiv = (double)tbHz / 1000.0;
    if (tStart > 0 || tKern > 0 || tReg > 0) {
        xinfo_emit(out, "%-20s: Start %.1fms | Debug %.1fms\n", "Reset / DebugWait",
                   (double)tStart / msDiv, (double)tDbg / msDiv);
        xinfo_emit(out, "%-20s: Kern %.1fms | DT %.1fms\n", "Kernel / Registry",
                   (double)tKern / msDiv, (double)tReg / msDiv);
    }

    // Decode DRTB 24-byte boot profiler events in iboot-profile-data
    CFTypeRef profRef = ibProps ? CFDictionaryGetValue(ibProps, CFSTR("iboot-profile-data")) : NULL;
    if (profRef && CFGetTypeID(profRef) == CFDataGetTypeID()) {
        CFDataRef pd = (CFDataRef)profRef;
        CFIndex plen = CFDataGetLength(pd);
        const UInt8 *pb = CFDataGetBytePtr(pd);
        if (pb && plen >= 40 && pb[0] == 'D' && pb[1] == 'R' && pb[2] == 'T' && pb[3] == 'B') {
            uint32_t evtCnt = 0, profHz = 0;
            memcpy(&evtCnt, pb + 4, 4);
            memcpy(&profHz, pb + 12, 4);
            evtCnt = OSSwapLittleToHostInt32(evtCnt);
            profHz = OSSwapLittleToHostInt32(profHz);
            if (profHz == 0) profHz = (uint32_t)tbHz;
            double pDiv = (double)profHz / 1000.0;

            uint32_t maxSlots = (uint32_t)((plen - 16) / 24);
            if (evtCnt > maxSlots) evtCnt = maxSlots;

            IBootOpenTag opens[64];
            int openCnt = 0;
            IBootPhase phases[256];
            int phaseCnt = 0;
            double minMs = 1e18, maxMs = 0.0;
            uint32_t validEvents = 0;

            for (uint32_t i = 0; i < evtCnt; i++) {
                const UInt8 *rec = pb + 16 + i * 24;
                uint64_t ts = 0;
                memcpy(&ts, rec, 8);
                ts = OSSwapLittleToHostInt64(ts);
                if (ts == 0) continue;
                validEvents++;
                double ms = (double)ts / pDiv;
                if (ms < minMs) minMs = ms;
                if (ms > maxMs) maxMs = ms;

                char tstr[5] = {
                    (rec[19] >= 0x20 && rec[19] < 0x7F) ? (char)rec[19] : '.',
                    (rec[18] >= 0x20 && rec[18] < 0x7F) ? (char)rec[18] : '.',
                    (rec[17] >= 0x20 && rec[17] < 0x7F) ? (char)rec[17] : '.',
                    (rec[16] >= 0x20 && rec[16] < 0x7F) ? (char)rec[16] : '.',
                    0
                };
                if (tstr[0] == '<') {
                    const char *name = tstr + 1;
                    int found = -1;
                    for (int k = openCnt - 1; k >= 0; k--) {
                        if (strcmp(opens[k].tag, name) == 0) { found = k; break; }
                    }
                    if (found >= 0) {
                        opens[found].startMs = ms;
                    } else if (openCnt < 64) {
                        snprintf(opens[openCnt].tag, sizeof(opens[openCnt].tag), "%s", name);
                        opens[openCnt].startMs = ms;
                        openCnt++;
                    }
                } else if (tstr[0] == '>') {
                    const char *name = tstr + 1;
                    for (int k = openCnt - 1; k >= 0; k--) {
                        if (strcmp(opens[k].tag, name) == 0) {
                            double dur = ms - opens[k].startMs;
                            if (dur >= 0.0 && phaseCnt < 256) {
                                snprintf(phases[phaseCnt].tag, sizeof(phases[phaseCnt].tag), "%s", name);
                                phases[phaseCnt].startMs = opens[k].startMs;
                                phases[phaseCnt].durMs = dur;
                                phaseCnt++;
                            }
                            opens[k] = opens[--openCnt];
                            break;
                        }
                    }
                }
            }

            if (validEvents > 0) {
                xinfo_emit(out, "%-20s: %u events | %.2fs trace span\n",
                           "DRTB Boot Trace", validEvents, (maxMs - minMs) / 1000.0);
                if (phaseCnt > 0) {
                    qsort(phases, (size_t)phaseCnt, sizeof(IBootPhase), cmp_iboot_phase_desc);
                    int show = phaseCnt < 5 ? phaseCnt : 5;
                    double topDur = phases[0].durMs > 0.0 ? phases[0].durMs : 1.0;
                    xinfo_emit(out, "\n Slowest Boot Phases (%d timed intervals):\n", phaseCnt);
                    for (int i = 0; i < show; i++) {
                        double pct = (phases[i].durMs / topDur) * 100.0;
                        xinfo_emit(out, " %s %-4s %7.1f ms  ",
                                   (i == show - 1) ? "└─" : "├─",
                                   phases[i].tag, phases[i].durMs);
                        xinfo_append_bar(out, pct, 14, "\x1b[38;2;254;37;109m");
                        xinfo_emit(out, "\n");
                    }
                }
            }
        }
    }

    // Boot breadcrumb init sequence (Stage 1 + Stage 2 firmware tags)
    if (chProps) {
        NSMutableArray *tags = [NSMutableArray array];
        xinfo_extract_breadcrumbs(xinfo_cf_to_string(CFDictionaryGetValue(chProps, CFSTR("breadcrumbs-stage-one"))), tags);
        xinfo_extract_breadcrumbs(xinfo_cf_to_string(CFDictionaryGetValue(chProps, CFSTR("breadcrumbs-stage-two"))), tags);
        if ([tags count] > 0) {
            NSString *joined = [tags componentsJoinedByString:@"→"];
            if ([joined length] > 56) {
                joined = [[joined substringToIndex:53] stringByAppendingString:@"..."];
            }
            xinfo_emit(out, "\n Init Pipeline (%d stages):\n └─ %s\n",
                       (int)[tags count], [joined UTF8String]);
        }
    }

    if (ibProps) CFRelease(ibProps);
    if (chProps) CFRelease(chProps);
    if (iboot)   IOObjectRelease(iboot);
    if (chosen)  IOObjectRelease(chosen);
}

// ---------------------------------------------------------------------------
// --- Page 2 Collectors (Storage/NVMe, Power, Kernel/VM, HID, Display/AGX, Audio)
// ---------------------------------------------------------------------------
static void xinfo_fmt_count(uint64_t val, char *buf, size_t len) {
    if (val >= 1000000000ULL) snprintf(buf, len, "%.2fB", (double)val / 1e9);
    else if (val >= 1000000ULL) snprintf(buf, len, "%.2fM", (double)val / 1e6);
    else if (val >= 1000ULL) snprintf(buf, len, "%.1fK", (double)val / 1e3);
    else snprintf(buf, len, "%llu", (unsigned long long)val);
}

void printStorageNVMe_to(NSMutableString *out) {
    // 60 visual columns (deep sky blue header)
    xinfo_emit(out, "\n\x1b[48;5;39m\x1b[1m\x1b[30m 💾 STORAGE & NVME                                           \x1b[0m\n");

    mach_port_t mainPort = xinfo_main_port();
    const char *nvmeClasses[2] = { "AppleEmbeddedNVMeController", "IONVMeController" };
    BOOL foundCtrl = NO;
    for (int c = 0; c < 2 && !foundCtrl; c++) {
        CFMutableDictionaryRef match = IOServiceMatching(nvmeClasses[c]);
        if (!match) continue;
        io_iterator_t it = 0;
        if (IOServiceGetMatchingServices(mainPort, match, &it) == KERN_SUCCESS && it) {
            io_registry_entry_t ctrl = IOIteratorNext(it);
            if (ctrl) {
                CFMutableDictionaryRef props = NULL;
                if (IORegistryEntryCreateCFProperties(ctrl, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) {
                    NSString *model = xinfo_cf_to_string(CFDictionaryGetValue(props, CFSTR("Model Number")));
                    NSString *sn = xinfo_cf_to_string(CFDictionaryGetValue(props, CFSTR("Serial Number")));
                    NSString *fw = xinfo_cf_to_string(CFDictionaryGetValue(props, CFSTR("Firmware Revision")));
                    if (model || sn) {
                        xinfo_emit(out, "%-20s: %s\n", "NVMe Controller", model ? [model UTF8String] : nvmeClasses[c]);
                        if (sn || fw) {
                            xinfo_emit(out, "%-20s: %s%s\n", "Serial / Rev",
                                       sn ? [sn UTF8String] : "-",
                                       fw ? [[NSString stringWithFormat:@" (FW %@)", fw] UTF8String] : "");
                        }
                        foundCtrl = YES;
                    }
                    CFRelease(props);
                }
                IOObjectRelease(ctrl);
            }
            IOObjectRelease(it);
        }
    }

    // Aggregate IOBlockStorageDriver kernel counters
    uint64_t bytesRead = 0, bytesWrite = 0, opsRead = 0, opsWrite = 0, errs = 0;
    CFMutableDictionaryRef bMatch = IOServiceMatching("IOBlockStorageDriver");
    if (bMatch) {
        io_iterator_t it = 0;
        if (IOServiceGetMatchingServices(mainPort, bMatch, &it) == KERN_SUCCESS && it) {
            io_registry_entry_t drv = 0;
            while ((drv = IOIteratorNext(it)) != 0) {
                CFTypeRef statsRef = IORegistryEntryCreateCFProperty(drv, CFSTR("Statistics"), kCFAllocatorDefault, 0);
                if (statsRef && CFGetTypeID(statsRef) == CFDictionaryGetTypeID()) {
                    CFDictionaryRef st = (CFDictionaryRef)statsRef;
                    int64_t br = 0, bw = 0, or_ = 0, ow = 0, er = 0, ew = 0;
                    xinfo_cf_to_int64(CFDictionaryGetValue(st, CFSTR("Bytes (Read)")), &br);
                    xinfo_cf_to_int64(CFDictionaryGetValue(st, CFSTR("Bytes (Write)")), &bw);
                    xinfo_cf_to_int64(CFDictionaryGetValue(st, CFSTR("Operations (Read)")), &or_);
                    xinfo_cf_to_int64(CFDictionaryGetValue(st, CFSTR("Operations (Write)")), &ow);
                    xinfo_cf_to_int64(CFDictionaryGetValue(st, CFSTR("Errors (Read)")), &er);
                    xinfo_cf_to_int64(CFDictionaryGetValue(st, CFSTR("Errors (Write)")), &ew);
                    if (br > 0) bytesRead += (uint64_t)br;
                    if (bw > 0) bytesWrite += (uint64_t)bw;
                    if (or_ > 0) opsRead += (uint64_t)or_;
                    if (ow > 0) opsWrite += (uint64_t)ow;
                    if (er > 0) errs += (uint64_t)er;
                    if (ew > 0) errs += (uint64_t)ew;
                }
                if (statsRef) CFRelease(statsRef);
                IOObjectRelease(drv);
            }
            IOObjectRelease(it);
        }
    }
    if (bytesRead > 0 || bytesWrite > 0) {
        char rb[24], wb[24], orb[20], owb[20];
        if (bytesRead >= (1ULL << 40)) snprintf(rb, sizeof(rb), "%.2f TB", (double)bytesRead / (double)(1ULL << 40));
        else xinfo_fmt_size(bytesRead, rb, sizeof(rb));
        if (bytesWrite >= (1ULL << 40)) snprintf(wb, sizeof(wb), "%.2f TB", (double)bytesWrite / (double)(1ULL << 40));
        else xinfo_fmt_size(bytesWrite, wb, sizeof(wb));
        xinfo_fmt_count(opsRead, orb, sizeof(orb));
        xinfo_fmt_count(opsWrite, owb, sizeof(owb));
        xinfo_emit(out, "%-20s: %s (%s ops)\n", "Lifetime Read", rb, orb);
        xinfo_emit(out, "%-20s: %s (%s ops) | Err:%llu\n", "Lifetime Written", wb, owb, (unsigned long long)errs);
    }

    // Mounted physical volumes via getmntinfo()
    struct statfs *mnts = NULL;
    int mcnt = getmntinfo(&mnts, MNT_NOWAIT);
    if (mcnt > 0 && mnts) {
        xinfo_emit(out, "\n Mounted Volumes:\n");
        int shown = 0;
        for (int i = 0; i < mcnt && shown < 7; i++) {
            if (strncmp(mnts[i].f_mntfromname, "/dev/", 5) != 0) continue;
            if (strstr(mnts[i].f_mntonname, "/System/Volumes/") != NULL &&
                strcmp(mnts[i].f_mntonname, "/") != 0) continue;
            if (strstr(mnts[i].f_mntonname, "DockerDesktop") != NULL ||
                strstr(mnts[i].f_mntonname, "CoreSimulator") != NULL ||
                strstr(mnts[i].f_mntonname, "/Cryptexes/") != NULL) continue;
            uint64_t tot = (uint64_t)mnts[i].f_blocks * (uint64_t)mnts[i].f_bsize;
            uint64_t avail = (uint64_t)mnts[i].f_bavail * (uint64_t)mnts[i].f_bsize;
            if (tot == 0) continue;
            uint64_t used = (tot > avail) ? (tot - avail) : 0;
            double pct = (100.0 * (double)used) / (double)tot;

            char ub[24], tb[24];
            xinfo_fmt_size(used, ub, sizeof(ub));
            xinfo_fmt_size(tot, tb, sizeof(tb));
            const char *mname = (strcmp(mnts[i].f_mntonname, "/") == 0) ? "/" : strrchr(mnts[i].f_mntonname, '/');
            if (!mname) mname = mnts[i].f_mntonname;
            else if (mname[0] == '/' && mname[1] != '\0') mname++;

            const char *clr = (pct >= 90.0) ? "\x1b[38;5;203m" : (pct >= 75.0 ? "\x1b[38;5;220m" : "\x1b[38;5;78m");
            xinfo_emit(out, " %-15.15s [%s] ", mname, mnts[i].f_fstypename);
            xinfo_append_bar(out, pct, 12, clr);
            xinfo_emit(out, " %4.0f%% (%s/%s)\n", pct, ub, tb);
            shown++;
        }
    }
}

void printPowerThermal_to(NSMutableString *out) {
    // 60 visual columns (amber yellow header)
    xinfo_emit(out, "\n\x1b[48;5;220m\x1b[1m\x1b[30m ⚡ POWER & PMU                                               \x1b[0m\n");

    struct timeval bt = {0, 0};
    size_t btSz = sizeof(bt);
    if (sysctlbyname("kern.boottime", &bt, &btSz, NULL, 0) == 0 && bt.tv_sec > 0) {
        time_t nowSec = time(NULL);
        long up = (long)(nowSec - bt.tv_sec);
        if (up < 0) up = 0;
        long d = up / 86400;
        long h = (up % 86400) / 3600;
        long m = (up % 3600) / 60;
        struct tm ltm;
        localtime_r(&bt.tv_sec, &ltm);
        char bootBuf[40];
        strftime(bootBuf, sizeof(bootBuf), "%Y-%m-%d %H:%M", &ltm);
        xinfo_emit(out, "%-20s: %ldd %02ldh %02ldm (since %s)\n", "System Uptime", d, h, m, bootBuf);
    }

    NSProcessInfoThermalState ts = [[NSProcessInfo processInfo] thermalState];
    const char *tsStr = "Nominal";
    const char *tsClr = "\x1b[38;5;78m";
    switch (ts) {
        case NSProcessInfoThermalStateFair:     tsStr = "Fair";     tsClr = "\x1b[38;5;220m"; break;
        case NSProcessInfoThermalStateSerious:  tsStr = "Serious";  tsClr = "\x1b[38;5;208m"; break;
        case NSProcessInfoThermalStateCritical: tsStr = "Critical"; tsClr = "\x1b[38;5;203m"; break;
        default: break;
    }
    BOOL lpm = [[NSProcessInfo processInfo] isLowPowerModeEnabled];
    xinfo_emit(out, "%-20s: %s%s\x1b[0m  |  Low Power Mode: %s\n", "Thermal Pressure",
               tsClr, tsStr, lpm ? "On" : "Off");

    mach_port_t mainPort = xinfo_main_port();
    CFMutableDictionaryRef pmMatch = IOServiceMatching("IOPMrootDomain");
    if (pmMatch) {
        io_iterator_t it = 0;
        if (IOServiceGetMatchingServices(mainPort, pmMatch, &it) == KERN_SUCCESS && it) {
            io_registry_entry_t pm = IOIteratorNext(it);
            if (pm) {
                CFMutableDictionaryRef props = NULL;
                if (IORegistryEntryCreateCFProperties(pm, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) {
                    NSString *wakeType = xinfo_cf_to_string(CFDictionaryGetValue(props, CFSTR("Wake Type")));
                    NSString *wakeReason = xinfo_cf_to_string(CFDictionaryGetValue(props, CFSTR("Wake Reason")));
                    int64_t clam = -1;
                    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("AppleClamshellState")), &clam);
                    int64_t hibMode = -1, standby = -1, sleepPwr = -1;
                    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("Hibernate Mode")), &hibMode);
                    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("Standby Enabled")), &standby);
                    xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("IOPMSystemSleepType")), &sleepPwr);

                    if (wakeType || wakeReason) {
                        xinfo_emit(out, "%-20s: %s%s\n", "Last Wake",
                                   wakeType ? [wakeType UTF8String] : "-",
                                   wakeReason ? [[NSString stringWithFormat:@" (%@)", wakeReason] UTF8String] : "");
                    }
                    xinfo_emit(out, "%-20s: %s  |  Standby: %s  |  HibMode: %lld\n",
                               "Clamshell / Sleep",
                               clam < 0 ? "-" : (clam ? "Closed" : "Open"),
                               standby == 1 ? "Yes" : (standby == 0 ? "No" : "-"),
                               (long long)(hibMode >= 0 ? hibMode : 0));
                    (void)sleepPwr;
                    CFRelease(props);
                }
                IOObjectRelease(pm);
            }
            IOObjectRelease(it);
        }
    }
}

void printKernelVM_to(NSMutableString *out) {
    // 60 visual columns (violet header)
    xinfo_emit(out, "\n\x1b[48;5;141m\x1b[1m\x1b[30m 🧬 KERNEL & VM ENGINE                                       \x1b[0m\n");

    char osRel[64] = "-", osVer[32] = "-", prodVer[32] = "-", machine[32] = "-";
    size_t sz = sizeof(osRel); sysctlbyname("kern.osrelease", osRel, &sz, NULL, 0);
    sz = sizeof(osVer); sysctlbyname("kern.osversion", osVer, &sz, NULL, 0);
    sz = sizeof(prodVer); sysctlbyname("kern.osproductversion", prodVer, &sz, NULL, 0);
    sz = sizeof(machine); sysctlbyname("hw.machine", machine, &sz, NULL, 0);
    xinfo_emit(out, "%-20s: macOS %s (%s) | Darwin %s\n", "OS / Kernel", prodVer, osVer, osRel);

    int devMode = 0, secKern = 0;
    sz = sizeof(devMode); sysctlbyname("security.mac.amfi.developer_mode_status", &devMode, &sz, NULL, 0);
    sz = sizeof(secKern); sysctlbyname("kern.secure_kernel", &secKern, &sz, NULL, 0);
    xinfo_emit(out, "%-20s: %s | DevMode: %s | SecureKern: %s\n", "Arch / Flags",
               machine, devMode ? "Enabled" : "Off", secKern ? "Yes" : "No");

    struct loadavg lavg = {{0, 0, 0}, 0};
    sz = sizeof(lavg);
    if (sysctlbyname("vm.loadavg", &lavg, &sz, NULL, 0) == 0 && lavg.fscale > 0) {
        double s = (double)lavg.fscale;
        xinfo_emit(out, "%-20s: %.2f  %.2f  %.2f (1m/5m/15m)\n", "Load Averages",
                   lavg.ldavg[0] / s, lavg.ldavg[1] / s, lavg.ldavg[2] / s);
    }

    int numFiles = 0, maxFiles = 0, maxProc = 0;
    sz = sizeof(numFiles); sysctlbyname("kern.num_files", &numFiles, &sz, NULL, 0);
    sz = sizeof(maxFiles); sysctlbyname("kern.maxfiles", &maxFiles, &sz, NULL, 0);
    sz = sizeof(maxProc);  sysctlbyname("kern.maxproc", &maxProc, &sz, NULL, 0);
    if (maxFiles > 0) {
        double fPct = (100.0 * (double)numFiles) / (double)maxFiles;
        xinfo_emit(out, "%-20s: ", "Open Files");
        xinfo_append_bar(out, fPct, 12, "\x1b[38;5;141m");
        xinfo_emit(out, " %d / %d (%.1f%%)\n", numFiles, maxFiles, fPct);
    }

    int64_t l1i = 0, l1d = 0, l2 = 0, cline = 0;
    sz = sizeof(l1i);   sysctlbyname("hw.l1icachesize", &l1i, &sz, NULL, 0);
    sz = sizeof(l1d);   sysctlbyname("hw.l1dcachesize", &l1d, &sz, NULL, 0);
    sz = sizeof(l2);    sysctlbyname("hw.perflevel0.l2cachesize", &l2, &sz, NULL, 0);
    if (l2 == 0) { sz = sizeof(l2); sysctlbyname("hw.l2cachesize", &l2, &sz, NULL, 0); }
    sz = sizeof(cline); sysctlbyname("hw.cachelinesize", &cline, &sz, NULL, 0);
    xinfo_emit(out, "%-20s: L1I:%lldK L1D:%lldK L2:%lldM Line:%lldB\n", "CPU Cache Line",
               (long long)(l1i / 1024), (long long)(l1d / 1024),
               (long long)(l2 / (1024 * 1024)), (long long)cline);

    struct xsw_usage swap = {0};
    sz = sizeof(swap);
    if (sysctlbyname("vm.swapusage", &swap, &sz, NULL, 0) == 0 && swap.xsu_total > 0) {
        double swPct = (100.0 * (double)swap.xsu_used) / (double)swap.xsu_total;
        char su[24], st[24];
        xinfo_fmt_size(swap.xsu_used, su, sizeof(su));
        xinfo_fmt_size(swap.xsu_total, st, sizeof(st));
        const char *sClr = (swPct >= 80.0) ? "\x1b[38;5;203m" : (swPct >= 50.0 ? "\x1b[38;5;220m" : "\x1b[38;5;117m");
        xinfo_emit(out, "%-20s: ", "Encrypted Swap");
        xinfo_append_bar(out, swPct, 12, sClr);
        xinfo_emit(out, " %s / %s (%.0f%%)\n", su, st, swPct);
    } else {
        xinfo_emit(out, "%-20s: None allocated\n", "Encrypted Swap");
    }

    vm_size_t pgSz = 0;
    mach_port_t mp = mach_host_self();
    host_page_size(mp, &pgSz);
    vm_statistics64_data_t vm;
    mach_msg_type_number_t cnt = HOST_VM_INFO64_COUNT;
    if (host_statistics64(mp, HOST_VM_INFO64, (host_info64_t)&vm, &cnt) == KERN_SUCCESS) {
        char pin[20], pout[20], zfill[20], cow[20], comp[20], decomp[20], swin[20], swout[20];
        xinfo_fmt_count(vm.pageins, pin, sizeof(pin));
        xinfo_fmt_count(vm.pageouts, pout, sizeof(pout));
        xinfo_fmt_count(vm.zero_fill_count, zfill, sizeof(zfill));
        xinfo_fmt_count(vm.cow_faults, cow, sizeof(cow));
        xinfo_fmt_count(vm.compressions, comp, sizeof(comp));
        xinfo_fmt_count(vm.decompressions, decomp, sizeof(decomp));
        xinfo_fmt_count(vm.swapins, swin, sizeof(swin));
        xinfo_fmt_count(vm.swapouts, swout, sizeof(swout));
        xinfo_emit(out, "%-20s: In:%s  Out:%s  PageSz:%luK\n", "Paging Activity",
                   pin, pout, (unsigned long)(pgSz / 1024));
        xinfo_emit(out, "%-20s: Comp:%s  Decomp:%s\n", "VM Compressor", comp, decomp);
        xinfo_emit(out, "%-20s: SwIn:%s  SwOut:%s | COW:%s  Z:%s\n", "Swap & Faults", swin, swout, cow, zfill);
    }
}

void printHIDDevices_to(NSMutableString *out) {
    // 60 visual columns (orange header)
    xinfo_emit(out, "\n\x1b[48;5;208m\x1b[1m\x1b[30m 🎛️ HID & SENSORS                                            \x1b[0m\n");

    mach_port_t mainPort = xinfo_main_port();
    CFMutableDictionaryRef match = IOServiceMatching("IOHIDEventService");
    if (!match) {
        xinfo_emit(out, "Unable to query IOHIDEventService.\n");
        return;
    }

    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(mainPort, match, &it) != KERN_SUCCESS || !it) {
        xinfo_emit(out, "No HID event services active.\n");
        return;
    }

    NSMutableArray *seen = [NSMutableArray array];
    int totalSvc = 0, sensorSvc = 0, pmuSvc = 0;
    io_registry_entry_t svc = 0;
    while ((svc = IOIteratorNext(it)) != 0) {
        totalSvc++;
        CFMutableDictionaryRef props = NULL;
        if (IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) {
            NSString *prod = xinfo_cf_to_string(CFDictionaryGetValue(props, CFSTR("Product")));
            NSString *trans = xinfo_cf_to_string(CFDictionaryGetValue(props, CFSTR("Transport")));
            int64_t builtIn = 0;
            xinfo_cf_to_int64(CFDictionaryGetValue(props, CFSTR("Built-In")), &builtIn);
            if (!prod || [prod length] == 0) {
                sensorSvc++;
            } else if ([prod hasPrefix:@"PMU "] || [prod hasPrefix:@"SPU "] || [prod hasPrefix:@"mic_"]) {
                pmuSvc++;
            } else {
                NSString *key = [NSString stringWithFormat:@"%@|%@|%lld", prod, trans ? trans : @"-", (long long)builtIn];
                if (![seen containsObject:key]) {
                    [seen addObject:key];
                }
            }
            CFRelease(props);
        }
        IOObjectRelease(svc);
    }
    IOObjectRelease(it);

    xinfo_emit(out, "%-20s: %d total (%d PMU + %d SPU + %d HID)\n",
               "HID Topology", totalSvc, pmuSvc, sensorSvc, (int)[seen count]);
    for (int i = 0; i < (int)[seen count] && i < 8; i++) {
        NSArray *parts = [seen[i] componentsSeparatedByString:@"|"];
        NSString *p = parts[0];
        NSString *t = [parts count] > 1 ? parts[1] : @"-";
        BOOL bi = ([parts count] > 2) ? [parts[2] boolValue] : NO;
        xinfo_emit(out, " %s %-36.36s [%s%s]\n",
                   (i == (int)[seen count] - 1 || i == 7) ? "└─" : "├─",
                   [p UTF8String], [t UTF8String], bi ? " · Int" : "");
    }
}

void printDisplaysAGX_to(NSMutableString *out) {
    // 60 visual columns (bright aqua cyan header)
    xinfo_emit(out, "\n\x1b[48;5;51m\x1b[1m\x1b[30m 🖥️ DISPLAYS & AGX                                           \x1b[0m\n");

    CGDirectDisplayID disps[8];
    uint32_t dCnt = 0;
    if (CGGetActiveDisplayList(8, disps, &dCnt) == kCGErrorSuccess && dCnt > 0) {
        xinfo_emit(out, "%-20s: %u active display%s\n", "Display Count", dCnt, dCnt == 1 ? "" : "s");
        for (uint32_t i = 0; i < dCnt; i++) {
            CGDirectDisplayID d = disps[i];
            BOOL isMain = CGDisplayIsMain(d);
            BOOL isBuiltIn = CGDisplayIsBuiltin(d);
            CGDisplayModeRef mode = CGDisplayCopyDisplayMode(d);
            size_t lw = CGDisplayPixelsWide(d), lh = CGDisplayPixelsHigh(d);
            size_t pw = mode ? CGDisplayModeGetPixelWidth(mode) : lw;
            size_t ph = mode ? CGDisplayModeGetPixelHeight(mode) : lh;
            double hz = mode ? CGDisplayModeGetRefreshRate(mode) : 0.0;
            if (mode) CGDisplayModeRelease(mode);

            CGSize mm = CGDisplayScreenSize(d);
            double diagIn = (mm.width > 0 && mm.height > 0) ? (sqrt(mm.width * mm.width + mm.height * mm.height) / 25.4) : 0.0;
            double ppi = (diagIn > 0.1 && pw > 0) ? (sqrt((double)pw * pw + (double)ph * ph) / diagIn) : 0.0;
            double scale = (lw > 0 && pw > 0) ? ((double)pw / (double)lw) : 1.0;

            xinfo_emit(out, "\n Display #%u (%s%s)\n", i + 1,
                       isBuiltIn ? "Built-In" : "External", isMain ? " · Main" : "");
            xinfo_emit(out, " ├─ %-15s: %zux%zupx (Scaled %zux%zu @%.0fx)\n",
                       "Resolution", pw, ph, lw, lh, scale);
            xinfo_emit(out, " └─ %-15s: %s%.1f\" | %.0f PPI | Rot:%g°\n",
                       "Panel / Refresh",
                       hz > 0.1 ? [[NSString stringWithFormat:@"%.0f Hz | ", hz] UTF8String] : "",
                       diagIn, ppi, CGDisplayRotation(d));
        }
    } else {
        xinfo_emit(out, "%-20s: Headless / No WindowServer displays\n", "Display Count");
    }

    // Live AGXAccelerator GPU pipeline breakdown (Device / Renderer / Tiler)
    mach_port_t mainPort = xinfo_main_port();
    CFMutableDictionaryRef match = IOServiceMatching("AGXAccelerator");
    if (match) {
        io_iterator_t it = 0;
        if (IOServiceGetMatchingServices(mainPort, match, &it) == KERN_SUCCESS && it) {
            io_registry_entry_t reg = IOIteratorNext(it);
            if (reg) {
                CFDictionaryRef gcfg = IORegistryEntrySearchCFProperty(reg, kIOServicePlane, CFSTR("GPUConfigurationVariable"),
                                                                       kCFAllocatorDefault, kIORegistryIterateRecursively | kIORegistryIterateParents);
                CFDictionaryRef ps = IORegistryEntrySearchCFProperty(reg, kIOServicePlane, CFSTR("PerformanceStatistics"),
                                                                     kCFAllocatorDefault, kIORegistryIterateRecursively | kIORegistryIterateParents);
                if (gcfg && CFGetTypeID(gcfg) == CFDictionaryGetTypeID()) {
                    int64_t gen = 0, cores = 0, gps = 0, mgpus = 0;
                    xinfo_cf_to_int64(CFDictionaryGetValue(gcfg, CFSTR("gpu_gen")), &gen);
                    xinfo_cf_to_int64(CFDictionaryGetValue(gcfg, CFSTR("num_cores")), &cores);
                    xinfo_cf_to_int64(CFDictionaryGetValue(gcfg, CFSTR("num_gps")), &gps);
                    xinfo_cf_to_int64(CFDictionaryGetValue(gcfg, CFSTR("num_mgpus")), &mgpus);
                    NSString *gvar = xinfo_cf_to_string(CFDictionaryGetValue(gcfg, CFSTR("gpu_var")));
                    xinfo_emit(out, "\n AGX Architecture    : Gen%lld%s | %lld USC | %lld GP | %lld mGPU\n",
                               (long long)gen, gvar ? [gvar UTF8String] : "",
                               (long long)cores, (long long)gps, (long long)mgpus);
                    CFRelease(gcfg);
                }
                if (ps && CFGetTypeID(ps) == CFDictionaryGetTypeID()) {
                    int64_t devU = 0, renU = 0, tilU = 0, tiledB = 0, pbB = 0;
                    xinfo_cf_to_int64(CFDictionaryGetValue(ps, CFSTR("Device Utilization %")), &devU);
                    xinfo_cf_to_int64(CFDictionaryGetValue(ps, CFSTR("Renderer Utilization %")), &renU);
                    xinfo_cf_to_int64(CFDictionaryGetValue(ps, CFSTR("Tiler Utilization %")), &tilU);
                    xinfo_cf_to_int64(CFDictionaryGetValue(ps, CFSTR("TiledSceneBytes")), &tiledB);
                    xinfo_cf_to_int64(CFDictionaryGetValue(ps, CFSTR("Allocated PB Size")), &pbB);

                    xinfo_emit(out, " AGX Pipeline Telemetry:\n");
                    xinfo_emit(out, " ├─ %-15s: ", "Device Util");
                    xinfo_append_bar(out, (double)devU, 14, "\x1b[38;5;51m");
                    xinfo_emit(out, " %lld%%\n", (long long)devU);

                    xinfo_emit(out, " ├─ %-15s: ", "Renderer Util");
                    xinfo_append_bar(out, (double)renU, 14, "\x1b[38;5;135m");
                    xinfo_emit(out, " %lld%%\n", (long long)renU);

                    xinfo_emit(out, " ├─ %-15s: ", "Tiler Util");
                    xinfo_append_bar(out, (double)tilU, 14, "\x1b[38;5;204m");
                    xinfo_emit(out, " %lld%%\n", (long long)tilU);

                    char tb[24], pb[24];
                    xinfo_fmt_size((uint64_t)(tiledB > 0 ? tiledB : 0), tb, sizeof(tb));
                    xinfo_fmt_size((uint64_t)(pbB > 0 ? pbB : 0), pb, sizeof(pb));
                    xinfo_emit(out, " └─ %-15s: Tiled %s | ParamBuf %s\n", "Scene Memory", tb, pb);
                    CFRelease(ps);
                }
                IOObjectRelease(reg);
            }
            IOObjectRelease(it);
        }
    }
}

static void xinfo_emit_audio_dev(NSMutableString *out, const char *label, AudioObjectPropertySelector sel) {
    AudioDeviceID devId = kAudioObjectUnknown;
    UInt32 sz = sizeof(devId);
    AudioObjectPropertyAddress addr = { sel, kAudioObjectPropertyScopeGlobal, 0 };
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &sz, &devId) != noErr ||
        devId == kAudioObjectUnknown) {
        xinfo_emit(out, "%-20s: None\n", label);
        return;
    }

    CFStringRef nameRef = NULL;
    sz = sizeof(nameRef);
    AudioObjectPropertyAddress nameAddr = { kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, 0 };
    NSString *name = @"Audio Device";
    if (AudioObjectGetPropertyData(devId, &nameAddr, 0, NULL, &sz, &nameRef) == noErr && nameRef) {
        name = [NSString stringWithString:(__bridge NSString *)nameRef];
        CFRelease(nameRef);
    }

    Float64 rate = 0.0;
    sz = sizeof(rate);
    AudioObjectPropertyAddress rateAddr = { kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, 0 };
    AudioObjectGetPropertyData(devId, &rateAddr, 0, NULL, &sz, &rate);

    xinfo_emit(out, "%-20s: %s (%.1f kHz)\n", label, [name UTF8String], rate / 1000.0);
}

void printAudioPorts_to(NSMutableString *out) {
    // 60 visual columns (orchid purple header)
    xinfo_emit(out, "\n\x1b[48;5;171m\x1b[1m\x1b[30m 🔊 AUDIO & PORTS                                             \x1b[0m\n");

    xinfo_emit_audio_dev(out, "Default Output", kAudioHardwarePropertyDefaultOutputDevice);
    xinfo_emit_audio_dev(out, "Default Input",  kAudioHardwarePropertyDefaultInputDevice);

    // Count physical ports in IODeviceTree
    mach_port_t mainPort = xinfo_main_port();
    io_registry_entry_t dt = IORegistryEntryFromPath(mainPort, "IODeviceTree:/");
    if (!dt) dt = IORegistryEntryFromPath(mainPort, "IODeviceTree:/device-tree");
    int usbcPorts = 0, hdmiPorts = 0, sdReaders = 0;
    if (dt) {
        io_iterator_t it = 0;
        if (IORegistryEntryGetChildIterator(dt, "IODeviceTree", &it) == KERN_SUCCESS && it) {
            io_registry_entry_t ch = 0;
            while ((ch = IOIteratorNext(it)) != 0) {
                io_name_t nbuf;
                if (IORegistryEntryGetName(ch, nbuf) == KERN_SUCCESS) {
                    if (strncmp(nbuf, "port-usb-c", 10) == 0) usbcPorts++;
                    else if (strncmp(nbuf, "port-hdmi", 9) == 0) hdmiPorts++;
                    else if (strstr(nbuf, "sdreader") != NULL) sdReaders++;
                }
                IOObjectRelease(ch);
            }
            IOObjectRelease(it);
        }
        IOObjectRelease(dt);
    }
    xinfo_emit(out, "%-20s: %d USB-C | %d HDMI | %d SD Reader\n",
               "Chassis I/O Ports", usbcPorts, hdmiPorts, sdReaders);

    // Thunderbolt controllers & Apple Neural Engine (ANE) presence via IOKit
    int tbCtrls = 0, aneCnt = 0;
    CFMutableDictionaryRef tbMatch = IOServiceMatching("IOThunderboltController");
    if (tbMatch) {
        io_iterator_t it = 0;
        if (IOServiceGetMatchingServices(mainPort, tbMatch, &it) == KERN_SUCCESS && it) {
            io_registry_entry_t e = 0;
            while ((e = IOIteratorNext(it)) != 0) { tbCtrls++; IOObjectRelease(e); }
            IOObjectRelease(it);
        }
    }
    CFMutableDictionaryRef aneMatch = IOServiceMatching("ANEHWDevice");
    if (aneMatch) {
        io_iterator_t it = 0;
        if (IOServiceGetMatchingServices(mainPort, aneMatch, &it) == KERN_SUCCESS && it) {
            io_registry_entry_t e = 0;
            while ((e = IOIteratorNext(it)) != 0) { aneCnt++; IOObjectRelease(e); }
            IOObjectRelease(it);
        }
    }
    xinfo_emit(out, "%-20s: %d TB Bus Ctrl | ANE: %s\n",
               "Thunderbolt / ANE", tbCtrls > 0 ? tbCtrls : usbcPorts,
               aneCnt > 0 ? "Active (Apple Neural Engine)" : "Present");
}

static const char *xinfo_skip_leading_nl(const char *s) {
    return (s && s[0] == '\n') ? (s + 1) : (s ? s : "");
}

typedef struct {
    XnuInfoDualProgressCb cb;
    void *ctx;
    const char *rightText;
} XnuInfoDualBridgeCtx;

static void xinfo_dual_bridge_cb(const char *leftText, void *ctx) {
    XnuInfoDualBridgeCtx *b = (XnuInfoDualBridgeCtx *)ctx;
    if (b && b->cb) b->cb(leftText, b->rightText, b->ctx);
}

void xnu_info_run_dual_with_callback(XnuInfoDualProgressCb cb, void *ctx) {
    @autoreleasepool {
        NSMutableString *left = [NSMutableString stringWithCapacity:8192];
        NSMutableString *right = [NSMutableString stringWithCapacity:8192];

        printSystemStats_to(right);
        printIBootStats_to(right);
        printUSBStats_to(right);
        const char *rightCStr = [right UTF8String];

        printRAMStats_to(left);
        if (cb) cb([left UTF8String], rightCStr, ctx);

        printGPUStats_to(left);
        if (cb) cb([left UTF8String], rightCStr, ctx);

        printCPUStats_to(left);
        [right setString:@""];
        printSystemStats_to(right);
        printIBootStats_to(right);
        printUSBStats_to(right);
        rightCStr = [right UTF8String];
        if (cb) cb([left UTF8String], rightCStr, ctx);

        XnuInfoDualBridgeCtx bridge = { cb, ctx, rightCStr };
        printNetworkStats_to(left, xinfo_dual_bridge_cb, &bridge);
        printBatteryStats_to(left);
        xinfo_emit(left, "\n");
        if (cb) cb([left UTF8String], rightCStr, ctx);
    }
}

typedef struct {
    XnuInfoTriProgressCb cb;
    void *ctx;
    const char *col2Text;
    const char *col3Text;
} XnuInfoTriBridgeCtx;

static void xinfo_tri_bridge_cb(const char *leftText, void *ctx) {
    XnuInfoTriBridgeCtx *b = (XnuInfoTriBridgeCtx *)ctx;
    if (b && b->cb) b->cb(xinfo_skip_leading_nl(leftText), b->col2Text, b->col3Text, b->ctx);
}

void xnu_info_run_tri_with_callback(XnuInfoTriProgressCb cb, void *ctx) {
    @autoreleasepool {
        NSMutableString *col1 = [NSMutableString stringWithCapacity:8192];
        NSMutableString *col2 = [NSMutableString stringWithCapacity:8192];
        NSMutableString *col3 = [NSMutableString stringWithCapacity:8192];

        printSystemStats_to(col2);
        printIBootStats_to(col3);
        printUSBStats_to(col3);

        const char *c2 = xinfo_skip_leading_nl([col2 UTF8String]);
        const char *c3 = xinfo_skip_leading_nl([col3 UTF8String]);

        printRAMStats_to(col1);
        if (cb) cb(xinfo_skip_leading_nl([col1 UTF8String]), c2, c3, ctx);

        printGPUStats_to(col1);
        if (cb) cb(xinfo_skip_leading_nl([col1 UTF8String]), c2, c3, ctx);

        printCPUStats_to(col1);
        [col2 setString:@""];
        printSystemStats_to(col2);
        c2 = xinfo_skip_leading_nl([col2 UTF8String]);
        if (cb) cb(xinfo_skip_leading_nl([col1 UTF8String]), c2, c3, ctx);

        XnuInfoTriBridgeCtx bridge = { cb, ctx, c2, c3 };
        printNetworkStats_to(col1, xinfo_tri_bridge_cb, &bridge);
        printBatteryStats_to(col1);
        xinfo_emit(col1, "\n");
        if (cb) cb(xinfo_skip_leading_nl([col1 UTF8String]), c2, c3, ctx);
    }
}

typedef struct {
    XnuInfoPagesProgressCb cb;
    void *ctx;
    const char *p1c2, *p1c3;
    const char *p2c1, *p2c2, *p2c3;
} XnuInfoPagesBridgeCtx;

static void xinfo_pages_bridge_cb(const char *p1c1Text, void *ctx) {
    XnuInfoPagesBridgeCtx *b = (XnuInfoPagesBridgeCtx *)ctx;
    if (b && b->cb) {
        b->cb(xinfo_skip_leading_nl(p1c1Text), b->p1c2, b->p1c3,
              b->p2c1, b->p2c2, b->p2c3, b->ctx);
    }
}

void xnu_info_run_pages_with_callback(XnuInfoPagesProgressCb cb, void *ctx) {
    @autoreleasepool {
        NSMutableString *p1c1 = [NSMutableString stringWithCapacity:8192];
        NSMutableString *p1c2 = [NSMutableString stringWithCapacity:8192];
        NSMutableString *p1c3 = [NSMutableString stringWithCapacity:8192];
        NSMutableString *p2c1 = [NSMutableString stringWithCapacity:4096];
        NSMutableString *p2c2 = [NSMutableString stringWithCapacity:4096];
        NSMutableString *p2c3 = [NSMutableString stringWithCapacity:4096];

        // Local native collectors populate immediately
        printSystemStats_to(p1c2);
        printIBootStats_to(p1c3);
        printUSBStats_to(p1c3);

        printStorageNVMe_to(p2c1);
        printPowerThermal_to(p2c1);
        printKernelVM_to(p2c2);
        printHIDDevices_to(p2c2);
        printDisplaysAGX_to(p2c3);
        printAudioPorts_to(p2c3);

        const char *s12 = xinfo_skip_leading_nl([p1c2 UTF8String]);
        const char *s13 = xinfo_skip_leading_nl([p1c3 UTF8String]);
        const char *s21 = xinfo_skip_leading_nl([p2c1 UTF8String]);
        const char *s22 = xinfo_skip_leading_nl([p2c2 UTF8String]);
        const char *s23 = xinfo_skip_leading_nl([p2c3 UTF8String]);

        printRAMStats_to(p1c1);
        if (cb) cb(xinfo_skip_leading_nl([p1c1 UTF8String]), s12, s13, s21, s22, s23, ctx);

        printGPUStats_to(p1c1);
        if (cb) cb(xinfo_skip_leading_nl([p1c1 UTF8String]), s12, s13, s21, s22, s23, ctx);

        printCPUStats_to(p1c1);
        [p1c2 setString:@""];
        printSystemStats_to(p1c2);
        s12 = xinfo_skip_leading_nl([p1c2 UTF8String]);
        if (cb) cb(xinfo_skip_leading_nl([p1c1 UTF8String]), s12, s13, s21, s22, s23, ctx);

        XnuInfoPagesBridgeCtx bridge = { cb, ctx, s12, s13, s21, s22, s23 };
        printNetworkStats_to(p1c1, xinfo_pages_bridge_cb, &bridge);
        printBatteryStats_to(p1c1);
        xinfo_emit(p1c1, "\n");
        if (cb) cb(xinfo_skip_leading_nl([p1c1 UTF8String]), s12, s13, s21, s22, s23, ctx);
    }
}

void xnu_info_run_with_callback(XnuInfoProgressCb cb, void *ctx) {
    @autoreleasepool {
        NSMutableString *buf = [NSMutableString stringWithCapacity:16384];
        printRAMStats_to(buf);
        if (cb) cb([buf UTF8String], ctx);
        printGPUStats_to(buf);
        if (cb) cb([buf UTF8String], ctx);
        printCPUStats_to(buf);
        if (cb) cb([buf UTF8String], ctx);
        printNetworkStats_to(buf, cb, ctx);
        printUSBStats_to(buf);
        if (cb) cb([buf UTF8String], ctx);
        printBatteryStats_to(buf);
        if (cb) cb([buf UTF8String], ctx);
        printSystemStats_to(buf);
        printIBootStats_to(buf);
        printStorageNVMe_to(buf);
        printPowerThermal_to(buf);
        printKernelVM_to(buf);
        printHIDDevices_to(buf);
        printDisplaysAGX_to(buf);
        printAudioPorts_to(buf);
        xinfo_emit(buf, "\n");
        if (cb) cb([buf UTF8String], ctx);
    }
}

#ifndef XNU_INFO_EMBEDDED
int main(int argc, const char * argv[]) {
    (void)argc; (void)argv;
    @autoreleasepool {
        printRAMStats();
        printGPUStats();
        printCPUStats();
        printNetworkStats();
        printUSBStats();
        printBatteryStats();
        printSystemStats();
        printIBootStats_to(nil);
        printStorageNVMe_to(nil);
        printPowerThermal_to(nil);
        printKernelVM_to(nil);
        printHIDDevices_to(nil);
        printDisplaysAGX_to(nil);
        printAudioPorts_to(nil);
        printf("\n");
    }
    return 0;
}
#endif
