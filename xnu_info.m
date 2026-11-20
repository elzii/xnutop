// clang -Wall -O2 -framework Foundation -framework SystemConfiguration -framework Metal -framework IOKit -o xnu_info xnu_info.m
#import <Foundation/Foundation.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <Metal/Metal.h>
#import <IOKit/IOKitLib.h>
#import <mach/mach.h>
#import <sys/sysctl.h>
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
    xinfo_emit(out, "\n\x1b[48;5;135m\x1b[1m\x1b[30m 📟 GPU                                               \x1b[0m\n");
    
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
            // Get Core Count
            CFTypeRef coreCountProp = IORegistryEntrySearchCFProperty(regEntry, kIOServicePlane, CFSTR("gpu-core-count"), kCFAllocatorDefault, kIORegistryIterateRecursively | kIORegistryIterateParents);
            if (coreCountProp) {
                int gpu_cores = 0;
                if (CFGetTypeID(coreCountProp) == CFDataGetTypeID()) {
                    const uint32_t *pCount = (const uint32_t *)CFDataGetBytePtr((CFDataRef)coreCountProp);
                    gpu_cores = *pCount;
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

// --- 3. CPU Core & Load Statistics ---
void printCPUStats_to(NSMutableString *out) {
    xinfo_emit(out, "\n\x1b[48;5;204m\x1b[1m\x1b[30m 🅰️ CPU                                                      \x1b[0m\n");
    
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

    // 2. Real-time CPU Load Calculation
    // CPU load requires measuring tick diffs over a slice of time.
    processor_info_array_t cpuInfo1, cpuInfo2;
    mach_msg_type_number_t numCpuInfo1, numCpuInfo2;
    natural_t numCPUs;
    
    // Take Snapshot 1
    kern_return_t kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &numCPUs, &cpuInfo1, &numCpuInfo1);
    if (kr != KERN_SUCCESS) return;
    
    // Sleep for 250ms to gather a delta
    [NSThread sleepForTimeInterval:0.25];
    
    // Take Snapshot 2
    kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &numCPUs, &cpuInfo2, &numCpuInfo2);
    if (kr == KERN_SUCCESS) {
        double total_user = 0, total_sys = 0, total_idle = 0;
        
        for (unsigned i = 0; i < numCPUs; i++) {
            integer_t user_diff = cpuInfo2[(CPU_STATE_MAX * i) + CPU_STATE_USER] - cpuInfo1[(CPU_STATE_MAX * i) + CPU_STATE_USER];
            integer_t sys_diff  = cpuInfo2[(CPU_STATE_MAX * i) + CPU_STATE_SYSTEM] - cpuInfo1[(CPU_STATE_MAX * i) + CPU_STATE_SYSTEM];
            integer_t idle_diff = cpuInfo2[(CPU_STATE_MAX * i) + CPU_STATE_IDLE] - cpuInfo1[(CPU_STATE_MAX * i) + CPU_STATE_IDLE];
            integer_t nice_diff = cpuInfo2[(CPU_STATE_MAX * i) + CPU_STATE_NICE] - cpuInfo1[(CPU_STATE_MAX * i) + CPU_STATE_NICE];
            
            double total_ticks = user_diff + sys_diff + idle_diff + nice_diff;
            if (total_ticks > 0) {
                total_user += (user_diff + nice_diff) / total_ticks;
                total_sys  += sys_diff / total_ticks;
                total_idle += idle_diff / total_ticks;
            }
        }
        
        // Average across all cores
        (void)total_idle;
        xinfo_emit(out, "%-20s: %.1f%% (User: %.1f%%, Sys: %.1f%%)\n", "Current Load", 
               ((total_user + total_sys) / numCPUs) * 100.0,
               (total_user / numCPUs) * 100.0,
               (total_sys / numCPUs) * 100.0);
        
        vm_deallocate(mach_task_self(), (vm_address_t)cpuInfo2, numCpuInfo2 * sizeof(integer_t));
    }
    vm_deallocate(mach_task_self(), (vm_address_t)cpuInfo1, numCpuInfo1 * sizeof(integer_t));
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

void xnu_info_run_with_callback(XnuInfoProgressCb cb, void *ctx) {
    @autoreleasepool {
        NSMutableString *buf = [NSMutableString stringWithCapacity:4096];
        printRAMStats_to(buf);
        if (cb) cb([buf UTF8String], ctx);
        printGPUStats_to(buf);
        if (cb) cb([buf UTF8String], ctx);
        printCPUStats_to(buf);
        if (cb) cb([buf UTF8String], ctx);
        printNetworkStats_to(buf, cb, ctx);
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
        printf("\n");
    }
    return 0;
}
#endif
