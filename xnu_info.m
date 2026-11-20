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

    const char *chgClr = (curPct >= 50) ? "\x1b[38;5;78m" : (curPct >= 20 ? "\x1b[38;5;220m" : "\x1b[38;5;203m");
    xinfo_emit(out, "%-20s: ", "Charge Level");
    xinfo_append_bar(out, (double)curPct, 14, chgClr);
    xinfo_emit(out, " %lld%% (%s)\n", (long long)curPct, stateStr);

    if (designCap > 0 && rawMax > 0) {
        double healthPct = (100.0 * (double)rawMax) / (double)designCap;
        const char *hClr = (healthPct >= 80.0) ? "\x1b[38;5;114m" : (healthPct >= 65.0 ? "\x1b[38;5;220m" : "\x1b[38;5;203m");
        xinfo_emit(out, "%-20s: ", "Battery Health");
        xinfo_append_bar(out, healthPct, 14, hClr);
        xinfo_emit(out, " %.1f%% (%lld / %lld mAh)\n", healthPct, (long long)rawMax, (long long)designCap);
    }

    xinfo_emit(out, "%-20s: %lld mAh now | %lld mAh nominal\n",
               "Raw Capacity", (long long)rawCur, (long long)(nomCap > 0 ? nomCap : rawMax));

    if (isChg && ttf > 0 && ttf < 65535) {
        xinfo_emit(out, "%-20s: %lldh %02lldm to full\n", "Time Remaining", (long long)(ttf / 60), (long long)(ttf % 60));
    } else if (!extConn && tte > 0 && tte < 65535) {
        xinfo_emit(out, "%-20s: %lldh %02lldm to empty\n", "Time Remaining", (long long)(tte / 60), (long long)(tte % 60));
    } else {
        xinfo_emit(out, "%-20s: AC %s (%s)\n", "Power Source",
                   extConn ? "External Attached" : "On Battery",
                   chgCapable ? "Charge Capable" : "Non-Charging");
    }

    double volts = (double)voltageMv / 1000.0;
    double watts = (volts * (double)activeMa) / 1000.0;
    xinfo_emit(out, "%-20s: %.3f V  |  %+lld mA  |  %+.2f W\n",
               "Electricals", volts, (long long)activeMa, watts);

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

    // Try alternate path if device-tree is nested one level down on newer Darwin trees
    if (!dt) dt = IORegistryEntryFromPath(mainPort, "IODeviceTree:/device-tree");
    if (!prod) prod = IORegistryEntryFromPath(mainPort, "IODeviceTree:/device-tree/product");
    if (!chosen) chosen = IORegistryEntryFromPath(mainPort, "IODeviceTree:/device-tree/chosen");
    if (!carve) carve = IORegistryEntryFromPath(mainPort, "IODeviceTree:/device-tree/chosen/carveout-memory-map");

    CFMutableDictionaryRef rootProps = NULL, dtProps = NULL, prodProps = NULL, chosenProps = NULL;
    if (root) IORegistryEntryCreateCFProperties(root, &rootProps, kCFAllocatorDefault, 0);
    if (dt) IORegistryEntryCreateCFProperties(dt, &dtProps, kCFAllocatorDefault, 0);
    if (prod) IORegistryEntryCreateCFProperties(prod, &prodProps, kCFAllocatorDefault, 0);
    if (chosen) IORegistryEntryCreateCFProperties(chosen, &chosenProps, kCFAllocatorDefault, 0);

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
    if (root) IOObjectRelease(root);
    if (dt) IOObjectRelease(dt);
    if (prod) IOObjectRelease(prod);
    if (chosen) IOObjectRelease(chosen);
    if (carve) IOObjectRelease(carve);
}

void printSystemStats(void) {
    printSystemStats_to(nil);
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
        NSMutableString *left = [NSMutableString stringWithCapacity:4096];
        NSMutableString *right = [NSMutableString stringWithCapacity:8192];

        // Right column hardware queries are purely local IOKit reads (<5ms): populate first!
        printUSBStats_to(right);
        printBatteryStats_to(right);
        printSystemStats_to(right);
        const char *rightCStr = [right UTF8String];

        // Emit RAM + complete right column immediately
        printRAMStats_to(left);
        if (cb) cb([left UTF8String], rightCStr, ctx);

        printGPUStats_to(left);
        if (cb) cb([left UTF8String], rightCStr, ctx);

        printCPUStats_to(left);
        if (cb) cb([left UTF8String], rightCStr, ctx);

        XnuInfoDualBridgeCtx bridge = { cb, ctx, rightCStr };
        printNetworkStats_to(left, xinfo_dual_bridge_cb, &bridge);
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

static const char *xinfo_skip_leading_nl(const char *s) {
    return (s && s[0] == '\n') ? (s + 1) : (s ? s : "");
}

static void xinfo_tri_bridge_cb(const char *leftText, void *ctx) {
    XnuInfoTriBridgeCtx *b = (XnuInfoTriBridgeCtx *)ctx;
    if (b && b->cb) b->cb(xinfo_skip_leading_nl(leftText), b->col2Text, b->col3Text, b->ctx);
}

void xnu_info_run_tri_with_callback(XnuInfoTriProgressCb cb, void *ctx) {
    @autoreleasepool {
        NSMutableString *col1 = [NSMutableString stringWithCapacity:4096];
        NSMutableString *col2 = [NSMutableString stringWithCapacity:4096];
        NSMutableString *col3 = [NSMutableString stringWithCapacity:4096];

        // Columns 2 & 3 use pure local IOKit queries (<5ms): populate first
        printBatteryStats_to(col2);
        printSystemStats_to(col2);
        printUSBStats_to(col3);

        const char *c2 = xinfo_skip_leading_nl([col2 UTF8String]);
        const char *c3 = xinfo_skip_leading_nl([col3 UTF8String]);

        printRAMStats_to(col1);
        if (cb) cb(xinfo_skip_leading_nl([col1 UTF8String]), c2, c3, ctx);

        printGPUStats_to(col1);
        if (cb) cb(xinfo_skip_leading_nl([col1 UTF8String]), c2, c3, ctx);

        printCPUStats_to(col1);
        if (cb) cb(xinfo_skip_leading_nl([col1 UTF8String]), c2, c3, ctx);

        XnuInfoTriBridgeCtx bridge = { cb, ctx, c2, c3 };
        printNetworkStats_to(col1, xinfo_tri_bridge_cb, &bridge);
        xinfo_emit(col1, "\n");
        if (cb) cb(xinfo_skip_leading_nl([col1 UTF8String]), c2, c3, ctx);
    }
}

void xnu_info_run_with_callback(XnuInfoProgressCb cb, void *ctx) {
    @autoreleasepool {
        NSMutableString *buf = [NSMutableString stringWithCapacity:8192];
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
        printf("\n");
    }
    return 0;
}
#endif
