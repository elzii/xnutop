//
//  main.m
//  xnutop — live volume, memory, CPU, process and network monitor for macOS
//

#import <Foundation/Foundation.h>
#import <CoreServices/CoreServices.h>
#import <CoreFoundation/CoreFoundation.h>
#import <IOKit/IOKitLib.h>
#import <sys/statvfs.h>
#import <sys/stat.h>
#import <sys/attr.h>
#import <sys/mount.h>
#import <sys/ioctl.h>
#import <sys/sysctl.h>
#import <mach/mach.h>
#import <mach/mach_host.h>
#import <mach/processor_info.h>
#import <mach/mach_time.h>
#import <libproc.h>
#import <dirent.h>
#import <pwd.h>
#import <errno.h>
#import <signal.h>
#import <unistd.h>
#import <termios.h>
#import <poll.h>
#import <time.h>
#import <math.h>
#import <ctype.h>
#import <locale.h>
#import <pthread.h>
#import <arpa/inet.h>
#import <netdb.h>
#include "netmon.h"
#import "bluetooth.h"
#include "xnu_info.h"

// ---------------------------------------------------------------------------
// Forward declarations for private IOHIDEvent APIs (temperature sensors)
// ---------------------------------------------------------------------------
typedef struct __IOHIDEventSystemClient * IOHIDEventSystemClientRef;
typedef struct __IOHIDServiceClient * IOHIDServiceClientRef;
typedef struct __IOHIDEvent * IOHIDEventRef;

IOHIDEventSystemClientRef IOHIDEventSystemClientCreate(CFAllocatorRef allocator);
int IOHIDEventSystemClientSetMatching(IOHIDEventSystemClientRef client, CFDictionaryRef match);
CFArrayRef IOHIDEventSystemClientCopyServices(IOHIDEventSystemClientRef client);
IOHIDEventRef IOHIDServiceClientCopyEvent(IOHIDServiceClientRef service, int64_t type, int32_t options, int64_t to);
double IOHIDEventGetFloatValue(IOHIDEventRef event, int32_t field);
CFStringRef IOHIDServiceClientCopyProperty(IOHIDServiceClientRef service, CFStringRef property);

#define IOHIDEventFieldBase(type) ((type) << 16)
#define kIOHIDEventTypeTemperature 15

// ---------------------------------------------------------------------------
// Constants & Section Navigation
// ---------------------------------------------------------------------------
typedef enum {
    SEC_VOLUMES = 0,
    SEC_MEMORY,
    SEC_CPU_CORES,
    SEC_CPU_GRAPH,
    SEC_NET_CHART,
    SEC_BT_DEVICES,
    SEC_PROC,
    SEC_NET_PROC,
    SEC_COUNT
} SectionIndex;

static const char *kSectionNames[SEC_COUNT] = {
    "💽 Volumes :: Disk Monitor",
    "🧠 Memory :: RAM Monitor",
    "🟪 CPU :: Core Usage Monitor",
    "🟣 CPU :: Activity Graph",
    "🌐 NET :: Bandwidth Monitor",
    "🌀 BLUETOOTH :: Nearby Devices",
    "🔶 PROC :: Processes Monitor",
    "📡 NET :: Network Processes & Sockets"
};

#define MAX_CORES 64
#define SPARK_SAMPLES 16
#define ACTIVITY_SECONDS 60

// Braille Sparkline Transition Matrix (LOW: 1, MED: 2, HIGH: 3, MAX: 4, 0: idle)
// 0: idle ("⠤" or "⣀"), 1: 1-25% ("⣀"), 2: >25-50% ("⣤"), 3: >50-75% ("⣶"), 4: >75-100% ("⣿")
static const char *kBrailleSpark[5][5] = {
    /* 0       1       2       3       4 */
    { "⠤",    "⣠",    "⣠",    "⣰",    "⣸" }, // 0 to X
    { "⣄",    "⣀",    "⣠",    "⣰",    "⣸" }, // 1 to X
    { "⣄",    "⣄",    "⣤",    "⣴",    "⣼" }, // 2 to X
    { "⣆",    "⣆",    "⣦",    "⣶",    "⣾" }, // 3 to X
    { "⣇",    "⣇",    "⣧",    "⣷",    "⣿" }  // 4 to X
};

// ---------------------------------------------------------------------------
// Global state
// ---------------------------------------------------------------------------
static double get_time_sec(void);

static bool g_edge_fade_enabled = true;
static bool g_edge_peek_enabled = true;
static int  g_workspace_page = 0; // 0 = Dashboard, 1 = Info 1/2, 2 = Info 2/2
static bool g_proc_group_mode = false;
static SectionIndex g_search_target_sec = SEC_PROC;
static char g_proc_expanded[32][64];
static int  g_proc_expanded_count = 0;
static double g_proc_start_time = 0.0;

static volatile sig_atomic_t g_running = 1;
static volatile sig_atomic_t g_need_render = 0;
static volatile sig_atomic_t g_soft_render = 0;
static double g_interval = 2.0;
static bool g_show_hint = false;
static bool g_show_cpu_graph = false;
static bool g_proc_icons = false;
static bool g_once = false;

static pthread_mutex_t g_info_mutex = PTHREAD_MUTEX_INITIALIZER;
static char g_info_pages[2][3][32768] = {{{0}}};
static volatile bool g_info_loading = false;
static bool g_info_prewarmed = false;
static int  g_info_scroll = 0;
static int  g_info_total_lines = 0;
static int  g_info_visible_lines = 1;
static int  g_info_sb_col = -1;
static int  g_info_left_peek_w = 0;
static int  g_info_right_peek_w = 0;

typedef enum {
    DRAG_NONE = 0,
    DRAG_PROC,
    DRAG_NET_PROC,
    DRAG_BT,
    DRAG_INFO
} DragTarget;
static DragTarget g_drag_target = DRAG_NONE;
static int  g_last_left_w = 80;
static int  g_last_right_w = 80;
static int  g_last_right_peek = 0; // 7 when right 6-col peek gutter is active on Page 0

static bool g_proc_search_mode = false;
static bool g_kill_confirm_active = false;
static pid_t g_kill_target_pid = 0;
static char g_kill_target_name[128] = {0};
static char g_kill_error[128] = {0};

static bool g_proc_detail_active = false;
static bool g_show_statusline = true;
static bool g_zoomed = false;
static SectionIndex g_zoom_section = SEC_PROC;

// Escape Menu & Config Persistence (~/.config/xnutop/xnutop.conf)
#define MENU_ITEM_COUNT 6
static bool g_menu_active = false;
static int  g_menu_selected = 0; // 0..4 toggles/rate, 5 = Quit
static bool g_persist_settings = false;
static int  g_menu_last_box_w = 0;
static int  g_menu_last_pad_x = 0;
static int  g_menu_last_pad_y = 0;
static int  g_menu_item_rel_y[MENU_ITEM_COUNT] = {0};

typedef struct {
    bool has_net_if;
    char net_ifname[32];
    bool has_net_chart;
    bool net_show_chart;
    bool has_net_totals;
    bool net_lifetime_totals;
    bool has_net_sort;
    int  net_sort_col;
    bool net_sort_desc;
    bool has_bt_sort;
    int  bt_sort_col;
    bool bt_sort_desc;
    bool has_edge_fade;
    bool edge_fade;
    bool has_edge_peek;
    bool edge_peek;
    bool has_group_procs;
    bool group_procs;
    bool has_bt_sparkline;
    bool bt_sparkline;
    bool has_refresh;
    double refresh_interval;
} LoadedSubsysConfig;

static LoadedSubsysConfig g_loaded_subsys_cfg = {0};

// Network Process Inspector Modal state & async IP enrichment cache
static bool g_net_detail_active = false;
static pid_t g_net_detail_pid = 0;
static char g_net_detail_name[128] = {0};
static int g_net_detail_scroll = 0;
static int g_net_detail_body_total = 0;
static int g_net_detail_body_visible = 1;

typedef struct {
    char ip[64];
    char ptr[160];
    char org[128];
    char cidr[64];
    char asn[48];
    char country[32];
    bool loading;
    bool done;
} NetIpInfoEntry;

#define MAX_NET_IP_CACHE 64
static pthread_mutex_t g_net_ip_mutex = PTHREAD_MUTEX_INITIALIZER;
static NetIpInfoEntry g_net_ip_cache[MAX_NET_IP_CACHE];
static int g_net_ip_cache_count = 0;

static pthread_mutex_t g_trace_mutex = PTHREAD_MUTEX_INITIALIZER;
static char g_trace_ip[64] = {0};
static bool g_trace_running = false;
static char g_trace_lines[16][256];
static int g_trace_line_count = 0;

// Bluetooth Device Inspector Modal state & async MAC vendor lookup cache
static bool g_bt_detail_active = false;
static char g_bt_detail_addr[32] = {0};
static int g_bt_detail_scroll = 0;
static int g_bt_detail_body_total = 0;
static int g_bt_detail_body_visible = 1;

typedef struct {
    char mac[32];
    bool loading;
    bool done;
    bool ok;
    bool found;
    bool is_rand;
    bool is_private;
    char mac_prefix[16];
    char company[128];
    char address[192];
    char country[16];
    char block_start[32];
    char block_end[32];
    long long block_size;
    char block_type[32];
    char updated[32];
    char error_msg[96];
} MacLookupEntry;

#define MAX_MAC_CACHE 64
static pthread_mutex_t g_mac_mutex = PTHREAD_MUTEX_INITIALIZER;
static MacLookupEntry g_mac_cache[MAX_MAC_CACHE];
static int g_mac_cache_count = 0;
static int  g_proc_detail_scroll = 0;
static int  g_proc_detail_body_total = 0;
static int  g_proc_detail_body_visible = 20;

static bool g_proc_follow_sel = true;
static bool g_net_follow_sel = true;
static bool g_bt_follow_sel = true;
static int  g_last_proc_avail = 10;
static int  g_last_net_visible = 10;
static int  g_last_bt_visible = 10;

static SectionIndex g_current_section = SEC_CPU_CORES;
static int g_bt_scroll = 0;
static int g_net_proc_scroll = 0;
static int g_view_scroll = 0;

static SectionIndex next_visible_section(SectionIndex cur) {
    SectionIndex nxt = (SectionIndex)((cur + 1) % SEC_COUNT);
    if (nxt == SEC_CPU_GRAPH && !g_show_cpu_graph) {
        nxt = (SectionIndex)((nxt + 1) % SEC_COUNT);
    }
    return nxt;
}

static SectionIndex prev_visible_section(SectionIndex cur) {
    SectionIndex prv = (SectionIndex)((cur + SEC_COUNT - 1) % SEC_COUNT);
    if (prv == SEC_CPU_GRAPH && !g_show_cpu_graph) {
        prv = (SectionIndex)((prv + SEC_COUNT - 1) % SEC_COUNT);
    }
    return prv;
}

static struct termios g_orig_termios;
static bool g_termios_saved = false;

// ---------------------------------------------------------------------------
// Terminal management
// ---------------------------------------------------------------------------
static void restore_terminal(void) {
    if (g_termios_saved) {
        // Disable SGR mouse tracking + drag, leave alternate screen, restore cursor
        if (!g_once) {
            fputs("\033[?1002l\033[?1000l\033[?1006l\033[?1049l\033[?25h\033[0m", stdout);
        } else {
            fputs("\033[?25h\033[0m", stdout);
        }
        fflush(stdout);
        tcsetattr(STDIN_FILENO, TCSANOW, &g_orig_termios);
        g_termios_saved = false;
    }
}

static void setup_terminal(void) {
    if (!isatty(STDIN_FILENO)) return;
    if (tcgetattr(STDIN_FILENO, &g_orig_termios) == 0) {
        g_termios_saved = true;
        atexit(restore_terminal);

        struct termios raw = g_orig_termios;
        raw.c_lflag &= ~(ICANON | ECHO);
        raw.c_cc[VMIN] = 0;
        raw.c_cc[VTIME] = 0;
        tcsetattr(STDIN_FILENO, TCSANOW, &raw);

        if (!g_once) {
            // Alternate screen, clear screen, enable SGR mouse tracking + button-event drag, hide cursor
            fputs("\033[?1049h\033[2J\033[?1000h\033[?1002h\033[?1006h\033[?25l", stdout);
            fflush(stdout);
        }
    }
}

static void handle_int(int sig) {
    (void)sig;
    g_running = 0;
}

static void handle_winch(int sig) {
    (void)sig;
    g_need_render = 1;
}

static void get_terminal_size(int *out_cols, int *out_rows) {
    const char *colStr = getenv("COLUMNS");
    const char *rowStr = getenv("LINES");
    if (colStr && rowStr) {
        int c = atoi(colStr);
        int r = atoi(rowStr);
        if (c > 0 && r > 0) {
            *out_cols = c;
            *out_rows = r;
            return;
        }
    }
    struct winsize ws;
    if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 && ws.ws_row > 0) {
        *out_cols = ws.ws_col;
        *out_rows = ws.ws_row;
        return;
    }
    *out_cols = colStr ? atoi(colStr) : 80;
    *out_rows = rowStr ? atoi(rowStr) : 24;
    if (*out_cols < 40) *out_cols = 80;
    if (*out_rows < 10) *out_rows = 24;
}

static void format_human_bytes(uint64_t bytes, bool memory_style, char *out, size_t out_len) {
    if (!out || out_len == 0) return;
    const double base = memory_style ? 1024.0 : 1000.0;
    if (bytes < (uint64_t)base) {
        snprintf(out, out_len, "%llu %s", (unsigned long long)bytes, memory_style ? "bytes" : "B");
        return;
    }
    static const char *kUnits[5] = { "KB", "MB", "GB", "TB", "PB" };
    double val = (double)bytes / base;
    int u = 0;
    while (val >= base && u < 4) {
        val /= base;
        u++;
    }
    // Strip trailing ".00" / ".0" cleanly to match Finder/Activity Monitor style
    double rounded = round(val * 100.0) / 100.0;
    if (fabs(rounded - round(rounded)) < 0.005) {
        snprintf(out, out_len, "%.0f %s", round(rounded), kUnits[u]);
    } else if (fabs(val * 10.0 - round(val * 10.0)) < 0.05 || u <= 1) {
        snprintf(out, out_len, "%.1f %s", val, kUnits[u]);
    } else {
        snprintf(out, out_len, "%.2f %s", val, kUnits[u]);
    }
}

// ---------------------------------------------------------------------------
// Color helpers for Temperature and CPU Usage
// ---------------------------------------------------------------------------
static const char *color_for_temp(double fahrenheit) {
    if (fahrenheit < 105.0) return "\033[1;36m";       // Below 105: Cyan
    if (fahrenheit <= 124.0) return "\033[1;32m";      // 105 to 124: Green
    if (fahrenheit <= 144.0) return "\033[38;5;135m";  // 125 to 144: Purple
    if (fahrenheit <= 169.0) return "\033[1;33m";      // 145 to 169: Yellow
    if (fahrenheit <= 194.0) return "\033[38;5;208m";  // 170 to 194: Orange
    return "\033[1;31m";                               // 195 and above: Red
}

static const char *color_for_cpu_pct(double pct) {
    if (pct < 16.0) return "\033[1;36m";       // Below 16: Cyan
    if (pct <= 34.0) return "\033[1;34m";      // 16 to 34: Blue
    if (pct <= 50.0) return "\033[38;5;135m";  // 35 to 50: Purple
    if (pct <= 67.0) return "\033[1;33m";      // 51 to 67: Yellow
    if (pct <= 84.0) return "\033[38;5;208m";  // 68 to 84: Orange
    return "\033[1;91m";                       // 85 to 100: Bright Red
}

static int pct_to_level(double pct) {
    if (pct <= 0.5) return 0;
    if (pct <= 25.0) return 1;
    if (pct <= 50.0) return 2;
    if (pct <= 75.0) return 3;
    return 4;
}



// ---------------------------------------------------------------------------
// Volumes Data Model
// ---------------------------------------------------------------------------
typedef struct {
    NSString *name;
    uint64_t total;
    uint64_t used;
    uint64_t freeSpace;
    double pctUsed;
    int trend;
} VolumeInfo;

typedef struct {
    uint32_t length;
    off_t size;
    off_t free;
    off_t avail;
    off_t used;
} __attribute__((aligned(4), packed)) VolSpaceInfo;

static int get_volume_stats(const char *path, uint64_t *out_total, uint64_t *out_used, uint64_t *out_free) {
    struct attrlist al;
    memset(&al, 0, sizeof(al));
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.volattr = ATTR_VOL_INFO | ATTR_VOL_SIZE | ATTR_VOL_SPACEFREE | ATTR_VOL_SPACEAVAIL | ATTR_VOL_SPACEUSED;

    VolSpaceInfo vi;
    if (getattrlist(path, &al, &vi, sizeof(vi), 0) == 0 && vi.size > 0) {
        *out_total = (uint64_t)vi.size;
        *out_free = (uint64_t)vi.avail;
        uint64_t used = (uint64_t)vi.used;

        char resolved[PATH_MAX];
        if (realpath(path, resolved) && strcmp(resolved, "/") == 0) {
            VolSpaceInfo data_vi;
            if (getattrlist("/System/Volumes/Data", &al, &data_vi, sizeof(data_vi), 0) == 0) {
                used += (uint64_t)data_vi.used;
            }
        }
        if (used == 0 && vi.size >= vi.avail) {
            used = (uint64_t)(vi.size - vi.avail);
        }
        *out_used = used;
        return 0;
    }

    struct statfs sf;
    if (statfs(path, &sf) == 0 && sf.f_blocks > 0) {
        uint64_t bsize = sf.f_bsize;
        uint64_t total = (uint64_t)sf.f_blocks * bsize;
        uint64_t freeVal = (uint64_t)sf.f_bavail * bsize;
        uint64_t used = total >= freeVal ? total - freeVal : 0;
        *out_total = total;
        *out_free = freeVal;
        *out_used = used;
        return 0;
    }
    return -1;
}

static int collect_volumes(VolumeInfo **out, NSUInteger *count) {
    DIR *dir = opendir("/Volumes");
    if (!dir) return -1;

    NSMutableArray *names = [NSMutableArray array];
    struct dirent *ent;
    while ((ent = readdir(dir)) != NULL) {
        const char *nm = ent->d_name;
        if (nm[0] == '.') continue;
        NSString *path = [NSString stringWithFormat:@"/Volumes/%@", [NSString stringWithUTF8String:nm]];
        uint64_t total = 0, used = 0, freeSpace = 0;
        if (get_volume_stats([path UTF8String], &total, &used, &freeSpace) != 0) continue;
        [names addObject:[NSString stringWithUTF8String:nm]];
    }
    closedir(dir);

    NSUInteger n = [names count];
    VolumeInfo *arr = (VolumeInfo *)calloc(n ? n : 1, sizeof(VolumeInfo));
    for (NSUInteger i = 0; i < n; i++) {
        NSString *nm = names[i];
        arr[i].name = [nm retain];
        NSString *path = [NSString stringWithFormat:@"/Volumes/%@", nm];
        uint64_t total = 0, used = 0, freeSpace = 0;
        if (get_volume_stats([path UTF8String], &total, &used, &freeSpace) != 0) {
            arr[i].name = nil;
            continue;
        }
        double pct = (total > 0) ? ((double)used / (double)total) * 100.0 : 0.0;
        arr[i].total = total;
        arr[i].used = used;
        arr[i].freeSpace = freeSpace;
        arr[i].pctUsed = pct;
        arr[i].trend = 0;
    }

    NSUInteger real = 0;
    for (NSUInteger i = 0; i < n; i++) {
        if (arr[i].name != nil) {
            arr[real++] = arr[i];
        } else {
            [arr[i].name release];
        }
    }
    arr = realloc(arr, real * sizeof(VolumeInfo));
    *out = arr;
    *count = real;
    return 0;
}

static void free_volumes(VolumeInfo *vols, NSUInteger count) {
    for (NSUInteger i = 0; i < count; i++) {
        [vols[i].name release];
    }
    if (vols) free(vols);
}

static void compute_volume_trends(VolumeInfo *vols, NSUInteger count, VolumeInfo *prev, NSUInteger prevCount) {
    for (NSUInteger i = 0; i < count; i++) {
        vols[i].trend = 0;
        if (prev == NULL) continue;
        for (NSUInteger j = 0; j < prevCount; j++) {
            if ([vols[i].name isEqualToString:prev[j].name]) {
                int64_t delta = (int64_t)vols[i].used - (int64_t)prev[j].used;
                if (delta > 0)      vols[i].trend = +1;
                else if (delta < 0) vols[i].trend = -1;
                break;
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Memory Data Model
// ---------------------------------------------------------------------------
typedef struct {
    uint64_t total;
    uint64_t used;
    uint64_t available;
    uint64_t cached;
    uint64_t freeMem;
} MemoryStats;

typedef struct {
    const char *name;
    uint64_t size;
    uint64_t total;
    double pct;
    int trend;
} MemoryRow;

static int collect_memory(MemoryStats *out) {
    if (!out) return -1;
    uint64_t total_mem = 0;
    size_t len = sizeof(total_mem);
    if (sysctlbyname("hw.memsize", &total_mem, &len, NULL, 0) != 0 || total_mem == 0) return -1;

    mach_port_t host = mach_host_self();
    vm_size_t page_size = 0;
    if (host_page_size(host, &page_size) != KERN_SUCCESS || page_size == 0) return -1;

    vm_statistics64_data_t vm_stat;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm_stat, &count) != KERN_SUCCESS) return -1;

    uint64_t app = (vm_stat.internal_page_count > vm_stat.purgeable_count)
                 ? (uint64_t)(vm_stat.internal_page_count - vm_stat.purgeable_count) * page_size : 0;
    uint64_t wired = (uint64_t)vm_stat.wire_count * page_size;
    uint64_t compressed = (uint64_t)vm_stat.compressor_page_count * page_size;
    uint64_t used = app + wired + compressed;
    uint64_t cached = (uint64_t)(vm_stat.purgeable_count + vm_stat.external_page_count) * page_size;
    uint64_t free_mem = (uint64_t)vm_stat.free_count * page_size;
    uint64_t available = free_mem + cached;

    if (used > total_mem) used = total_mem;
    if (available > total_mem) available = total_mem;
    if (cached > total_mem) cached = total_mem;
    if (free_mem > total_mem) free_mem = total_mem;

    out->total = total_mem;
    out->used = used;
    out->available = available;
    out->cached = cached;
    out->freeMem = free_mem;
    return 0;
}

static void compute_memory_rows(const MemoryStats *curr, const MemoryStats *prev, MemoryRow rows[5]) {
    rows[0].name = "TOTAL";
    rows[0].size = curr->total;
    rows[0].total = curr->total;
    rows[0].pct = 100.0;
    rows[0].trend = 0;

    rows[1].name = "USED";
    rows[1].size = curr->used;
    rows[1].total = curr->total;
    rows[1].pct = (curr->total > 0) ? ((double)curr->used / (double)curr->total) * 100.0 : 0.0;
    if (prev) {
        int64_t d = (int64_t)curr->used - (int64_t)prev->used;
        rows[1].trend = (d > 0) ? +1 : ((d < 0) ? -1 : 0);
    } else rows[1].trend = 0;

    rows[2].name = "AVAILABLE";
    rows[2].size = curr->available;
    rows[2].total = curr->total;
    rows[2].pct = (curr->total > 0) ? ((double)curr->available / (double)curr->total) * 100.0 : 0.0;
    if (prev) {
        int64_t d = (int64_t)curr->available - (int64_t)prev->available;
        rows[2].trend = (d > 0) ? +1 : ((d < 0) ? -1 : 0);
    } else rows[2].trend = 0;

    rows[3].name = "CACHED";
    rows[3].size = curr->cached;
    rows[3].total = curr->total;
    rows[3].pct = (curr->total > 0) ? ((double)curr->cached / (double)curr->total) * 100.0 : 0.0;
    if (prev) {
        int64_t d = (int64_t)curr->cached - (int64_t)prev->cached;
        rows[3].trend = (d > 0) ? +1 : ((d < 0) ? -1 : 0);
    } else rows[3].trend = 0;

    rows[4].name = "FREE";
    rows[4].size = curr->freeMem;
    rows[4].total = curr->total;
    rows[4].pct = (curr->total > 0) ? ((double)curr->freeMem / (double)curr->total) * 100.0 : 0.0;
    if (prev) {
        int64_t d = (int64_t)curr->freeMem - (int64_t)prev->freeMem;
        rows[4].trend = (d > 0) ? +1 : ((d < 0) ? -1 : 0);
    } else rows[4].trend = 0;
}

// ---------------------------------------------------------------------------
// CPU & GPU Data Model
// ---------------------------------------------------------------------------
typedef struct {
    int core_index;
    const char *type_name; // "PERFORMANCE", "EFFICIENCY", "STANDARD"
    double temp_f;
    double cpu_pct;
    double history[SPARK_SAMPLES];
    char sparkline[32];
} CoreInfo;

typedef struct {
    int num_cores;
    int perf_cores;
    int eff_cores;
    double total_cpu_pct;
    double total_temp_f;
    char total_stats[32];
    double total_history[SPARK_SAMPLES];
    char total_sparkline[32];

    CoreInfo cores[MAX_CORES];

    // GPU
    double gpu_pct;
    double gpu_temp_f;
    double gpu_power_w;
    uint64_t gpu_mem_used;
    uint64_t gpu_mem_total;
    char gpu_stats[64];
} CpuGpuSnapshot;

static processor_cpu_load_info_t g_prev_cpu_ticks = NULL;
static natural_t g_prev_num_cpus = 0;
static double g_cpu_activity[ACTIVITY_SECONDS] = {0};

static IOHIDEventSystemClientRef g_hid_client = NULL;
typedef struct {
    IOHIDServiceClientRef svc;
    int mask; // bit 0: CPU die, bit 1: GPU die
} CachedThermalSensor;
static CachedThermalSensor g_hid_sensors[MAX_CORES * 2];
static int  g_hid_sensor_count = 0;
static bool g_hid_cache_ready = false;

static io_service_t g_gpu_accel_svcs[8] = {0};
static int  g_gpu_accel_cnt = 0;
static bool g_gpu_accel_ready = false;

static void cleanup_hardware_monitors(void) {
    for (int i = 0; i < g_hid_sensor_count; i++) {
        if (g_hid_sensors[i].svc) CFRelease(g_hid_sensors[i].svc);
        g_hid_sensors[i].svc = NULL;
    }
    g_hid_sensor_count = 0;
    g_hid_cache_ready = false;
    if (g_hid_client) {
        CFRelease(g_hid_client);
        g_hid_client = NULL;
    }
    for (int i = 0; i < g_gpu_accel_cnt; i++) {
        if (g_gpu_accel_svcs[i]) IOObjectRelease(g_gpu_accel_svcs[i]);
        g_gpu_accel_svcs[i] = 0;
    }
    g_gpu_accel_cnt = 0;
    g_gpu_accel_ready = false;
}

static void init_thermal_sensor_cache(void) {
    for (int i = 0; i < g_hid_sensor_count; i++) {
        if (g_hid_sensors[i].svc) CFRelease(g_hid_sensors[i].svc);
        g_hid_sensors[i].svc = NULL;
    }
    g_hid_sensor_count = 0;
    if (!g_hid_client) {
        g_hid_client = IOHIDEventSystemClientCreate(kCFAllocatorDefault);
        if (!g_hid_client) return;
        int page = 0xff00;
        int usage = 5;
        CFNumberRef pageNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &page);
        CFNumberRef usageNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &usage);
        const void *keys[2] = { CFSTR("PrimaryUsagePage"), CFSTR("PrimaryUsage") };
        const void *values[2] = { pageNum, usageNum };
        CFDictionaryRef dict = CFDictionaryCreate(kCFAllocatorDefault, keys, values, 2,
                                                  &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        IOHIDEventSystemClientSetMatching(g_hid_client, dict);
        CFRelease(dict);
        CFRelease(pageNum);
        CFRelease(usageNum);
    }
    CFArrayRef services = IOHIDEventSystemClientCopyServices(g_hid_client);
    if (!services) return;

    CFIndex count = CFArrayGetCount(services);
    for (CFIndex i = 0; i < count && g_hid_sensor_count < (int)(sizeof(g_hid_sensors) / sizeof(g_hid_sensors[0])); i++) {
        IOHIDServiceClientRef service = (IOHIDServiceClientRef)CFArrayGetValueAtIndex(services, i);
        CFStringRef name = IOHIDServiceClientCopyProperty(service, CFSTR("Product"));
        char nameBuf[128] = {0};
        if (name) {
            CFStringGetCString(name, nameBuf, sizeof(nameBuf), kCFStringEncodingUTF8);
            CFRelease(name);
        }
        int mask = 0;
        if (strstr(nameBuf, "tdie") || strstr(nameBuf, "TP0") || strstr(nameBuf, "TP1") || strstr(nameBuf, "CPU")) {
            mask |= 1;
        }
        if (strstr(nameBuf, "TP2g") || strstr(nameBuf, "TP1g") || strstr(nameBuf, "GPU")) {
            mask |= 2;
        }
        if (mask != 0) {
            CFRetain(service);
            g_hid_sensors[g_hid_sensor_count].svc = service;
            g_hid_sensors[g_hid_sensor_count].mask = mask;
            g_hid_sensor_count++;
        }
    }
    CFRelease(services);
    g_hid_cache_ready = true;
}

static void read_hardware_temperatures(double *out_total_temp, double out_core_temps[MAX_CORES], int num_cores, double *out_gpu_temp) {
    *out_total_temp = 135.0;
    for (int i = 0; i < num_cores; i++) out_core_temps[i] = 135.0;
    *out_gpu_temp = 130.0;

    if (!g_hid_cache_ready) {
        init_thermal_sensor_cache();
    }
    if (g_hid_sensor_count == 0) return;

    double die_temps[MAX_CORES];
    int die_count = 0;
    double gpu_sum = 0;
    int gpu_count = 0;

    for (int i = 0; i < g_hid_sensor_count; i++) {
        IOHIDEventRef event = IOHIDServiceClientCopyEvent(g_hid_sensors[i].svc, kIOHIDEventTypeTemperature, 0, 0);
        if (event) {
            double tempC = IOHIDEventGetFloatValue(event, IOHIDEventFieldBase(kIOHIDEventTypeTemperature));
            double tempF = tempC * 9.0 / 5.0 + 32.0;
            if (tempC > 10.0 && tempC < 125.0) {
                if ((g_hid_sensors[i].mask & 1) && die_count < MAX_CORES) {
                    die_temps[die_count++] = tempF;
                }
                if (g_hid_sensors[i].mask & 2) {
                    gpu_sum += tempF;
                    gpu_count++;
                }
            }
            CFRelease(event);
        }
    }

    if (die_count > 0) {
        double sum = 0;
        for (int i = 0; i < die_count; i++) sum += die_temps[i];
        *out_total_temp = sum / die_count;
        for (int i = 0; i < num_cores; i++) out_core_temps[i] = die_temps[i % die_count];
    }
    if (gpu_count > 0) {
        *out_gpu_temp = gpu_sum / gpu_count;
    } else {
        *out_gpu_temp = *out_total_temp - 2.0;
    }
}

static void init_gpu_accel_cache(void) {
    for (int i = 0; i < g_gpu_accel_cnt; i++) {
        if (g_gpu_accel_svcs[i]) IOObjectRelease(g_gpu_accel_svcs[i]);
        g_gpu_accel_svcs[i] = 0;
    }
    g_gpu_accel_cnt = 0;
    CFMutableDictionaryRef match = IOServiceMatching("IOAccelerator");
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) == KERN_SUCCESS && it) {
        io_service_t service;
        while ((service = IOIteratorNext(it)) != 0) {
            if (g_gpu_accel_cnt < 8) {
                g_gpu_accel_svcs[g_gpu_accel_cnt++] = service;
            } else {
                IOObjectRelease(service);
            }
        }
        IOObjectRelease(it);
    }
    g_gpu_accel_ready = true;
}

static void read_gpu_statistics(double *out_pct, double *out_power_w, uint64_t *out_used, uint64_t *out_total) {
    *out_pct = 0.0;
    *out_power_w = 0.5;
    *out_used = 0;

    static uint64_t cached_memsize = 0;
    if (cached_memsize == 0) {
        size_t len = sizeof(cached_memsize);
        sysctlbyname("hw.memsize", &cached_memsize, &len, NULL, 0);
    }
    *out_total = cached_memsize;

    if (!g_gpu_accel_ready) {
        init_gpu_accel_cache();
    }

    for (int i = 0; i < g_gpu_accel_cnt; i++) {
        CFMutableDictionaryRef props = NULL;
        if (IORegistryEntryCreateCFProperties(g_gpu_accel_svcs[i], &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) {
            CFDictionaryRef stats = (CFDictionaryRef)CFDictionaryGetValue(props, CFSTR("PerformanceStatistics"));
            if (stats) {
                CFNumberRef util = (CFNumberRef)CFDictionaryGetValue(stats, CFSTR("Device Utilization %"));
                if (util) {
                    int val = 0;
                    CFNumberGetValue(util, kCFNumberIntType, &val);
                    if (val > *out_pct) *out_pct = val;
                }
                CFNumberRef inUse = (CFNumberRef)CFDictionaryGetValue(stats, CFSTR("In use system memory"));
                if (inUse) {
                    uint64_t val = 0;
                    CFNumberGetValue(inUse, kCFNumberSInt64Type, &val);
                    if (val > *out_used) *out_used = val;
                }
            }
            CFRelease(props);
        } else {
            g_gpu_accel_ready = false; // Refresh cache on next poll if registry entry invalidated
        }
    }

    *out_power_w = 0.8 + (*out_pct / 100.0) * 19.5;
}

static void build_sparkline(const double history[SPARK_SAMPLES], char out_spark[32]) {
    int off = 0;
    for (int k = 0; k < 8; k++) {
        int l1 = pct_to_level(history[k * 2]);
        int l2 = pct_to_level(history[k * 2 + 1]);
        const char *ch = kBrailleSpark[l1][l2];
        off += sprintf(out_spark + off, "%s", ch);
    }
}

static void collect_cpu_gpu(CpuGpuSnapshot *cg, uint64_t mem_used, uint64_t mem_total) {
    // Determine core layout
    int num_cores = 0;
    size_t len = sizeof(num_cores);
    sysctlbyname("hw.ncpu", &num_cores, &len, NULL, 0);
    if (num_cores <= 0) num_cores = 1;
    if (num_cores > MAX_CORES) num_cores = MAX_CORES;
    cg->num_cores = num_cores;

    int p_cores = 0, e_cores = 0;
    len = sizeof(p_cores);
    if (sysctlbyname("hw.perflevel0.physicalcpu", &p_cores, &len, NULL, 0) == 0 && p_cores > 0) {
        len = sizeof(e_cores);
        sysctlbyname("hw.perflevel1.physicalcpu", &e_cores, &len, NULL, 0);
        cg->perf_cores = p_cores;
        cg->eff_cores = e_cores;
        snprintf(cg->total_stats, sizeof(cg->total_stats), "%d(%dP|%dE)", num_cores, p_cores, e_cores);
    } else {
        cg->perf_cores = num_cores;
        cg->eff_cores = 0;
        snprintf(cg->total_stats, sizeof(cg->total_stats), "%d Cores", num_cores);
    }

    // Read per-core CPU load
    natural_t cpus = 0;
    processor_info_array_t cpu_info;
    mach_msg_type_number_t num_cpu_info;
    kern_return_t kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &cpus, &cpu_info, &num_cpu_info);

    double total_user = 0, total_system = 0, total_idle = 0, total_nice = 0;
    if (kr == KERN_SUCCESS && cpus > 0) {
        processor_cpu_load_info_t curr = (processor_cpu_load_info_t)cpu_info;
        for (natural_t i = 0; i < (natural_t)num_cores && i < cpus; i++) {
            if (cg->eff_cores > 0 && i < (natural_t)cg->eff_cores) {
                cg->cores[i].type_name = "EFFICIENCY";
            } else if (i < (natural_t)(cg->eff_cores + cg->perf_cores)) {
                cg->cores[i].type_name = "PERFORMANCE";
            } else {
                cg->cores[i].type_name = "STANDARD";
            }
            cg->cores[i].core_index = i;

            if (g_prev_cpu_ticks && i < g_prev_num_cpus) {
                uint64_t u = curr[i].cpu_ticks[CPU_STATE_USER] - g_prev_cpu_ticks[i].cpu_ticks[CPU_STATE_USER];
                uint64_t s = curr[i].cpu_ticks[CPU_STATE_SYSTEM] - g_prev_cpu_ticks[i].cpu_ticks[CPU_STATE_SYSTEM];
                uint64_t id = curr[i].cpu_ticks[CPU_STATE_IDLE] - g_prev_cpu_ticks[i].cpu_ticks[CPU_STATE_IDLE];
                uint64_t ni = curr[i].cpu_ticks[CPU_STATE_NICE] - g_prev_cpu_ticks[i].cpu_ticks[CPU_STATE_NICE];
                uint64_t tot = u + s + id + ni;
                double pct = tot > 0 ? (double)(u + s + ni) / tot * 100.0 : 0.0;
                cg->cores[i].cpu_pct = pct;

                total_user += u; total_system += s; total_idle += id; total_nice += ni;
            } else {
                cg->cores[i].cpu_pct = 0.0;
            }

            // Shift sparkline history
            for (int k = 0; k < SPARK_SAMPLES - 1; k++) {
                cg->cores[i].history[k] = cg->cores[i].history[k + 1];
            }
            cg->cores[i].history[SPARK_SAMPLES - 1] = cg->cores[i].cpu_pct;
            build_sparkline(cg->cores[i].history, cg->cores[i].sparkline);
        }

        double all_tot = total_user + total_system + total_idle + total_nice;
        cg->total_cpu_pct = all_tot > 0 ? (total_user + total_system + total_nice) / all_tot * 100.0 : 0.0;

        // Save prev ticks
        if (!g_prev_cpu_ticks || g_prev_num_cpus != cpus) {
            free(g_prev_cpu_ticks);
            g_prev_cpu_ticks = (processor_cpu_load_info_t)malloc(sizeof(processor_cpu_load_info_data_t) * cpus);
            g_prev_num_cpus = cpus;
        }
        for (natural_t i = 0; i < cpus; i++) g_prev_cpu_ticks[i] = curr[i];
        vm_deallocate(mach_task_self(), (vm_address_t)cpu_info, num_cpu_info * sizeof(integer_t));
    }

    // Shift total sparkline history
    for (int k = 0; k < SPARK_SAMPLES - 1; k++) {
        cg->total_history[k] = cg->total_history[k + 1];
    }
    cg->total_history[SPARK_SAMPLES - 1] = cg->total_cpu_pct;
    build_sparkline(cg->total_history, cg->total_sparkline);

    // Update 60-second activity history
    for (int k = 0; k < ACTIVITY_SECONDS - 1; k++) {
        g_cpu_activity[k] = g_cpu_activity[k + 1];
    }
    g_cpu_activity[ACTIVITY_SECONDS - 1] = cg->total_cpu_pct;

    // Read hardware temps
    double core_temps[MAX_CORES];
    read_hardware_temperatures(&cg->total_temp_f, core_temps, num_cores, &cg->gpu_temp_f);
    for (int i = 0; i < num_cores; i++) cg->cores[i].temp_f = core_temps[i];

    // Read GPU stats
    read_gpu_statistics(&cg->gpu_pct, &cg->gpu_power_w, &cg->gpu_mem_used, &cg->gpu_mem_total);
    uint64_t usedG = (mem_used + (uint64_t)512 * 1024 * 1024) / ((uint64_t)1024 * 1024 * 1024);
    uint64_t totG = (mem_total + (uint64_t)512 * 1024 * 1024) / ((uint64_t)1024 * 1024 * 1024);
    if (totG == 0 && cg->gpu_mem_total > 0) {
        totG = (cg->gpu_mem_total + (uint64_t)512 * 1024 * 1024) / ((uint64_t)1024 * 1024 * 1024);
    }
    if (usedG > totG) usedG = totG;
    double pwr = ceil(cg->gpu_power_w * 10.0) / 10.0;
    snprintf(cg->gpu_stats, sizeof(cg->gpu_stats), "%04.1f\033[38;5;244mW\033[0m %02llu/%02llu\033[38;5;244mGB\033[0m ",
             pwr, usedG, totG);
}

// ---------------------------------------------------------------------------
// Processes Data Model
// ---------------------------------------------------------------------------
typedef struct {
    pid_t pid;
    uint64_t total_time;
    uint64_t gpu_time_ns;
    uint64_t mem_bytes;
    char name[64];
    double cpu_pct;
    double gpu_pct;
    double mem_pct;
    bool is_user;
    bool has_taskinfo;
    double first_seen;
    int group_count;
    bool is_group_parent;
    bool is_expanded;
    bool is_group_child;
} ProcessEntry;

typedef struct {
    int user_procs;
    double user_cpu_pct;
    double user_cpu_raw;
    double user_mem_pct;
    double user_gpu_pct;
    int sys_procs;
    double sys_cpu_pct;
    double sys_cpu_raw;
    double sys_mem_pct;
    double sys_gpu_pct;
    bool valid;
} ProcSummaryStats;

static ProcSummaryStats g_proc_summary = {0};
static bool g_proc_cpu_per_core = true;

static ProcessEntry *g_prev_procs = NULL;
static int g_prev_proc_count = 0;
static uint64_t g_prev_proc_ts = 0;

static ProcessEntry *g_filtered_procs = NULL;
static int g_filtered_count = 0;

static int g_proc_sort_col = 0; // 0: CPU%, 1: MEM%, 2: PID, 3: NAME, 4: GPU%
static int g_proc_sort_asc = 0; // 0: desc, 1: asc
static int g_proc_scroll = 0;
static int g_proc_selected = 0;
static char g_search_query[64] = {0};

#define PROC_HIST_SLOTS 512
#define PROC_HIST_LEN   36

typedef struct {
    pid_t pid;
    double cpu[PROC_HIST_LEN];
    double mem[PROC_HIST_LEN];
    int count;
    uint64_t gen;
} ProcHistSlot;

static ProcHistSlot g_proc_hist[PROC_HIST_SLOTS];
static uint64_t g_proc_hist_gen = 0;

static void record_proc_history(pid_t pid, double cpu_pct, double mem_pct, uint64_t gen) {
    int free_idx = -1, oldest_idx = 0;
    uint64_t oldest_gen = UINT64_MAX;
    for (int i = 0; i < PROC_HIST_SLOTS; i++) {
        if (g_proc_hist[i].pid == pid) {
            ProcHistSlot *s = &g_proc_hist[i];
            if (s->count < PROC_HIST_LEN) {
                s->cpu[s->count] = cpu_pct;
                s->mem[s->count] = mem_pct;
                s->count++;
            } else {
                memmove(&s->cpu[0], &s->cpu[1], sizeof(double) * (PROC_HIST_LEN - 1));
                memmove(&s->mem[0], &s->mem[1], sizeof(double) * (PROC_HIST_LEN - 1));
                s->cpu[PROC_HIST_LEN - 1] = cpu_pct;
                s->mem[PROC_HIST_LEN - 1] = mem_pct;
            }
            s->gen = gen;
            return;
        }
        if (g_proc_hist[i].pid <= 0 && free_idx == -1) free_idx = i;
        if (g_proc_hist[i].gen < oldest_gen) {
            oldest_gen = g_proc_hist[i].gen;
            oldest_idx = i;
        }
    }
    int slot = (free_idx != -1) ? free_idx : oldest_idx;
    memset(&g_proc_hist[slot], 0, sizeof(ProcHistSlot));
    g_proc_hist[slot].pid = pid;
    g_proc_hist[slot].cpu[0] = cpu_pct;
    g_proc_hist[slot].mem[0] = mem_pct;
    g_proc_hist[slot].count = 1;
    g_proc_hist[slot].gen = gen;
}

static void get_proc_history(pid_t pid, double cpu_out[PROC_HIST_LEN], double mem_out[PROC_HIST_LEN], int *count_out) {
    for (int i = 0; i < PROC_HIST_SLOTS; i++) {
        if (g_proc_hist[i].pid == pid) {
            memcpy(cpu_out, g_proc_hist[i].cpu, sizeof(double) * PROC_HIST_LEN);
            memcpy(mem_out, g_proc_hist[i].mem, sizeof(double) * PROC_HIST_LEN);
            *count_out = g_proc_hist[i].count;
            return;
        }
    }
    memset(cpu_out, 0, sizeof(double) * PROC_HIST_LEN);
    memset(mem_out, 0, sizeof(double) * PROC_HIST_LEN);
    *count_out = 0;
}

static int proc_compare(const void *a, const void *b) {
    const ProcessEntry *pa = (const ProcessEntry *)a;
    const ProcessEntry *pb = (const ProcessEntry *)b;
    int res = 0;
    if (g_proc_sort_col == 0) { // CPU%
        double diff = pb->cpu_pct - pa->cpu_pct;
        if (fabs(diff) > 0.05) {
            res = (diff > 0) ? 1 : -1;
        } else {
            double mdiff = pb->mem_pct - pa->mem_pct;
            if (fabs(mdiff) > 0.05) res = (mdiff > 0) ? 1 : -1;
            else res = (pb->pid > pa->pid) ? 1 : -1;
        }
    } else if (g_proc_sort_col == 1) { // MEM%
        double diff = pb->mem_pct - pa->mem_pct;
        if (fabs(diff) > 0.05) {
            res = (diff > 0) ? 1 : -1;
        } else {
            double cdiff = pb->cpu_pct - pa->cpu_pct;
            if (fabs(cdiff) > 0.05) res = (cdiff > 0) ? 1 : -1;
            else res = (pb->pid > pa->pid) ? 1 : -1;
        }
    } else if (g_proc_sort_col == 2) { // PID
        res = (pa->pid > pb->pid) ? 1 : (pa->pid < pb->pid ? -1 : 0);
    } else if (g_proc_sort_col == 3) { // NAME
        res = strcasecmp(pa->name, pb->name);
    } else if (g_proc_sort_col == 4) { // GPU%
        double diff = pb->gpu_pct - pa->gpu_pct;
        if (fabs(diff) > 0.05) {
            res = (diff > 0) ? 1 : -1;
        } else {
            double cdiff = pb->cpu_pct - pa->cpu_pct;
            if (fabs(cdiff) > 0.05) res = (cdiff > 0) ? 1 : -1;
            else res = (pb->pid > pa->pid) ? 1 : -1;
        }
    }
    return g_proc_sort_asc ? -res : res;
}

static bool is_proc_group_expanded(const char *name) {
    for (int i = 0; i < g_proc_expanded_count; i++) {
        if (strcasecmp(g_proc_expanded[i], name) == 0) return true;
    }
    return false;
}

static bool toggle_proc_selected_group_expand(void) {
    if (!g_proc_group_mode || g_filtered_count <= 0 || g_proc_selected < 0 || g_proc_selected >= g_filtered_count) {
        return false;
    }
    ProcessEntry *sel = &g_filtered_procs[g_proc_selected];
    if (!sel->is_group_parent && !sel->is_group_child) return false;
    int found = -1;
    for (int i = 0; i < g_proc_expanded_count; i++) {
        if (strcasecmp(g_proc_expanded[i], sel->name) == 0) { found = i; break; }
    }
    if (found >= 0) {
        for (int i = found; i < g_proc_expanded_count - 1; i++) {
            snprintf(g_proc_expanded[i], sizeof(g_proc_expanded[i]), "%s", g_proc_expanded[i + 1]);
        }
        g_proc_expanded_count--;
    } else if (g_proc_expanded_count < 32) {
        snprintf(g_proc_expanded[g_proc_expanded_count++], sizeof(g_proc_expanded[0]), "%s", sel->name);
    }
    return true;
}

static void apply_process_filter(void) {
    free(g_filtered_procs);
    if (!g_prev_procs || g_prev_proc_count <= 0) {
        g_filtered_procs = NULL;
        g_filtered_count = 0;
        g_proc_selected = 0;
        g_proc_scroll = 0;
        return;
    }

    ProcessEntry *matched = (ProcessEntry *)malloc(sizeof(ProcessEntry) * (size_t)g_prev_proc_count);
    int matched_cnt = 0;
    for (int i = 0; i < g_prev_proc_count; i++) {
        if (g_search_query[0] != '\0') {
            char pidBuf[16];
            snprintf(pidBuf, sizeof(pidBuf), "%d", g_prev_procs[i].pid);
            if (!strcasestr(g_prev_procs[i].name, g_search_query) && !strstr(pidBuf, g_search_query)) {
                continue;
            }
        }
        ProcessEntry pe = g_prev_procs[i];
        pe.group_count = 1;
        pe.is_group_parent = false;
        pe.is_expanded = false;
        pe.is_group_child = false;
        matched[matched_cnt++] = pe;
    }

    if (!g_proc_group_mode) {
        g_filtered_procs = matched;
        g_filtered_count = matched_cnt;
        qsort(g_filtered_procs, (size_t)g_filtered_count, sizeof(ProcessEntry), proc_compare);
    } else {
        ProcessEntry *parents = (ProcessEntry *)malloc(sizeof(ProcessEntry) * (size_t)(matched_cnt > 0 ? matched_cnt : 1));
        int pcnt = 0;
        for (int i = 0; i < matched_cnt; i++) {
            int found = -1;
            for (int k = 0; k < pcnt; k++) {
                if (strcasecmp(parents[k].name, matched[i].name) == 0) { found = k; break; }
            }
            if (found < 0) {
                ProcessEntry pr = matched[i];
                pr.group_count = 1;
                pr.is_group_parent = true;
                pr.is_expanded = is_proc_group_expanded(pr.name);
                parents[pcnt++] = pr;
            } else {
                ProcessEntry *pr = &parents[found];
                pr->cpu_pct += matched[i].cpu_pct;
                pr->gpu_pct += matched[i].gpu_pct;
                if (pr->gpu_pct > 100.0) pr->gpu_pct = 100.0;
                pr->mem_pct += matched[i].mem_pct;
                pr->mem_bytes += matched[i].mem_bytes;
                pr->total_time += matched[i].total_time;
                if (matched[i].first_seen > pr->first_seen) pr->first_seen = matched[i].first_seen;
                pr->group_count++;
            }
        }
        qsort(parents, (size_t)pcnt, sizeof(ProcessEntry), proc_compare);

        int cap = matched_cnt + pcnt;
        g_filtered_procs = (ProcessEntry *)malloc(sizeof(ProcessEntry) * (size_t)(cap > 0 ? cap : 1));
        g_filtered_count = 0;
        for (int k = 0; k < pcnt; k++) {
            if (parents[k].group_count == 1) parents[k].is_group_parent = false;
            g_filtered_procs[g_filtered_count++] = parents[k];
            if (parents[k].is_group_parent && parents[k].is_expanded) {
                ProcessEntry children[128];
                int ccnt = 0;
                for (int i = 0; i < matched_cnt && ccnt < 128; i++) {
                    if (strcasecmp(matched[i].name, parents[k].name) == 0) {
                        ProcessEntry cr = matched[i];
                        cr.is_group_child = true;
                        children[ccnt++] = cr;
                    }
                }
                qsort(children, (size_t)ccnt, sizeof(ProcessEntry), proc_compare);
                for (int c = 0; c < ccnt; c++) {
                    g_filtered_procs[g_filtered_count++] = children[c];
                }
            }
        }
        free(parents);
        free(matched);
    }

    if (g_filtered_count == 0) {
        g_proc_selected = 0;
        g_proc_scroll = 0;
    } else if (g_proc_selected >= g_filtered_count) {
        g_proc_selected = g_filtered_count - 1;
    }
}

static int get_logical_cpu_count(void) {
    static int cached_ncpu = 0;
    if (cached_ncpu <= 0) {
        size_t len = sizeof(cached_ncpu);
        if (sysctlbyname("hw.ncpu", &cached_ncpu, &len, NULL, 0) != 0 || cached_ncpu <= 0) {
            cached_ncpu = 1;
        }
    }
    return cached_ncpu;
}

typedef struct {
    pid_t pid;
    uint64_t gpu_time_ns;
} PidGpuTime;

#define MAX_PID_GPU_ENTRIES 512

static uint64_t sum_agx_client_gpu_time(io_registry_entry_t child, char *api_out, size_t api_len) {
    uint64_t sum_ns = 0;
    CFTypeRef usageRef = IORegistryEntryCreateCFProperty(child, CFSTR("AppUsage"), kCFAllocatorDefault, 0);
    if (usageRef && CFGetTypeID(usageRef) == CFArrayGetTypeID()) {
        CFArrayRef arr = (CFArrayRef)usageRef;
        CFIndex cnt = CFArrayGetCount(arr);
        for (CFIndex i = 0; i < cnt; i++) {
            CFTypeRef elem = CFArrayGetValueAtIndex(arr, i);
            if (elem && CFGetTypeID(elem) == CFDictionaryGetTypeID()) {
                CFDictionaryRef d = (CFDictionaryRef)elem;
                CFNumberRef gpuTime = (CFNumberRef)CFDictionaryGetValue(d, CFSTR("accumulatedGPUTime"));
                if (gpuTime) {
                    int64_t val = 0;
                    CFNumberGetValue(gpuTime, kCFNumberSInt64Type, &val);
                    if (val > 0) sum_ns += (uint64_t)val;
                }
                if (api_out && api_len > 0 && api_out[0] == '\0') {
                    CFStringRef apiStr = (CFStringRef)CFDictionaryGetValue(d, CFSTR("API"));
                    if (apiStr && CFGetTypeID(apiStr) == CFStringGetTypeID()) {
                        CFStringGetCString(apiStr, api_out, (CFIndex)api_len, kCFStringEncodingUTF8);
                    }
                }
            }
        }
    }
    if (usageRef) CFRelease(usageRef);
    return sum_ns;
}

static int collect_all_pid_gpu_times(PidGpuTime *entries, int max_entries) {
    if (!entries || max_entries <= 0) return 0;
    mach_port_t mainPort = MACH_PORT_NULL;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (IOMainPort(MACH_PORT_NULL, &mainPort) != KERN_SUCCESS) return 0;
#pragma clang diagnostic pop

    CFMutableDictionaryRef matchDict = IOServiceMatching("AGXAccelerator");
    if (!matchDict) return 0;

    int count = 0;
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(mainPort, matchDict, &it) == KERN_SUCCESS && it) {
        io_registry_entry_t agx = 0;
        while ((agx = IOIteratorNext(it)) != 0) {
            io_iterator_t childIt = 0;
            if (IORegistryEntryGetChildIterator(agx, kIOServicePlane, &childIt) == KERN_SUCCESS && childIt) {
                io_registry_entry_t child = 0;
                while ((child = IOIteratorNext(childIt)) != 0) {
                    CFTypeRef creatorRef = IORegistryEntryCreateCFProperty(child, CFSTR("IOUserClientCreator"), kCFAllocatorDefault, 0);
                    if (creatorRef && CFGetTypeID(creatorRef) == CFStringGetTypeID()) {
                        char cbuf[128] = {0};
                        CFStringGetCString((CFStringRef)creatorRef, cbuf, sizeof(cbuf), kCFStringEncodingUTF8);
                        int cpid = 0;
                        if (sscanf(cbuf, "pid %d,", &cpid) == 1 && cpid > 0) {
                            uint64_t tns = sum_agx_client_gpu_time(child, NULL, 0);
                            if (tns > 0) {
                                bool merged = false;
                                for (int k = 0; k < count; k++) {
                                    if (entries[k].pid == (pid_t)cpid) {
                                        entries[k].gpu_time_ns += tns;
                                        merged = true;
                                        break;
                                    }
                                }
                                if (!merged && count < max_entries) {
                                    entries[count].pid = (pid_t)cpid;
                                    entries[count].gpu_time_ns = tns;
                                    count++;
                                }
                            }
                        }
                    }
                    if (creatorRef) CFRelease(creatorRef);
                    IOObjectRelease(child);
                }
                IOObjectRelease(childIt);
            }
            IOObjectRelease(agx);
        }
        IOObjectRelease(it);
    }
    return count;
}

static int cmp_pid_gpu_entry(const void *a, const void *b) {
    pid_t pa = ((const PidGpuTime *)a)->pid;
    pid_t pb = ((const PidGpuTime *)b)->pid;
    return (pa > pb) - (pa < pb);
}

static int cmp_kinfo_by_pid(const void *a, const void *b) {
    pid_t pa = ((const struct kinfo_proc *)a)->kp_proc.p_pid;
    pid_t pb = ((const struct kinfo_proc *)b)->kp_proc.p_pid;
    return (pa > pb) - (pa < pb);
}

static const ProcessEntry *find_prev_proc_sorted(pid_t pid) {
    if (!g_prev_procs || g_prev_proc_count <= 0) return NULL;
    int lo = 0, hi = g_prev_proc_count - 1;
    while (lo <= hi) {
        int mid = lo + (hi - lo) / 2;
        pid_t mp = g_prev_procs[mid].pid;
        if (mp == pid) return &g_prev_procs[mid];
        if (mp < pid) lo = mid + 1;
        else hi = mid - 1;
    }
    return NULL;
}

static uint64_t lookup_pid_gpu_ns(pid_t pid, const PidGpuTime *entries, int count) {
    int lo = 0, hi = count - 1;
    while (lo <= hi) {
        int mid = lo + (hi - lo) / 2;
        pid_t mp = entries[mid].pid;
        if (mp == pid) return entries[mid].gpu_time_ns;
        if (mp < pid) lo = mid + 1;
        else hi = mid - 1;
    }
    return 0;
}

static void collect_processes(uint64_t total_ram) {
    uint64_t now_ts = mach_absolute_time();
    static mach_timebase_info_data_t tb = {0};
    if (tb.denom == 0) mach_timebase_info(&tb);

    double elapsed_sec = 0.0;
    if (g_prev_proc_ts > 0 && now_ts > g_prev_proc_ts) {
        uint64_t diff_mach = now_ts - g_prev_proc_ts;
        uint64_t diff_ns = (diff_mach * tb.numer) / tb.denom;
        elapsed_sec = (double)diff_ns / 1000000000.0;
    }

    if (elapsed_sec <= 0.05 && g_prev_procs) {
        apply_process_filter();
        return;
    }

    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t ksz = 0;
    if (sysctl(mib, 4, NULL, &ksz, NULL, 0) != 0 || ksz == 0) return;
    struct kinfo_proc *kprocs = (struct kinfo_proc *)malloc(ksz);
    if (!kprocs) return;
    if (sysctl(mib, 4, kprocs, &ksz, NULL, 0) != 0) {
        free(kprocs);
        return;
    }
    int count = (int)(ksz / sizeof(struct kinfo_proc));
    if (count <= 0) {
        free(kprocs);
        return;
    }

    // Sort kprocs once by PID so duplicate check is O(1) and g_prev_procs stays sorted for O(log N) binary search
    qsort(kprocs, (size_t)count, sizeof(struct kinfo_proc), cmp_kinfo_by_pid);

    ProcessEntry *curr = (ProcessEntry *)calloc((size_t)count, sizeof(ProcessEntry));
    if (!curr) {
        free(kprocs);
        return;
    }
    int valid = 0;

    PidGpuTime gpu_map[MAX_PID_GPU_ENTRIES];
    int gpu_map_cnt = collect_all_pid_gpu_times(gpu_map, MAX_PID_GPU_ENTRIES);
    if (gpu_map_cnt > 1) {
        qsort(gpu_map, (size_t)gpu_map_cnt, sizeof(PidGpuTime), cmp_pid_gpu_entry);
    }
    uid_t my_uid = getuid();
    int ncpu = get_logical_cpu_count();

    ProcSummaryStats summary;
    memset(&summary, 0, sizeof(summary));

    double sample_now_sec = get_time_sec();
    pid_t last_p = -1;
    for (int i = 0; i < count; i++) {
        pid_t p = kprocs[i].kp_proc.p_pid;
        if (p <= 0 || p == last_p) continue;
        last_p = p;

        uid_t puid = kprocs[i].kp_eproc.e_ucred.cr_uid;
        bool is_user = (my_uid >= 500) ? (puid == my_uid) : (puid >= 500 && puid < 65534);

        const ProcessEntry *prev = find_prev_proc_sorted(p);
        curr[valid].pid = p;
        curr[valid].is_user = is_user;
        curr[valid].gpu_time_ns = lookup_pid_gpu_ns(p, gpu_map, gpu_map_cnt);
        curr[valid].first_seen = prev ? prev->first_seen : sample_now_sec;

        proc_name(p, curr[valid].name, sizeof(curr[valid].name));
        if (curr[valid].name[0] == '\0' && kprocs[i].kp_proc.p_comm[0] != '\0') {
            snprintf(curr[valid].name, sizeof(curr[valid].name), "%s", kprocs[i].kp_proc.p_comm);
        }
        if (curr[valid].name[0] == '\0') {
            snprintf(curr[valid].name, sizeof(curr[valid].name), "PID %d", p);
        }

        struct proc_taskinfo ti;
        if (proc_pidinfo(p, PROC_PIDTASKINFO, 0, &ti, sizeof(ti)) == sizeof(ti)) {
            curr[valid].has_taskinfo = true;
            curr[valid].total_time = ((ti.pti_total_user + ti.pti_total_system) * tb.numer) / tb.denom;
            curr[valid].mem_bytes = ti.pti_resident_size;
            curr[valid].mem_pct = total_ram > 0 ? ((double)ti.pti_resident_size / (double)total_ram) * 100.0 : 0.0;

            if (elapsed_sec > 0.05 && prev && prev->has_taskinfo && curr[valid].total_time >= prev->total_time) {
                uint64_t dt_ns = curr[valid].total_time - prev->total_time;
                curr[valid].cpu_pct = (double)dt_ns / (elapsed_sec * 1000000000.0) * 100.0;
            }
        } else {
            curr[valid].has_taskinfo = false;
        }

        double gpu_pct = 0.0;
        if (elapsed_sec > 0.05 && prev && curr[valid].gpu_time_ns >= prev->gpu_time_ns) {
            uint64_t gpu_dt_ns = curr[valid].gpu_time_ns - prev->gpu_time_ns;
            gpu_pct = (double)gpu_dt_ns / (elapsed_sec * 1000000000.0) * 100.0;
            if (gpu_pct > 100.0) gpu_pct = 100.0;
        }
        curr[valid].gpu_pct = gpu_pct;

        if (is_user) {
            summary.user_procs++;
            summary.user_cpu_raw += curr[valid].cpu_pct;
            summary.user_cpu_pct += curr[valid].cpu_pct / (double)ncpu;
            summary.user_mem_pct += curr[valid].mem_pct;
            summary.user_gpu_pct += gpu_pct;
        } else {
            summary.sys_procs++;
            summary.sys_cpu_raw += curr[valid].cpu_pct;
            summary.sys_cpu_pct += curr[valid].cpu_pct / (double)ncpu;
            summary.sys_mem_pct += curr[valid].mem_pct;
            summary.sys_gpu_pct += gpu_pct;
        }
        valid++;
    }
    free(kprocs);

    if (summary.user_cpu_pct > 100.0) summary.user_cpu_pct = 100.0;
    if (summary.user_mem_pct > 100.0) summary.user_mem_pct = 100.0;
    if (summary.user_gpu_pct > 100.0) summary.user_gpu_pct = 100.0;
    if (summary.sys_cpu_pct > 100.0) summary.sys_cpu_pct = 100.0;
    if (summary.sys_mem_pct > 100.0) summary.sys_mem_pct = 100.0;
    if (summary.sys_gpu_pct > 100.0) summary.sys_gpu_pct = 100.0;
    summary.valid = true;

    free(g_prev_procs);
    g_prev_procs = curr;
    g_prev_proc_count = valid;
    g_prev_proc_ts = now_ts;
    g_proc_summary = summary;

    if (elapsed_sec > 0.05) {
        g_proc_hist_gen++;
        for (int i = 0; i < valid; i++) {
            record_proc_history(curr[i].pid, curr[i].cpu_pct, curr[i].mem_pct, g_proc_hist_gen);
        }
    }

    apply_process_filter();
}

// ---------------------------------------------------------------------------
// Rendering
// ---------------------------------------------------------------------------
#define MAX_BUFFER_LINES 512
#define LINE_BUFFER_LEN 2048

static char g_left_lines[MAX_BUFFER_LINES][LINE_BUFFER_LEN];
static int  g_left_line_count = 0;

static char g_right_lines[MAX_BUFFER_LINES][LINE_BUFFER_LEN];
static int  g_right_line_count = 0;

static char g_render_lines[MAX_BUFFER_LINES][LINE_BUFFER_LEN];
static int  g_total_render_lines = 0;

static int  g_sec_start[SEC_COUNT];
static int  g_sec_end[SEC_COUNT];

static void buf_left_line(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void buf_left_line(const char *fmt, ...) {
    if (g_left_line_count >= MAX_BUFFER_LINES) return;
    va_list args;
    va_start(args, fmt);
    vsnprintf(g_left_lines[g_left_line_count++], LINE_BUFFER_LEN, fmt, args);
    va_end(args);
}

static void buf_right_line(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void buf_right_line(const char *fmt, ...) {
    if (g_right_line_count >= MAX_BUFFER_LINES) return;
    va_list args;
    va_start(args, fmt);
    vsnprintf(g_right_lines[g_right_line_count++], LINE_BUFFER_LEN, fmt, args);
    va_end(args);
}

static void pad_line_to_width(char *line, size_t maxlen, int target_width) {
    int cur_w = term_display_width(line);
    if (cur_w == target_width) return;
    if (cur_w < target_width) {
        int off = (int)strlen(line);
        int needed = target_width - cur_w;
        for (int i = 0; i < needed && off < (int)maxlen - 1; i++) {
            line[off++] = ' ';
        }
        line[off] = '\0';
        return;
    }
    // cur_w > target_width: safely truncate at target_width
    char tmp[LINE_BUFFER_LEN];
    const unsigned char *s = (const unsigned char *)line;
    int out_i = 0;
    int w = 0;
    while (*s && out_i < (int)sizeof(tmp) - 10) {
        if (*s == '\033') {
            tmp[out_i++] = *s++;
            if (*s == '[') {
                tmp[out_i++] = *s++;
                while (*s && !((*s >= 'a' && *s <= 'z') || (*s >= 'A' && *s <= 'Z'))) {
                    if (out_i < (int)sizeof(tmp) - 10) tmp[out_i++] = *s;
                    s++;
                }
                if (*s && out_i < (int)sizeof(tmp) - 10) tmp[out_i++] = *s++;
            }
            continue;
        }
        int char_len = 1, char_w = 1;
        utf8_char_step((const char *)s, &char_len, &char_w);

        if (w + char_w > target_width || out_i + char_len >= (int)sizeof(tmp) - 10) break;
        for (int k = 0; k < char_len && s[k]; k++) {
            tmp[out_i++] = s[k];
        }
        s += char_len;
        w += char_w;
    }
    while (w < target_width && out_i < (int)sizeof(tmp) - 10) {
        tmp[out_i++] = ' ';
        w++;
    }
    tmp[out_i++] = '\033';
    tmp[out_i++] = '[';
    tmp[out_i++] = '0';
    tmp[out_i++] = 'm';
    tmp[out_i] = '\0';
    snprintf(line, maxlen, "%s", tmp);
}

static const int kLeftMask[5]  = { 0, 0x40, 0x44, 0x46, 0x47 };
static const int kRightMask[5] = { 0, 0x80, 0xA0, 0xB0, 0xB8 };

static void append_braille(char *buf, size_t maxlen, int left_height, int right_height) {
    int code = 0x2800 | kLeftMask[left_height] | kRightMask[right_height];
    int off = (int)strlen(buf);
    if (code == 0x2800) {
        if (off < (int)maxlen - 1) {
            buf[off] = ' ';
            buf[off + 1] = '\0';
        }
    } else {
        if (off < (int)maxlen - 4) {
            buf[off] = (char)(0xE0 | ((code >> 12) & 0x0F));
            buf[off + 1] = (char)(0x80 | ((code >> 6) & 0x3F));
            buf[off + 2] = (char)(0x80 | (code & 0x3F));
            buf[off + 3] = '\0';
        }
    }
}

static void append_cpu_bar_colored(char *buf, size_t maxlen, double pct, int width, const char *fg) {
    int filled = (int)((pct / 100.0) * width + 0.5);
    if (filled > width) filled = width;
    if (filled < 0) filled = 0;

    int off = (int)strlen(buf);
    off += snprintf(buf + off, maxlen - off, "%s", fg);
    for (int i = 0; i < filled && off < (int)maxlen - 4; i++) {
        off += snprintf(buf + off, maxlen - off, "█");
    }
    off += snprintf(buf + off, maxlen - off, "\033[0m\033[38;5;240m");
    for (int i = filled; i < width && off < (int)maxlen - 4; i++) {
        off += snprintf(buf + off, maxlen - off, "░");
    }
    snprintf(buf + off, maxlen - off, "\033[0m");
}

static void append_cpu_bar(char *buf, size_t maxlen, double pct, int width) {
    append_cpu_bar_colored(buf, maxlen, pct, width, color_for_cpu_pct(pct));
}

static void append_bar(char *buf, size_t maxlen, double pct, int width, int trend) {
    int filled = (int)((pct / 100.0) * width + 0.5);
    if (filled > width) filled = width;
    if (filled < 0) filled = 0;

    const char *color;
    if (trend == +1) color = "\033[5;1;92m";
    else if (trend == -1) color = "\033[5;1;91m";
    else color = "\033[1;36m";

    int off = (int)strlen(buf);
    off += snprintf(buf + off, maxlen - off, "%s", color);
    for (int i = 0; i < filled && off < (int)maxlen - 4; i++) {
        off += snprintf(buf + off, maxlen - off, "█");
    }
    off += snprintf(buf + off, maxlen - off, "\033[0m\033[38;5;240m");
    for (int i = filled; i < width && off < (int)maxlen - 4; i++) {
        off += snprintf(buf + off, maxlen - off, "░");
    }
    snprintf(buf + off, maxlen - off, "\033[0m");
}

static void format_proc_summary_center(char *out, size_t maxlen, bool show_pct, const char *sep, const char *fg_restore) {
    int u_cpu = (int)llround(g_proc_cpu_per_core ? g_proc_summary.user_cpu_pct : g_proc_summary.user_cpu_raw);
    int u_mem = (int)llround(g_proc_summary.user_mem_pct);
    int u_gpu = (int)llround(g_proc_summary.user_gpu_pct);
    int s_cpu = (int)llround(g_proc_cpu_per_core ? g_proc_summary.sys_cpu_pct : g_proc_summary.sys_cpu_raw);
    int s_mem = (int)llround(g_proc_summary.sys_mem_pct);
    int s_gpu = (int)llround(g_proc_summary.sys_gpu_pct);
    const char *pct = show_pct ? "%" : "";

    char sep_buf[64];
    snprintf(sep_buf, sizeof(sep_buf), "%s\x1b[2m%s\x1b[22m%s", fg_restore, sep, fg_restore);

    if (g_proc_icons) {
        snprintf(out, maxlen,
                 "👤 \x1b[38;5;220m⊟%s%d \x1b[38;5;126m▣%s%d%s \x1b[38;5;49m⊞%s%d%s \x1b[38;5;39m▨%s%d%s%s🤖 \x1b[38;5;220m▤%s%d \x1b[38;5;126m▣%s%d%s \x1b[38;5;49m⊞%s%d%s \x1b[38;5;39m▨%s%d%s",
                 fg_restore, g_proc_summary.user_procs,
                 fg_restore, u_cpu, pct,
                 fg_restore, u_mem, pct,
                 fg_restore, u_gpu, pct,
                 sep_buf,
                 fg_restore, g_proc_summary.sys_procs,
                 fg_restore, s_cpu, pct,
                 fg_restore, s_mem, pct,
                 fg_restore, s_gpu, pct);
    } else {
        // Default: color numbers and % directly (User = 220/126/49/39, System = dimmed 136/90/36/31)
        snprintf(out, maxlen,
                 "👤 \x1b[38;5;220m%d \x1b[38;5;126m%d%s \x1b[38;5;49m%d%s \x1b[38;5;39m%d%s%s🤖 \x1b[38;5;136m%d \x1b[38;5;90m%d%s \x1b[38;5;36m%d%s \x1b[38;5;31m%d%s%s",
                 g_proc_summary.user_procs,
                 u_cpu, pct,
                 u_mem, pct,
                 u_gpu, pct,
                 sep_buf,
                 g_proc_summary.sys_procs,
                 s_cpu, pct,
                 s_mem, pct,
                 s_gpu, pct,
                 fg_restore);
    }
}

static void draw_section_header_to_buf(char *buf, size_t maxlen, SectionIndex idx, int width) {
    bool active = (g_current_section == idx);
    const char *title = kSectionNames[idx];
    const char *base_seq = active ? "\x1b[48;5;250;38;5;236;1m" : "\x1b[48;5;236;1;37m";
    const char *fg_restore = active ? "\x1b[38;5;236;1m" : "\x1b[37;1m";

    char left_part[256];
    char center_part[512] = {0};
    char right_part[512];
    const char *cpu_mode_tag = g_proc_cpu_per_core ? "PER CORE" : "TOTAL";

    if (active) {
        snprintf(left_part, sizeof(left_part), "  %s", title);
        if (idx == SEC_NET_CHART) {
            snprintf(right_part, sizeof(right_part), "◀ %s ▶ ", netmon_get_current_ifname());
        } else if (idx == SEC_PROC) {
            if (g_proc_search_mode || g_search_query[0] != '\0') {
                snprintf(right_part, sizeof(right_part),
                         "\x1b[1;38;5;196m/%s%s\x1b[38;5;236;1m ",
                         g_search_query,
                         g_proc_search_mode ? "_" : "");
            } else if (g_proc_group_mode) {
                snprintf(right_part, sizeof(right_part), "[c] %s  [g] Grouped  [/] Search  [k] Kill ", cpu_mode_tag);
            } else {
                snprintf(right_part, sizeof(right_part), "[c] %s  [/] Search  [k] Kill ", cpu_mode_tag);
            }
        } else if (idx == SEC_NET_PROC) {
            const char *nf = netmon_get_filter();
            bool typing_net = (g_proc_search_mode && g_search_target_sec == SEC_NET_PROC);
            if (typing_net || (nf && nf[0] != '\0')) {
                snprintf(right_part, sizeof(right_part),
                         "\x1b[1;38;5;196m/%s%s%s ",
                         nf ? nf : "",
                         typing_net ? "_" : "",
                         fg_restore);
            } else if (netmon_is_grouping()) {
                snprintf(right_part, sizeof(right_part), "%s[g] Grouped%s ",
                         active ? "" : "\x1b[2m", active ? "" : "\x1b[22m");
            } else {
                right_part[0] = '\0';
            }
        } else if (idx == SEC_BT_DEVICES) {
            const char *bf = bluetooth_get_filter();
            bool typing_bt = (g_proc_search_mode && g_search_target_sec == SEC_BT_DEVICES);
            if (typing_bt || (bf && bf[0] != '\0')) {
                snprintf(right_part, sizeof(right_part),
                         "\x1b[1;38;5;196m/%s%s%s ",
                         bf ? bf : "",
                         typing_bt ? "_" : "",
                         fg_restore);
            } else {
                right_part[0] = '\0';
            }
        } else {
            right_part[0] = '\0';
        }
    } else {
        snprintf(left_part, sizeof(left_part), "  %s", title);
        if (idx == SEC_NET_CHART) {
            snprintf(right_part, sizeof(right_part), "[%s] ", netmon_get_current_ifname());
        } else if (idx == SEC_PROC) {
            bool typing_proc = (g_proc_search_mode && g_search_target_sec == SEC_PROC);
            if (typing_proc || g_search_query[0] != '\0') {
                snprintf(right_part, sizeof(right_part),
                         "\x1b[1;38;5;196m/%s%s\x1b[37;1m ",
                         g_search_query,
                         typing_proc ? "_" : "");
            } else if (g_proc_group_mode) {
                snprintf(right_part, sizeof(right_part), "\x1b[2m[c] %s  [g] Grouped  [/] Search  [k] Kill\x1b[22m ", cpu_mode_tag);
            } else {
                snprintf(right_part, sizeof(right_part), "\x1b[2m[c] %s  [/] Search  [k] Kill\x1b[22m ", cpu_mode_tag);
            }
        } else if (idx == SEC_NET_PROC) {
            const char *nf = netmon_get_filter();
            bool typing_net = (g_proc_search_mode && g_search_target_sec == SEC_NET_PROC);
            if (typing_net || (nf && nf[0] != '\0')) {
                snprintf(right_part, sizeof(right_part),
                         "\x1b[1;38;5;196m/%s%s\x1b[37;1m ",
                         nf ? nf : "",
                         typing_net ? "_" : "");
            } else if (netmon_is_grouping()) {
                snprintf(right_part, sizeof(right_part), "\x1b[2m[g] Grouped\x1b[22m ");
            } else {
                right_part[0] = '\0';
            }
        } else if (idx == SEC_BT_DEVICES) {
            const char *bf = bluetooth_get_filter();
            bool typing_bt = (g_proc_search_mode && g_search_target_sec == SEC_BT_DEVICES);
            if (typing_bt || (bf && bf[0] != '\0')) {
                snprintf(right_part, sizeof(right_part),
                         "\x1b[1;38;5;196m/%s%s\x1b[37;1m ",
                         bf ? bf : "",
                         typing_bt ? "_" : "");
            } else {
                right_part[0] = '\0';
            }
        } else {
            right_part[0] = '\0';
        }
    }

    if (idx == SEC_PROC && g_proc_summary.valid) {
        const char *short_left = "  🔶 PROC";
        int w_right = term_display_width(right_part);
        int w_full_left = term_display_width(left_part);
        int w_short_left = term_display_width(short_left);

        char cand_pct[512], cand_nopct[512], cand_compact[512];
        format_proc_summary_center(cand_pct, sizeof(cand_pct), true, "   |   ", fg_restore);
        format_proc_summary_center(cand_nopct, sizeof(cand_nopct), false, "   |   ", fg_restore);
        format_proc_summary_center(cand_compact, sizeof(cand_compact), false, " | ", fg_restore);

        int w_pct = term_display_width(cand_pct);
        int w_nopct = term_display_width(cand_nopct);
        int w_compact = term_display_width(cand_compact);

        // If full [c] mode + Search/Kill crowds out full title, drop the [c] tag before shrinking stats
        if (w_full_left + 1 + w_pct + 1 + w_right > width && !g_proc_search_mode && g_search_query[0] == '\0') {
            if (g_proc_group_mode) {
                snprintf(right_part, sizeof(right_part), active ? "[g] Grouped  [/] Search  [k] Kill " : "\x1b[2m[g] Grouped  [/] Search  [k] Kill\x1b[22m ");
            } else {
                snprintf(right_part, sizeof(right_part), active ? "[/] Search  [k] Kill " : "\x1b[2m[/] Search  [k] Kill\x1b[22m ");
            }
            w_right = term_display_width(right_part);
        }

        bool use_center = false;
        if (w_full_left + 1 + w_pct + 1 + w_right <= width) {
            // Tier 0: Full title + centered stats with '%'
            snprintf(center_part, sizeof(center_part), "%s", cand_pct);
            use_center = true;
        } else if (w_short_left + 1 + w_pct + 1 + w_right <= width) {
            // Tier 1: Drop ' :: Processes Monitor' first, keep '%'
            snprintf(left_part, sizeof(left_part), "%s", short_left);
            snprintf(center_part, sizeof(center_part), "%s", cand_pct);
            use_center = true;
        } else if (w_short_left + 1 + w_nopct + 1 + w_right <= width) {
            // Tier 2: Drop ' :: Processes Monitor' AND '%'
            snprintf(left_part, sizeof(left_part), "%s", short_left);
            snprintf(center_part, sizeof(center_part), "%s", cand_nopct);
            use_center = true;
        } else if (w_short_left + 1 + w_compact + 1 + w_right <= width) {
            // Tier 3: Ultra-narrow dual pane: also tighten '   |   ' -> ' | '
            snprintf(left_part, sizeof(left_part), "%s", short_left);
            snprintf(center_part, sizeof(center_part), "%s", cand_compact);
            use_center = true;
        } else {
            // Narrow fallback: omit subtitle if needed to preserve Search/Kill hints
            if (w_full_left + 1 + w_right > width) {
                snprintf(left_part, sizeof(left_part), "%s", short_left);
            }
        }

        if (use_center) {
            int w_left = term_display_width(left_part);
            int w_center = term_display_width(center_part);
            int center_pos = (width - w_center) / 2;
            if (center_pos < w_left + 1) center_pos = w_left + 1;
            if (center_pos + w_center + 1 > width - w_right) {
                center_pos = width - w_right - w_center - 1;
            }
            int gap_left = center_pos - w_left;
            int gap_right = width - center_pos - w_center - w_right;
            if (gap_left < 1) gap_left = 1;
            if (gap_right < 1) gap_right = 1;
            snprintf(buf, maxlen, "%s%s%*s%s%*s%s\x1b[0m",
                     base_seq, left_part, gap_left, "", center_part, gap_right, "", right_part);
            return;
        }
    }

    int w_left = term_display_width(left_part);
    int w_right = term_display_width(right_part);
    int rem = width - w_left - w_right;
    if (rem < 1) rem = 1;
    snprintf(buf, maxlen, "%s%s%*s%s\x1b[0m", base_seq, left_part, rem, "", right_part);
}

static void format_modal_row_clr(char *out, size_t out_len, const char *content, int box_w, const char *bdr_clr) {
    int inner_w = box_w - 2;
    int content_w = term_display_width(content);
    int pad = inner_w - content_w;
    if (pad < 0) pad = 0;
    snprintf(out, out_len, "%s│\033[0m%s%*s%s│\033[0m", bdr_clr, content, pad, "", bdr_clr);
}

static void format_modal_border_clr(char *out, size_t out_len, const char *left_ch, const char *title, const char *right_ch, int box_w, const char *bdr_clr) {
    char tmp[512] = {0};
    int off = snprintf(tmp, sizeof(tmp), "%s%s%s", bdr_clr, left_ch, title ? title : "");
    int used_w = term_display_width(left_ch) + (title ? term_display_width(title) : 0);
    for (int i = used_w; i < box_w - 1 && off < (int)sizeof(tmp) - 12; i++) {
        off += snprintf(tmp + off, sizeof(tmp) - off, "─");
    }
    snprintf(tmp + off, sizeof(tmp) - off, "%s\033[0m", right_ch);
    snprintf(out, out_len, "%s", tmp);
}

static int build_help_modal(char lines[32][LINE_BUFFER_LEN], int box_w) {
    const char *clr = "\033[1;36m";
    int idx = 0;

    format_modal_border_clr(lines[idx++], LINE_BUFFER_LEN, "╭", "── 💡 XNUTOP HELP & SYSTEM REFERENCE ", "╮", box_w, clr);

    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "  \033[1;36m🧠 MEMORY BREAKDOWN GUIDE ('?' to toggle)\033[0m", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "   \033[1;37m• AVAILABLE\033[0m : Memory ready for apps without disk paging.", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "                 \033[38;5;244mFormula: AVAILABLE = FREE + CACHED\033[0m", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "   \033[1;37m• CACHED\033[0m    : Purgeable caches & files kept in RAM for speed.", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "                 \033[38;5;244mmacOS frees this immediately when apps request memory.\033[0m", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "   \033[1;37m• FREE\033[0m      : Completely unallocated memory with no data stored.", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "                 \033[38;5;244mmacOS keeps this minimal (unused RAM is wasted RAM).\033[0m", box_w, clr);

    format_modal_border_clr(lines[idx++], LINE_BUFFER_LEN, "├", NULL, "┤", box_w, clr);

    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "  \033[1;36m🎹 NAVIGATION & SHORTCUT KEYS\033[0m", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "   \033[1;33m[Tab / Shift+Tab]\033[0m  Hop section forward / backward", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "   \033[1;33m[← / →]\033[0m            Carousel page (Panes ⇋ Info 1/2 ⇋ Info 2/2)", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "   \033[1;33m[[ / ]]\033[0m            Cycle active network interface (en0, lo0...)", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "   \033[1;33m[↑ / ↓ / Wheel]\033[0m    Select & scroll (PROC / NET / BT / Info)", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "   \033[1;33m[/] / [k]\033[0m          Filter active list (PROC/NET/BT) / Kill -9", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "   \033[1;33m[g] / [Space]\033[0m      Group helpers / BT Sparkline / Expand group", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "   \033[1;33m[s] / [r]\033[0m          Cycle sort column / Reverse sort direction (▲ / ▼)", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "   \033[1;33m[c / m / p / n]\033[0m    CPU Per-Core/Total (c in PROC) | Quick sort (C/m/p/n)", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "   \033[1;33m[Enter] / [z]\033[0m      Inspect item (PROC/NET/BT) / Zoom pane fullscreen", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "   \033[1;33m[t] / [L] / [i]\033[0m    Net Totals / Toggle Status Bar / Info Jump", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "   \033[1;33m[Esc] / [?] / [q]\033[0m  Settings Menu / Help / Quit", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "        \033[1;37mPress \033[1;33m'?'\033[1;37m, \033[1;33m[Esc]\033[1;37m, or click anywhere to close this popup\033[0m", box_w, clr);

    format_modal_border_clr(lines[idx++], LINE_BUFFER_LEN, "╰", NULL, "╯", box_w, clr);

    return idx;
}

static int build_kill_modal(char lines[32][LINE_BUFFER_LEN], int box_w) {
    const char *clr = "\033[1;31m";
    int idx = 0;

    format_modal_border_clr(lines[idx++], LINE_BUFFER_LEN, "╭", "── ⚠️  CONFIRM PROCESS TERMINATION (SIGKILL) ", "╮", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "", box_w, clr);

    char msg[256];
    snprintf(msg, sizeof(msg), "   \033[1;37mPID  :\033[0m \033[1;33m%d\033[0m", g_kill_target_pid);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, msg, box_w, clr);

    snprintf(msg, sizeof(msg), "   \033[1;37mName :\033[0m \033[1;36m%.*s\033[0m", box_w - 14, g_kill_target_name);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, msg, box_w, clr);

    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "", box_w, clr);

    if (g_kill_error[0] != '\0') {
        snprintf(msg, sizeof(msg), "   \033[1;31mKill failed: %.*s\033[0m", box_w - 19, g_kill_error);
        format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, msg, box_w, clr);
        format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "", box_w, clr);
        format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "   \033[1;37mPress any key or \033[1;33m[Esc]\033[1;37m to dismiss\033[0m", box_w, clr);
    } else {
        format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "   Send \033[1;31mkill -9 (SIGKILL)\033[0m to immediately terminate this process?", box_w, clr);
        format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "", box_w, clr);
        format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "   \033[1;31m[y / Enter]\033[1;37m Confirm Kill (-9)       \033[1;32m[n / Esc]\033[1;37m Cancel\033[0m", box_w, clr);
    }

    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "", box_w, clr);
    format_modal_border_clr(lines[idx++], LINE_BUFFER_LEN, "╰", NULL, "╯", box_w, clr);

    return idx;
}

// ---------------------------------------------------------------------------
// Config Persistence (~/.config/xnutop/xnutop.conf) & Escape Menu Modal
// ---------------------------------------------------------------------------
static NSString *get_xnutop_config_dir(void) {
    NSString *home = NSHomeDirectory();
    if (!home || [home length] == 0) return nil;
    return [home stringByAppendingPathComponent:@".config/xnutop"];
}

static NSString *get_xnutop_config_path(void) {
    NSString *dir = get_xnutop_config_dir();
    if (!dir) return nil;
    return [dir stringByAppendingPathComponent:@"xnutop.conf"];
}

static void save_xnutop_config(void) {
    NSString *dir = get_xnutop_config_dir();
    NSString *path = get_xnutop_config_path();
    if (!dir || !path) return;

    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dir isDirectory:&isDir] || !isDir) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    }

    FILE *fp = fopen([path UTF8String], "w");
    if (!fp) return;

    fprintf(fp, "# xnutop configuration\n");
    fprintf(fp, "persist_settings = %s\n", g_persist_settings ? "true" : "false");
    if (g_persist_settings) {
        fprintf(fp, "proc_cpu_per_core = %s\n", g_proc_cpu_per_core ? "true" : "false");
        fprintf(fp, "net_interface = \"%s\"\n", netmon_get_current_ifname());
        fprintf(fp, "net_show_chart = %s\n", netmon_is_chart_shown() ? "true" : "false");
        fprintf(fp, "net_lifetime_totals = %s\n", netmon_is_lifetime_totals() ? "true" : "false");
        fprintf(fp, "show_statusline = %s\n", g_show_statusline ? "true" : "false");
        fprintf(fp, "proc_sort_col = %d\n", g_proc_sort_col);
        fprintf(fp, "proc_sort_asc = %s\n", g_proc_sort_asc ? "true" : "false");
        fprintf(fp, "net_sort_col = %d\n", (int)netmon_get_sort_col());
        fprintf(fp, "net_sort_desc = %s\n", netmon_get_sort_desc() ? "true" : "false");
        fprintf(fp, "bt_sort_col = %d\n", (int)bluetooth_get_sort_col());
        fprintf(fp, "bt_sort_desc = %s\n", bluetooth_get_sort_desc() ? "true" : "false");
        fprintf(fp, "edge_fade = %s\n", g_edge_fade_enabled ? "true" : "false");
        fprintf(fp, "edge_peek = %s\n", g_edge_peek_enabled ? "true" : "false");
        fprintf(fp, "group_procs = %s\n", g_proc_group_mode ? "true" : "false");
        fprintf(fp, "bt_sparkline = %s\n", bluetooth_is_sparkline() ? "true" : "false");
        fprintf(fp, "refresh_interval = %.2f\n", g_interval);
    }
    fclose(fp);
}

static void save_xnutop_config_if_persisted(void) {
    if (g_persist_settings) {
        save_xnutop_config();
    }
}

static void parse_cfg_trim(char *s) {
    if (!s) return;
    char *p = s;
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
    if (p != s) memmove(s, p, strlen(p) + 1);
    size_t len = strlen(s);
    while (len > 0 && (s[len - 1] == ' ' || s[len - 1] == '\t' || s[len - 1] == '\r' || s[len - 1] == '\n')) {
        s[--len] = '\0';
    }
}

static bool parse_cfg_bool(const char *v) {
    return (strcasecmp(v, "true") == 0 || strcmp(v, "1") == 0 || strcasecmp(v, "yes") == 0);
}

static void load_xnutop_config(void) {
    memset(&g_loaded_subsys_cfg, 0, sizeof(g_loaded_subsys_cfg));
    NSString *path = get_xnutop_config_path();
    if (!path) return;
    FILE *fp = fopen([path UTF8String], "r");
    if (!fp) return;

    bool persist = false;
    bool proc_per_core = g_proc_cpu_per_core;
    bool statusline = g_show_statusline;
    int  proc_scol = g_proc_sort_col;
    int  proc_sasc = g_proc_sort_asc;

    LoadedSubsysConfig sub;
    memset(&sub, 0, sizeof(sub));

    char line[512];
    while (fgets(line, sizeof(line), fp)) {
        char *hash = strchr(line, '#');
        if (hash) *hash = '\0';
        parse_cfg_trim(line);
        if (!line[0]) continue;
        char *eq = strchr(line, '=');
        if (!eq) continue;
        *eq = '\0';
        char *k = line;
        char *v = eq + 1;
        parse_cfg_trim(k);
        parse_cfg_trim(v);
        size_t vlen = strlen(v);
        if (vlen >= 2 && ((v[0] == '"' && v[vlen - 1] == '"') || (v[0] == '\'' && v[vlen - 1] == '\''))) {
            v[vlen - 1] = '\0';
            v++;
        }

        if (strcmp(k, "persist_settings") == 0) {
            persist = parse_cfg_bool(v);
        } else if (strcmp(k, "proc_cpu_per_core") == 0) {
            proc_per_core = parse_cfg_bool(v);
        } else if (strcmp(k, "show_statusline") == 0) {
            statusline = parse_cfg_bool(v);
        } else if (strcmp(k, "proc_sort_col") == 0) {
            int col = atoi(v);
            if (col >= 0 && col < 5) proc_scol = col;
        } else if (strcmp(k, "proc_sort_asc") == 0) {
            proc_sasc = parse_cfg_bool(v) ? 1 : 0;
        } else if (strcmp(k, "net_interface") == 0 && v[0]) {
            sub.has_net_if = true;
            snprintf(sub.net_ifname, sizeof(sub.net_ifname), "%s", v);
        } else if (strcmp(k, "net_show_chart") == 0) {
            sub.has_net_chart = true;
            sub.net_show_chart = parse_cfg_bool(v);
        } else if (strcmp(k, "net_lifetime_totals") == 0) {
            sub.has_net_totals = true;
            sub.net_lifetime_totals = parse_cfg_bool(v);
        } else if (strcmp(k, "net_sort_col") == 0) {
            sub.has_net_sort = true;
            sub.net_sort_col = atoi(v);
        } else if (strcmp(k, "net_sort_desc") == 0) {
            sub.net_sort_desc = parse_cfg_bool(v);
        } else if (strcmp(k, "bt_sort_col") == 0) {
            sub.has_bt_sort = true;
            sub.bt_sort_col = atoi(v);
        } else if (strcmp(k, "bt_sort_desc") == 0) {
            sub.bt_sort_desc = parse_cfg_bool(v);
        } else if (strcmp(k, "edge_fade") == 0) {
            sub.has_edge_fade = true;
            sub.edge_fade = parse_cfg_bool(v);
        } else if (strcmp(k, "edge_peek") == 0) {
            sub.has_edge_peek = true;
            sub.edge_peek = parse_cfg_bool(v);
        } else if (strcmp(k, "group_procs") == 0) {
            sub.has_group_procs = true;
            sub.group_procs = parse_cfg_bool(v);
        } else if (strcmp(k, "bt_sparkline") == 0) {
            sub.has_bt_sparkline = true;
            sub.bt_sparkline = parse_cfg_bool(v);
        } else if (strcmp(k, "refresh_interval") == 0) {
            double iv = atof(v);
            if (iv >= 0.1 && iv <= 60.0) {
                sub.has_refresh = true;
                sub.refresh_interval = iv;
            }
        }
    }
    fclose(fp);

    g_persist_settings = persist;
    if (persist) {
        g_proc_cpu_per_core = proc_per_core;
        g_show_statusline = statusline;
        g_proc_sort_col = proc_scol;
        g_proc_sort_asc = proc_sasc;
        if (sub.has_edge_fade) g_edge_fade_enabled = sub.edge_fade;
        if (sub.has_edge_peek) g_edge_peek_enabled = sub.edge_peek;
        if (sub.has_group_procs) g_proc_group_mode = sub.group_procs;
        if (sub.has_refresh) g_interval = sub.refresh_interval;
        g_loaded_subsys_cfg = sub;
    }
}

static void apply_loaded_subsys_config(void) {
    if (!g_persist_settings) return;
    if (g_loaded_subsys_cfg.has_net_if && g_loaded_subsys_cfg.net_ifname[0]) {
        netmon_set_interface(g_loaded_subsys_cfg.net_ifname);
    }
    if (g_loaded_subsys_cfg.has_net_chart) {
        netmon_set_chart_shown(g_loaded_subsys_cfg.net_show_chart);
    }
    if (g_loaded_subsys_cfg.has_net_totals) {
        netmon_set_totals(g_loaded_subsys_cfg.net_lifetime_totals);
    }
    if (g_loaded_subsys_cfg.has_net_sort) {
        netmon_set_sort_state((NetSortColumn)g_loaded_subsys_cfg.net_sort_col, g_loaded_subsys_cfg.net_sort_desc);
    }
    if (g_loaded_subsys_cfg.has_bt_sort) {
        bluetooth_set_sort_state((BtSortColumn)g_loaded_subsys_cfg.bt_sort_col, g_loaded_subsys_cfg.bt_sort_desc);
    }
    if (g_loaded_subsys_cfg.has_edge_fade) {
        netmon_set_fade_enabled(g_loaded_subsys_cfg.edge_fade);
        bluetooth_set_fade_enabled(g_loaded_subsys_cfg.edge_fade);
    }
    if (g_loaded_subsys_cfg.has_group_procs) {
        netmon_set_grouping(g_loaded_subsys_cfg.group_procs);
        apply_process_filter();
    }
    if (g_loaded_subsys_cfg.has_bt_sparkline) {
        bluetooth_set_sparkline(g_loaded_subsys_cfg.bt_sparkline);
    }
}

static void append_menu_button(char lines[][LINE_BUFFER_LEN], int *idx, int box_w,
                               const char *bdr_clr, int btn_w, const char *label, bool active) {
    int inner_w = box_w - 2;
    int left_pad = (inner_w - btn_w) / 2;
    if (left_pad < 0) left_pad = 0;

    // Inactive: white outline + white FG text; Active: solid white BG (255) + black FG text (232)
    const char *btn_style = active ? "\033[48;5;255;38;5;232;1m" : "\033[38;5;255;1m";

    char hbar[256] = {0};
    int hoff = 0;
    for (int i = 0; i < btn_w - 2 && hoff < (int)sizeof(hbar) - 4; i++) {
        hoff += snprintf(hbar + hoff, sizeof(hbar) - (size_t)hoff, "─");
    }

    char top_row[LINE_BUFFER_LEN], mid_row[LINE_BUFFER_LEN], bot_row[LINE_BUFFER_LEN];
    snprintf(top_row, sizeof(top_row), "%*s%s╭%s╮\033[0m", left_pad, "", btn_style, hbar);

    int lbl_w = term_display_width(label);
    int btn_inner = btn_w - 2;
    int l_pad = (btn_inner - lbl_w) / 2;
    if (l_pad < 0) l_pad = 0;
    int r_pad = btn_inner - lbl_w - l_pad;
    if (r_pad < 0) r_pad = 0;
    snprintf(mid_row, sizeof(mid_row), "%*s%s│%*s%s%*s│\033[0m",
             left_pad, "", btn_style, l_pad, "", label, r_pad, "");

    snprintf(bot_row, sizeof(bot_row), "%*s%s╰%s╯\033[0m", left_pad, "", btn_style, hbar);

    format_modal_row_clr(lines[(*idx)++], LINE_BUFFER_LEN, top_row, box_w, bdr_clr);
    format_modal_row_clr(lines[(*idx)++], LINE_BUFFER_LEN, mid_row, box_w, bdr_clr);
    format_modal_row_clr(lines[(*idx)++], LINE_BUFFER_LEN, bot_row, box_w, bdr_clr);
}

static void append_menu_pill(char lines[][LINE_BUFFER_LEN], int *idx, int box_w,
                             const char *bdr_clr, int pill_w, const char *label, bool selected) {
    int inner_w = box_w - 2;
    int left_pad = (inner_w - pill_w) / 2;
    if (left_pad < 0) left_pad = 0;

    char plain[256];
    snprintf(plain, sizeof(plain), "%s %s", selected ? "▸" : " ", label);
    int pw = term_display_width(plain);
    int rpad = pill_w - 2 - pw;
    if (rpad < 0) rpad = 0;

    char row[LINE_BUFFER_LEN];
    if (selected) {
        snprintf(row, sizeof(row), "%*s\033[48;5;255;38;5;232;1m %s%*s \033[0m",
                 left_pad, "", plain, rpad, "");
    } else {
        snprintf(row, sizeof(row), "%*s\033[38;5;252m %s%*s \033[0m",
                 left_pad, "", plain, rpad, "");
    }
    format_modal_row_clr(lines[(*idx)++], LINE_BUFFER_LEN, row, box_w, bdr_clr);
}

static int build_menu_modal(char lines[64][LINE_BUFFER_LEN], int box_w) {
    const char *clr = "\033[1;36m";
    int inner_w = box_w - 2;
    int idx = 0;

    static const char *kLogo[6] = {
        "██╗  ██╗███╗   ██╗██╗   ██╗████████╗ ██████╗ ██████╗ ",
        "╚██╗██╔╝████╗  ██║██║   ██║╚══██╔══╝██╔═══██╗██╔══██╗",
        " ╚███╔╝ ██╔██╗ ██║██║   ██║   ██║   ██║   ██║██████╔╝",
        " ██╔██╗ ██║╚████║██║   ██║   ██║   ██║   ██║██╔═══╝ ",
        "██╔╝ ██╗██║ ╚███║╚██████╔╝   ██║   ╚██████╔╝██║     ",
        "╚═╝  ╚═╝╚═╝  ╚══╝ ╚═════╝    ╚═╝    ╚═════╝ ╚═╝     "
    };

    format_modal_border_clr(lines[idx++], LINE_BUFFER_LEN, "╭", "── XNUTOP MENU ", "╮", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "", box_w, clr);

    if (inner_w >= 55) {
        int lpad = (inner_w - 53) / 2;
        if (lpad < 0) lpad = 0;
        for (int i = 0; i < 6; i++) {
            char row[LINE_BUFFER_LEN];
            const char *lclr = (i < 2) ? "\033[1;36m" : ((i < 4) ? "\033[1;38;5;117m" : "\033[1;37m");
            snprintf(row, sizeof(row), "%*s%s%s\033[0m", lpad, "", lclr, kLogo[i]);
            format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, row, box_w, clr);
        }
    } else {
        const char *compact = "X N U T O P";
        int lpad = (inner_w - term_display_width(compact)) / 2;
        if (lpad < 0) lpad = 0;
        char row[LINE_BUFFER_LEN];
        snprintf(row, sizeof(row), "%*s\033[1;36m%s\033[0m", lpad, "", compact);
        format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, row, box_w, clr);
    }

    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "", box_w, clr);
    format_modal_border_clr(lines[idx++], LINE_BUFFER_LEN, "├", NULL, "┤", box_w, clr);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "", box_w, clr);

    int pill_w = (inner_w >= 54) ? 50 : (inner_w > 6 ? inner_w - 4 : inner_w);
    int btn_w  = (inner_w >= 40) ? 34 : (inner_w > 6 ? inner_w - 4 : inner_w);
    char lbl[96];

    snprintf(lbl, sizeof(lbl), "[%s]  Persist Settings (~/.config/xnutop)", g_persist_settings ? "✓" : " ");
    g_menu_item_rel_y[0] = idx;
    append_menu_pill(lines, &idx, box_w, clr, pill_w, lbl, g_menu_selected == 0);

    snprintf(lbl, sizeof(lbl), "[%s]  Edge Fade Effect (Top/bottom scroll)", g_edge_fade_enabled ? "✓" : " ");
    g_menu_item_rel_y[1] = idx;
    append_menu_pill(lines, &idx, box_w, clr, pill_w, lbl, g_menu_selected == 1);

    snprintf(lbl, sizeof(lbl), "[%s]  Edge Peek Carousel (6-col preview)", g_edge_peek_enabled ? "✓" : " ");
    g_menu_item_rel_y[2] = idx;
    append_menu_pill(lines, &idx, box_w, clr, pill_w, lbl, g_menu_selected == 2);

    snprintf(lbl, sizeof(lbl), "[%s]  Group Helper Procs ([g] collapse)", g_proc_group_mode ? "✓" : " ");
    g_menu_item_rel_y[3] = idx;
    append_menu_pill(lines, &idx, box_w, clr, pill_w, lbl, g_menu_selected == 3);

    snprintf(lbl, sizeof(lbl), "⏱   Refresh Rate              ◀  %.1fs  ▶", g_interval);
    g_menu_item_rel_y[4] = idx;
    append_menu_pill(lines, &idx, box_w, clr, pill_w, lbl, g_menu_selected == 4);

    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "", box_w, clr);
    g_menu_item_rel_y[5] = idx;
    append_menu_button(lines, &idx, box_w, clr, btn_w, "Quit", g_menu_selected == 5);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, "", box_w, clr);

    format_modal_border_clr(lines[idx++], LINE_BUFFER_LEN, "├", NULL, "┤", box_w, clr);
    const char *hint = "[↑/↓] Navigate  [←/→] Rate  [Enter/Space] Toggle  [Esc] Close";
    int hpad = (inner_w - term_display_width(hint)) / 2;
    if (hpad < 1) hpad = 1;
    char ftr[LINE_BUFFER_LEN];
    snprintf(ftr, sizeof(ftr), "%*s\033[38;5;246m%s\033[0m", hpad, "", hint);
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, ftr, box_w, clr);
    format_modal_border_clr(lines[idx++], LINE_BUFFER_LEN, "╰", NULL, "╯", box_w, clr);

    return idx;
}

// ---------------------------------------------------------------------------
// Process Detail Inspector Modal (Enter in PROC)
// ---------------------------------------------------------------------------
#define MAX_DETAIL_ARGS 96
#define MAX_DETAIL_PS   8

typedef struct {
    pid_t pid;
    pid_t ppid;
    pid_t pgid;
    uid_t uid;
    gid_t gid;
    int nice_val;
    uint32_t bsd_status;
    uint64_t start_sec;
    char name[128];
    char user[64];
    char parent_name[128];
    char lineage[512];
    char exec_path[PATH_MAX];
    char cwd_path[PATH_MAX];

    double cpu_pct;
    double gpu_pct;
    double mem_pct;
    uint64_t mem_rss;
    uint64_t mem_vsz;
    uint64_t cpu_user_ns;
    uint64_t cpu_sys_ns;
    int threads;
    int csw;
    int faults;
    int pageins;
    int syscalls_mach;
    int syscalls_unix;

    int fd_total;
    int fd_vnode;
    int fd_socket;
    int fd_pipe;
    int fd_kqueue;

    uint64_t gpu_total_ns;
    char gpu_api[32];

    uint64_t prev_cpu_ns;
    uint64_t prev_gpu_ns;
    uint64_t prev_sample_ts;

    double cpu_hist[PROC_HIST_LEN];
    double gpu_hist[PROC_HIST_LEN];
    double mem_hist[PROC_HIST_LEN];
    int hist_count;

    int argc_val;
    char arg_lines[MAX_DETAIL_ARGS][512];
    int arg_line_count;

    char ps_lines[MAX_DETAIL_PS][512];
    int ps_line_count;
    bool alive;
} ProcDetailState;

static ProcDetailState g_proc_detail;

static uint64_t read_pid_gpu_time_ns(pid_t target_pid, char *api_out, size_t api_len) {
    if (api_out && api_len > 0) api_out[0] = '\0';
    if (target_pid <= 0) return 0;

    mach_port_t mainPort = MACH_PORT_NULL;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (IOMainPort(MACH_PORT_NULL, &mainPort) != KERN_SUCCESS) return 0;
#pragma clang diagnostic pop

    CFMutableDictionaryRef matchDict = IOServiceMatching("AGXAccelerator");
    if (!matchDict) return 0;

    uint64_t sum_ns = 0;
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(mainPort, matchDict, &it) == KERN_SUCCESS && it) {
        io_registry_entry_t agx = 0;
        while ((agx = IOIteratorNext(it)) != 0) {
            io_iterator_t childIt = 0;
            if (IORegistryEntryGetChildIterator(agx, kIOServicePlane, &childIt) == KERN_SUCCESS && childIt) {
                io_registry_entry_t child = 0;
                while ((child = IOIteratorNext(childIt)) != 0) {
                    CFTypeRef creatorRef = IORegistryEntryCreateCFProperty(child, CFSTR("IOUserClientCreator"), kCFAllocatorDefault, 0);
                    if (creatorRef && CFGetTypeID(creatorRef) == CFStringGetTypeID()) {
                        char cbuf[128] = {0};
                        CFStringGetCString((CFStringRef)creatorRef, cbuf, sizeof(cbuf), kCFStringEncodingUTF8);
                        int cpid = 0;
                        if (sscanf(cbuf, "pid %d,", &cpid) == 1 && cpid == (int)target_pid) {
                            sum_ns += sum_agx_client_gpu_time(child, api_out, api_len);
                        }
                    }
                    if (creatorRef) CFRelease(creatorRef);
                    IOObjectRelease(child);
                }
                IOObjectRelease(childIt);
            }
            IOObjectRelease(agx);
        }
        IOObjectRelease(it);
    }
    return sum_ns;
}

static void strip_procargs_prefix(char *line) {
    // Strips NSLog prefix: "YYYY-MM-DD HH:MM:SS.SSS procargs[pid:tid] "
    char *tag = strstr(line, "procargs[");
    if (tag && (tag - line) < 40) {
        char *rb = strstr(tag, "] ");
        if (rb) {
            memmove(line, rb + 2, strlen(rb + 2) + 1);
            return;
        }
        rb = strchr(tag, ']');
        if (rb && rb[1] != '\0') {
            memmove(line, rb + 1, strlen(rb + 1) + 1);
        }
    }
}

static void collect_proc_args_info(ProcDetailState *st) {
    st->arg_line_count = 0;
    st->argc_val = 0;
    st->exec_path[0] = '\0';

    if (proc_pidpath(st->pid, st->exec_path, sizeof(st->exec_path)) <= 0) {
        st->exec_path[0] = '\0';
    }

    // Native sysctl KERN_PROCARGS2 extraction (matching procargs behavior)
    int mib[3] = { CTL_KERN, KERN_ARGMAX, 0 };
    int argmax = 0;
    size_t sz = sizeof(argmax);
    if (sysctl(mib, 2, &argmax, &sz, NULL, 0) == 0 && argmax > 0) {
        char *buf = (char *)malloc((size_t)argmax);
        if (buf) {
            int pmib[3] = { CTL_KERN, KERN_PROCARGS2, st->pid };
            size_t psize = (size_t)argmax;
            if (sysctl(pmib, 3, buf, &psize, NULL, 0) == 0 && psize >= sizeof(int)) {
                int nargs = 0;
                memcpy(&nargs, buf, sizeof(int));
                st->argc_val = nargs;

                char *p = buf + sizeof(int);
                char *end = buf + psize;
                if (p < end && *p != '\0') {
                    snprintf(st->exec_path, sizeof(st->exec_path), "%.*s", (int)(end - p), p);
                }
                while (p < end && *p != '\0') p++;
                while (p < end && *p == '\0') p++;

                for (int i = 0; i < nargs && p < end && st->arg_line_count < MAX_DETAIL_ARGS; i++) {
                    snprintf(st->arg_lines[st->arg_line_count++], 512, "argv[%d]: %.*s", i, (int)(end - p), p);
                    while (p < end && *p != '\0') p++;
                    p++;
                }
                free(buf);
                return;
            }
            free(buf);
        }
    }

    // Fallback: invoke 'procargs' as a child process and strip NSLog prefix
    char cmd[128];
    snprintf(cmd, sizeof(cmd), "procargs %d 2>&1", (int)st->pid);
    FILE *fp = popen(cmd, "r");
    if (fp) {
        char line[1024];
        bool skip_next_exec_line = false;
        while (fgets(line, sizeof(line), fp) && st->arg_line_count < MAX_DETAIL_ARGS) {
            size_t len = strlen(line);
            while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r')) {
                line[--len] = '\0';
            }
            strip_procargs_prefix(line);
            if (strncmp(line, "Attempting to get arguments", 27) == 0) continue;
            if (strncmp(line, "Executable Path:", 16) == 0) {
                skip_next_exec_line = true;
                continue;
            }
            if (skip_next_exec_line) {
                skip_next_exec_line = false;
                char *trimmed = line;
                while (*trimmed == ' ') trimmed++;
                if (trimmed[0] != '\0' && st->exec_path[0] == '\0') {
                    snprintf(st->exec_path, sizeof(st->exec_path), "%s", trimmed);
                }
                continue;
            }
            if (strncmp(line, "Arguments (argc =", 17) == 0) {
                sscanf(line, "Arguments (argc = %d)", &st->argc_val);
                continue;
            }
            char *trimmed = line;
            while (*trimmed == ' ') trimmed++;
            if (trimmed[0] != '\0') {
                snprintf(st->arg_lines[st->arg_line_count++], 512, "%s", trimmed);
            }
        }
        pclose(fp);
    }
}

static void collect_proc_ps_lines(ProcDetailState *st) {
    st->ps_line_count = 0;
    char cmd[256];
    snprintf(cmd, sizeof(cmd),
             "ps -p %d -o pid,ppid,pgid,uid,user,stat,ni,pri,etime,time,%%cpu,%%mem,rss,vsz,tty 2>/dev/null",
             (int)st->pid);
    FILE *fp = popen(cmd, "r");
    if (fp) {
        char line[512];
        while (fgets(line, sizeof(line), fp) && st->ps_line_count < MAX_DETAIL_PS) {
            size_t len = strlen(line);
            while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r')) {
                line[--len] = '\0';
            }
            if (len > 0) {
                snprintf(st->ps_lines[st->ps_line_count++], 512, "%s", line);
            }
        }
        pclose(fp);
    }
}

static void build_spawn_lineage(pid_t pid, char *out, size_t out_len, char *parent_out, size_t parent_len) {
    pid_t chain_pids[16];
    char chain_names[16][64];
    int depth = 0;
    pid_t cur = pid;

    while (cur > 0 && depth < 16) {
        struct proc_bsdinfo bsd;
        if (proc_pidinfo(cur, PROC_PIDTBSDINFO, 0, &bsd, sizeof(bsd)) != sizeof(bsd)) break;

        chain_pids[depth] = cur;
        if (proc_name(cur, chain_names[depth], sizeof(chain_names[depth])) <= 0 || chain_names[depth][0] == '\0') {
            snprintf(chain_names[depth], sizeof(chain_names[depth]), "%s",
                     bsd.pbi_name[0] ? bsd.pbi_name : bsd.pbi_comm);
        }
        if (depth == 1 && parent_out && parent_len > 0) {
            snprintf(parent_out, parent_len, "%s", chain_names[depth]);
        }
        depth++;

        pid_t pp = (pid_t)bsd.pbi_ppid;
        if (pp == cur || pp <= 0) break;
        bool seen = false;
        for (int k = 0; k < depth; k++) {
            if (chain_pids[k] == pp) { seen = true; break; }
        }
        if (seen) break;
        cur = pp;
    }

    int off = 0;
    out[0] = '\0';
    for (int i = depth - 1; i >= 0; i--) {
        off += snprintf(out + off, out_len - (size_t)off, "%s%s (%d)",
                        (i == depth - 1) ? "" : " ➔ ",
                        chain_names[i], (int)chain_pids[i]);
        if (off >= (int)out_len - 1) break;
    }
}

static void refresh_proc_detail_live(uint64_t total_ram, bool refresh_ps) {
    ProcDetailState *st = &g_proc_detail;
    if (st->pid <= 0) return;

    uint64_t now_ts = mach_absolute_time();
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);

    struct proc_bsdinfo bsd;
    if (proc_pidinfo(st->pid, PROC_PIDTBSDINFO, 0, &bsd, sizeof(bsd)) == sizeof(bsd)) {
        st->ppid = (pid_t)bsd.pbi_ppid;
        st->pgid = (pid_t)bsd.pbi_pgid;
        st->uid = bsd.pbi_uid;
        st->gid = bsd.pbi_gid;
        st->nice_val = bsd.pbi_nice;
        st->bsd_status = bsd.pbi_status;
        st->start_sec = bsd.pbi_start_tvsec;
        struct passwd *pw = getpwuid(bsd.pbi_uid);
        snprintf(st->user, sizeof(st->user), "%s", pw ? pw->pw_name : "unknown");
    }

    struct proc_taskinfo ti;
    if (proc_pidinfo(st->pid, PROC_PIDTASKINFO, 0, &ti, sizeof(ti)) == sizeof(ti)) {
        st->alive = true;
        st->mem_rss = ti.pti_resident_size;
        st->mem_vsz = ti.pti_virtual_size;
        st->mem_pct = total_ram > 0 ? ((double)ti.pti_resident_size / (double)total_ram) * 100.0 : 0.0;
        st->cpu_user_ns = (ti.pti_total_user * tb.numer) / tb.denom;
        st->cpu_sys_ns = (ti.pti_total_system * tb.numer) / tb.denom;
        st->threads = ti.pti_threadnum;
        st->csw = ti.pti_csw;
        st->faults = ti.pti_faults;
        st->pageins = ti.pti_pageins;
        st->syscalls_mach = ti.pti_syscalls_mach;
        st->syscalls_unix = ti.pti_syscalls_unix;

        uint64_t tot_cpu_ns = st->cpu_user_ns + st->cpu_sys_ns;
        char api_tmp[32] = {0};
        uint64_t tot_gpu_ns = read_pid_gpu_time_ns(st->pid, api_tmp, sizeof(api_tmp));
        if (api_tmp[0] != '\0') {
            snprintf(st->gpu_api, sizeof(st->gpu_api), "%s", api_tmp);
        }
        st->gpu_total_ns = tot_gpu_ns;

        if (st->prev_sample_ts > 0 && now_ts > st->prev_sample_ts) {
            uint64_t diff_ns = ((now_ts - st->prev_sample_ts) * tb.numer) / tb.denom;
            if (diff_ns > 50000000ULL) {
                double dt = (double)diff_ns;
                st->cpu_pct = (tot_cpu_ns >= st->prev_cpu_ns) ? ((double)(tot_cpu_ns - st->prev_cpu_ns) / dt) * 100.0 : 0.0;
                st->gpu_pct = (tot_gpu_ns >= st->prev_gpu_ns) ? ((double)(tot_gpu_ns - st->prev_gpu_ns) / dt) * 100.0 : 0.0;
                if (st->gpu_pct > 100.0) st->gpu_pct = 100.0;

                if (st->hist_count < PROC_HIST_LEN) {
                    st->cpu_hist[st->hist_count] = st->cpu_pct;
                    st->gpu_hist[st->hist_count] = st->gpu_pct;
                    st->mem_hist[st->hist_count] = st->mem_pct;
                    st->hist_count++;
                } else {
                    memmove(&st->cpu_hist[0], &st->cpu_hist[1], sizeof(double) * (PROC_HIST_LEN - 1));
                    memmove(&st->gpu_hist[0], &st->gpu_hist[1], sizeof(double) * (PROC_HIST_LEN - 1));
                    memmove(&st->mem_hist[0], &st->mem_hist[1], sizeof(double) * (PROC_HIST_LEN - 1));
                    st->cpu_hist[PROC_HIST_LEN - 1] = st->cpu_pct;
                    st->gpu_hist[PROC_HIST_LEN - 1] = st->gpu_pct;
                    st->mem_hist[PROC_HIST_LEN - 1] = st->mem_pct;
                }
                st->prev_cpu_ns = tot_cpu_ns;
                st->prev_gpu_ns = tot_gpu_ns;
                st->prev_sample_ts = now_ts;
            }
        } else {
            st->prev_cpu_ns = tot_cpu_ns;
            st->prev_gpu_ns = tot_gpu_ns;
            st->prev_sample_ts = now_ts;
        }
    } else {
        st->alive = false;
    }

    struct proc_vnodepathinfo vpi;
    if (proc_pidinfo(st->pid, PROC_PIDVNODEPATHINFO, 0, &vpi, sizeof(vpi)) == sizeof(vpi)) {
        snprintf(st->cwd_path, sizeof(st->cwd_path), "%s", vpi.pvi_cdir.vip_path);
    }

    int fdbuf_size = proc_pidinfo(st->pid, PROC_PIDLISTFDS, 0, NULL, 0);
    if (fdbuf_size > 0) {
        struct proc_fdinfo *fds = (struct proc_fdinfo *)malloc((size_t)fdbuf_size);
        if (fds) {
            int nbytes = proc_pidinfo(st->pid, PROC_PIDLISTFDS, 0, fds, fdbuf_size);
            int nfd = nbytes / (int)sizeof(struct proc_fdinfo);
            st->fd_total = nfd;
            st->fd_vnode = 0;
            st->fd_socket = 0;
            st->fd_pipe = 0;
            st->fd_kqueue = 0;
            for (int i = 0; i < nfd; i++) {
                if (fds[i].proc_fdtype == PROX_FDTYPE_VNODE) st->fd_vnode++;
                else if (fds[i].proc_fdtype == PROX_FDTYPE_SOCKET) st->fd_socket++;
                else if (fds[i].proc_fdtype == PROX_FDTYPE_PIPE) st->fd_pipe++;
                else if (fds[i].proc_fdtype == PROX_FDTYPE_KQUEUE) st->fd_kqueue++;
            }
            free(fds);
        }
    }

    if (refresh_ps) {
        collect_proc_ps_lines(st);
    }
}

static void open_proc_detail(const ProcessEntry *pe, uint64_t total_ram) {
    memset(&g_proc_detail, 0, sizeof(g_proc_detail));
    ProcDetailState *st = &g_proc_detail;
    st->pid = pe->pid;
    snprintf(st->name, sizeof(st->name), "%s", pe->name);
    st->cpu_pct = pe->cpu_pct;
    st->mem_pct = pe->mem_pct;
    st->mem_rss = pe->mem_bytes;
    st->alive = true;

    get_proc_history(pe->pid, st->cpu_hist, st->mem_hist, &st->hist_count);
    if (st->hist_count == 0) {
        st->cpu_hist[0] = pe->cpu_pct;
        st->mem_hist[0] = pe->mem_pct;
        st->hist_count = 1;
    }

    build_spawn_lineage(pe->pid, st->lineage, sizeof(st->lineage), st->parent_name, sizeof(st->parent_name));
    collect_proc_args_info(st);
    refresh_proc_detail_live(total_ram, true);

    g_proc_detail_scroll = 0;
    g_proc_detail_active = true;
}

static void append_detail_wrapped(char body[][LINE_BUFFER_LEN], int *cnt, int max_cnt,
                                  const char *first_prefix, const char *cont_prefix,
                                  const char *text, const char *text_clr, int inner_w) {
    if (!text || text[0] == '\0') return;
    int p1_w = term_display_width(first_prefix);
    int pc_w = term_display_width(cont_prefix);
    const char *p = text;
    bool first = true;

    while (*p && *cnt < max_cnt) {
        const char *pfx = first ? first_prefix : cont_prefix;
        int avail = inner_w - (first ? p1_w : pc_w);
        if (avail < 12) avail = 12;

        char chunk[LINE_BUFFER_LEN];
        int ci = 0, cw = 0;
        while (*p && ci < (int)sizeof(chunk) - 8) {
            int clen = 1, w = 1;
            utf8_char_step(p, &clen, &w);
            if (cw > 0 && cw + w > avail) break;
            if (cw == 0 && w > avail) break;
            if (clen == 1 && ((unsigned char)*p < 0x20 || (unsigned char)*p == 0x7f)) {
                chunk[ci++] = ' ';
                cw += 1;
            } else {
                for (int k = 0; k < clen && p[k]; k++) chunk[ci++] = p[k];
                cw += w;
            }
            p += clen;
        }
        chunk[ci] = '\0';
        if (ci == 0 && *p) p++;
        snprintf(body[(*cnt)++], LINE_BUFFER_LEN, "%s%s%s\033[0m",
                 pfx, text_clr ? text_clr : "", chunk);
        first = false;
    }
}

static void append_metric_graph_rows(char body[][LINE_BUFFER_LEN], int *cnt, int max_cnt,
                                     const char *label, double pct, const char *bar_clr,
                                     const double hist[PROC_HIST_LEN], int hist_count,
                                     const char *extra_info) {
    if (*cnt + 2 > max_cnt) return;

    double peak = 25.0;
    for (int i = 0; i < hist_count; i++) {
        if (hist[i] > peak) peak = hist[i];
    }
    if (peak <= 25.0) peak = 25.0;
    else if (peak <= 50.0) peak = 50.0;
    else if (peak <= 100.0) peak = 100.0;
    else {
        peak = ceil(peak / 50.0) * 50.0;
    }

    char top_line[LINE_BUFFER_LEN];
    char bot_line[LINE_BUFFER_LEN];

    // Top row: label + bar + pct + top half of 2-row braille graph (50%..100% of scale)
    snprintf(top_line, sizeof(top_line), "   \033[1;37m%-4s\033[0m ", label);
    append_cpu_bar_colored(top_line, sizeof(top_line), pct > 100.0 ? 100.0 : pct, 16, bar_clr);
    int off = (int)strlen(top_line);
    snprintf(top_line + off, sizeof(top_line) - (size_t)off, " %s%5.1f%%\033[0m  \033[38;5;244m%3.0f%% ┤\033[0m ", bar_clr, pct, peak);

    snprintf(bot_line, sizeof(bot_line), "        %-16s         \033[38;5;244m  0%% ┴\033[0m ", "");

    int pad_slots = PROC_HIST_LEN - hist_count;
    for (int s = 0; s < PROC_HIST_LEN; s += 2) {
        double v1 = (s >= pad_slots) ? hist[s - pad_slots] : 0.0;
        double v2 = (s + 1 >= pad_slots) ? hist[s + 1 - pad_slots] : 0.0;
        double p1 = (v1 / peak) * 100.0;
        double p2 = (v2 / peak) * 100.0;
        if (p1 > 100.0) p1 = 100.0;
        if (p2 > 100.0) p2 = 100.0;

        int h1_tot = (int)((p1 / 100.0) * 8.0 + 0.5);
        int h2_tot = (int)((p2 / 100.0) * 8.0 + 0.5);
        if (p1 > 0.2 && h1_tot == 0) h1_tot = 1;
        if (p2 > 0.2 && h2_tot == 0) h2_tot = 1;

        int t1 = (h1_tot > 4) ? (h1_tot - 4) : 0;
        int t2 = (h2_tot > 4) ? (h2_tot - 4) : 0;
        int b1 = (h1_tot > 4) ? 4 : h1_tot;
        int b2 = (h2_tot > 4) ? 4 : h2_tot;

        const char *gclr = (s >= pad_slots) ? bar_clr : "\033[38;5;238m";
        size_t tlen = strlen(top_line);
        snprintf(top_line + tlen, sizeof(top_line) - tlen, "%s", gclr);
        append_braille(top_line, sizeof(top_line), t1, t2);

        size_t blen = strlen(bot_line);
        if (s < pad_slots) {
            snprintf(bot_line + blen, sizeof(bot_line) - blen, "\033[38;5;238m─");
        } else if (b1 == 0 && b2 == 0) {
            snprintf(bot_line + blen, sizeof(bot_line) - blen, "\033[38;5;240m⣀");
        } else {
            snprintf(bot_line + blen, sizeof(bot_line) - blen, "%s", gclr);
            append_braille(bot_line, sizeof(bot_line), b1, b2);
        }
    }

    size_t tlen = strlen(top_line);
    snprintf(top_line + tlen, sizeof(top_line) - tlen, "\033[0m");
    size_t blen = strlen(bot_line);
    snprintf(bot_line + blen, sizeof(bot_line) - blen, "\033[0m  %s", extra_info ? extra_info : "");

    snprintf(body[(*cnt)++], LINE_BUFFER_LEN, "%s", top_line);
    snprintf(body[(*cnt)++], LINE_BUFFER_LEN, "%s", bot_line);
}

static int build_proc_detail_modal(char lines[64][LINE_BUFFER_LEN], int box_w, int max_box_h) {
    const ProcDetailState *st = &g_proc_detail;
    const char *clr = "\033[1;36m";
    static char body[256][LINE_BUFFER_LEN];
    int bcnt = 0;
    int content_w = box_w - 4; // -2 borders, -2 scrollbar gutter

    // Resource graphs section
    snprintf(body[bcnt++], LINE_BUFFER_LEN,
             "  \033[1;36m📊 LIVE USAGE & TELEMETRY GRAPHS\033[0m   %s",
             st->alive ? "\033[1;32m● RUNNING\033[0m" : "\033[1;31m● EXITED\033[0m");

    char extra[160];
    double tot_cpu_s = (double)(st->cpu_user_ns + st->cpu_sys_ns) / 1e9;
    snprintf(extra, sizeof(extra), "\033[38;5;245mThreads: %d | CPU Time: %.2fs\033[0m", st->threads, tot_cpu_s);
    append_metric_graph_rows(body, &bcnt, 256, "CPU", st->cpu_pct, color_for_cpu_pct(st->cpu_pct), st->cpu_hist, st->hist_count, extra);

    if (st->gpu_total_ns > 0 || st->gpu_api[0] != '\0') {
        snprintf(extra, sizeof(extra), "\033[38;5;245m%s GPU Time: %.2fs\033[0m",
                 st->gpu_api[0] ? st->gpu_api : "Metal", (double)st->gpu_total_ns / 1e9);
    } else {
        snprintf(extra, sizeof(extra), "\033[38;5;244mNo active GPU/Metal client\033[0m");
    }
    append_metric_graph_rows(body, &bcnt, 256, "GPU", st->gpu_pct, "\033[1;35m", st->gpu_hist, st->hist_count, extra);

    char rssStr[32], vszStr[32];
    format_human_bytes(st->mem_rss, true, rssStr, sizeof(rssStr));
    format_human_bytes(st->mem_vsz, true, vszStr, sizeof(vszStr));
    snprintf(extra, sizeof(extra), "\033[38;5;245mRSS: %s | VSZ: %s\033[0m", rssStr, vszStr);
    append_metric_graph_rows(body, &bcnt, 256, "MEM", st->mem_pct, "\033[1;36m", st->mem_hist, st->hist_count, extra);

    body[bcnt++][0] = '\0';

    // Identity & Spawn Lineage
    snprintf(body[bcnt++], LINE_BUFFER_LEN, "  \033[1;36m🧬 IDENTITY & SPAWN LINEAGE\033[0m");
    append_detail_wrapped(body, &bcnt, 256,
                          "   \033[1;37mSpawned By :\033[0m ", "                ",
                          st->lineage[0] ? st->lineage : "(unknown)", "\033[1;33m", content_w);

    char start_buf[64] = "unknown";
    if (st->start_sec > 0) {
        time_t t = (time_t)st->start_sec;
        struct tm tm_info;
        localtime_r(&t, &tm_info);
        strftime(start_buf, sizeof(start_buf), "%Y-%m-%d %H:%M:%S", &tm_info);
    }
    snprintf(body[bcnt++], LINE_BUFFER_LEN,
             "   \033[1;37mPID / PPID :\033[0m %d / %d (%s)   \033[1;37mPGID:\033[0m %d   \033[1;37mUser:\033[0m %s (uid %d)",
             (int)st->pid, (int)st->ppid, st->parent_name[0] ? st->parent_name : "?",
             (int)st->pgid, st->user, (int)st->uid);
    snprintf(body[bcnt++], LINE_BUFFER_LEN,
             "   \033[1;37mStarted    :\033[0m %s   \033[1;37mNice:\033[0m %d   \033[1;37mOpen FDs:\033[0m %d (Files:%d Sock:%d Pipe:%d KQ:%d)",
             start_buf, st->nice_val, st->fd_total, st->fd_vnode, st->fd_socket, st->fd_pipe, st->fd_kqueue);
    snprintf(body[bcnt++], LINE_BUFFER_LEN,
             "   \033[1;37mCounters   :\033[0m CtxSw: %d | Faults: %d | Pageins: %d | Syscalls (Mach/Unix): %d / %d",
             st->csw, st->faults, st->pageins, st->syscalls_mach, st->syscalls_unix);

    append_detail_wrapped(body, &bcnt, 256,
                          "   \033[1;37mExecutable :\033[0m ", "                ",
                          st->exec_path[0] ? st->exec_path : "(restricted)", "\033[38;5;252m", content_w);
    if (st->cwd_path[0] != '\0') {
        append_detail_wrapped(body, &bcnt, 256,
                              "   \033[1;37mWorking Dir:\033[0m ", "                ",
                              st->cwd_path, "\033[38;5;250m", content_w);
    }

    // ps Output
    if (st->ps_line_count > 0) {
        body[bcnt++][0] = '\0';
        snprintf(body[bcnt++], LINE_BUFFER_LEN, "  \033[1;36m📋 PS SNAPSHOT\033[0m");
        for (int i = 0; i < st->ps_line_count && bcnt < 256; i++) {
            append_detail_wrapped(body, &bcnt, 256, "   ", "   ", st->ps_lines[i],
                                  (i == 0) ? "\033[1;37m" : "\033[38;5;152m", content_w);
        }
    }

    // Command Arguments (from KERN_PROCARGS2 / procargs)
    body[bcnt++][0] = '\0';
    snprintf(body[bcnt++], LINE_BUFFER_LEN, "  \033[1;36m🔧 ARGUMENTS (argc = %d)\033[0m", st->argc_val);
    if (st->arg_line_count == 0) {
        snprintf(body[bcnt++], LINE_BUFFER_LEN, "   \033[38;5;244m(No accessible arguments or permission denied)\033[0m");
    } else {
        for (int i = 0; i < st->arg_line_count && bcnt < 256; i++) {
            append_detail_wrapped(body, &bcnt, 256, "   ", "     ", st->arg_lines[i], "\033[38;5;250m", content_w);
        }
    }

    // Assemble final bordered popup with visible scrollable window & scrollbar
    int view_h = max_box_h - 4; // top border, divider, footer row, bottom border
    if (view_h < 6) view_h = 6;
    if (view_h > bcnt && bcnt >= 6) view_h = bcnt;
    if (view_h > 58) view_h = 58;

    g_proc_detail_body_total = bcnt;
    g_proc_detail_body_visible = view_h;

    if (g_proc_detail_scroll < 0) g_proc_detail_scroll = 0;
    int max_s = (bcnt > view_h) ? (bcnt - view_h) : 0;
    if (g_proc_detail_scroll > max_s) g_proc_detail_scroll = max_s;

    int thumb_top = -1, thumb_bot = -1;
    if (bcnt > view_h) {
        int thumb_h = (view_h * view_h) / bcnt;
        if (thumb_h < 1) thumb_h = 1;
        if (thumb_h > view_h) thumb_h = view_h;
        thumb_top = (max_s > 0) ? (g_proc_detail_scroll * (view_h - thumb_h) + max_s / 2) / max_s : 0;
        if (thumb_top < 0) thumb_top = 0;
        if (thumb_top > view_h - thumb_h) thumb_top = view_h - thumb_h;
        thumb_bot = thumb_top + thumb_h - 1;
    }

    int idx = 0;
    char title[256];
    snprintf(title, sizeof(title), "── 🔬 PROCESS INSPECTOR :: PID %d (%s) ", (int)st->pid, st->name);
    format_modal_border_clr(lines[idx++], LINE_BUFFER_LEN, "╭", title, "╮", box_w, clr);

    for (int i = 0; i < view_h && idx < 61; i++) {
        int bi = g_proc_detail_scroll + i;
        char row_content[LINE_BUFFER_LEN];
        if (bi < bcnt) {
            snprintf(row_content, sizeof(row_content), "%s", body[bi]);
        } else {
            row_content[0] = '\0';
        }
        pad_line_to_width(row_content, sizeof(row_content), box_w - 4);
        bool has_thumb = (thumb_top >= 0 && i >= thumb_top && i <= thumb_bot);
        char full_row[LINE_BUFFER_LEN];
        snprintf(full_row, sizeof(full_row), "%s%s", row_content, has_thumb ? " \033[38;5;248m▐\033[0m" : "  ");
        format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, full_row, box_w, clr);
    }

    format_modal_border_clr(lines[idx++], LINE_BUFFER_LEN, "├", NULL, "┤", box_w, clr);

    char footer[256];
    if (bcnt > view_h) {
        snprintf(footer, sizeof(footer),
                 "  \033[1;33m[↑/↓/Wheel]\033[1;37m Scroll (%d-%d/%d)   \033[1;31m[k]\033[1;37m Kill (-9)   \033[1;32m[Esc]\033[1;37m Close",
                 g_proc_detail_scroll + 1, g_proc_detail_scroll + view_h, bcnt);
    } else {
        snprintf(footer, sizeof(footer),
                 "  \033[1;31m[k]\033[1;37m Kill Process (-9)   \033[1;32m[Esc]\033[1;37m Close Inspector");
    }
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, footer, box_w, clr);
    format_modal_border_clr(lines[idx++], LINE_BUFFER_LEN, "╰", NULL, "╯", box_w, clr);

    return idx;
}

// ---------------------------------------------------------------------------
// Async Network Endpoint Intelligence (Reverse DNS + WHOIS + Traceroute)
// ---------------------------------------------------------------------------
static bool extract_ip_from_endpoint(const char *ep, char *ip_out, size_t ip_sz) {
    if (!ep || !ep[0] || ep[0] == '*') return false;
    if (ep[0] == '[') {
        const char *rb = strchr(ep, ']');
        if (!rb || rb == ep + 1) return false;
        size_t len = (size_t)(rb - (ep + 1));
        if (len >= ip_sz) len = ip_sz - 1;
        memcpy(ip_out, ep + 1, len);
        ip_out[len] = '\0';
        return true;
    }
    const char *colon = strrchr(ep, ':');
    size_t len = colon ? (size_t)(colon - ep) : strlen(ep);
    if (len == 0 || len >= ip_sz) return false;
    memcpy(ip_out, ep, len);
    ip_out[len] = '\0';
    return true;
}

static bool is_public_ip(const char *ip) {
    if (!ip || !ip[0]) return false;
    if (strcmp(ip, "0.0.0.0") == 0 || strcmp(ip, "::") == 0 || strcmp(ip, "::1") == 0) return false;
    if (strncmp(ip, "127.", 4) == 0 || strncmp(ip, "10.", 3) == 0 ||
        strncmp(ip, "192.168.", 8) == 0 || strncmp(ip, "169.254.", 8) == 0) return false;
    if (strncmp(ip, "172.", 4) == 0) {
        int second = atoi(ip + 4);
        if (second >= 16 && second <= 31) return false;
    }
    if (strncasecmp(ip, "fe80:", 5) == 0 || strncasecmp(ip, "fc", 2) == 0 || strncasecmp(ip, "fd", 2) == 0) return false;
    return true;
}

static void trim_ws_inplace(char *s) {
    if (!s) return;
    char *p = s;
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
    if (p != s) memmove(s, p, strlen(p) + 1);
    size_t len = strlen(s);
    while (len > 0 && (s[len - 1] == ' ' || s[len - 1] == '\t' || s[len - 1] == '\r' || s[len - 1] == '\n')) {
        s[--len] = '\0';
    }
}

static void *net_ip_lookup_worker(void *arg) {
    char *ip = (char *)arg;
    if (!ip) return NULL;

    char ptr_buf[160] = {0};
    char org_buf[128] = {0};
    char cidr_buf[64] = {0};
    char asn_buf[48] = {0};
    char ctry_buf[32] = {0};

    // 1. Native Reverse DNS (PTR) via getnameinfo
    struct sockaddr_storage ss;
    memset(&ss, 0, sizeof(ss));
    socklen_t sslen = 0;
    if (strchr(ip, ':')) {
        struct sockaddr_in6 *s6 = (struct sockaddr_in6 *)&ss;
        s6->sin6_family = AF_INET6;
        if (inet_pton(AF_INET6, ip, &s6->sin6_addr) == 1) sslen = sizeof(*s6);
    } else {
        struct sockaddr_in *s4 = (struct sockaddr_in *)&ss;
        s4->sin_family = AF_INET;
        if (inet_pton(AF_INET, ip, &s4->sin_addr) == 1) sslen = sizeof(*s4);
    }
    if (sslen > 0) {
        char host[NI_MAXHOST] = {0};
        if (getnameinfo((struct sockaddr *)&ss, sslen, host, sizeof(host), NULL, 0, NI_NAMEREQD) == 0) {
            snprintf(ptr_buf, sizeof(ptr_buf), "%s", host);
        }
    }

    // 2. Lightweight WHOIS query for Org / ASN / CIDR / Country (validate IP chars first)
    bool ip_safe = true;
    for (const char *p = ip; *p; p++) {
        if (!isxdigit((unsigned char)*p) && *p != '.' && *p != ':') {
            ip_safe = false;
            break;
        }
    }
    if (ip_safe) {
        char cmd[160];
        snprintf(cmd, sizeof(cmd), "whois %s 2>/dev/null", ip);
        FILE *fp = popen(cmd, "r");
        if (fp) {
            char line[512];
            int lines_read = 0;
            while (fgets(line, sizeof(line), fp) && lines_read < 160) {
                lines_read++;
                if (line[0] == '#' || line[0] == '%' || line[0] == '\n') continue;
                char *colon = strchr(line, ':');
                if (!colon) continue;
                *colon = '\0';
                char *key = line;
                char *val = colon + 1;
                trim_ws_inplace(key);
                trim_ws_inplace(val);
                if (!val[0]) continue;
                if (!org_buf[0] && (strcasecmp(key, "OrgName") == 0 || strcasecmp(key, "org-name") == 0 ||
                                    strcasecmp(key, "owner") == 0 || strcasecmp(key, "descr") == 0 ||
                                    strcasecmp(key, "NetName") == 0)) {
                    snprintf(org_buf, sizeof(org_buf), "%s", val);
                } else if (!cidr_buf[0] && (strcasecmp(key, "CIDR") == 0 || strcasecmp(key, "route") == 0 ||
                                            strcasecmp(key, "inetnum") == 0 || strcasecmp(key, "inet6num") == 0)) {
                    snprintf(cidr_buf, sizeof(cidr_buf), "%s", val);
                } else if (!asn_buf[0] && (strcasecmp(key, "OriginAS") == 0 || strcasecmp(key, "origin") == 0)) {
                    snprintf(asn_buf, sizeof(asn_buf), "%s", val);
                } else if (!ctry_buf[0] && strcasecmp(key, "Country") == 0) {
                    snprintf(ctry_buf, sizeof(ctry_buf), "%s", val);
                }
            }
            pclose(fp);
        }
    }

    pthread_mutex_lock(&g_net_ip_mutex);
    for (int i = 0; i < g_net_ip_cache_count; i++) {
        if (strcmp(g_net_ip_cache[i].ip, ip) == 0) {
            snprintf(g_net_ip_cache[i].ptr, sizeof(g_net_ip_cache[i].ptr), "%s", ptr_buf);
            snprintf(g_net_ip_cache[i].org, sizeof(g_net_ip_cache[i].org), "%s", org_buf);
            snprintf(g_net_ip_cache[i].cidr, sizeof(g_net_ip_cache[i].cidr), "%s", cidr_buf);
            snprintf(g_net_ip_cache[i].asn, sizeof(g_net_ip_cache[i].asn), "%s", asn_buf);
            snprintf(g_net_ip_cache[i].country, sizeof(g_net_ip_cache[i].country), "%s", ctry_buf);
            g_net_ip_cache[i].loading = false;
            g_net_ip_cache[i].done = true;
            break;
        }
    }
    pthread_mutex_unlock(&g_net_ip_mutex);
    g_need_render = 1;
    free(ip);
    return NULL;
}

static void request_net_ip_lookup(const char *ip) {
    if (!is_public_ip(ip)) return;
    pthread_mutex_lock(&g_net_ip_mutex);
    for (int i = 0; i < g_net_ip_cache_count; i++) {
        if (strcmp(g_net_ip_cache[i].ip, ip) == 0) {
            pthread_mutex_unlock(&g_net_ip_mutex);
            return;
        }
    }
    if (g_net_ip_cache_count >= MAX_NET_IP_CACHE) {
        memmove(&g_net_ip_cache[0], &g_net_ip_cache[1], sizeof(NetIpInfoEntry) * (MAX_NET_IP_CACHE - 1));
        g_net_ip_cache_count = MAX_NET_IP_CACHE - 1;
    }
    NetIpInfoEntry *e = &g_net_ip_cache[g_net_ip_cache_count++];
    memset(e, 0, sizeof(*e));
    snprintf(e->ip, sizeof(e->ip), "%s", ip);
    e->loading = true;
    pthread_mutex_unlock(&g_net_ip_mutex);

    char *ip_copy = strdup(ip);
    if (!ip_copy) return;
    pthread_t tid;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    if (pthread_create(&tid, &attr, net_ip_lookup_worker, ip_copy) != 0) {
        free(ip_copy);
    }
    pthread_attr_destroy(&attr);
}

static void *net_traceroute_worker(void *arg) {
    char *ip = (char *)arg;
    if (!ip) return NULL;
    char cmd[160];
    snprintf(cmd, sizeof(cmd), "traceroute -n -m 10 -w 1 %s 2>&1", ip);
    FILE *fp = popen(cmd, "r");
    if (fp) {
        char line[256];
        while (fgets(line, sizeof(line), fp)) {
            trim_ws_inplace(line);
            if (!line[0]) continue;
            pthread_mutex_lock(&g_trace_mutex);
            if (strcmp(g_trace_ip, ip) != 0) {
                pthread_mutex_unlock(&g_trace_mutex);
                break;
            }
            if (g_trace_line_count < 16) {
                snprintf(g_trace_lines[g_trace_line_count++], 256, "%s", line);
            }
            pthread_mutex_unlock(&g_trace_mutex);
            g_need_render = 1;
        }
        pclose(fp);
    }
    pthread_mutex_lock(&g_trace_mutex);
    if (strcmp(g_trace_ip, ip) == 0) {
        g_trace_running = false;
    }
    pthread_mutex_unlock(&g_trace_mutex);
    g_need_render = 1;
    free(ip);
    return NULL;
}

static void start_net_traceroute(const char *ip) {
    if (!is_public_ip(ip)) return;
    for (const char *p = ip; *p; p++) {
        if (!isxdigit((unsigned char)*p) && *p != '.' && *p != ':') return;
    }
    pthread_mutex_lock(&g_trace_mutex);
    if (g_trace_running && strcmp(g_trace_ip, ip) == 0) {
        pthread_mutex_unlock(&g_trace_mutex);
        return;
    }
    snprintf(g_trace_ip, sizeof(g_trace_ip), "%s", ip);
    g_trace_line_count = 0;
    g_trace_running = true;
    pthread_mutex_unlock(&g_trace_mutex);

    char *ip_copy = strdup(ip);
    if (!ip_copy) return;
    pthread_t tid;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    if (pthread_create(&tid, &attr, net_traceroute_worker, ip_copy) != 0) {
        free(ip_copy);
    }
    pthread_attr_destroy(&attr);
}

static void open_net_detail(const NetProcessRecord *rec) {
    if (!rec || rec->pid <= 0) return;
    g_net_detail_pid = rec->pid;
    snprintf(g_net_detail_name, sizeof(g_net_detail_name), "%s", rec->name);
    g_net_detail_scroll = 0;
    g_net_detail_active = true;

    pthread_mutex_lock(&g_trace_mutex);
    g_trace_ip[0] = '\0';
    g_trace_line_count = 0;
    g_trace_running = false;
    pthread_mutex_unlock(&g_trace_mutex);

    NetSocketDetail socks[NETMON_MAX_SOCKETS];
    int scnt = netmon_get_sockets_for_pid(rec->pid, socks, NETMON_MAX_SOCKETS);
    int queued = 0;
    for (int i = 0; i < scnt && queued < 6; i++) {
        char ip[64];
        if (extract_ip_from_endpoint(socks[i].remote, ip, sizeof(ip)) && is_public_ip(ip)) {
            request_net_ip_lookup(ip);
            queued++;
        }
    }
}

static int build_net_detail_modal(char lines[64][LINE_BUFFER_LEN], int box_w, int max_box_h) {
    const char *clr = "\033[1;36m";
    static char body[256][LINE_BUFFER_LEN];
    int bcnt = 0;
    int inner_w = box_w - 4;
    if (inner_w < 44) inner_w = 44;

    NetProcessRecord rec;
    memset(&rec, 0, sizeof(rec));
    bool found_rec = netmon_get_proc_by_pid(g_net_detail_pid, &rec);
    if (!found_rec) {
        rec.pid = g_net_detail_pid;
        snprintf(rec.name, sizeof(rec.name), "%s", g_net_detail_name);
    }

    NetSocketDetail socks[NETMON_MAX_SOCKETS];
    int scnt = netmon_get_sockets_for_pid(g_net_detail_pid, socks, NETMON_MAX_SOCKETS);

    int tcp_est = 0, tcp_listen = 0, udp_cnt = 0;
    char unique_ips[8][64];
    int unique_ip_cnt = 0;
    for (int i = 0; i < scnt; i++) {
        if (strncasecmp(socks[i].proto, "TCP", 3) == 0) {
            if (strcmp(socks[i].state, "ESTABLISHED") == 0) tcp_est++;
            else if (strcmp(socks[i].state, "LISTEN") == 0) tcp_listen++;
        } else {
            udp_cnt++;
        }
        char ip[64];
        if (extract_ip_from_endpoint(socks[i].remote, ip, sizeof(ip)) && is_public_ip(ip)) {
            bool dup = false;
            for (int u = 0; u < unique_ip_cnt; u++) {
                if (strcmp(unique_ips[u], ip) == 0) { dup = true; break; }
            }
            if (!dup && unique_ip_cnt < 6) {
                snprintf(unique_ips[unique_ip_cnt++], 64, "%s", ip);
                request_net_ip_lookup(ip);
            }
        }
    }

    // Section 1: Per-Process Live Bandwidth Graph (7-row dual-horizon Braille + boxed stats)
    snprintf(body[bcnt++], LINE_BUFFER_LEN,
             "  \033[1;36m📈 PROCESS BANDWIDTH GRAPH\033[0m  \033[38;5;244m(PID %d • %s • %d sockets: %d EST, %d LISTEN, %d UDP)\033[0m",
             (int)rec.pid, rec.name, scnt, tcp_est, tcp_listen, udp_cnt);
    snprintf(body[bcnt++], LINE_BUFFER_LEN, "");

    char chart_lines[7][1024];
    int chart_w = inner_w - 2;
    if (chart_w < 44) chart_w = 44;
    int clines = netmon_render_pid_chart_lines(rec.pid, chart_lines, chart_w);
    for (int i = 0; i < clines && bcnt < 250; i++) {
        snprintf(body[bcnt++], LINE_BUFFER_LEN, "%s", chart_lines[i]);
    }
    snprintf(body[bcnt++], LINE_BUFFER_LEN, "");

    // Section 2: Active Sockets & Connections (moved from inline drawer, clean modal-framed table)
    snprintf(body[bcnt++], LINE_BUFFER_LEN,
             "  \033[1;36m🔌 ACTIVE SOCKETS & CONNECTIONS\033[0m  \033[38;5;244m(%d total)\033[0m", scnt);
    if (scnt == 0) {
        snprintf(body[bcnt++], LINE_BUFFER_LEN,
                 "   \033[38;5;245mNo active TCP/UDP sockets reported for PID %d.\033[0m", (int)rec.pid);
    } else {
        int addr_w = (inner_w - 26) / 2;
        if (addr_w < 20) addr_w = 20;
        if (addr_w > 34) addr_w = 34;
        snprintf(body[bcnt++], LINE_BUFFER_LEN,
                 "   \033[1;37m%-5s %-*s %-*s %-12s\033[0m",
                 "PROTO", addr_w, "LOCAL ADDRESS", addr_w, "REMOTE ADDRESS", "STATE");
        char rule[512] = {0};
        int roff = 0;
        int rule_len = 5 + 1 + addr_w + 1 + addr_w + 1 + 12;
        if (rule_len > inner_w - 3) rule_len = inner_w - 3;
        for (int i = 0; i < rule_len && roff < (int)sizeof(rule) - 4; i++) {
            roff += snprintf(rule + roff, sizeof(rule) - (size_t)roff, "─");
        }
        snprintf(body[bcnt++], LINE_BUFFER_LEN, "   \033[38;5;240m%s\033[0m", rule);

        for (int i = 0; i < scnt && bcnt < 200; i++) {
            const NetSocketDetail *sd = &socks[i];
            const char *st_clr = "\033[38;5;245m";
            if (strcmp(sd->state, "ESTABLISHED") == 0) st_clr = "\033[1;32m";
            else if (strcmp(sd->state, "LISTEN") == 0) st_clr = "\033[1;36m";
            else if (strstr(sd->state, "WAIT") || strstr(sd->state, "SYN")) st_clr = "\033[1;33m";
            snprintf(body[bcnt++], LINE_BUFFER_LEN,
                     "   \033[38;5;117m%-5s\033[0m \033[38;5;250m%-*.*s\033[0m \033[38;5;221m%-*.*s\033[0m %s%-12.12s\033[0m",
                     sd->proto,
                     addr_w, addr_w, sd->local,
                     addr_w, addr_w, sd->remote,
                     st_clr, sd->state);
        }
    }
    snprintf(body[bcnt++], LINE_BUFFER_LEN, "");

    // Section 3: Remote Endpoint Intelligence (Reverse DNS PTR + WHOIS Org/ASN/CIDR/Country)
    snprintf(body[bcnt++], LINE_BUFFER_LEN,
             "  \033[1;36m🌍 REMOTE ENDPOINT INTELLIGENCE\033[0m  \033[38;5;244m(Reverse DNS + WHOIS)\033[0m");
    if (unique_ip_cnt == 0) {
        snprintf(body[bcnt++], LINE_BUFFER_LEN,
                 "   \033[38;5;245mNo external public remote IPs currently connected.\033[0m");
    } else {
        pthread_mutex_lock(&g_net_ip_mutex);
        for (int u = 0; u < unique_ip_cnt && bcnt < 230; u++) {
            NetIpInfoEntry *found = NULL;
            for (int c = 0; c < g_net_ip_cache_count; c++) {
                if (strcmp(g_net_ip_cache[c].ip, unique_ips[u]) == 0) {
                    found = &g_net_ip_cache[c];
                    break;
                }
            }
            if (!found || found->loading) {
                snprintf(body[bcnt++], LINE_BUFFER_LEN,
                         "   \033[1;33m%-18s\033[0m \033[38;5;245mResolving PTR & WHOIS...\033[0m", unique_ips[u]);
            } else {
                char meta[384] = {0};
                size_t moff = 0;
                if (found->ptr[0]) {
                    moff += (size_t)snprintf(meta + moff, sizeof(meta) - moff, "PTR: %s", found->ptr);
                }
                if (found->org[0]) {
                    moff += (size_t)snprintf(meta + moff, sizeof(meta) - moff, "%sOrg: %s", moff ? "  |  " : "", found->org);
                }
                if (found->asn[0]) {
                    moff += (size_t)snprintf(meta + moff, sizeof(meta) - moff, "%s%s", moff ? "  |  " : "", found->asn);
                }
                if (found->cidr[0]) {
                    moff += (size_t)snprintf(meta + moff, sizeof(meta) - moff, "%sCIDR: %s", moff ? "  |  " : "", found->cidr);
                }
                if (found->country[0]) {
                    moff += (size_t)snprintf(meta + moff, sizeof(meta) - moff, "%s[%s]", moff ? " " : "", found->country);
                }
                if (!meta[0]) snprintf(meta, sizeof(meta), "(no PTR / WHOIS record returned)");
                char pfx[96];
                snprintf(pfx, sizeof(pfx), "   \033[1;33m%-18s\033[0m ", unique_ips[u]);
                append_detail_wrapped(body, &bcnt, 232, pfx, "                      ", meta, "\033[38;5;252m", inner_w);
            }
        }
        pthread_mutex_unlock(&g_net_ip_mutex);
    }

    // Section 4: Optional On-Demand Traceroute ([t])
    pthread_mutex_lock(&g_trace_mutex);
    if (g_trace_ip[0] != '\0' && bcnt < 245) {
        snprintf(body[bcnt++], LINE_BUFFER_LEN, "");
        snprintf(body[bcnt++], LINE_BUFFER_LEN,
                 "  \033[1;36m🧭 TRACEROUTE -> %s\033[0m  \033[38;5;244m%s\033[0m",
                 g_trace_ip, g_trace_running ? "(running...)" : "(complete)");
        for (int i = 0; i < g_trace_line_count && bcnt < 252; i++) {
            append_detail_wrapped(body, &bcnt, 252, "   ", "   ", g_trace_lines[i], "\033[38;5;250m", inner_w);
        }
    }
    pthread_mutex_unlock(&g_trace_mutex);

    int view_h = max_box_h - 4;
    if (view_h < 8) view_h = 8;
    if (view_h > 48) view_h = 48;
    if (bcnt < view_h) view_h = bcnt;

    g_net_detail_body_total = bcnt;
    g_net_detail_body_visible = view_h;
    int max_scroll = (bcnt > view_h) ? (bcnt - view_h) : 0;
    if (g_net_detail_scroll > max_scroll) g_net_detail_scroll = max_scroll;
    if (g_net_detail_scroll < 0) g_net_detail_scroll = 0;

    int thumb_top = -1, thumb_bot = -1;
    if (bcnt > view_h) {
        int thumb_h = (view_h * view_h) / bcnt;
        if (thumb_h < 1) thumb_h = 1;
        if (thumb_h > view_h) thumb_h = view_h;
        thumb_top = (max_scroll > 0) ? (g_net_detail_scroll * (view_h - thumb_h) + max_scroll / 2) / max_scroll : 0;
        if (thumb_top < 0) thumb_top = 0;
        if (thumb_top > view_h - thumb_h) thumb_top = view_h - thumb_h;
        thumb_bot = thumb_top + thumb_h - 1;
    }

    int idx = 0;
    char title[256];
    snprintf(title, sizeof(title), "── 📡 NETWORK INSPECTOR :: %s (PID %d) ", rec.name, (int)rec.pid);
    format_modal_border_clr(lines[idx++], LINE_BUFFER_LEN, "╭", title, "╮", box_w, clr);

    for (int r = 0; r < view_h && idx < 61; r++) {
        int bi = g_net_detail_scroll + r;
        char row_content[LINE_BUFFER_LEN];
        snprintf(row_content, sizeof(row_content), "%s", (bi < bcnt) ? body[bi] : "");
        pad_line_to_width(row_content, sizeof(row_content), box_w - 4);
        bool has_thumb = (thumb_top >= 0 && r >= thumb_top && r <= thumb_bot);
        char framed[LINE_BUFFER_LEN];
        snprintf(framed, sizeof(framed), "%s%s", row_content, has_thumb ? " \033[38;5;248m▐\033[0m" : "  ");
        format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, framed, box_w, clr);
    }

    format_modal_border_clr(lines[idx++], LINE_BUFFER_LEN, "├", NULL, "┤", box_w, clr);
    char footer[256];
    if (bcnt > view_h) {
        snprintf(footer, sizeof(footer),
                 "  \033[1;33m[↑/↓/Wheel]\033[1;37m Scroll (%d-%d/%d)   \033[1;36m[t]\033[1;37m Traceroute   \033[1;31m[k]\033[1;37m Kill (-9)   \033[1;32m[Esc]\033[1;37m Close",
                 g_net_detail_scroll + 1, g_net_detail_scroll + view_h, bcnt);
    } else {
        snprintf(footer, sizeof(footer),
                 "  \033[1;36m[t]\033[1;37m Traceroute   \033[1;31m[k]\033[1;37m Kill Process (-9)   \033[1;32m[Esc]\033[1;37m Close Inspector");
    }
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, footer, box_w, clr);
    format_modal_border_clr(lines[idx++], LINE_BUFFER_LEN, "╰", NULL, "╯", box_w, clr);
    return idx;
}

// ---------------------------------------------------------------------------
// Async Bluetooth MAC Vendor Lookup (https://api.maclookup.app/v2/macs/<MAC>)
// ---------------------------------------------------------------------------
static void normalize_mac_colons(const char *in, char *out, size_t out_sz) {
    size_t i = 0;
    for (; in && in[i] && i < out_sz - 1; i++) {
        char c = in[i];
        if (c == '-') c = ':';
        out[i] = (char)tolower((unsigned char)c);
    }
    out[i] = '\0';
}

static NSString *get_mac_cache_dir(void) {
    NSString *home = NSHomeDirectory();
    if (!home || [home length] == 0) return nil;
    return [home stringByAppendingPathComponent:@".cache/xnumemtop"];
}

static void ensure_mac_cache_dir(void) {
    NSString *dir = get_mac_cache_dir();
    if (!dir) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dir isDirectory:&isDir] || !isDir) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    }
}

static void normalize_mac_dashes(const char *in, char *out, size_t out_sz) {
    size_t i = 0;
    for (; in && in[i] && i < out_sz - 1; i++) {
        char c = in[i];
        if (c == ':') c = '-';
        out[i] = (char)tolower((unsigned char)c);
    }
    out[i] = '\0';
}

static bool parse_mac_lookup_json(NSData *data, const char *mac_colons, MacLookupEntry *res) {
    if (!data || !res) return false;
    memset(res, 0, sizeof(*res));
    snprintf(res->mac, sizeof(res->mac), "%s", mac_colons);
    res->done = true;
    res->loading = false;

    NSError *jerr = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jerr];
    if (jerr || ![obj isKindOfClass:[NSDictionary class]]) {
        res->ok = false;
        snprintf(res->error_msg, sizeof(res->error_msg), "Invalid JSON from api.maclookup.app");
        return false;
    }
    NSDictionary *d = (NSDictionary *)obj;
    res->ok = [d[@"success"] boolValue];
    res->found = [d[@"found"] boolValue];
    res->is_rand = [d[@"isRand"] boolValue];
    res->is_private = [d[@"isPrivate"] boolValue];
    if ([d[@"macPrefix"] isKindOfClass:[NSString class]])
        snprintf(res->mac_prefix, sizeof(res->mac_prefix), "%s", [d[@"macPrefix"] UTF8String]);
    if ([d[@"company"] isKindOfClass:[NSString class]])
        snprintf(res->company, sizeof(res->company), "%s", [d[@"company"] UTF8String]);
    if ([d[@"address"] isKindOfClass:[NSString class]])
        snprintf(res->address, sizeof(res->address), "%s", [d[@"address"] UTF8String]);
    if ([d[@"country"] isKindOfClass:[NSString class]])
        snprintf(res->country, sizeof(res->country), "%s", [d[@"country"] UTF8String]);
    if ([d[@"blockStart"] isKindOfClass:[NSString class]])
        snprintf(res->block_start, sizeof(res->block_start), "%s", [d[@"blockStart"] UTF8String]);
    if ([d[@"blockEnd"] isKindOfClass:[NSString class]])
        snprintf(res->block_end, sizeof(res->block_end), "%s", [d[@"blockEnd"] UTF8String]);
    if ([d[@"blockSize"] isKindOfClass:[NSNumber class]])
        res->block_size = [d[@"blockSize"] longLongValue];
    if ([d[@"blockType"] isKindOfClass:[NSString class]])
        snprintf(res->block_type, sizeof(res->block_type), "%s", [d[@"blockType"] UTF8String]);
    if ([d[@"updated"] isKindOfClass:[NSString class]])
        snprintf(res->updated, sizeof(res->updated), "%s", [d[@"updated"] UTF8String]);
    return res->ok;
}

static void start_mac_vendor_lookup(const char *raw_mac, bool force_refresh) {
    char mac[32];
    char mac_file[32];
    normalize_mac_colons(raw_mac, mac, sizeof(mac));
    normalize_mac_dashes(raw_mac, mac_file, sizeof(mac_file));
    if (!mac[0]) return;

    NSString *cacheDir = get_mac_cache_dir();
    NSString *cachePathDash = cacheDir ? [cacheDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%s.json", mac_file]] : nil;
    NSString *cachePathColon = cacheDir ? [cacheDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%s.json", mac]] : nil;

    pthread_mutex_lock(&g_mac_mutex);
    MacLookupEntry *slot = NULL;
    for (int i = 0; i < g_mac_cache_count; i++) {
        if (strcasecmp(g_mac_cache[i].mac, mac) == 0) {
            slot = &g_mac_cache[i];
            if (!force_refresh && (slot->loading || slot->done)) {
                pthread_mutex_unlock(&g_mac_mutex);
                return;
            }
            break;
        }
    }
    if (!slot) {
        if (g_mac_cache_count >= MAX_MAC_CACHE) {
            memmove(&g_mac_cache[0], &g_mac_cache[1], sizeof(MacLookupEntry) * (MAX_MAC_CACHE - 1));
            g_mac_cache_count = MAX_MAC_CACHE - 1;
        }
        slot = &g_mac_cache[g_mac_cache_count++];
    }

    // Check on-disk JSON cache (~/.cache/xnumemtop/<macid>.json) before issuing any HTTP request
    if (!force_refresh && cacheDir) {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *hitPath = nil;
        if (cachePathDash && [fm fileExistsAtPath:cachePathDash]) hitPath = cachePathDash;
        else if (cachePathColon && [fm fileExistsAtPath:cachePathColon]) hitPath = cachePathColon;
        if (hitPath) {
            NSData *diskData = [NSData dataWithContentsOfFile:hitPath];
            MacLookupEntry cached;
            if (diskData && parse_mac_lookup_json(diskData, mac, &cached)) {
                *slot = cached;
                pthread_mutex_unlock(&g_mac_mutex);
                g_need_render = 1;
                return;
            }
        }
    }

    memset(slot, 0, sizeof(*slot));
    snprintf(slot->mac, sizeof(slot->mac), "%s", mac);
    slot->loading = true;
    pthread_mutex_unlock(&g_mac_mutex);

    NSString *macStr = [NSString stringWithUTF8String:mac];
    NSString *savePath = cachePathDash;
    NSString *urlStr = [NSString stringWithFormat:@"https://api.maclookup.app/v2/macs/%@", macStr];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) return;

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 6.0;
    cfg.timeoutIntervalForResource = 8.0;
    NSURLSession *sess = [NSURLSession sessionWithConfiguration:cfg];

    NSURLSessionDataTask *task = [sess dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        (void)resp;
        MacLookupEntry res;
        memset(&res, 0, sizeof(res));
        snprintf(res.mac, sizeof(res.mac), "%s", [macStr UTF8String]);
        res.done = true;
        res.loading = false;

        if (err || !data) {
            res.ok = false;
            snprintf(res.error_msg, sizeof(res.error_msg), "%s",
                     err ? [[err localizedDescription] UTF8String] : "Empty response");
        } else {
            if (parse_mac_lookup_json(data, [macStr UTF8String], &res) && savePath) {
                ensure_mac_cache_dir();
                [data writeToFile:savePath atomically:YES];
            }
        }

        pthread_mutex_lock(&g_mac_mutex);
        for (int i = 0; i < g_mac_cache_count; i++) {
            if (strcasecmp(g_mac_cache[i].mac, res.mac) == 0) {
                g_mac_cache[i] = res;
                break;
            }
        }
        pthread_mutex_unlock(&g_mac_mutex);
        g_need_render = 1;
        [sess finishTasksAndInvalidate];
    }];
    [task resume];
}

static void open_bt_detail(const BtDeviceRecord *dev) {
    if (!dev || !dev->address[0]) return;
    snprintf(g_bt_detail_addr, sizeof(g_bt_detail_addr), "%s", dev->address);
    g_bt_detail_scroll = 0;
    g_bt_detail_active = true;
    start_mac_vendor_lookup(dev->address, false);
}

static int build_bt_detail_modal(char lines[64][LINE_BUFFER_LEN], int box_w, int max_box_h) {
    const char *clr = "\033[1;36m";
    static char body[256][LINE_BUFFER_LEN];
    int bcnt = 0;
    int inner_w = box_w - 4;
    if (inner_w < 44) inner_w = 44;

    BtDeviceRecord dev;
    memset(&dev, 0, sizeof(dev));
    dev.battery_percent = -1;
    dev.battery_left = -1;
    dev.battery_right = -1;
    dev.battery_case = -1;
    if (!bluetooth_get_device_by_addr(g_bt_detail_addr, &dev)) {
        snprintf(dev.address, sizeof(dev.address), "%s", g_bt_detail_addr);
        snprintf(dev.name, sizeof(dev.name), "%s", g_bt_detail_addr);
        snprintf(dev.type, sizeof(dev.type), "DEVICE");
    }

    char mac_colons[32];
    normalize_mac_colons(dev.address, mac_colons, sizeof(mac_colons));
    char mac_upper[32];
    for (size_t i = 0; i < sizeof(mac_upper) - 1 && mac_colons[i]; i++) {
        mac_upper[i] = (char)toupper((unsigned char)mac_colons[i]);
        mac_upper[i + 1] = '\0';
    }
    if (!mac_colons[0]) mac_upper[0] = '\0';

    // Section 1: Device Overview
    const char *status_str = dev.connected ? "\033[1;32mCONNECTED\033[0m"
                           : (dev.in_range ? "\033[1;33mNEARBY\033[0m" : "\033[38;5;245mPAIRED\033[0m");
    snprintf(body[bcnt++], LINE_BUFFER_LEN,
             "  \033[1;36m🌀 DEVICE OVERVIEW\033[0m");
    char bat_str[128] = "\033[38;5;244mN/A\033[0m";
    if (dev.battery_left >= 0 || dev.battery_right >= 0 || dev.battery_case >= 0) {
        int boff = 0;
        if (dev.battery_left >= 0) {
            boff += snprintf(bat_str + boff, sizeof(bat_str) - (size_t)boff, "L:%d%% ", dev.battery_left);
        }
        if (dev.battery_right >= 0 && boff < (int)sizeof(bat_str) - 1) {
            boff += snprintf(bat_str + boff, sizeof(bat_str) - (size_t)boff, "R:%d%% ", dev.battery_right);
        }
        if (dev.battery_case >= 0 && boff < (int)sizeof(bat_str) - 1) {
            snprintf(bat_str + boff, sizeof(bat_str) - (size_t)boff, "Case:%d%%", dev.battery_case);
        }
    } else if (dev.battery_percent >= 0) {
        const char *bclr = (dev.battery_percent >= 50) ? "\033[1;32m" : (dev.battery_percent >= 20 ? "\033[1;33m" : "\033[1;31m");
        snprintf(bat_str, sizeof(bat_str), "%s%d%%\033[0m", bclr, dev.battery_percent);
    }
    snprintf(body[bcnt++], LINE_BUFFER_LEN,
             "   \033[1;37mName:\033[0m \033[1;37m%-28.28s\033[0m  \033[1;37mType:\033[0m \033[1;36m%-10s\033[0m  \033[1;37mStatus:\033[0m %s",
             dev.name, dev.type, status_str);
    snprintf(body[bcnt++], LINE_BUFFER_LEN,
             "   \033[1;37mMAC: \033[0m \033[1;33m%-28s\033[0m  \033[1;37mCoD: \033[0m \033[38;5;250m0x%06X\033[0m    \033[1;37mBattery:\033[0m %s",
             mac_upper, dev.class_of_device, bat_str);
    if (dev.services[0]) {
        append_detail_wrapped(body, &bcnt, 240, "   \033[1;37mSDP: \033[0m ", "         ", dev.services, "\033[38;5;250m", inner_w);
    }
    snprintf(body[bcnt++], LINE_BUFFER_LEN, "");

    // Section 2: Large Signal Strength (RSSI) Braille Graph (4 rows, -100 dBm to -20 dBm)
    const char *qual = "\033[38;5;244mNO SIGNAL\033[0m";
    const char *sig_clr = "\033[38;5;244m";
    if (dev.rssi < 0) {
        if (dev.rssi >= -55) { qual = "\033[1;32mEXCELLENT\033[0m"; sig_clr = "\033[1;32m"; }
        else if (dev.rssi >= -70) { qual = "\033[1;32mGOOD\033[0m"; sig_clr = "\033[1;32m"; }
        else if (dev.rssi >= -82) { qual = "\033[1;33mFAIR\033[0m"; sig_clr = "\033[1;33m"; }
        else { qual = "\033[1;31mWEAK\033[0m"; sig_clr = "\033[1;31m"; }
    }
    if (dev.rssi < 0) {
        snprintf(body[bcnt++], LINE_BUFFER_LEN,
                 "  \033[1;36m📶 SIGNAL STRENGTH (RSSI)\033[0m  %s%d dBm\033[0m [%s]   \033[38;5;244mMin: %d dBm  Max: %d dBm  (%d samples)\033[0m",
                 sig_clr, dev.rssi, qual, dev.rssi_min, dev.rssi_max, dev.rssi_hist_count);
    } else {
        const char *reason = dev.connected
                           ? "Classic HID ACL — RSSI restricted by macOS"
                           : "Out of active inquiry range";
        snprintf(body[bcnt++], LINE_BUFFER_LEN,
                 "  \033[1;36m📶 SIGNAL STRENGTH (RSSI)\033[0m  [%s]   \033[38;5;244m(%s)\033[0m",
                 qual, reason);
    }

    int g_cols = inner_w - 18;
    if (g_cols > BT_RSSI_HIST_LEN / 2) g_cols = BT_RSSI_HIST_LEN / 2;
    if (g_cols < 20) g_cols = 20;
    const char *y_lbls[4] = { "-20 dBm", "-47 dBm", "-73 dBm", "-100dBm" };
    int pad_samples = g_cols * 2 - dev.rssi_hist_count;
    if (pad_samples < 0) pad_samples = 0;

    for (int row = 0; row < 4; row++) {
        char gline[LINE_BUFFER_LEN];
        int goff = snprintf(gline, sizeof(gline), "   \033[38;5;244m%7s %s\033[0m ",
                            y_lbls[row], (row == 3) ? "┴" : "┤");
        int row_hi = (4 - row) * 4;     // 16, 12, 8, 4
        int row_lo = (3 - row) * 4;     // 12,  8, 4, 0
        for (int c = 0; c < g_cols; c++) {
            int s1 = c * 2;
            int s2 = c * 2 + 1;
            int h[2] = {0, 0};
            int r_val = 0;
            for (int k = 0; k < 2; k++) {
                int s = (k == 0) ? s1 : s2;
                int hi = s - pad_samples;
                if (hi >= 0 && hi < dev.rssi_hist_count) {
                    int rssi = dev.rssi_hist[hi];
                    if (rssi < -100) rssi = -100;
                    if (rssi > -20) rssi = -20;
                    r_val = rssi;
                    int lvl16 = (int)round(((double)(rssi + 100) / 80.0) * 16.0);
                    if (lvl16 < 1) lvl16 = 1;
                    if (lvl16 >= row_hi) h[k] = 4;
                    else if (lvl16 <= row_lo) h[k] = 0;
                    else h[k] = lvl16 - row_lo;
                }
            }
            if (s1 < pad_samples && s2 < pad_samples) {
                goff += snprintf(gline + goff, sizeof(gline) - (size_t)goff,
                                 "%s", (row == 3) ? "\033[38;5;238m─" : " ");
            } else if (h[0] == 0 && h[1] == 0) {
                goff += snprintf(gline + goff, sizeof(gline) - (size_t)goff,
                                 "%s", (row == 3) ? "\033[38;5;240m⣀" : " ");
            } else {
                const char *cclr = (r_val >= -65) ? "\033[1;32m" : (r_val >= -80 ? "\033[1;33m" : "\033[1;31m");
                goff += snprintf(gline + goff, sizeof(gline) - (size_t)goff, "%s", cclr);
                append_braille(gline, sizeof(gline), h[0], h[1]);
                goff = (int)strlen(gline);
            }
        }
        snprintf(gline + goff, sizeof(gline) - (size_t)goff, "\033[0m");
        snprintf(body[bcnt++], LINE_BUFFER_LEN, "%s", gline);
    }
    snprintf(body[bcnt++], LINE_BUFFER_LEN, "");

    // Section 3: Octet 0 Bit Analysis (U/L & I/G Bits)
    unsigned int octet0 = 0;
    bool has_octet0 = (sscanf(mac_colons, "%x", &octet0) == 1);
    if (has_octet0) {
        int ul_bit = (octet0 >> 1) & 1;
        int ig_bit = octet0 & 1;
        char bits_str[16];
        for (int b = 7; b >= 0; b--) {
            bits_str[7 - b] = ((octet0 >> b) & 1) ? '1' : '0';
        }
        bits_str[8] = '\0';

        snprintf(body[bcnt++], LINE_BUFFER_LEN,
                 "  \033[1;36m🧬 OCTET 0 BIT ANALYSIS (U/L & I/G)\033[0m   \033[38;5;244mFirst Octet: \033[1;37m0x%02X = %s₂\033[0m",
                 octet0 & 0xFF, bits_str);
        snprintf(body[bcnt++], LINE_BUFFER_LEN,
                 "   \033[38;5;244m[B7:%c] [B6:%c] [B5:%c] [B4:%c] [B3:%c] [B2:%c]\033[0m  %s[U/L(B1):%d]\033[0m  %s[I/G(B0):%d]\033[0m",
                 bits_str[0], bits_str[1], bits_str[2], bits_str[3], bits_str[4], bits_str[5],
                 ul_bit ? "\033[1;33m" : "\033[1;32m", ul_bit,
                 ig_bit ? "\033[1;35m" : "\033[1;36m", ig_bit);
        snprintf(body[bcnt++], LINE_BUFFER_LEN,
                 "   \033[1;37m• Bit 1 (U/L) = %d:\033[0m %s",
                 ul_bit,
                 ul_bit ? "\033[1;33mLocally Administered Address (LAA)\033[0m \033[38;5;245m— manual, virtualized, or randomized (2nd hex digit 2/6/A/E)\033[0m"
                        : "\033[1;32mUniversally Administered Address (UAA)\033[0m \033[38;5;245m— globally assigned IEEE OUI hardware address\033[0m");
        snprintf(body[bcnt++], LINE_BUFFER_LEN,
                 "   \033[1;37m• Bit 0 (I/G) = %d:\033[0m %s",
                 ig_bit,
                 ig_bit ? "\033[1;35mMulticast / Group\033[0m \033[38;5;245m— broadcast/group delivery\033[0m"
                        : "\033[1;36mUnicast\033[0m \033[38;5;245m— point-to-point destination delivery\033[0m");
        snprintf(body[bcnt++], LINE_BUFFER_LEN, "");
    }

    // Section 4: Vendor / OUI Lookup via api.maclookup.app/v2/macs/<MAC>
    snprintf(body[bcnt++], LINE_BUFFER_LEN,
             "  \033[1;36m🔖 VENDOR / OUI RESOLUTION\033[0m  \033[38;5;244m(api.maclookup.app/v2/macs/%s)\033[0m",
             mac_colons);
    MacLookupEntry mac_res;
    bool have_entry = false;
    pthread_mutex_lock(&g_mac_mutex);
    for (int i = 0; i < g_mac_cache_count; i++) {
        if (strcasecmp(g_mac_cache[i].mac, mac_colons) == 0) {
            mac_res = g_mac_cache[i];
            have_entry = true;
            break;
        }
    }
    pthread_mutex_unlock(&g_mac_mutex);

    if (!have_entry || mac_res.loading) {
        snprintf(body[bcnt++], LINE_BUFFER_LEN,
                 "   \033[1;33m⏳ Querying api.maclookup.app...\033[0m");
    } else if (!mac_res.ok) {
        append_detail_wrapped(body, &bcnt, 245, "   \033[1;31m❗ Lookup Error:\033[0m ", "                   ",
                              mac_res.error_msg[0] ? mac_res.error_msg : "Request failed", "\033[38;5;245m", inner_w);
    } else if (mac_res.found) {
        snprintf(body[bcnt++], LINE_BUFFER_LEN,
                 "   \033[1;32m✔ Registered IEEE OUI Vendor\033[0m");
        append_detail_wrapped(body, &bcnt, 245, "   \033[1;37mCompany:    \033[0m", "               ",
                              mac_res.company, "\033[1;32m", inner_w);
        snprintf(body[bcnt++], LINE_BUFFER_LEN,
                 "   \033[1;37mMAC Prefix: \033[0m\033[1;33m%-10s\033[0m  \033[1;37mBlock Type:\033[0m \033[1;36m%-8s\033[0m  \033[1;37mCountry:\033[0m \033[1;37m%s\033[0m",
                 mac_res.mac_prefix[0] ? mac_res.mac_prefix : "—",
                 mac_res.block_type[0] ? mac_res.block_type : "—",
                 mac_res.country[0] ? mac_res.country : "—");
        if (mac_res.block_start[0] || mac_res.block_end[0]) {
            snprintf(body[bcnt++], LINE_BUFFER_LEN,
                     "   \033[1;37mBlock Range:\033[0m \033[38;5;250m%s – %s\033[0m  \033[38;5;244m(%lld addrs • Updated: %s)\033[0m",
                     mac_res.block_start, mac_res.block_end, mac_res.block_size,
                     mac_res.updated[0] ? mac_res.updated : "—");
        }
        if (mac_res.address[0]) {
            append_detail_wrapped(body, &bcnt, 245, "   \033[1;37mAddress:    \033[0m", "               ",
                                  mac_res.address, "\033[38;5;250m", inner_w);
        }
    } else if (mac_res.is_rand) {
        snprintf(body[bcnt++], LINE_BUFFER_LEN,
                 "   \033[1;33m🔒 LOCALLY ADMINISTERED / RANDOMIZED MAC\033[0m  \033[38;5;244m(isRand: true, found: false)\033[0m");
        append_detail_wrapped(body, &bcnt, 245, "   ", "   ",
                              "No IEEE OUI registrant exists. U/L bit marks this address as locally administered (privacy-randomized or manually/virtually assigned).",
                              "\033[38;5;250m", inner_w);
    } else if (mac_res.is_private) {
        snprintf(body[bcnt++], LINE_BUFFER_LEN,
                 "   \033[1;35m🔐 PRIVATE / SHIELDED IEEE OUI\033[0m  \033[38;5;244m(isPrivate: true, found: false)\033[0m");
        append_detail_wrapped(body, &bcnt, 245, "   ", "   ",
                              "Manufacturer opted for an IEEE Private registration; company identity is withheld from the public OUI registry.",
                              "\033[38;5;250m", inner_w);
    } else {
        snprintf(body[bcnt++], LINE_BUFFER_LEN,
                 "   \033[38;5;245m❓ INDETERMINATE / PRIVATELY ASSIGNED\033[0m  \033[38;5;244m(found: false, isRand: false, isPrivate: false)\033[0m");
        append_detail_wrapped(body, &bcnt, 245, "   ", "   ",
                              "No public IEEE OUI assignment found. Many Apple peripherals (Keyboards, Trackpads, AirPods) and BLE devices use private or unregistered hardware ranges.",
                              "\033[38;5;250m", inner_w);
    }

    int view_h = max_box_h - 4;
    if (view_h < 8) view_h = 8;
    if (view_h > 48) view_h = 48;
    if (bcnt < view_h) view_h = bcnt;

    g_bt_detail_body_total = bcnt;
    g_bt_detail_body_visible = view_h;
    int max_scroll = (bcnt > view_h) ? (bcnt - view_h) : 0;
    if (g_bt_detail_scroll > max_scroll) g_bt_detail_scroll = max_scroll;
    if (g_bt_detail_scroll < 0) g_bt_detail_scroll = 0;

    int thumb_top = -1, thumb_bot = -1;
    if (bcnt > view_h) {
        int thumb_h = (view_h * view_h) / bcnt;
        if (thumb_h < 1) thumb_h = 1;
        if (thumb_h > view_h) thumb_h = view_h;
        thumb_top = (max_scroll > 0) ? (g_bt_detail_scroll * (view_h - thumb_h) + max_scroll / 2) / max_scroll : 0;
        if (thumb_top < 0) thumb_top = 0;
        if (thumb_top > view_h - thumb_h) thumb_top = view_h - thumb_h;
        thumb_bot = thumb_top + thumb_h - 1;
    }

    int idx = 0;
    char title[256];
    snprintf(title, sizeof(title), "── 🌀 BLUETOOTH INSPECTOR :: %s (%s) ", dev.name, mac_upper);
    format_modal_border_clr(lines[idx++], LINE_BUFFER_LEN, "╭", title, "╮", box_w, clr);

    for (int r = 0; r < view_h && idx < 61; r++) {
        int bi = g_bt_detail_scroll + r;
        char row_content[LINE_BUFFER_LEN];
        snprintf(row_content, sizeof(row_content), "%s", (bi < bcnt) ? body[bi] : "");
        pad_line_to_width(row_content, sizeof(row_content), box_w - 4);
        bool has_thumb = (thumb_top >= 0 && r >= thumb_top && r <= thumb_bot);
        char framed[LINE_BUFFER_LEN];
        snprintf(framed, sizeof(framed), "%s%s", row_content, has_thumb ? " \033[38;5;248m▐\033[0m" : "  ");
        format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, framed, box_w, clr);
    }

    format_modal_border_clr(lines[idx++], LINE_BUFFER_LEN, "├", NULL, "┤", box_w, clr);
    char footer[256];
    if (bcnt > view_h) {
        snprintf(footer, sizeof(footer),
                 "  \033[1;33m[↑/↓/Wheel]\033[1;37m Scroll (%d-%d/%d)   \033[1;36m[r]\033[1;37m Re-query MAC   \033[1;32m[Esc]\033[1;37m Close",
                 g_bt_detail_scroll + 1, g_bt_detail_scroll + view_h, bcnt);
    } else {
        snprintf(footer, sizeof(footer),
                 "  \033[1;36m[r]\033[1;37m Re-query Vendor API   \033[1;32m[Esc]\033[1;37m Close Inspector");
    }
    format_modal_row_clr(lines[idx++], LINE_BUFFER_LEN, footer, box_w, clr);
    format_modal_border_clr(lines[idx++], LINE_BUFFER_LEN, "╰", NULL, "╯", box_w, clr);
    return idx;
}

static void get_slice_dimmed(const char *src, int start_col, int target_w, char *out, size_t out_len) {
    if (target_w <= 0 || !out || out_len == 0) {
        if (out && out_len > 0) out[0] = '\0';
        return;
    }
    char text[LINE_BUFFER_LEN];
    int t_i = 0;
    int col = 0;
    const unsigned char *s = (const unsigned char *)src;

    while (*s && col < start_col + target_w) {
        if (*s == '\033') {
            s++;
            if (*s == '[') {
                s++;
                while (*s && !((*s >= 'a' && *s <= 'z') || (*s >= 'A' && *s <= 'Z'))) s++;
                if (*s) s++;
            }
            continue;
        }
        int char_len = 1, char_w = 1;
        utf8_char_step((const char *)s, &char_len, &char_w);

        if (col >= start_col && col + char_w <= start_col + target_w) {
            for (int k = 0; k < char_len && s[k] && t_i < (int)sizeof(text) - 1; k++) {
                text[t_i++] = s[k];
            }
        } else if (col >= start_col && col < start_col + target_w) {
            if (t_i < (int)sizeof(text) - 1) text[t_i++] = ' ';
        }
        col += char_w;
        s += char_len;
    }
    while (col < start_col + target_w && t_i < (int)sizeof(text) - 1) {
        if (col >= start_col) {
            text[t_i++] = ' ';
        }
        col++;
    }
    text[t_i] = '\0';
    snprintf(out, out_len, "\033[38;5;238m%s\033[0m", text);
}

static void peek_append_cell(char *out, size_t out_len, size_t *ooff,
                             const char *glyph, int gbytes,
                             bool has_bg, int bg_r, int bg_g, int bg_b,
                             bool *last_has_bg, int *last_r, int *last_g, int *last_b,
                             bool *styled_started) {
    if (*ooff >= out_len - 48) return;
    int dr = 0, dg = 0, db = 0;
    if (has_bg) {
        dr = 24 + ((bg_r - 24) * 38) / 100;
        dg = 24 + ((bg_g - 24) * 38) / 100;
        db = 24 + ((bg_b - 24) * 38) / 100;
        if (dr < 40 && dg < 40 && db < 40) { dr = 42; dg = 42; db = 42; }
        if (dr < 0) dr = 0; if (dr > 255) dr = 255;
        if (dg < 0) dg = 0; if (dg > 255) dg = 255;
        if (db < 0) db = 0; if (db > 255) db = 255;
    }
    if (!(*styled_started) || has_bg != *last_has_bg ||
        (has_bg && (dr != *last_r || dg != *last_g || db != *last_b))) {
        if (has_bg) {
            *ooff += (size_t)snprintf(out + *ooff, out_len - *ooff,
                                      "\033[0;38;5;247;48;2;%d;%d;%dm", dr, dg, db);
        } else {
            *ooff += (size_t)snprintf(out + *ooff, out_len - *ooff, "\033[0;38;5;238m");
        }
        *styled_started = true;
        *last_has_bg = has_bg;
        *last_r = dr; *last_g = dg; *last_b = db;
    }
    for (int k = 0; k < gbytes && glyph[k] && *ooff < out_len - 8; k++) {
        out[(*ooff)++] = glyph[k];
    }
}

static void get_slice_peek(const char *src, int start_col, int target_w, char *out, size_t out_len) {
    if (target_w <= 0 || !out || out_len == 0) {
        if (out && out_len > 0) out[0] = '\0';
        return;
    }
    size_t ooff = 0;
    int col = 0;
    bool cur_has_bg = false;
    int cur_bg[3] = { 0, 0, 0 };
    bool last_has_bg = false, styled_started = false;
    int last_r = -1, last_g = -1, last_b = -1;

    const unsigned char *s = (const unsigned char *)src;
    while (*s && col < start_col + target_w) {
        if (*s == '\033') {
            s++;
            if (*s == '[') {
                s++;
                const unsigned char *seq_start = s;
                while (*s && !((*s >= 'a' && *s <= 'z') || (*s >= 'A' && *s <= 'Z'))) s++;
                char term = *s ? (char)*s++ : '\0';
                if (term == 'm') {
                    int toks[16], nt = 0, val = 0;
                    bool in_num = false;
                    for (const unsigned char *q = seq_start; q < s - 1; q++) {
                        if (*q >= '0' && *q <= '9') {
                            val = val * 10 + (*q - '0');
                            in_num = true;
                        } else if (*q == ';' || *q == ':') {
                            if (nt < 16) toks[nt++] = in_num ? val : 0;
                            val = 0; in_num = false;
                        }
                    }
                    if (in_num && nt < 16) toks[nt++] = val;
                    if (nt == 0) toks[nt++] = 0;
                    for (int ti = 0; ti < nt; ti++) {
                        int c = toks[ti];
                        if (c == 0 || c == 49) {
                            cur_has_bg = false;
                        } else if (c >= 40 && c <= 47) {
                            cur_has_bg = true;
                            ansi_xterm256_to_rgb(c - 40, &cur_bg[0], &cur_bg[1], &cur_bg[2]);
                        } else if (c >= 100 && c <= 107) {
                            cur_has_bg = true;
                            ansi_xterm256_to_rgb(8 + (c - 100), &cur_bg[0], &cur_bg[1], &cur_bg[2]);
                        } else if (c == 48 && ti + 2 < nt && toks[ti + 1] == 5) {
                            cur_has_bg = true;
                            ansi_xterm256_to_rgb(toks[ti + 2], &cur_bg[0], &cur_bg[1], &cur_bg[2]);
                            ti += 2;
                        } else if (c == 48 && ti + 4 < nt && toks[ti + 1] == 2) {
                            cur_has_bg = true;
                            cur_bg[0] = toks[ti + 2]; cur_bg[1] = toks[ti + 3]; cur_bg[2] = toks[ti + 4];
                            ti += 4;
                        }
                    }
                }
            }
            continue;
        }
        int char_len = 1, char_w = 1;
        utf8_char_step((const char *)s, &char_len, &char_w);
        if (col >= start_col && col + char_w <= start_col + target_w) {
            peek_append_cell(out, out_len, &ooff, (const char *)s, char_len,
                             cur_has_bg, cur_bg[0], cur_bg[1], cur_bg[2],
                             &last_has_bg, &last_r, &last_g, &last_b, &styled_started);
        } else if (col >= start_col && col < start_col + target_w) {
            peek_append_cell(out, out_len, &ooff, " ", 1,
                             cur_has_bg, cur_bg[0], cur_bg[1], cur_bg[2],
                             &last_has_bg, &last_r, &last_g, &last_b, &styled_started);
        }
        col += char_w;
        s += char_len;
    }
    while (col < start_col + target_w) {
        if (col >= start_col) {
            peek_append_cell(out, out_len, &ooff, " ", 1,
                             cur_has_bg, cur_bg[0], cur_bg[1], cur_bg[2],
                             &last_has_bg, &last_r, &last_g, &last_b, &styled_started);
        }
        col++;
    }
    snprintf(out + ooff, out_len - ooff, "\033[0m");
}

static void proc_compute_col_widths(int target_w, int *pid_w, int *name_w, int *cpu_w, int *gpu_w, int *mem_w, int *bytes_w) {
    int pw = 6, cw = 7, gw = 7, mw = 7, bw = 11;
    int fixed = 2 + pw + 1 + 1 + cw + 1 + gw + 1 + mw + 1 + bw + 2; // +2 for scrollbar
    int nw = target_w - fixed;
    if (nw < 12) nw = 12;
    if (pid_w)   *pid_w = pw;
    if (name_w)  *name_w = nw;
    if (cpu_w)   *cpu_w = cw;
    if (gpu_w)   *gpu_w = gw;
    if (mem_w)   *mem_w = mw;
    if (bytes_w) *bytes_w = bw;
}

static void render_proc_section_lines(int target_w, int sec_h, bool to_right_buf) {
    char hdr[LINE_BUFFER_LEN];
    draw_section_header_to_buf(hdr, sizeof(hdr), SEC_PROC, target_w);
    if (to_right_buf) buf_right_line("%s", hdr);
    else buf_left_line("%s", hdr);

    const char *ind = g_proc_sort_asc ? "▲" : "▼";
    char pidHdr[32], nameHdr[512], cpuHdr[32], gpuHdr[32], memHdr[32], memBytesHdr[32];

    int pid_col_w = 6, name_col_w = 16, cpu_col_w = 7, gpu_col_w = 7, mem_col_w = 7, bytes_col_w = 11;
    proc_compute_col_widths(target_w, &pid_col_w, &name_col_w, &cpu_col_w, &gpu_col_w, &mem_col_w, &bytes_col_w);

    char raw_pid[32];
    if (g_proc_sort_col == 2) snprintf(raw_pid, sizeof(raw_pid), "PID %s", ind);
    else                      snprintf(raw_pid, sizeof(raw_pid), "PID");
    format_display_col(raw_pid, pid_col_w, pidHdr, sizeof(pidHdr));

    char raw_name[64];
    if (g_proc_sort_col == 3) snprintf(raw_name, sizeof(raw_name), "NAME %s", ind);
    else                      snprintf(raw_name, sizeof(raw_name), "NAME");
    format_display_col(raw_name, name_col_w, nameHdr, sizeof(nameHdr));

    if (g_proc_sort_col == 0) snprintf(cpuHdr, sizeof(cpuHdr), " CPU%% %s", ind);
    else                      snprintf(cpuHdr, sizeof(cpuHdr), "   CPU%%");

    if (g_proc_sort_col == 4) snprintf(gpuHdr, sizeof(gpuHdr), " GPU%% %s", ind);
    else                      snprintf(gpuHdr, sizeof(gpuHdr), "   GPU%%");

    if (g_proc_sort_col == 1) snprintf(memHdr, sizeof(memHdr), " MEM%% %s", ind);
    else                      snprintf(memHdr, sizeof(memHdr), "   MEM%%");

    snprintf(memBytesHdr, sizeof(memBytesHdr), "%*s", bytes_col_w, "MEMORY");

    const char *sec_clr = (g_current_section == SEC_PROC) ? "\033[1;36m" : "\033[1;37m";
    if (to_right_buf) {
        buf_right_line("  %s%s %s %s %s %s %s\033[0m",
                       sec_clr, pidHdr, nameHdr, cpuHdr, gpuHdr, memHdr, memBytesHdr);
    } else {
        buf_left_line("  %s%s %s %s %s %s %s\033[0m",
                      sec_clr, pidHdr, nameHdr, cpuHdr, gpuHdr, memHdr, memBytesHdr);
    }

    char sepStr[1024] = {0};
    int rsoff = 0;
    for (int i = 2; i < target_w - 2 && rsoff < (int)sizeof(sepStr) - 4; i++) {
        rsoff += snprintf(sepStr + rsoff, sizeof(sepStr) - (size_t)rsoff, "─");
    }
    if (to_right_buf) {
        buf_right_line("  %s%s\033[0m", g_current_section == SEC_PROC ? "\033[1;36m" : "\033[0;37m", sepStr);
    } else {
        buf_left_line("  %s%s\033[0m", g_current_section == SEC_PROC ? "\033[1;36m" : "\033[0;37m", sepStr);
    }

    int proc_avail = sec_h - 3; // header + col_hdr + sep
    if (proc_avail < 4) proc_avail = 4;
    g_last_proc_avail = proc_avail;

    if (g_proc_follow_sel && g_filtered_count > 0) {
        if (g_proc_selected < g_proc_scroll) {
            g_proc_scroll = g_proc_selected;
        }
        if (g_proc_selected >= g_proc_scroll + proc_avail) {
            g_proc_scroll = g_proc_selected - proc_avail + 1;
        }
    }
    if (g_proc_scroll < 0) g_proc_scroll = 0;
    if (g_proc_scroll > g_filtered_count - proc_avail) {
        g_proc_scroll = (g_filtered_count > proc_avail) ? (g_filtered_count - proc_avail) : 0;
    }

    int proc_thumb_top = -1, proc_thumb_bot = -1;
    if (g_filtered_count > 0) {
        if (g_filtered_count <= proc_avail) {
            proc_thumb_top = 0;
            proc_thumb_bot = proc_avail - 1;
        } else {
            int thumb_h = (proc_avail * proc_avail) / g_filtered_count;
            if (thumb_h < 1) thumb_h = 1;
            if (thumb_h > proc_avail) thumb_h = proc_avail;
            int max_s = g_filtered_count - proc_avail;
            proc_thumb_top = (max_s > 0) ? (g_proc_scroll * (proc_avail - thumb_h) + max_s / 2) / max_s : 0;
            if (proc_thumb_top < 0) proc_thumb_top = 0;
            if (proc_thumb_top > proc_avail - thumb_h) proc_thumb_top = proc_avail - thumb_h;
            proc_thumb_bot = proc_thumb_top + thumb_h - 1;
        }
    }

    bool search_match_active = (g_search_query[0] != '\0');
    int ncpu = get_logical_cpu_count();
    double now_sec = get_time_sec();
    bool warmup_done = (g_proc_start_time > 0.0 && (now_sec - g_proc_start_time) > 3.5);
    for (int i = 0; i < proc_avail; i++) {
        int idx = g_proc_scroll + i;
        char line[LINE_BUFFER_LEN];
        if (idx < g_filtered_count) {
            ProcessEntry pe = g_filtered_procs[idx];
            bool is_selected = (g_current_section == SEC_PROC && idx == g_proc_selected);
            bool is_new_pulse = (warmup_done && pe.first_seen > 0.0 && (now_sec - pe.first_seen) <= 2.5);
            const char *row_prefix = "";
            const char *row_suffix = "";
            if (search_match_active) {
                row_prefix = is_selected ? "\033[48;5;238m\033[1;31m" : "\033[1;31m";
                row_suffix = "\033[0m";
            } else if (is_selected) {
                row_prefix = "\033[48;5;238m\033[1m";
                row_suffix = "\033[0m";
            } else if (is_new_pulse) {
                row_prefix = "\033[1;32m";
                row_suffix = "\033[0m";
            }

            char disp_name[128], col_name[256];
            if (pe.is_group_parent) {
                snprintf(disp_name, sizeof(disp_name), "%s %s (%d)",
                         pe.is_expanded ? "▾" : "▸", pe.name, pe.group_count);
            } else if (pe.is_group_child) {
                snprintf(disp_name, sizeof(disp_name), "  └ %s", pe.name);
            } else {
                snprintf(disp_name, sizeof(disp_name), "%s", pe.name);
            }
            format_display_col(disp_name, name_col_w, col_name, sizeof(col_name));

            char mem_str[32];
            format_human_bytes(pe.mem_bytes, true, mem_str, sizeof(mem_str));
            double disp_cpu = g_proc_cpu_per_core ? (pe.cpu_pct / (double)ncpu) : pe.cpu_pct;
            snprintf(line, sizeof(line), "  %s%-*d %s %6.1f%% %6.1f%% %6.1f%% %*s%s",
                     row_prefix,
                     pid_col_w, pe.pid,
                     col_name,
                     disp_cpu, pe.gpu_pct, pe.mem_pct,
                     bytes_col_w, mem_str,
                     row_suffix);
            if (g_edge_fade_enabled && !is_selected && !search_match_active && !is_new_pulse) {
                int fstep = ansi_table_fade_step(i, proc_avail, g_proc_scroll, g_filtered_count);
                if (fstep >= 0) {
                    ansi_apply_vertical_fade(line, sizeof(line), fstep, false);
                }
            }
        } else {
            snprintf(line, sizeof(line), "  \033[38;5;240m--\033[0m");
        }
        pad_line_to_width(line, sizeof(line), target_w - 2);
        bool has_thumb = (proc_thumb_top >= 0 && i >= proc_thumb_top && i <= proc_thumb_bot);
        if (to_right_buf) buf_right_line("%s%s", line, has_thumb ? " \033[38;5;248m▐\033[0m" : "  ");
        else buf_left_line("%s%s", line, has_thumb ? " \033[38;5;248m▐\033[0m" : "  ");
    }
}

static void build_dashboard_buffers(VolumeInfo *vols, NSUInteger volCount, VolumeInfo *prevVols, NSUInteger prevVolCount,
                                    const MemoryStats *mem, const MemoryStats *prevMem,
                                    CpuGpuSnapshot *cg, int cols, int rows,
                                    int *out_dual_pane, int *out_left_w, int *out_right_w, int *out_peek_r) {
    compute_volume_trends(vols, volCount, prevVols, prevVolCount);

    g_left_line_count = 0;
    g_right_line_count = 0;

    char hdr[LINE_BUFFER_LEN];
    int panel_h = g_show_statusline ? (rows - 1) : rows;
    if (panel_h < 10) panel_h = 10;

    bool dual_pane = (cols >= 120);
    int peek_r = (g_edge_peek_enabled && dual_pane && cols >= 140) ? 7 : 0;
    int left_w = dual_pane ? ((cols >= 180) ? 82 : 80) : cols;
    int right_w = dual_pane ? (cols - left_w - 3 - peek_r) : cols;
    if (right_w < 50 && dual_pane) right_w = 50;

    if (out_dual_pane) *out_dual_pane = dual_pane ? 1 : 0;
    if (out_left_w)    *out_left_w = left_w;
    if (out_right_w)   *out_right_w = right_w;
    if (out_peek_r)    *out_peek_r = peek_r;

    int sepLeftWidth = left_w > 82 ? left_w - 4 : 76;
    int barLeftWidth = 20;

    char sepLeftStr[512];
    int soff = 0;
    for (int i = 0; i < sepLeftWidth && soff < (int)sizeof(sepLeftStr) - 4; i++) {
        soff += snprintf(sepLeftStr + soff, sizeof(sepLeftStr) - soff, "─");
    }

    // -----------------------------------------------------------------------
    // LEFT PANE: System Monitor + NET Bandwidth + BLUETOOTH
    // -----------------------------------------------------------------------

    // Section 0: 💽 Volumes :: Disk Monitor
    g_sec_start[SEC_VOLUMES] = g_left_line_count;
    draw_section_header_to_buf(hdr, sizeof(hdr), SEC_VOLUMES, left_w);
    buf_left_line("%s", hdr);

    buf_left_line("  %s%-18s %9s %9s %11s  %s\033[0m",
                  g_current_section == SEC_VOLUMES ? "\033[1;36m" : "\033[1;37m",
                  "VOLUME", "USED", "FREE", "TOTAL", "USAGE");
    buf_left_line("  %s%s\033[0m",
                  g_current_section == SEC_VOLUMES ? "\033[1;36m" : "\033[0;37m", sepLeftStr);

    if (volCount == 0) {
        buf_left_line("  \033[1;33mNo volumes found under /Volumes\033[0m");
    } else {
        for (NSUInteger i = 0; i < volCount; i++) {
            VolumeInfo v = vols[i];
            NSString *shortName = v.name;
            if ([shortName length] > 18) shortName = [shortName substringToIndex:18];

            char line[LINE_BUFFER_LEN];
            char usedStr[32], freeStr[32], totStr[32];
            format_human_bytes(v.used, false, usedStr, sizeof(usedStr));
            format_human_bytes(v.freeSpace, false, freeStr, sizeof(freeStr));
            format_human_bytes(v.total, false, totStr, sizeof(totStr));
            snprintf(line, sizeof(line), "  \033[1;37m%-18s\033[0m\033[0;37m%9s %9s %11s\033[0m  ",
                     [shortName UTF8String],
                     usedStr, freeStr, totStr);
            append_bar(line, sizeof(line), v.pctUsed, barLeftWidth, v.trend);
            int loff = (int)strlen(line);
            snprintf(line + loff, sizeof(line) - loff, " %5.1f%%", v.pctUsed);
            buf_left_line("%s", line);
        }
    }
    buf_left_line("  \033[0;37m%s\033[0m", sepLeftStr);
    g_sec_end[SEC_VOLUMES] = g_left_line_count - 1;
    buf_left_line("");

    // Section 1: 🧠 Memory :: RAM Monitor
    g_sec_start[SEC_MEMORY] = g_left_line_count;
    draw_section_header_to_buf(hdr, sizeof(hdr), SEC_MEMORY, left_w);
    buf_left_line("%s", hdr);

    MemoryRow memRows[5];
    compute_memory_rows(mem, prevMem, memRows);

    buf_left_line("  %s%-18s %9s %9s %11s  %s\033[0m",
                  g_current_section == SEC_MEMORY ? "\033[1;36m" : "\033[1;37m",
                  "MEMORY", "SIZE", "", "TOTAL", "USAGE");
    buf_left_line("  %s%s\033[0m",
                  g_current_section == SEC_MEMORY ? "\033[1;36m" : "\033[0;37m", sepLeftStr);

    for (int i = 0; i < 5; i++) {
        MemoryRow r = memRows[i];
        char line[LINE_BUFFER_LEN];
        char szStr[32], totStr[32];
        format_human_bytes(r.size, true, szStr, sizeof(szStr));
        format_human_bytes(r.total, true, totStr, sizeof(totStr));
        snprintf(line, sizeof(line), "  \033[1;37m%-18s\033[0m\033[0;37m%9s %9s %11s\033[0m  ",
                 r.name, szStr, "", totStr);
        append_bar(line, sizeof(line), r.pct, barLeftWidth, r.trend);
        int loff = (int)strlen(line);
        snprintf(line + loff, sizeof(line) - loff, " %5.1f%%", r.pct);
        buf_left_line("%s", line);
    }
    buf_left_line("  \033[0;37m%s\033[0m", sepLeftStr);


    g_sec_end[SEC_MEMORY] = g_left_line_count - 1;
    buf_left_line("");

    // Section 2: 🟪 CPU :: Core Usage Monitor
    g_sec_start[SEC_CPU_CORES] = g_left_line_count;
    draw_section_header_to_buf(hdr, sizeof(hdr), SEC_CPU_CORES, left_w);
    buf_left_line("%s", hdr);

    buf_left_line("  %s%-8s %-13s %-8s   %-14s  %s\033[0m",
                  g_current_section == SEC_CPU_CORES ? "\033[1;36m" : "\033[1;37m",
                  "CPU|GPU", "TYPE", "TEMP(°F)", "STATS", "USAGE");
    buf_left_line("  %s%s\033[0m",
                  g_current_section == SEC_CPU_CORES ? "\033[1;36m" : "\033[0;37m", sepLeftStr);

    // TOTAL row
    {
        char line[LINE_BUFFER_LEN];
        snprintf(line, sizeof(line), "  \033[1;37m%-8s\033[0m %-13s %s%7.0f°\033[0m   %-14s  ",
                 "TOTAL", "---", color_for_temp(cg->total_temp_f), cg->total_temp_f, cg->total_stats);
        append_cpu_bar_colored(line, sizeof(line), cg->total_cpu_pct, barLeftWidth, "\033[1;37m");
        int loff = (int)strlen(line);
        snprintf(line + loff, sizeof(line) - loff, " \033[1;37m%5.1f%%\033[0m",
                 cg->total_cpu_pct);
        buf_left_line("%s", line);
    }

    // Cores rows
    for (int i = 0; i < cg->num_cores; i++) {
        char coreName[16];
        snprintf(coreName, sizeof(coreName), "C%d", cg->cores[i].core_index);

        char line[LINE_BUFFER_LEN];
        snprintf(line, sizeof(line), "  \033[1;37m%-8s\033[0m %-13s %s%7.0f°\033[0m   %s%s\033[0m        ",
                 coreName, cg->cores[i].type_name,
                 color_for_temp(cg->cores[i].temp_f), cg->cores[i].temp_f,
                 color_for_cpu_pct(cg->cores[i].cpu_pct), cg->cores[i].sparkline);
        append_cpu_bar(line, sizeof(line), cg->cores[i].cpu_pct, barLeftWidth);
        int loff = (int)strlen(line);
        snprintf(line + loff, sizeof(line) - loff, " %s%5.1f%%\033[0m",
                 color_for_cpu_pct(cg->cores[i].cpu_pct), cg->cores[i].cpu_pct);
        buf_left_line("%s", line);
    }

    // GPU row at bottom
    {
        char line[LINE_BUFFER_LEN];
        snprintf(line, sizeof(line), "  \033[1;37m%-8s\033[0m %-13s %s%7.0f°\033[0m   %s  ",
                 "GPU", "---", color_for_temp(cg->gpu_temp_f), cg->gpu_temp_f, cg->gpu_stats);
        append_cpu_bar_colored(line, sizeof(line), cg->gpu_pct, barLeftWidth, "\033[1;37m");
        int loff = (int)strlen(line);
        snprintf(line + loff, sizeof(line) - loff, " \033[1;37m%5.1f%%\033[0m",
                 cg->gpu_pct);
        buf_left_line("%s", line);
    }

    buf_left_line("  \033[0;37m%s\033[0m", sepLeftStr);
    g_sec_end[SEC_CPU_CORES] = g_left_line_count - 1;
    buf_left_line("");

    // Section 3: 🟣 CPU :: Activity Graph (shown only if --graph-cpu flag is passed)
    if (g_show_cpu_graph) {
        g_sec_start[SEC_CPU_GRAPH] = g_left_line_count;
        draw_section_header_to_buf(hdr, sizeof(hdr), SEC_CPU_GRAPH, left_w);
        buf_left_line("%s", hdr);

        const char *labels[4] = { " 100% ┤ ", "  75% ┤ ", "  50% ┤ ", "  25% ┤ " };
        for (int row = 3; row >= 0; row--) {
            char line[LINE_BUFFER_LEN];
            snprintf(line, sizeof(line), " %s%s\033[0m",
                     g_current_section == SEC_CPU_GRAPH ? "\033[1;36m" : "\033[1;37m",
                     labels[3 - row]);
            double row_low = row * 25.0;
            for (int i = 0; i < ACTIVITY_SECONDS; i++) {
                double p = g_cpu_activity[i];
                int h = 0;
                if (p > row_low) {
                    double frac = (p - row_low) / 25.0;
                    h = (int)(frac * 4.0 + 0.5);
                    if (h > 4) h = 4;
                    if (h < 1 && p > row_low) h = 1;
                }
                int loff = (int)strlen(line);
                snprintf(line + loff, sizeof(line) - loff, "%s", color_for_cpu_pct(p));
                append_braille(line, sizeof(line), h, h);
            }
            int loff = (int)strlen(line);
            snprintf(line + loff, sizeof(line) - loff, "\033[0m");
            buf_left_line("%s", line);
        }
        {
            char axis[256];
            int aoff = snprintf(axis, sizeof(axis), "    0%% ┴%s",
                                g_current_section == SEC_CPU_GRAPH ? "\033[1;36m" : "\033[0;37m");
            for (int i = 0; i < ACTIVITY_SECONDS && aoff < (int)sizeof(axis) - 4; i++) {
                aoff += snprintf(axis + aoff, sizeof(axis) - aoff, "─");
            }
            snprintf(axis + aoff, sizeof(axis) - aoff, "\033[0m");
            buf_left_line("%s", axis);
        }
        buf_left_line("        60s ago                                                   Now");
        g_sec_end[SEC_CPU_GRAPH] = g_left_line_count - 1;
        buf_left_line("");
    } else {
        g_sec_start[SEC_CPU_GRAPH] = -1;
        g_sec_end[SEC_CPU_GRAPH] = -1;
    }

    // Section 4 (Left Pane): 🌐 NET :: Bandwidth Monitor
    g_sec_start[SEC_NET_CHART] = g_left_line_count;
    draw_section_header_to_buf(hdr, sizeof(hdr), SEC_NET_CHART, left_w);
    buf_left_line("%s", hdr);

    if (netmon_is_chart_shown()) {
        char chart_lines[7][1024];
        int clines = netmon_render_chart_lines(chart_lines, left_w);
        for (int i = 0; i < clines; i++) {
            buf_left_line("%s", chart_lines[i]);
        }
    }
    g_sec_end[SEC_NET_CHART] = g_left_line_count - 1;
    buf_left_line("");

    // Section 5 (Left Pane Bottom): 🌀 BLUETOOTH :: Nearby Devices
    g_sec_start[SEC_BT_DEVICES] = g_left_line_count;
    draw_section_header_to_buf(hdr, sizeof(hdr), SEC_BT_DEVICES, left_w);
    buf_left_line("%s", hdr);

    int left_total = panel_h;
    int bt_avail_rows = dual_pane ? (left_total - g_left_line_count) : 10;
    if (bt_avail_rows < 4) bt_avail_rows = 4;

    int bt_total = bluetooth_get_count();
    int bt_sel = bluetooth_get_selected_index();
    int visible_bt_rows = bt_avail_rows - 2;
    if (visible_bt_rows < 1) visible_bt_rows = 1;
    g_last_bt_visible = visible_bt_rows;
    if (g_bt_follow_sel) {
        if (bt_sel < g_bt_scroll) g_bt_scroll = bt_sel;
        if (bt_sel >= g_bt_scroll + visible_bt_rows) g_bt_scroll = bt_sel - visible_bt_rows + 1;
    }
    if (g_bt_scroll < 0) g_bt_scroll = 0;
    if (g_bt_scroll > bt_total - visible_bt_rows) {
        g_bt_scroll = (bt_total > visible_bt_rows) ? (bt_total - visible_bt_rows) : 0;
    }

    char bt_lines[64][1024];
    int bt_req = bt_avail_rows > 64 ? 64 : bt_avail_rows;
    int blines = bluetooth_render_lines(bt_lines, bt_req, left_w, g_bt_scroll, g_current_section == SEC_BT_DEVICES);
    for (int i = 0; i < blines; i++) {
        buf_left_line("%s", bt_lines[i]);
    }
    // No bottom separator line for bluetooth: extends to height of window!
    g_sec_end[SEC_BT_DEVICES] = g_left_line_count - 1;

    // -----------------------------------------------------------------------
    // RIGHT PANE: PROC (50%) + NET Processes & Sockets (50%)
    // -----------------------------------------------------------------------
    if (dual_pane) {
        int right_total = panel_h;
        if (right_total < 20) right_total = 20;

        int proc_sec_h = right_total / 2;
        if (proc_sec_h < 8) proc_sec_h = 8;

        // Section 6 (Right Pane Top, 50%): 🔶 PROC :: Processes Monitor
        g_sec_start[SEC_PROC] = g_right_line_count;
        render_proc_section_lines(right_w, proc_sec_h - 1, true); // -1 for trailing blank separator
        g_sec_end[SEC_PROC] = g_right_line_count - 1;
        buf_right_line("");

        // Section 7 (Right Pane Bottom, 50%): 📡 NET :: Network Processes & Sockets
        g_sec_start[SEC_NET_PROC] = g_right_line_count;
        draw_section_header_to_buf(hdr, sizeof(hdr), SEC_NET_PROC, right_w);
        buf_right_line("%s", hdr);

        int net_proc_rows = right_total - g_right_line_count;
        if (net_proc_rows < 5) net_proc_rows = 5;

        int total_net_procs = netmon_get_proc_count();
        int sel_idx = netmon_get_selected_index();
        int visible_net_rows = net_proc_rows - 2;
        if (visible_net_rows < 1) visible_net_rows = 1;
        g_last_net_visible = visible_net_rows;
        if (g_net_follow_sel) {
            if (sel_idx < g_net_proc_scroll) {
                g_net_proc_scroll = sel_idx;
            }
            if (sel_idx >= g_net_proc_scroll + visible_net_rows) {
                g_net_proc_scroll = sel_idx - visible_net_rows + 1;
            }
        }
        if (g_net_proc_scroll < 0) g_net_proc_scroll = 0;
        if (g_net_proc_scroll > total_net_procs - visible_net_rows) {
            g_net_proc_scroll = (total_net_procs > visible_net_rows) ? (total_net_procs - visible_net_rows) : 0;
        }

        char proc_lines[128][1024];
        int req_net = net_proc_rows > 128 ? 128 : net_proc_rows;
        int plines = netmon_render_proc_lines(proc_lines, req_net, right_w, g_net_proc_scroll, g_current_section == SEC_NET_PROC);
        for (int i = 0; i < plines; i++) {
            buf_right_line("%s", proc_lines[i]);
        }
        g_sec_end[SEC_NET_PROC] = g_right_line_count - 1;
    } else {
        // Fallback for very narrow terminals: append PROC and NET_PROC after BLUETOOTH
        buf_left_line("");
        g_sec_start[SEC_PROC] = g_left_line_count;
        render_proc_section_lines(cols, 13, false);
        g_sec_end[SEC_PROC] = g_left_line_count - 1;
        buf_left_line("");

        g_sec_start[SEC_NET_PROC] = g_left_line_count;
        draw_section_header_to_buf(hdr, sizeof(hdr), SEC_NET_PROC, cols);
        buf_left_line("%s", hdr);
        g_last_net_visible = 10;
        char proc_lines[64][1024];
        int plines = netmon_render_proc_lines(proc_lines, 12, cols, g_net_proc_scroll, g_current_section == SEC_NET_PROC);
        for (int i = 0; i < plines; i++) buf_left_line("%s", proc_lines[i]);
        g_sec_end[SEC_NET_PROC] = g_left_line_count - 1;
    }
}

static int split_info_lines(const char *buf, const char *ptrs[], int lens[], int max_lines);
static void copy_info_slice(const char *ptr, int len, char *out, size_t out_sz);
static void pad_info_col_line(char *line, size_t maxlen, int target_w);

static void render_all(VolumeInfo *vols, NSUInteger volCount, VolumeInfo *prevVols, NSUInteger prevVolCount,
                       const MemoryStats *mem, const MemoryStats *prevMem,
                       CpuGpuSnapshot *cg, int cols, int rows) {
    g_total_render_lines = 0;
    int panel_h = g_show_statusline ? (rows - 1) : rows;
    if (panel_h < 10) panel_h = 10;

    if (g_zoomed) {
        g_left_line_count = 0;
        g_right_line_count = 0;
        g_last_right_peek = 0;
        char hdr[LINE_BUFFER_LEN];
        int full_h = panel_h;
        for (int s = 0; s < SEC_COUNT; s++) {
            g_sec_start[s] = -1;
            g_sec_end[s] = -1;
        }
        g_current_section = g_zoom_section;
        if (g_zoom_section == SEC_PROC) {
            g_sec_start[SEC_PROC] = 0;
            render_proc_section_lines(cols, full_h, false);
            g_sec_end[SEC_PROC] = g_left_line_count - 1;
        } else if (g_zoom_section == SEC_NET_PROC) {
            g_sec_start[SEC_NET_PROC] = 0;
            draw_section_header_to_buf(hdr, sizeof(hdr), SEC_NET_PROC, cols);
            buf_left_line("%s", hdr);
            int net_rows = full_h - 1;
            if (net_rows < 4) net_rows = 4;
            int total_net_procs = netmon_get_proc_count();
            int sel_idx = netmon_get_selected_index();
            int visible_net_rows = net_rows - 2;
            if (visible_net_rows < 1) visible_net_rows = 1;
            g_last_net_visible = visible_net_rows;
            if (g_net_follow_sel) {
                if (sel_idx < g_net_proc_scroll) g_net_proc_scroll = sel_idx;
                if (sel_idx >= g_net_proc_scroll + visible_net_rows) g_net_proc_scroll = sel_idx - visible_net_rows + 1;
            }
            if (g_net_proc_scroll < 0) g_net_proc_scroll = 0;
            if (g_net_proc_scroll > total_net_procs - visible_net_rows) {
                g_net_proc_scroll = (total_net_procs > visible_net_rows) ? (total_net_procs - visible_net_rows) : 0;
            }
            char proc_lines[128][1024];
            int req_rows = net_rows > 128 ? 128 : net_rows;
            int plines = netmon_render_proc_lines(proc_lines, req_rows, cols, g_net_proc_scroll, true);
            for (int i = 0; i < plines; i++) buf_left_line("%s", proc_lines[i]);
            g_sec_end[SEC_NET_PROC] = g_left_line_count - 1;
        } else if (g_zoom_section == SEC_BT_DEVICES) {
            g_sec_start[SEC_BT_DEVICES] = 0;
            draw_section_header_to_buf(hdr, sizeof(hdr), SEC_BT_DEVICES, cols);
            buf_left_line("%s", hdr);
            int bt_rows = full_h - 1;
            if (bt_rows < 4) bt_rows = 4;
            int bt_total = bluetooth_get_count();
            int bt_sel = bluetooth_get_selected_index();
            int visible_bt_rows = bt_rows - 2;
            if (visible_bt_rows < 1) visible_bt_rows = 1;
            g_last_bt_visible = visible_bt_rows;
            if (g_bt_follow_sel) {
                if (bt_sel < g_bt_scroll) g_bt_scroll = bt_sel;
                if (bt_sel >= g_bt_scroll + visible_bt_rows) g_bt_scroll = bt_sel - visible_bt_rows + 1;
            }
            if (g_bt_scroll < 0) g_bt_scroll = 0;
            if (g_bt_scroll > bt_total - visible_bt_rows) {
                g_bt_scroll = (bt_total > visible_bt_rows) ? (bt_total - visible_bt_rows) : 0;
            }
            char bt_lines[128][1024];
            int req_rows = bt_rows > 128 ? 128 : bt_rows;
            int blines = bluetooth_render_lines(bt_lines, req_rows, cols, g_bt_scroll, true);
            for (int i = 0; i < blines; i++) buf_left_line("%s", bt_lines[i]);
            g_sec_end[SEC_BT_DEVICES] = g_left_line_count - 1;
        }
        for (int r = 0; r < g_left_line_count && g_total_render_lines < MAX_BUFFER_LINES; r++) {
            snprintf(g_render_lines[g_total_render_lines++], LINE_BUFFER_LEN, "%s", g_left_lines[r]);
            pad_line_to_width(g_render_lines[g_total_render_lines - 1], LINE_BUFFER_LEN, cols);
        }
        goto render_viewport;
    }

    int dual_pane_i = 0, left_w = cols, right_w = cols, peek_r = 0;
    build_dashboard_buffers(vols, volCount, prevVols, prevVolCount, mem, prevMem, cg,
                            cols, rows, &dual_pane_i, &left_w, &right_w, &peek_r);
    bool dual_pane = (dual_pane_i != 0);
    g_last_left_w = left_w;
    g_last_right_w = right_w;
    g_last_right_peek = peek_r;

    // -----------------------------------------------------------------------
    // COMPOSITOR: Side-by-Side Dual Pane Assembly (+ Optional 6-Col Info Peek)
    // -----------------------------------------------------------------------
    if (dual_pane) {
        char copy_p1_c1[32768];
        const char *p1_c1_p[512];
        int p1_c1_l[512];
        int p1_c1_n = 0;
        if (peek_r > 0) {
            pthread_mutex_lock(&g_info_mutex);
            snprintf(copy_p1_c1, sizeof(copy_p1_c1), "%s", g_info_pages[0][0]);
            pthread_mutex_unlock(&g_info_mutex);
            p1_c1_n = split_info_lines(copy_p1_c1, p1_c1_p, p1_c1_l, 512);
        }

        int max_rows = g_left_line_count > g_right_line_count ? g_left_line_count : g_right_line_count;
        g_total_render_lines = 0;
        for (int r = 0; r < max_rows && g_total_render_lines < MAX_BUFFER_LINES; r++) {
            char left_buf[LINE_BUFFER_LEN];
            char right_buf[LINE_BUFFER_LEN];

            if (r < g_left_line_count) {
                snprintf(left_buf, sizeof(left_buf), "%s", g_left_lines[r]);
            } else {
                left_buf[0] = '\0';
            }
            pad_line_to_width(left_buf, sizeof(left_buf), left_w);

            if (r < g_right_line_count) {
                snprintf(right_buf, sizeof(right_buf), "%s", g_right_lines[r]);
            } else {
                right_buf[0] = '\0';
            }
            pad_line_to_width(right_buf, sizeof(right_buf), right_w);

            if (peek_r > 0) {
                char peek_src[LINE_BUFFER_LEN] = {0};
                if (r < p1_c1_n) {
                    copy_info_slice(p1_c1_p[r], p1_c1_l[r], peek_src, sizeof(peek_src));
                } else if (p1_c1_n == 0) {
                    if (r == 0) snprintf(peek_src, sizeof(peek_src), "INFO 1");
                    else if (r == 1) snprintf(peek_src, sizeof(peek_src), "RAM/GP");
                    else if (r == 2) snprintf(peek_src, sizeof(peek_src), "[→→]");
                }
                char peek_dim[LINE_BUFFER_LEN];
                get_slice_peek(peek_src, 0, 6, peek_dim, sizeof(peek_dim));
                snprintf(g_render_lines[g_total_render_lines++], LINE_BUFFER_LEN,
                         "%s\033[38;5;238m │ \033[0m%s\033[38;5;238m│\033[0m%s",
                         left_buf, right_buf, peek_dim);
            } else {
                snprintf(g_render_lines[g_total_render_lines++], LINE_BUFFER_LEN,
                         "%s\033[38;5;238m │ \033[0m%s", left_buf, right_buf);
            }
        }
    } else {
        g_total_render_lines = 0;
        for (int r = 0; r < g_left_line_count && g_total_render_lines < MAX_BUFFER_LINES; r++) {
            snprintf(g_render_lines[g_total_render_lines++], LINE_BUFFER_LEN, "%s", g_left_lines[r]);
        }
    }

    // -----------------------------------------------------------------------
    // Viewport Output & Screen Buffer Writing (Zero Runaway Scrolling)
    // -----------------------------------------------------------------------
render_viewport:
    if (!g_once) {
        int visible_height = g_show_statusline ? (rows - 1) : rows; // Row 'rows' reserved for statusline only when shown
        if (visible_height < 1) visible_height = 1;

        if (g_total_render_lines <= visible_height) {
            g_view_scroll = 0;
        } else {
            int sec_top = g_sec_start[g_current_section];
            int sec_bot = g_sec_end[g_current_section];
            if (sec_top < 0) sec_top = 0;
            if (sec_bot < 0) sec_bot = 0;

            // Ensure active section is in view
            if (g_view_scroll > sec_top) {
                g_view_scroll = sec_top;
            }
            if (g_view_scroll + visible_height <= sec_bot) {
                g_view_scroll = sec_bot - visible_height + 1;
            }
            if (g_view_scroll < 0) g_view_scroll = 0;
            if (g_view_scroll > g_total_render_lines - visible_height) {
                g_view_scroll = g_total_render_lines - visible_height;
            }
        }

        // Move cursor to home (row 1, col 1)
        fputs("\033[H", stdout);

        bool has_modal = (g_show_hint || g_menu_active || g_kill_confirm_active || g_proc_detail_active || g_net_detail_active || g_bt_detail_active);
        char modal_lines[64][LINE_BUFFER_LEN];
        int modal_count = 0;
        int box_w = 0, pad_x = 0, pad_y = 0;
        if (g_kill_confirm_active) {
            box_w = (cols >= 74) ? 70 : (cols > 10 ? cols - 4 : cols);
            pad_x = (cols - box_w) / 2;
            modal_count = build_kill_modal(modal_lines, box_w);
            pad_y = (visible_height - modal_count) / 2;
        } else if (g_menu_active) {
            box_w = (cols >= 72) ? 66 : (cols > 10 ? cols - 4 : cols);
            if (box_w < 40 && cols >= 42) box_w = 40;
            pad_x = (cols - box_w) / 2;
            modal_count = build_menu_modal(modal_lines, box_w);
            pad_y = (visible_height - modal_count) / 2;
            g_menu_last_box_w = box_w;
            g_menu_last_pad_x = pad_x;
            g_menu_last_pad_y = pad_y;
        } else if (g_proc_detail_active) {
            box_w = (cols >= 122) ? 114 : (cols > 12 ? cols - 6 : cols);
            if (box_w < 68 && cols >= 70) box_w = 68;
            int max_bh = visible_height - 4;
            if (max_bh > 42) max_bh = 42;
            if (max_bh < 16) max_bh = visible_height - 2;
            if (max_bh < 10) max_bh = 10;
            pad_x = (cols - box_w) / 2;
            modal_count = build_proc_detail_modal(modal_lines, box_w, max_bh);
            pad_y = (visible_height - modal_count) / 2;
        } else if (g_net_detail_active) {
            box_w = (cols >= 126) ? 118 : (cols > 12 ? cols - 6 : cols);
            if (box_w < 72 && cols >= 74) box_w = 72;
            int max_bh = visible_height - 4;
            if (max_bh > 46) max_bh = 46;
            if (max_bh < 16) max_bh = visible_height - 2;
            if (max_bh < 10) max_bh = 10;
            pad_x = (cols - box_w) / 2;
            modal_count = build_net_detail_modal(modal_lines, box_w, max_bh);
            pad_y = (visible_height - modal_count) / 2;
        } else if (g_bt_detail_active) {
            box_w = (cols >= 114) ? 106 : (cols > 12 ? cols - 6 : cols);
            if (box_w < 68 && cols >= 70) box_w = 68;
            int max_bh = visible_height - 4;
            if (max_bh > 42) max_bh = 42;
            if (max_bh < 16) max_bh = visible_height - 2;
            if (max_bh < 10) max_bh = 10;
            pad_x = (cols - box_w) / 2;
            modal_count = build_bt_detail_modal(modal_lines, box_w, max_bh);
            pad_y = (visible_height - modal_count) / 2;
        } else if (g_show_hint) {
            box_w = (cols >= 82) ? 78 : (cols > 10 ? cols - 4 : cols);
            pad_x = (cols - box_w) / 2;
            modal_count = build_help_modal(modal_lines, box_w);
            pad_y = (visible_height - modal_count) / 2;
        }
        if (pad_y < 0) pad_y = 0;
        if (pad_x < 0) pad_x = 0;

        for (int r = 0; r < visible_height; r++) {
            int line_idx = g_view_scroll + r;
            const char *src_line = (line_idx < g_total_render_lines) ? g_render_lines[line_idx] : "";

            if (has_modal) {
                if (r >= pad_y && r < pad_y + modal_count) {
                    int k = r - pad_y;
                    char left_dim[LINE_BUFFER_LEN];
                    char right_dim[LINE_BUFFER_LEN];
                    get_slice_dimmed(src_line, 0, pad_x, left_dim, sizeof(left_dim));
                    int right_start = pad_x + box_w;
                    int right_w = cols - right_start;
                    if (right_w < 0) right_w = 0;
                    get_slice_dimmed(src_line, right_start, right_w, right_dim, sizeof(right_dim));
                    printf("%s%s%s", left_dim, modal_lines[k], right_dim);
                } else {
                    char full_dim[LINE_BUFFER_LEN];
                    get_slice_dimmed(src_line, 0, cols, full_dim, sizeof(full_dim));
                    fputs(full_dim, stdout);
                }
            } else {
                fputs(src_line, stdout);
            }
            // Clear line to edge; omit newline on very last terminal row when statusline is hidden
            if (!g_show_statusline && r == visible_height - 1) {
                fputs("\033[K", stdout);
            } else {
                fputs("\033[K\n", stdout);
            }
        }

        // Pinned Bottom Status Bar on row 'rows' (only when g_show_statusline is true; NO trailing newline!)
        if (g_show_statusline) {
            printf("\033[%d;1H", rows);
            char status_left[512];
            if (g_kill_confirm_active) {
                snprintf(status_left, sizeof(status_left),
                         " 🎹 \x1b[1m\x1b[38;5;124mKILL CONFIRM:\x1b[22m \x1b[38;5;244m[y/Enter] Send SIGKILL (-9) | [n/Esc] Cancel\x1b[39m");
            } else if (g_menu_active) {
                snprintf(status_left, sizeof(status_left),
                         " 🎹 \x1b[1mMENU:\x1b[22m \x1b[38;5;244m[↑/↓] Navigate | [←/→] Rate | [Enter/Space] Toggle | [Esc] Close Menu\x1b[39m");
            } else if (g_proc_detail_active) {
                snprintf(status_left, sizeof(status_left),
                         " 🎹 \x1b[1mPROC INSPECTOR:\x1b[22m \x1b[38;5;244mPID %d (%s) | [↑/↓/Wheel] Scroll | [k] Kill (-9) | [Esc] Close\x1b[39m",
                         (int)g_proc_detail.pid, g_proc_detail.name);
            } else if (g_net_detail_active) {
                snprintf(status_left, sizeof(status_left),
                         " 🎹 \x1b[1mNET INSPECTOR:\x1b[22m \x1b[38;5;244mPID %d (%s) | [↑/↓/Wheel] Scroll | [t] Traceroute | [k] Kill | [Esc] Close\x1b[39m",
                         (int)g_net_detail_pid, g_net_detail_name);
            } else if (g_bt_detail_active) {
                snprintf(status_left, sizeof(status_left),
                         " 🎹 \x1b[1mBT INSPECTOR:\x1b[22m \x1b[38;5;244m%s | [↑/↓/Wheel] Scroll | [r] Re-query Vendor | [Esc] Close\x1b[39m",
                         g_bt_detail_addr);
            } else if (g_show_hint) {
                snprintf(status_left, sizeof(status_left),
                         " 🎹 \x1b[1mHELP:\x1b[22m \x1b[38;5;244mPress '?', [Esc], or click anywhere to close\x1b[39m");
            } else if (g_proc_search_mode) {
                snprintf(status_left, sizeof(status_left),
                         " 🎹 \x1b[1m\x1b[38;5;124mFILTER:\x1b[22m \x1b[38;5;244mType filter text | [Enter] Apply | [Backspace] Delete | [Esc] Clear\x1b[39m");
            } else {
                snprintf(status_left, sizeof(status_left),
                         " 🎹 \x1b[1mBINDS:\x1b[22m \x1b[38;5;244m[Tab] Sec | [←/→] Carousel | [[/]] NetIF | [g] Group | [/] Filter | [Enter] Inspect | [z] Zoom | [Esc] Menu | [?] Help\x1b[39m");
            }

            if (g_zoomed) {
                const char *zname = (g_zoom_section == SEC_PROC) ? "PROC"
                                  : (g_zoom_section == SEC_NET_PROC ? "NET" : "BLUETOOTH");
                char zbadge[128];
                snprintf(zbadge, sizeof(zbadge), "🔍 \x1b[1m\x1b[38;5;124mZOOMED :: %s\x1b[22m ", zname);
                int lw = term_display_width(status_left);
                int rw = term_display_width(zbadge);
                int gap = cols - lw - rw;
                if (gap < 1) gap = 1;
                printf("\x1b[48;5;232m%s%*s%s\x1b[K\x1b[0m", status_left, gap, "", zbadge);
            } else {
                const char *pg_badge = (peek_r > 0) ? "\x1b[38;5;244m[DASH | 1/2 | 2/2 ▶] \x1b[39m" : "";
                if (pg_badge[0]) {
                    int lw = term_display_width(status_left);
                    int rw = term_display_width(pg_badge);
                    int gap = cols - lw - rw;
                    if (gap < 1) gap = 1;
                    printf("\x1b[48;5;232m%s%*s%s\x1b[K\x1b[0m", status_left, gap, "", pg_badge);
                } else {
                    printf("\x1b[48;5;232m%s\x1b[K\x1b[0m", status_left);
                }
            }
        }
        fflush(stdout);
    } else {
        // In --once mode, print all lines to stdout normally
        if (g_show_hint) {
            char modal_lines[32][LINE_BUFFER_LEN];
            int box_w = (cols >= 82) ? 78 : (cols > 10 ? cols - 4 : cols);
            int pad_x = (cols - box_w) / 2;
            if (pad_x < 0) pad_x = 0;
            int modal_count = build_help_modal(modal_lines, box_w);
            for (int i = 0; i < modal_count; i++) {
                printf("%*s%s\n", pad_x, "", modal_lines[i]);
            }
        } else {
            for (int i = 0; i < g_total_render_lines; i++) {
                printf("%s\n", g_render_lines[i]);
            }
        }
        printf("\n  Tip: [Tab] Section | [←/→] IF/Panes | [↑/↓] Select | [/] Search | [k] Kill | [s/r] Sort | [i] Info | [?] Help | [q] Quit\n");
        fflush(stdout);
    }
}

// ---------------------------------------------------------------------------
// Info Screen (xnu_info 2-page x 3-column integration triggered by 'i')
// ---------------------------------------------------------------------------
static void on_xnu_info_pages_progress(
    const char *p1_c1, const char *p1_c2, const char *p1_c3,
    const char *p2_c1, const char *p2_c2, const char *p2_c3,
    void *ctx) {
    (void)ctx;
    pthread_mutex_lock(&g_info_mutex);
    snprintf(g_info_pages[0][0], sizeof(g_info_pages[0][0]), "%s", p1_c1 ? p1_c1 : "");
    snprintf(g_info_pages[0][1], sizeof(g_info_pages[0][1]), "%s", p1_c2 ? p1_c2 : "");
    snprintf(g_info_pages[0][2], sizeof(g_info_pages[0][2]), "%s", p1_c3 ? p1_c3 : "");
    snprintf(g_info_pages[1][0], sizeof(g_info_pages[1][0]), "%s", p2_c1 ? p2_c1 : "");
    snprintf(g_info_pages[1][1], sizeof(g_info_pages[1][1]), "%s", p2_c2 ? p2_c2 : "");
    snprintf(g_info_pages[1][2], sizeof(g_info_pages[1][2]), "%s", p2_c3 ? p2_c3 : "");
    pthread_mutex_unlock(&g_info_mutex);
    g_soft_render = 1;
}

static void *info_worker_thread(void *arg) {
    (void)arg;
    @autoreleasepool {
        usleep(200000); // Avoid contending with startup first-frame hardware polls
        xnu_info_run_pages_with_callback(on_xnu_info_pages_progress, NULL);
        pthread_mutex_lock(&g_info_mutex);
        g_info_loading = false;
        pthread_mutex_unlock(&g_info_mutex);
        g_soft_render = 1;
    }
    return NULL;
}

static void start_info_collection(void) {
    pthread_mutex_lock(&g_info_mutex);
    if (g_info_loading) {
        pthread_mutex_unlock(&g_info_mutex);
        return;
    }
    g_info_loading = true;
    if (!g_info_prewarmed) {
        for (int p = 0; p < 2; p++) {
            for (int c = 0; c < 3; c++) g_info_pages[p][c][0] = '\0';
        }
        g_info_prewarmed = true;
    }
    g_info_scroll = 0;
    pthread_mutex_unlock(&g_info_mutex);

    pthread_t tid;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_create(&tid, &attr, info_worker_thread, NULL);
    pthread_attr_destroy(&attr);
}

static int split_info_lines(const char *buf, const char *ptrs[], int lens[], int max_lines) {
    int count = 0;
    if (!buf || buf[0] == '\0') return 0;
    const char *p = buf;
    while (*p && count < max_lines) {
        const char *nl = strchr(p, '\n');
        if (nl) {
            ptrs[count] = p;
            lens[count] = (int)(nl - p);
            count++;
            p = nl + 1;
        } else {
            ptrs[count] = p;
            lens[count] = (int)strlen(p);
            count++;
            break;
        }
    }
    return count;
}

static void copy_info_slice(const char *ptr, int len, char *out, size_t out_sz) {
    if (!ptr || len <= 0 || out_sz == 0) {
        if (out_sz > 0) out[0] = '\0';
        return;
    }
    int cp = len;
    if (cp >= (int)out_sz) cp = (int)out_sz - 1;
    memcpy(out, ptr, (size_t)cp);
    out[cp] = '\0';
}

static void pad_info_col_line(char *line, size_t maxlen, int target_w) {
    // Expand full-background section headers (\x1b[48;5;...m or \x1b[48;2;...m ... \x1b[0m) to span full column width
    if (strncmp(line, "\033[48;5;", 7) == 0 || strncmp(line, "\033[48;2;", 7) == 0) {
        char *reset = strstr(line, "\033[0m");
        if (reset && reset[4] == '\0') {
            while (reset > line && reset[-1] == ' ') {
                reset--;
            }
            *reset = '\0';
            int cur_w = term_display_width(line);
            if (cur_w <= target_w) {
                int off = (int)(reset - line);
                int need = target_w - cur_w;
                for (int i = 0; i < need && off < (int)maxlen - 5; i++) {
                    line[off++] = ' ';
                }
                snprintf(line + off, maxlen - (size_t)off, "\033[0m");
                return;
            }
            // Narrow fallback: put reset back and let pad_line_to_width safely truncate
            snprintf(reset, maxlen - (size_t)(reset - line), "\033[0m");
        }
    }
    pad_line_to_width(line, maxlen, target_w);
}

static void render_info_screen(int cols, int rows,
                               VolumeInfo *vols, NSUInteger volCount, VolumeInfo *prevVols, NSUInteger prevVolCount,
                               const MemoryStats *mem, const MemoryStats *prevMem, CpuGpuSnapshot *cg) {
    int page = g_workspace_page - 1;
    if (page < 0) page = 0;
    if (page > 1) page = 1;

    bool do_peek = (g_edge_peek_enabled && cols >= 140);
    int left_peek_w  = do_peek ? 7 : 0;                  // 6 dimmed cols + "│"
    int right_peek_w = (do_peek && page == 0) ? 7 : 0;   // "│" + 6 dimmed cols (only on Info 1/2 -> 2/2)
    int info_w = cols - left_peek_w - right_peek_w;
    g_info_left_peek_w = left_peek_w;
    g_info_right_peek_w = right_peek_w;

    // Prepare adjacent-page buffers under mutex (current page + peek page)
    pthread_mutex_lock(&g_info_mutex);
    char copy_c1[32768], copy_c2[32768], copy_c3[32768];
    snprintf(copy_c1, sizeof(copy_c1), "%s", g_info_pages[page][0]);
    snprintf(copy_c2, sizeof(copy_c2), "%s", g_info_pages[page][1]);
    snprintf(copy_c3, sizeof(copy_c3), "%s", g_info_pages[page][2]);

    char peek_next_buf[32768] = {0};
    char peek_prev_c1[32768] = {0}, peek_prev_c2[32768] = {0}, peek_prev_c3[32768] = {0};
    if (right_peek_w > 0) {
        snprintf(peek_next_buf, sizeof(peek_next_buf), "%s", g_info_pages[1][0]);
    }
    if (left_peek_w > 0 && page == 1) {
        snprintf(peek_prev_c1, sizeof(peek_prev_c1), "%s", g_info_pages[0][0]);
        snprintf(peek_prev_c2, sizeof(peek_prev_c2), "%s", g_info_pages[0][1]);
        snprintf(peek_prev_c3, sizeof(peek_prev_c3), "%s", g_info_pages[0][2]);
    }
    bool loading = g_info_loading;
    pthread_mutex_unlock(&g_info_mutex);

    int dash_right_w = 0;
    if (left_peek_w > 0 && page == 0) {
        build_dashboard_buffers(vols, volCount, prevVols, prevVolCount, mem, prevMem, cg,
                                cols, rows, NULL, NULL, &dash_right_w, NULL);
    }

    const char *c1_p[512], *c2_p[512], *c3_p[512];
    int c1_l[512], c2_l[512], c3_l[512];
    int c1_n = split_info_lines(copy_c1, c1_p, c1_l, 512);
    int c2_n = split_info_lines(copy_c2, c2_p, c2_l, 512);
    int c3_n = split_info_lines(copy_c3, c3_p, c3_l, 512);

    const char *pn_p[512];
    int pn_l[512];
    int pn_n = (right_peek_w > 0) ? split_info_lines(peek_next_buf, pn_p, pn_l, 512) : 0;

    // 3 columns for wide info_w (>= 165), 2 columns for medium (>= 105), 1 column for narrow (< 105)
    int num_cols = (info_w >= 165) ? 3 : ((info_w >= 105) ? 2 : 1);

    // Prepare combined right array if 2-col or stacked array if 1-col
    const char *r2_p[1024];
    int r2_l[1024];
    int r2_n = 0;
    if (num_cols == 2) {
        for (int i = 0; i < c2_n && r2_n < 1024; i++) { r2_p[r2_n] = c2_p[i]; r2_l[r2_n] = c2_l[i]; r2_n++; }
        if (c2_n > 0 && c3_n > 0 && r2_n < 1024) { r2_p[r2_n] = ""; r2_l[r2_n] = 0; r2_n++; }
        for (int i = 0; i < c3_n && r2_n < 1024; i++) { r2_p[r2_n] = c3_p[i]; r2_l[r2_n] = c3_l[i]; r2_n++; }
    } else if (num_cols == 1) {
        for (int i = 0; i < c1_n && r2_n < 1024; i++) { r2_p[r2_n] = c1_p[i]; r2_l[r2_n] = c1_l[i]; r2_n++; }
        if (c1_n > 0 && c2_n > 0 && r2_n < 1024) { r2_p[r2_n] = ""; r2_l[r2_n] = 0; r2_n++; }
        for (int i = 0; i < c2_n && r2_n < 1024; i++) { r2_p[r2_n] = c2_p[i]; r2_l[r2_n] = c2_l[i]; r2_n++; }
        if (c2_n > 0 && c3_n > 0 && r2_n < 1024) { r2_p[r2_n] = ""; r2_l[r2_n] = 0; r2_n++; }
        for (int i = 0; i < c3_n && r2_n < 1024; i++) { r2_p[r2_n] = c3_p[i]; r2_l[r2_n] = c3_l[i]; r2_n++; }
    }

    // Prepare Page 1 last column for Page 2's Left Peek
    const char *pp_p[1024];
    int pp_l[1024];
    int pp_n = 0;
    int pp_col_w = 50;
    if (left_peek_w > 0 && page == 1) {
        const char *pc1_p[512], *pc2_p[512], *pc3_p[512];
        int pc1_l[512], pc2_l[512], pc3_l[512];
        int pc1_n = split_info_lines(peek_prev_c1, pc1_p, pc1_l, 512);
        int pc2_n = split_info_lines(peek_prev_c2, pc2_p, pc2_l, 512);
        int pc3_n = split_info_lines(peek_prev_c3, pc3_p, pc3_l, 512);
        int p1_info_w = cols - 14;
        int p1_cols = (p1_info_w >= 165) ? 3 : ((p1_info_w >= 105) ? 2 : 1);
        if (p1_cols == 3) {
            int pw1 = (p1_info_w - 6) / 3;
            int pw2 = (p1_info_w - 6) / 3;
            pp_col_w = p1_info_w - 6 - pw1 - pw2;
            for (int i = 0; i < pc3_n && pp_n < 1024; i++) { pp_p[pp_n] = pc3_p[i]; pp_l[pp_n] = pc3_l[i]; pp_n++; }
        } else if (p1_cols == 2) {
            int pw1 = (p1_info_w >= 140) ? 62 : ((p1_info_w - 3) / 2);
            pp_col_w = p1_info_w - 3 - pw1;
            for (int i = 0; i < pc2_n && pp_n < 1024; i++) { pp_p[pp_n] = pc2_p[i]; pp_l[pp_n] = pc2_l[i]; pp_n++; }
            if (pc2_n > 0 && pc3_n > 0 && pp_n < 1024) { pp_p[pp_n] = ""; pp_l[pp_n] = 0; pp_n++; }
            for (int i = 0; i < pc3_n && pp_n < 1024; i++) { pp_p[pp_n] = pc3_p[i]; pp_l[pp_n] = pc3_l[i]; pp_n++; }
        } else {
            pp_col_w = p1_info_w;
            for (int i = 0; i < pc1_n && pp_n < 1024; i++) { pp_p[pp_n] = pc1_p[i]; pp_l[pp_n] = pc1_l[i]; pp_n++; }
            for (int i = 0; i < pc2_n && pp_n < 1024; i++) { pp_p[pp_n] = pc2_p[i]; pp_l[pp_n] = pc2_l[i]; pp_n++; }
            for (int i = 0; i < pc3_n && pp_n < 1024; i++) { pp_p[pp_n] = pc3_p[i]; pp_l[pp_n] = pc3_l[i]; pp_n++; }
        }
    }

    int total_lines = 0;
    if (num_cols == 3) {
        total_lines = c1_n;
        if (c2_n > total_lines) total_lines = c2_n;
        if (c3_n > total_lines) total_lines = c3_n;
    } else if (num_cols == 2) {
        total_lines = (c1_n > r2_n) ? c1_n : r2_n;
    } else {
        total_lines = r2_n;
    }

    int visible_height = g_show_statusline ? (rows - 1) : rows;
    if (visible_height < 1) visible_height = 1;

    bool has_sb = (total_lines > visible_height);
    g_info_total_lines = total_lines;
    g_info_visible_lines = visible_height;

    if (g_info_scroll < 0) g_info_scroll = 0;
    int max_scroll = has_sb ? (total_lines - visible_height) : 0;
    if (g_info_scroll > max_scroll) g_info_scroll = max_scroll;

    int thumb_top = -1, thumb_bot = -1;
    if (has_sb) {
        int thumb_h = (visible_height * visible_height) / total_lines;
        if (thumb_h < 1) thumb_h = 1;
        if (thumb_h > visible_height) thumb_h = visible_height;
        thumb_top = (max_scroll > 0) ? (g_info_scroll * (visible_height - thumb_h) + max_scroll / 2) / max_scroll : 0;
        if (thumb_top < 0) thumb_top = 0;
        if (thumb_top > visible_height - thumb_h) thumb_top = visible_height - thumb_h;
        thumb_bot = thumb_top + thumb_h - 1;
    }

    int avail_w = info_w - (has_sb ? 2 : 0);
    g_info_sb_col = has_sb ? (left_peek_w + avail_w + 2) : -1;

    int w1 = avail_w, w2 = 0, w3 = 0;
    if (num_cols == 3) {
        w1 = (avail_w - 6) / 3;
        w2 = (avail_w - 6) / 3;
        w3 = avail_w - 6 - w1 - w2;
    } else if (num_cols == 2) {
        w1 = (avail_w >= 140) ? 62 : ((avail_w - 3) / 2);
        w2 = avail_w - 3 - w1;
    }

    for (int r = 0; r < visible_height; r++) {
        printf("\033[%d;1H", r + 1);

        // Optional 6-column Left Peek Gutter
        if (left_peek_w > 0) {
            char lp_dim[LINE_BUFFER_LEN];
            if (page == 0) {
                char rsrc[LINE_BUFFER_LEN] = {0};
                if (r < g_right_line_count) snprintf(rsrc, sizeof(rsrc), "%s", g_right_lines[r]);
                pad_line_to_width(rsrc, sizeof(rsrc), dash_right_w);
                get_slice_peek(rsrc, dash_right_w - 6, 6, lp_dim, sizeof(lp_dim));
            } else {
                char psrc[LINE_BUFFER_LEN] = {0};
                if (r < pp_n) copy_info_slice(pp_p[r], pp_l[r], psrc, sizeof(psrc));
                pad_info_col_line(psrc, sizeof(psrc), pp_col_w);
                get_slice_peek(psrc, pp_col_w - 6, 6, lp_dim, sizeof(lp_dim));
            }
            fputs(lp_dim, stdout);
            fputs("\033[38;5;238m│\033[0m", stdout);
        }

        // Main Info Content Area (width = avail_w)
        if (total_lines == 0) {
            char empty_line[LINE_BUFFER_LEN] = {0};
            if (r == 1) {
                snprintf(empty_line, sizeof(empty_line),
                         "  \033[1;36mGathering system hardware, battery, DeviceTree, USB & network info (xnu_info)...\033[0m");
            }
            pad_line_to_width(empty_line, sizeof(empty_line), avail_w);
            fputs(empty_line, stdout);
        } else if (num_cols == 3) {
            int idx = g_info_scroll + r;
            char b1[LINE_BUFFER_LEN] = {0}, b2[LINE_BUFFER_LEN] = {0}, b3[LINE_BUFFER_LEN] = {0};
            if (idx < c1_n) copy_info_slice(c1_p[idx], c1_l[idx], b1, sizeof(b1));
            if (idx < c2_n) copy_info_slice(c2_p[idx], c2_l[idx], b2, sizeof(b2));
            if (idx < c3_n) copy_info_slice(c3_p[idx], c3_l[idx], b3, sizeof(b3));
            pad_info_col_line(b1, sizeof(b1), w1);
            pad_info_col_line(b2, sizeof(b2), w2);
            pad_info_col_line(b3, sizeof(b3), w3);
            fputs(b1, stdout);
            fputs(" \033[38;5;238m│\033[0m ", stdout);
            fputs(b2, stdout);
            fputs(" \033[38;5;238m│\033[0m ", stdout);
            fputs(b3, stdout);
        } else if (num_cols == 2) {
            int idx = g_info_scroll + r;
            char b1[LINE_BUFFER_LEN] = {0}, b2[LINE_BUFFER_LEN] = {0};
            if (idx < c1_n) copy_info_slice(c1_p[idx], c1_l[idx], b1, sizeof(b1));
            if (idx < r2_n) copy_info_slice(r2_p[idx], r2_l[idx], b2, sizeof(b2));
            pad_info_col_line(b1, sizeof(b1), w1);
            pad_info_col_line(b2, sizeof(b2), w2);
            fputs(b1, stdout);
            fputs(" \033[38;5;238m│\033[0m ", stdout);
            fputs(b2, stdout);
        } else {
            int idx = g_info_scroll + r;
            char line[LINE_BUFFER_LEN] = {0};
            if (idx < r2_n) copy_info_slice(r2_p[idx], r2_l[idx], line, sizeof(line));
            pad_info_col_line(line, sizeof(line), avail_w);
            fputs(line, stdout);
        }

        if (has_sb) {
            bool on = (thumb_top >= 0 && r >= thumb_top && r <= thumb_bot);
            fputs(on ? " \033[38;5;248m▐\033[0m" : "  ", stdout);
        }

        // Optional 6-column Right Peek Gutter (only on Info 1/2 -> 2/2)
        if (right_peek_w > 0) {
            char rsrc[LINE_BUFFER_LEN] = {0};
            if (r < pn_n) copy_info_slice(pn_p[r], pn_l[r], rsrc, sizeof(rsrc));
            char rp_dim[LINE_BUFFER_LEN];
            get_slice_peek(rsrc, 0, 6, rp_dim, sizeof(rp_dim));
            fputs("\033[38;5;238m│\033[0m", stdout);
            fputs(rp_dim, stdout);
        }

        fputs("\033[K", stdout);
    }

    if (g_show_statusline) {
        char left_bar[512];
        if (has_sb) {
            snprintf(left_bar, sizeof(left_bar),
                     "\033[1;36m  ℹ️  XNU_INFO (%d/2)%s (%d-%d/%d) \033[38;5;255m[←/→] Carousel | [↑/↓/Wheel/Drag] Scroll | [r] Refresh | [i/Esc] Dashboard | [q] Quit",
                     page + 1, loading ? " (loading...)" : "",
                     g_info_scroll + 1, g_info_scroll + visible_height, total_lines);
        } else {
            snprintf(left_bar, sizeof(left_bar),
                     "\033[1;36m  ℹ️  XNU_INFO (%d/2)%s \033[38;5;255m[←/→] Carousel | [↑/↓/Wheel] Scroll | [r] Refresh | [i/Esc] Dashboard | [q] Quit",
                     page + 1, loading ? " (loading...)" : ":");
        }
        char right_badge[96];
        if (page == 0) {
            snprintf(right_badge, sizeof(right_badge), "\033[1;36m[◀ DASH | 1/2 | 2/2 ▶] \033[0m");
        } else {
            snprintf(right_badge, sizeof(right_badge), "\033[1;36m[◀ 1/2 | 2/2] \033[0m");
        }
        int lw = term_display_width(left_bar);
        int rw = term_display_width(right_badge);
        int gap = cols - lw - rw;
        if (gap < 1) gap = 1;

        printf("\033[%d;1H", rows);
        fputs("\x1b[48;5;235m\x1b[1m", stdout);
        fputs(left_bar, stdout);
        for (int i = 0; i < gap; i++) putchar(' ');
        fputs("\x1b[48;5;235m", stdout);
        fputs(right_badge, stdout);
        fputs("\x1b[K\x1b[0m", stdout);
    }
    fflush(stdout);
}

// ---------------------------------------------------------------------------
// Argument parsing
// ---------------------------------------------------------------------------
static void print_usage(const char *prog) {
    printf(
        "%s — live volume, memory, CPU, process & network monitor for macOS\n"
        "\n"
        "USAGE:\n"
        "    %s [--interval SECONDS] [--graph-cpu] [--help]\n"
        "\n"
        "OPTIONS:\n"
        "    --interval, -i SECONDS Refresh rate in seconds (default: 2.0)\n"
        "    --graph-cpu            Show CPU Activity Graph section (hidden by default)\n"
        "    --proc-icons           Show square Unicode icons in PROC header summary\n"
        "    --once, -1             Run one update cycle and exit\n"
        "    --hint                 Show memory & keybindings guide\n"
        "    --help, -h             Show this help message and exit\n"
        "\n"
        "CONTROLS:\n"
        "    <Tab> / <Shift+Tab>    Hop between sections\n"
        "    <Left> / <Right>       Cycle interface (NET) or jump between Left and Right Panes\n"
        "    <Up> / <Down> / Wheel  Navigate or scroll active list (PROC / NET / BT)\n"
        "    <Enter>                Open Process Inspector in PROC; toggle Socket Drawer in NET_PROC\n"
        "    s / S                  Cycle sort column in active table\n"
        "    r / R                  Reverse sort order in active table\n"
        "    t / T                  Toggle Session vs Cumulative bandwidth totals\n"
        "    g / G                  Toggle dual-band network graph\n"
        "    /                      Search and filter processes in PROC\n"
        "    k / K                  Kill -9 selected process in PROC (with confirmation)\n"
        "    i / I                  Toggle detailed System Info view (xnu_info)\n"
        "    <Esc>                  Exit search mode / Close modal / Return from Info\n"
        "    ? or h                 Toggle help guide overlay\n"
        "    q or Q                 Quit\n"
        "\n", prog, prog);
}

static int parse_args(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (strcmp(a, "--help") == 0 || strcmp(a, "-h") == 0) {
            print_usage(argv[0]);
            exit(0);
        } else if (strcmp(a, "--once") == 0 || strcmp(a, "-1") == 0) {
            g_once = true;
        } else if (strcmp(a, "--hint") == 0) {
            g_show_hint = true;
        } else if (strcmp(a, "--graph-cpu") == 0) {
            g_show_cpu_graph = true;
        } else if (strcmp(a, "--proc-icons") == 0) {
            g_proc_icons = true;
        } else if (strcmp(a, "--interval") == 0 || strcmp(a, "-i") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "error: %s requires a value\n", a);
                return 1;
            }
            char *end = NULL;
            double val = strtod(argv[i + 1], &end);
            if (end == argv[i + 1] || *end != '\0' || val <= 0.0 || val > 3600.0) {
                fprintf(stderr, "error: invalid interval '%s'\n", argv[i + 1]);
                return 1;
            }
            g_interval = val;
            i++;
        }
    }
    return 0;
}

// ---------------------------------------------------------------------------
// Background Network Poller Thread
// ---------------------------------------------------------------------------
static pthread_t g_net_thread;
static volatile bool g_net_running = false;

static void *net_worker_thread(void *arg) {
    (void)arg;
    while (g_net_running && g_running) {
        netmon_poll();
        int slices = (int)llround(g_interval * 10.0);
        if (slices < 10) slices = 10;
        if (slices > 50) slices = 50;
        for (int i = 0; i < slices && g_net_running && g_running; i++) {
            usleep(100000);
        }
    }
    return NULL;
}

static double get_time_sec(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (double)tv.tv_sec + (double)tv.tv_usec / 1000000.0;
}

static void cycle_refresh_rate(int dir) {
    static const double kRates[4] = { 0.5, 1.0, 2.0, 5.0 };
    int best = 2;
    double best_diff = 999.0;
    for (int i = 0; i < 4; i++) {
        double d = fabs(g_interval - kRates[i]);
        if (d < best_diff) {
            best_diff = d;
            best = i;
        }
    }
    best = (best + (dir >= 0 ? 1 : 3)) % 4;
    g_interval = kRates[best];
}

static void activate_menu_item(int item, int dir) {
    if (item == 0) {
        g_persist_settings = !g_persist_settings;
        save_xnutop_config();
    } else if (item == 1) {
        g_edge_fade_enabled = !g_edge_fade_enabled;
        netmon_set_fade_enabled(g_edge_fade_enabled);
        bluetooth_set_fade_enabled(g_edge_fade_enabled);
        save_xnutop_config_if_persisted();
    } else if (item == 2) {
        g_edge_peek_enabled = !g_edge_peek_enabled;
        g_need_render = 1;
        save_xnutop_config_if_persisted();
    } else if (item == 3) {
        g_proc_group_mode = !g_proc_group_mode;
        g_proc_selected = 0;
        g_proc_scroll = 0;
        g_proc_follow_sel = true;
        apply_process_filter();
        netmon_set_grouping(g_proc_group_mode);
        g_net_proc_scroll = 0;
        g_net_follow_sel = true;
        save_xnutop_config_if_persisted();
    } else if (item == 4) {
        cycle_refresh_rate(dir);
        save_xnutop_config_if_persisted();
    } else if (item == 5) {
        g_running = 0;
    }
}

static const char *get_active_filter_text(SectionIndex sec) {
    if (sec == SEC_NET_PROC) return netmon_get_filter();
    if (sec == SEC_BT_DEVICES) return bluetooth_get_filter();
    return g_search_query;
}

static void apply_active_filter_text(SectionIndex sec, const char *q) {
    if (sec == SEC_NET_PROC) {
        netmon_set_filter(q);
        g_net_proc_scroll = 0;
        g_net_follow_sel = true;
    } else if (sec == SEC_BT_DEVICES) {
        bluetooth_set_filter(q);
        g_bt_scroll = 0;
        g_bt_follow_sel = true;
    } else {
        snprintf(g_search_query, sizeof(g_search_query), "%s", q ? q : "");
        g_proc_selected = 0;
        g_proc_scroll = 0;
        g_proc_follow_sel = true;
        apply_process_filter();
    }
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------
int main(int argc, char **argv) {
    @autoreleasepool {
        if (!setlocale(LC_CTYPE, "") || strcmp(setlocale(LC_CTYPE, NULL), "C") == 0) {
            setlocale(LC_CTYPE, "en_US.UTF-8");
        }
        if (parse_args(argc, argv) != 0) return 1;
        g_proc_start_time = get_time_sec();
        ensure_mac_cache_dir();
        load_xnutop_config();

        signal(SIGINT, handle_int);
        signal(SIGTERM, handle_int);
        signal(SIGWINCH, handle_winch);

        setup_terminal();

        VolumeInfo *vols = NULL;
        VolumeInfo *prevVols = NULL;
        NSUInteger volCount = 0;
        NSUInteger prevVolCount = 0;

        MemoryStats currMem, prevMem;
        memset(&currMem, 0, sizeof(currMem));
        memset(&prevMem, 0, sizeof(prevMem));

        CpuGpuSnapshot cg;
        memset(&cg, 0, sizeof(cg));

        // Initial warm-up sample for CPU, memory and processes so the first render has valid deltas
        collect_memory(&currMem);
        collect_cpu_gpu(&cg, currMem.used, currMem.total);
        collect_processes(currMem.total);

        // Initialize Bluetooth monitor (skip background threads in --once mode)
        bluetooth_set_background(!g_once);
        bluetooth_init();
        bluetooth_poll();

        // Initialize and warm up network monitor
        netmon_init();
        netmon_poll();

        // Apply saved config preferences (e.g. network interface, sort orders) after init
        apply_loaded_subsys_config();

        if (!g_once) {
            g_net_running = true;
            pthread_create(&g_net_thread, NULL, net_worker_thread, NULL);
        }

        usleep(150000); // 150ms

        double last_metric_poll = 0.0;
        double last_detail_poll = 0.0;
        double last_detail_ps_poll = 0.0;
        bool first = true;
        bool need_redraw = true;

        while (g_running) {
            @autoreleasepool {
                int cols = 80, rows = 24;
                get_terminal_size(&cols, &rows);

                double now = get_time_sec();

                // Periodic hardware metrics polling (Volumes, Memory, CPU/GPU, Processes)
                if (first || (now - last_metric_poll >= g_interval)) {
                    VolumeInfo *newVols = NULL;
                    NSUInteger newVolCount = 0;
                    if (collect_volumes(&newVols, &newVolCount) != 0) {
                        newVols = NULL;
                        newVolCount = 0;
                    }
                    free_volumes(prevVols, prevVolCount);
                    prevVols = vols;
                    prevVolCount = volCount;
                    vols = newVols;
                    volCount = newVolCount;

                    prevMem = currMem;
                    if (collect_memory(&currMem) != 0) {
                        memset(&currMem, 0, sizeof(currMem));
                    }

                    collect_cpu_gpu(&cg, currMem.used, currMem.total);
                    collect_processes(currMem.total);
                    last_metric_poll = now;
                    need_redraw = true;
                }

                // Live 0.5s telemetry refresh while Process Inspector popup is open
                if (g_proc_detail_active && !g_kill_confirm_active && (now - last_detail_poll >= 0.5)) {
                    bool do_ps = (now - last_detail_ps_poll >= 5.0);
                    refresh_proc_detail_live(currMem.total, do_ps);
                    last_detail_poll = now;
                    if (do_ps) last_detail_ps_poll = now;
                    need_redraw = true;
                }

                if (g_once) {
                    bluetooth_poll();
                    netmon_poll();
                } else {
                    // Dirty flags set by background BT and netmon worker threads trigger redraws without busy 10fps polling
                    if (bluetooth_consume_dirty() || netmon_consume_dirty()) {
                        need_redraw = true;
                    }
                }

                if (need_redraw || g_need_render || g_soft_render) {
                    if (g_need_render) {
                        g_need_render = 0;
                        g_soft_render = 0;
                        fputs("\033[2J", stdout);
                    } else {
                        g_soft_render = 0;
                    }
                    need_redraw = false;

                    if (g_workspace_page > 0) {
                        render_info_screen(cols, rows,
                                           vols, volCount, first ? NULL : prevVols, prevVolCount,
                                           &currMem, first ? NULL : &prevMem, &cg);
                    } else {
                        render_all(vols, volCount, first ? NULL : prevVols, prevVolCount,
                                   &currMem, first ? NULL : &prevMem, &cg, cols, rows);
                    }
                    if (first && !g_once && !g_info_prewarmed) {
                        start_info_collection();
                    }
                    first = false;
                }

                if (g_once) break;

                // Block in poll() up to next scheduled metric/inspector tick or 200ms background check
                double time_until_poll = g_interval - (get_time_sec() - last_metric_poll);
                if (g_proc_detail_active && !g_kill_confirm_active) {
                    double det_rem = 0.5 - (get_time_sec() - last_detail_poll);
                    if (det_rem < time_until_poll) time_until_poll = det_rem;
                }
                if (time_until_poll < 0.01) time_until_poll = 0.01;
                int wait_ms = (int)(time_until_poll * 1000.0);
                int max_wait = g_proc_detail_active ? 100 : 250;
                if (wait_ms > max_wait) wait_ms = max_wait;
                if (wait_ms < 10)  wait_ms = 10;

                struct pollfd pfd;
                pfd.fd = STDIN_FILENO;
                pfd.events = POLLIN;

                if (isatty(STDIN_FILENO)) {
                    int pret = poll(&pfd, 1, wait_ms);
                    if (pret > 0 && (pfd.revents & POLLIN)) {
                        char ch = 0;
                        if (read(STDIN_FILENO, &ch, 1) == 1) {
                            need_redraw = true;

                        // Handle Info screen (xnu_info 3-page carousel: workspace_page 1 & 2)
                        if (g_workspace_page > 0) {
                            if (ch == 'q' || ch == 'Q' || ch == 3) {
                                g_running = 0;
                            } else if (ch == 'i' || ch == 'I') {
                                g_workspace_page = 0;
                                g_drag_target = DRAG_NONE;
                                g_need_render = 1;
                            } else if (ch == 'r' || ch == 'R') {
                                start_info_collection();
                            } else if (ch == '<' || ch == ',') {
                                g_workspace_page--;
                                if (g_workspace_page < 0) g_workspace_page = 0;
                                g_info_scroll = 0;
                                g_drag_target = DRAG_NONE;
                                g_need_render = 1;
                            } else if (ch == '>' || ch == '.') {
                                if (g_workspace_page < 2) {
                                    g_workspace_page++;
                                    g_info_scroll = 0;
                                    g_drag_target = DRAG_NONE;
                                    g_need_render = 1;
                                }
                            } else if (ch == 27) {
                                struct pollfd pfd2 = { STDIN_FILENO, POLLIN, 0 };
                                if (poll(&pfd2, 1, 25) > 0) {
                                    char seq[32];
                                    int n = (int)read(STDIN_FILENO, seq, sizeof(seq) - 1);
                                    if (n > 0) {
                                        seq[n] = '\0';
                                        int max_s = (g_info_total_lines > g_info_visible_lines) ? (g_info_total_lines - g_info_visible_lines) : 0;
                                        if (seq[0] == '[' && seq[1] == 'A') {
                                            if (g_info_scroll > 0) g_info_scroll--;
                                        } else if (seq[0] == '[' && seq[1] == 'B') {
                                            if (g_info_scroll < max_s) g_info_scroll++;
                                        } else if (seq[0] == '[' && seq[1] == 'D') {
                                            g_workspace_page--;
                                            if (g_workspace_page < 0) g_workspace_page = 0;
                                            g_info_scroll = 0;
                                            g_drag_target = DRAG_NONE;
                                            g_need_render = 1;
                                        } else if (seq[0] == '[' && seq[1] == 'C') {
                                            if (g_workspace_page < 2) {
                                                g_workspace_page++;
                                                g_info_scroll = 0;
                                                g_drag_target = DRAG_NONE;
                                                g_need_render = 1;
                                            }
                                        } else if (seq[0] == '[' && seq[1] == '5' && seq[2] == '~') {
                                            g_info_scroll -= g_info_visible_lines;
                                            if (g_info_scroll < 0) g_info_scroll = 0;
                                        } else if (seq[0] == '[' && seq[1] == '6' && seq[2] == '~') {
                                            g_info_scroll += g_info_visible_lines;
                                            if (g_info_scroll > max_s) g_info_scroll = max_s;
                                        } else if (seq[0] == '[' && seq[1] == 'H') {
                                            g_info_scroll = 0;
                                        } else if (seq[0] == '[' && seq[1] == 'F') {
                                            g_info_scroll = max_s;
                                        } else if (seq[0] == '[' && seq[1] == '<') {
                                            int btn = 0, px = 0, py = 0;
                                            char mode = 0;
                                            if (sscanf(seq + 2, "%d;%d;%d%c", &btn, &px, &py, &mode) == 4) {
                                                if (mode == 'm') {
                                                    g_drag_target = DRAG_NONE;
                                                } else if (mode == 'M') {
                                                    if (btn == 64 && g_info_scroll > 0) {
                                                        g_info_scroll -= 3;
                                                        if (g_info_scroll < 0) g_info_scroll = 0;
                                                    } else if (btn == 65) {
                                                        g_info_scroll += 3;
                                                        if (g_info_scroll > max_s) g_info_scroll = max_s;
                                                    } else if (btn == 0) {
                                                        if (g_info_left_peek_w > 0 && px <= g_info_left_peek_w) {
                                                            g_workspace_page--;
                                                            if (g_workspace_page < 0) g_workspace_page = 0;
                                                            g_info_scroll = 0;
                                                            g_drag_target = DRAG_NONE;
                                                            g_need_render = 1;
                                                        } else if (g_info_right_peek_w > 0 && px > cols - g_info_right_peek_w) {
                                                            if (g_workspace_page < 2) {
                                                                g_workspace_page++;
                                                                g_info_scroll = 0;
                                                                g_drag_target = DRAG_NONE;
                                                                g_need_render = 1;
                                                            }
                                                        } else if (g_info_sb_col > 0 && px >= g_info_sb_col - 1 && px <= g_info_sb_col &&
                                                                   g_info_visible_lines > 1 && max_s > 0) {
                                                            g_drag_target = DRAG_INFO;
                                                            int row_y = py - 1;
                                                            if (row_y < 0) row_y = 0;
                                                            if (row_y >= g_info_visible_lines) row_y = g_info_visible_lines - 1;
                                                            g_info_scroll = (row_y * max_s) / (g_info_visible_lines - 1);
                                                        }
                                                    } else if (btn == 32 && g_drag_target == DRAG_INFO &&
                                                               g_info_visible_lines > 1 && max_s > 0) {
                                                        int row_y = py - 1;
                                                        if (row_y < 0) row_y = 0;
                                                        if (row_y >= g_info_visible_lines) row_y = g_info_visible_lines - 1;
                                                        g_info_scroll = (row_y * max_s) / (g_info_visible_lines - 1);
                                                    }
                                                }
                                            }
                                        }
                                    }
                                } else {
                                    g_workspace_page = 0;
                                    g_drag_target = DRAG_NONE;
                                    g_need_render = 1;
                                }
                            }
                            continue;
                        }

                        // Handle Escape Menu Modal
                        if (g_menu_active) {
                            if (ch == 'q' || ch == 'Q' || ch == 3) {
                                g_running = 0;
                            } else if (ch == '\t') {
                                g_menu_selected = (g_menu_selected + 1) % MENU_ITEM_COUNT;
                            } else if (ch == '\n' || ch == '\r' || ch == ' ') {
                                activate_menu_item(g_menu_selected, +1);
                            } else if (ch == 27) {
                                struct pollfd pfd2 = { STDIN_FILENO, POLLIN, 0 };
                                if (poll(&pfd2, 1, 25) > 0) {
                                    char seq[32];
                                    int n = (int)read(STDIN_FILENO, seq, sizeof(seq) - 1);
                                    if (n > 0) {
                                        seq[n] = '\0';
                                        if (seq[0] == '[' && (seq[1] == 'A' || seq[1] == 'Z')) {
                                            g_menu_selected = (g_menu_selected + MENU_ITEM_COUNT - 1) % MENU_ITEM_COUNT;
                                        } else if (seq[0] == '[' && seq[1] == 'B') {
                                            g_menu_selected = (g_menu_selected + 1) % MENU_ITEM_COUNT;
                                        } else if (seq[0] == '[' && seq[1] == 'C') {
                                            if (g_menu_selected == 4) activate_menu_item(4, +1);
                                        } else if (seq[0] == '[' && seq[1] == 'D') {
                                            if (g_menu_selected == 4) activate_menu_item(4, -1);
                                        } else if (seq[0] == '[' && seq[1] == '<') {
                                            int btn = 0, px = 0, py = 0;
                                            char mode = 0;
                                            if (sscanf(seq + 2, "%d;%d;%d%c", &btn, &px, &py, &mode) == 4 && mode == 'M' && btn == 0) {
                                                int bx0 = g_menu_last_pad_x + 1;
                                                int bx1 = g_menu_last_pad_x + g_menu_last_box_w;
                                                bool handled = false;
                                                if (px >= bx0 && px <= bx1) {
                                                    for (int i = 0; i < 5; i++) {
                                                        int iy = g_menu_last_pad_y + g_menu_item_rel_y[i] + 1;
                                                        if (py == iy) {
                                                            g_menu_selected = i;
                                                            activate_menu_item(i, +1);
                                                            handled = true;
                                                            break;
                                                        }
                                                    }
                                                    if (!handled) {
                                                        int qtop = g_menu_last_pad_y + g_menu_item_rel_y[5] + 1;
                                                        if (py >= qtop && py <= qtop + 2) {
                                                            g_menu_selected = 5;
                                                            activate_menu_item(5, +1);
                                                            handled = true;
                                                        }
                                                    }
                                                }
                                                if (!handled && (px < bx0 || px > bx1 || py < g_menu_last_pad_y + 1)) {
                                                    g_menu_active = false;
                                                }
                                            }
                                        }
                                    }
                                } else {
                                    g_menu_active = false;
                                }
                            }
                            continue;
                        }

                        // Handle Kill Confirmation Modal
                        if (g_kill_confirm_active) {
                            if (g_kill_error[0] != '\0') {
                                g_kill_confirm_active = false;
                                g_kill_error[0] = '\0';
                                if (ch == 27) {
                                    struct pollfd pfd_esc = { STDIN_FILENO, POLLIN, 0 };
                                    while (poll(&pfd_esc, 1, 20) > 0) {
                                        char tmp[64];
                                        if (read(STDIN_FILENO, tmp, sizeof(tmp)) <= 0) break;
                                    }
                                }
                            } else if (ch == 'y' || ch == 'Y' || ch == '\n' || ch == '\r') {
                                if (kill(g_kill_target_pid, SIGKILL) == 0 || errno == ESRCH) {
                                    g_kill_confirm_active = false;
                                    g_proc_detail_active = false;
                                    g_net_detail_active = false;
                                    g_kill_error[0] = '\0';
                                    usleep(50000);
                                    collect_processes(currMem.total);
                                } else {
                                    snprintf(g_kill_error, sizeof(g_kill_error), "%s", strerror(errno));
                                }
                            } else {
                                g_kill_confirm_active = false;
                                g_kill_error[0] = '\0';
                                if (ch == 27) {
                                    struct pollfd pfd_esc = { STDIN_FILENO, POLLIN, 0 };
                                    while (poll(&pfd_esc, 1, 20) > 0) {
                                        char tmp[64];
                                        if (read(STDIN_FILENO, tmp, sizeof(tmp)) <= 0) break;
                                    }
                                }
                            }
                            continue;
                        }

                        // Handle Process Detail Inspector Modal
                        if (g_proc_detail_active) {
                            int max_s = (g_proc_detail_body_total > g_proc_detail_body_visible) ? (g_proc_detail_body_total - g_proc_detail_body_visible) : 0;
                            if (ch == 'q' || ch == 'Q' || ch == 3) {
                                g_running = 0;
                            } else if (ch == 'k' || ch == 'K') {
                                g_kill_target_pid = g_proc_detail.pid;
                                snprintf(g_kill_target_name, sizeof(g_kill_target_name), "%s", g_proc_detail.name);
                                g_kill_error[0] = '\0';
                                g_kill_confirm_active = true;
                            } else if (ch == 'r' || ch == 'R') {
                                refresh_proc_detail_live(currMem.total, true);
                                last_detail_poll = now;
                                last_detail_ps_poll = now;
                            } else if (ch == 27) {
                                struct pollfd pfd2 = { STDIN_FILENO, POLLIN, 0 };
                                if (poll(&pfd2, 1, 25) > 0) {
                                    char seq[32];
                                    int n = (int)read(STDIN_FILENO, seq, sizeof(seq) - 1);
                                    if (n > 0) {
                                        seq[n] = '\0';
                                        if (seq[0] == '[' && seq[1] == 'A') { // Up
                                            if (g_proc_detail_scroll > 0) g_proc_detail_scroll--;
                                        } else if (seq[0] == '[' && seq[1] == 'B') { // Down
                                            if (g_proc_detail_scroll < max_s) g_proc_detail_scroll++;
                                        } else if (seq[0] == '[' && seq[1] == '5' && seq[2] == '~') { // PgUp
                                            int step = g_proc_detail_body_visible / 2;
                                            if (step < 1) step = 1;
                                            g_proc_detail_scroll -= step;
                                            if (g_proc_detail_scroll < 0) g_proc_detail_scroll = 0;
                                        } else if (seq[0] == '[' && seq[1] == '6' && seq[2] == '~') { // PgDn
                                            int step = g_proc_detail_body_visible / 2;
                                            if (step < 1) step = 1;
                                            g_proc_detail_scroll += step;
                                            if (g_proc_detail_scroll > max_s) g_proc_detail_scroll = max_s;
                                        } else if (seq[0] == '[' && seq[1] == '<') { // SGR Mouse
                                            int btn = 0, px = 0, py = 0;
                                            char mode = 0;
                                            if (sscanf(seq + 2, "%d;%d;%d%c", &btn, &px, &py, &mode) == 4 && mode == 'M') {
                                                if (btn == 64) {
                                                    g_proc_detail_scroll -= 3;
                                                    if (g_proc_detail_scroll < 0) g_proc_detail_scroll = 0;
                                                } else if (btn == 65) {
                                                    g_proc_detail_scroll += 3;
                                                    if (g_proc_detail_scroll > max_s) g_proc_detail_scroll = max_s;
                                                }
                                            }
                                        }
                                    }
                                } else {
                                    g_proc_detail_active = false;
                                }
                            }
                            continue;
                        }

                        // Handle Network Process Inspector Modal
                        if (g_net_detail_active) {
                            int max_s = (g_net_detail_body_total > g_net_detail_body_visible) ? (g_net_detail_body_total - g_net_detail_body_visible) : 0;
                            if (ch == 'q' || ch == 'Q' || ch == 3) {
                                g_running = 0;
                            } else if (ch == 'k' || ch == 'K') {
                                g_kill_target_pid = g_net_detail_pid;
                                snprintf(g_kill_target_name, sizeof(g_kill_target_name), "%s", g_net_detail_name);
                                g_kill_error[0] = '\0';
                                g_kill_confirm_active = true;
                            } else if (ch == 't' || ch == 'T') {
                                NetSocketDetail socks[NETMON_MAX_SOCKETS];
                                int scnt = netmon_get_sockets_for_pid(g_net_detail_pid, socks, NETMON_MAX_SOCKETS);
                                for (int i = 0; i < scnt; i++) {
                                    char ip[64];
                                    if (extract_ip_from_endpoint(socks[i].remote, ip, sizeof(ip)) && is_public_ip(ip)) {
                                        start_net_traceroute(ip);
                                        break;
                                    }
                                }
                            } else if (ch == 27) {
                                struct pollfd pfd2 = { STDIN_FILENO, POLLIN, 0 };
                                if (poll(&pfd2, 1, 25) > 0) {
                                    char seq[32];
                                    int n = (int)read(STDIN_FILENO, seq, sizeof(seq) - 1);
                                    if (n > 0) {
                                        seq[n] = '\0';
                                        if (seq[0] == '[' && seq[1] == 'A') {
                                            if (g_net_detail_scroll > 0) g_net_detail_scroll--;
                                        } else if (seq[0] == '[' && seq[1] == 'B') {
                                            if (g_net_detail_scroll < max_s) g_net_detail_scroll++;
                                        } else if (seq[0] == '[' && seq[1] == '5' && seq[2] == '~') {
                                            int step = g_net_detail_body_visible / 2;
                                            if (step < 1) step = 1;
                                            g_net_detail_scroll -= step;
                                            if (g_net_detail_scroll < 0) g_net_detail_scroll = 0;
                                        } else if (seq[0] == '[' && seq[1] == '6' && seq[2] == '~') {
                                            int step = g_net_detail_body_visible / 2;
                                            if (step < 1) step = 1;
                                            g_net_detail_scroll += step;
                                            if (g_net_detail_scroll > max_s) g_net_detail_scroll = max_s;
                                        } else if (seq[0] == '[' && seq[1] == '<') {
                                            int btn = 0, px = 0, py = 0;
                                            char mode = 0;
                                            if (sscanf(seq + 2, "%d;%d;%d%c", &btn, &px, &py, &mode) == 4 && mode == 'M') {
                                                if (btn == 64) {
                                                    g_net_detail_scroll -= 3;
                                                    if (g_net_detail_scroll < 0) g_net_detail_scroll = 0;
                                                } else if (btn == 65) {
                                                    g_net_detail_scroll += 3;
                                                    if (g_net_detail_scroll > max_s) g_net_detail_scroll = max_s;
                                                }
                                            }
                                        }
                                    }
                                } else {
                                    g_net_detail_active = false;
                                }
                            }
                            continue;
                        }

                        // Handle Bluetooth Device Inspector Modal
                        if (g_bt_detail_active) {
                            int max_s = (g_bt_detail_body_total > g_bt_detail_body_visible) ? (g_bt_detail_body_total - g_bt_detail_body_visible) : 0;
                            if (ch == 'q' || ch == 'Q' || ch == 3) {
                                g_running = 0;
                            } else if (ch == 'r' || ch == 'R') {
                                start_mac_vendor_lookup(g_bt_detail_addr, true);
                            } else if (ch == 27) {
                                struct pollfd pfd2 = { STDIN_FILENO, POLLIN, 0 };
                                if (poll(&pfd2, 1, 25) > 0) {
                                    char seq[32];
                                    int n = (int)read(STDIN_FILENO, seq, sizeof(seq) - 1);
                                    if (n > 0) {
                                        seq[n] = '\0';
                                        if (seq[0] == '[' && seq[1] == 'A') {
                                            if (g_bt_detail_scroll > 0) g_bt_detail_scroll--;
                                        } else if (seq[0] == '[' && seq[1] == 'B') {
                                            if (g_bt_detail_scroll < max_s) g_bt_detail_scroll++;
                                        } else if (seq[0] == '[' && seq[1] == '5' && seq[2] == '~') {
                                            int step = g_bt_detail_body_visible / 2;
                                            if (step < 1) step = 1;
                                            g_bt_detail_scroll -= step;
                                            if (g_bt_detail_scroll < 0) g_bt_detail_scroll = 0;
                                        } else if (seq[0] == '[' && seq[1] == '6' && seq[2] == '~') {
                                            int step = g_bt_detail_body_visible / 2;
                                            if (step < 1) step = 1;
                                            g_bt_detail_scroll += step;
                                            if (g_bt_detail_scroll > max_s) g_bt_detail_scroll = max_s;
                                        } else if (seq[0] == '[' && seq[1] == '<') {
                                            int btn = 0, px = 0, py = 0;
                                            char mode = 0;
                                            if (sscanf(seq + 2, "%d;%d;%d%c", &btn, &px, &py, &mode) == 4 && mode == 'M') {
                                                if (btn == 64) {
                                                    g_bt_detail_scroll -= 3;
                                                    if (g_bt_detail_scroll < 0) g_bt_detail_scroll = 0;
                                                } else if (btn == 65) {
                                                    g_bt_detail_scroll += 3;
                                                    if (g_bt_detail_scroll > max_s) g_bt_detail_scroll = max_s;
                                                }
                                            }
                                        }
                                    }
                                } else {
                                    g_bt_detail_active = false;
                                }
                            }
                            continue;
                        }

                        // Handle Help Modal
                        if (g_show_hint) {
                            if (ch == 'q' || ch == 'Q' || ch == 3) {
                                g_running = 0;
                            } else {
                                g_show_hint = false;
                                if (ch == 27) {
                                    struct pollfd pfd_esc = { STDIN_FILENO, POLLIN, 0 };
                                    while (poll(&pfd_esc, 1, 20) > 0) {
                                        char tmp[64];
                                        if (read(STDIN_FILENO, tmp, sizeof(tmp)) <= 0) break;
                                    }
                                }
                            }
                            continue;
                        }

                        // Handle universal incremental search typing mode (PROC / NET_PROC / BLUETOOTH)
                        if (g_proc_search_mode) {
                            if (ch == 3) {
                                g_running = 0;
                            } else if (ch == '\n' || ch == '\r') {
                                g_proc_search_mode = false;
                            } else if (ch == 127 || ch == 8) {
                                char tmp[64];
                                snprintf(tmp, sizeof(tmp), "%s", get_active_filter_text(g_search_target_sec));
                                size_t sl = strlen(tmp);
                                if (sl > 0) {
                                    tmp[sl - 1] = '\0';
                                    apply_active_filter_text(g_search_target_sec, tmp);
                                }
                            } else if (ch == 27) {
                                struct pollfd pfd2 = { STDIN_FILENO, POLLIN, 0 };
                                if (poll(&pfd2, 1, 25) > 0) {
                                    char seq[32];
                                    int n = (int)read(STDIN_FILENO, seq, sizeof(seq) - 1);
                                    if (n > 0) {
                                        seq[n] = '\0';
                                        if (seq[0] == '[' && seq[1] == 'A') {
                                            if (g_search_target_sec == SEC_PROC) {
                                                g_proc_follow_sel = true;
                                                if (g_proc_selected > 0) g_proc_selected--;
                                            } else if (g_search_target_sec == SEC_NET_PROC) {
                                                g_net_follow_sel = true;
                                                netmon_select_prev();
                                            } else if (g_search_target_sec == SEC_BT_DEVICES) {
                                                g_bt_follow_sel = true;
                                                bluetooth_select_prev();
                                            }
                                        } else if (seq[0] == '[' && seq[1] == 'B') {
                                            if (g_search_target_sec == SEC_PROC) {
                                                g_proc_follow_sel = true;
                                                if (g_proc_selected < g_filtered_count - 1) g_proc_selected++;
                                            } else if (g_search_target_sec == SEC_NET_PROC) {
                                                g_net_follow_sel = true;
                                                netmon_select_next();
                                            } else if (g_search_target_sec == SEC_BT_DEVICES) {
                                                g_bt_follow_sel = true;
                                                bluetooth_select_next();
                                            }
                                        }
                                    }
                                } else {
                                    g_proc_search_mode = false;
                                    apply_active_filter_text(g_search_target_sec, "");
                                }
                            } else if (ch >= 32 && ch < 127) {
                                char tmp[64];
                                snprintf(tmp, sizeof(tmp), "%s", get_active_filter_text(g_search_target_sec));
                                size_t sl = strlen(tmp);
                                if (sl + 1 < sizeof(tmp)) {
                                    tmp[sl] = ch;
                                    tmp[sl + 1] = '\0';
                                    apply_active_filter_text(g_search_target_sec, tmp);
                                }
                            }
                            continue;
                        }

                        if (ch == 'q' || ch == 'Q' || ch == 3) {
                            g_running = 0;
                        } else if (ch == '\t') { // Tab
                            g_current_section = next_visible_section(g_current_section);
                        } else if (ch == '/') { // Start universal filter on focused table (or jump to PROC)
                            if (g_current_section != SEC_PROC &&
                                g_current_section != SEC_NET_PROC &&
                                g_current_section != SEC_BT_DEVICES) {
                                g_current_section = SEC_PROC;
                            }
                            g_search_target_sec = g_current_section;
                            g_proc_search_mode = true;
                        } else if (ch == 'k' || ch == 'K') { // Kill -9 selected PROC
                            if (g_current_section == SEC_PROC && g_filtered_count > 0 &&
                                g_proc_selected >= 0 && g_proc_selected < g_filtered_count &&
                                g_filtered_procs[g_proc_selected].pid > 0) {
                                g_kill_target_pid = g_filtered_procs[g_proc_selected].pid;
                                snprintf(g_kill_target_name, sizeof(g_kill_target_name), "%s", g_filtered_procs[g_proc_selected].name);
                                g_kill_error[0] = '\0';
                                g_kill_confirm_active = true;
                            }
                        } else if (ch == 'i' || ch == 'I') { // Jump to Info 1/2 in carousel
                            if (!g_info_prewarmed) start_info_collection();
                            g_workspace_page = 1;
                            g_info_scroll = 0;
                            g_drag_target = DRAG_NONE;
                            g_need_render = 1;
                        } else if (ch == '>') { // Step right into Info carousel
                            if (!g_zoomed) {
                                if (!g_info_prewarmed) start_info_collection();
                                g_workspace_page = 1;
                                g_info_scroll = 0;
                                g_drag_target = DRAG_NONE;
                                g_need_render = 1;
                            }
                        } else if (ch == '[') { // Previous network interface
                            netmon_prev_interface();
                            save_xnutop_config_if_persisted();
                        } else if (ch == ']') { // Next network interface
                            netmon_next_interface();
                            save_xnutop_config_if_persisted();
                        } else if (ch == 's' || ch == 'S') { // Cycle Sort
                            if (g_current_section == SEC_PROC) {
                                g_proc_sort_col = (g_proc_sort_col + 1) % 5;
                                qsort(g_filtered_procs, (size_t)g_filtered_count, sizeof(ProcessEntry), proc_compare);
                            } else if (g_current_section == SEC_NET_PROC) {
                                netmon_cycle_sort();
                            } else if (g_current_section == SEC_BT_DEVICES) {
                                bluetooth_cycle_sort();
                            }
                            save_xnutop_config_if_persisted();
                        } else if (ch == 'r' || ch == 'R') { // Reverse sort
                            if (g_current_section == SEC_PROC) {
                                g_proc_sort_asc = !g_proc_sort_asc;
                                qsort(g_filtered_procs, (size_t)g_filtered_count, sizeof(ProcessEntry), proc_compare);
                            } else if (g_current_section == SEC_NET_PROC) {
                                netmon_toggle_sort_dir();
                            } else if (g_current_section == SEC_BT_DEVICES) {
                                bluetooth_toggle_sort_dir();
                            }
                            save_xnutop_config_if_persisted();
                        } else if (ch == 'c') { // Toggle CPU TOTAL vs PER CORE in PROC, or Sort CONN in NET
                            if (g_current_section == SEC_PROC) {
                                g_proc_cpu_per_core = !g_proc_cpu_per_core;
                            } else if (g_current_section == SEC_NET_PROC) {
                                netmon_set_sort(NET_SORT_CONNS);
                            }
                            save_xnutop_config_if_persisted();
                        } else if (ch == 'C') { // Sort by CPU% (proc) or CONN (net)
                            if (g_current_section == SEC_PROC) {
                                if (g_proc_sort_col == 0) g_proc_sort_asc = !g_proc_sort_asc;
                                else { g_proc_sort_col = 0; g_proc_sort_asc = 0; }
                                qsort(g_filtered_procs, (size_t)g_filtered_count, sizeof(ProcessEntry), proc_compare);
                            } else if (g_current_section == SEC_NET_PROC) {
                                netmon_set_sort(NET_SORT_CONNS);
                            }
                            save_xnutop_config_if_persisted();
                        } else if (ch == 'm' || ch == 'M') { // Sort by MEM%
                            if (g_current_section == SEC_PROC) {
                                if (g_proc_sort_col == 1) g_proc_sort_asc = !g_proc_sort_asc;
                                else { g_proc_sort_col = 1; g_proc_sort_asc = 0; }
                                qsort(g_filtered_procs, (size_t)g_filtered_count, sizeof(ProcessEntry), proc_compare);
                                save_xnutop_config_if_persisted();
                            }
                        } else if (ch == 'p' || ch == 'P') { // Sort by PID (proc/net) or TYPE (bt)
                            if (g_current_section == SEC_PROC) {
                                if (g_proc_sort_col == 2) g_proc_sort_asc = !g_proc_sort_asc;
                                else { g_proc_sort_col = 2; g_proc_sort_asc = 0; }
                                qsort(g_filtered_procs, (size_t)g_filtered_count, sizeof(ProcessEntry), proc_compare);
                            } else if (g_current_section == SEC_NET_PROC) {
                                netmon_set_sort(NET_SORT_PID);
                            } else if (g_current_section == SEC_BT_DEVICES) {
                                bluetooth_set_sort(BT_SORT_TYPE);
                            }
                            save_xnutop_config_if_persisted();
                        } else if (ch == 'n' || ch == 'N') { // Sort by Name
                            if (g_current_section == SEC_PROC) {
                                if (g_proc_sort_col == 3) g_proc_sort_asc = !g_proc_sort_asc;
                                else { g_proc_sort_col = 3; g_proc_sort_asc = 0; }
                                qsort(g_filtered_procs, (size_t)g_filtered_count, sizeof(ProcessEntry), proc_compare);
                            } else if (g_current_section == SEC_NET_PROC) {
                                netmon_set_sort(NET_SORT_NAME);
                            } else if (g_current_section == SEC_BT_DEVICES) {
                                bluetooth_set_sort(BT_SORT_NAME);
                            }
                            save_xnutop_config_if_persisted();
                        } else if (ch == 'd' || ch == 'D') { // Sort by DOWN rate
                            if (g_current_section == SEC_NET_PROC) {
                                netmon_set_sort(NET_SORT_DOWN_RATE);
                                save_xnutop_config_if_persisted();
                            }
                        } else if (ch == 'u' || ch == 'U') { // Sort by UP rate (net) or GPU% (proc)
                            if (g_current_section == SEC_PROC) {
                                if (g_proc_sort_col == 4) g_proc_sort_asc = !g_proc_sort_asc;
                                else { g_proc_sort_col = 4; g_proc_sort_asc = 0; }
                                qsort(g_filtered_procs, (size_t)g_filtered_count, sizeof(ProcessEntry), proc_compare);
                                save_xnutop_config_if_persisted();
                            } else if (g_current_section == SEC_NET_PROC) {
                                netmon_set_sort(NET_SORT_UP_RATE);
                                save_xnutop_config_if_persisted();
                            }
                        } else if (ch == 'x' || ch == 'X') { // Sort by TOT RX
                            if (g_current_section == SEC_NET_PROC) {
                                netmon_set_sort(NET_SORT_TOTAL_RX);
                                save_xnutop_config_if_persisted();
                            }
                        } else if (ch == 'y' || ch == 'Y') { // Sort by TOT TX
                            if (g_current_section == SEC_NET_PROC) {
                                netmon_set_sort(NET_SORT_TOTAL_TX);
                                save_xnutop_config_if_persisted();
                            }
                        } else if (ch == 't' || ch == 'T') { // Toggle totals (net) or Sort by STATUS (bt)
                            if (g_current_section == SEC_NET_PROC) {
                                netmon_toggle_totals();
                            } else if (g_current_section == SEC_BT_DEVICES) {
                                bluetooth_set_sort(BT_SORT_STATUS);
                            }
                            save_xnutop_config_if_persisted();
                        } else if (ch == 'a' || ch == 'A') { // Sort by ADDRESS (bt)
                            if (g_current_section == SEC_BT_DEVICES) {
                                bluetooth_set_sort(BT_SORT_ADDR);
                                save_xnutop_config_if_persisted();
                            }
                        } else if (ch == 'b' || ch == 'B') { // Sort by BATTERY (bt)
                            if (g_current_section == SEC_BT_DEVICES) {
                                bluetooth_set_sort(BT_SORT_BATTERY);
                                save_xnutop_config_if_persisted();
                            }
                        } else if (ch == 'l' || ch == 'L') { // Toggle bottom statusline
                            g_show_statusline = !g_show_statusline;
                            g_need_render = 1;
                            save_xnutop_config_if_persisted();
                        } else if (ch == 'z' || ch == 'Z') { // Toggle fullscreen tmux-style zoom for PROC / NET_PROC / BLUETOOTH
                            if (g_zoomed) {
                                g_zoomed = false;
                                g_need_render = 1;
                            } else if (g_current_section == SEC_PROC ||
                                       g_current_section == SEC_NET_PROC ||
                                       g_current_section == SEC_BT_DEVICES) {
                                g_zoomed = true;
                                g_zoom_section = g_current_section;
                                g_need_render = 1;
                            }
                        } else if (ch == 'g' || ch == 'G') { // Contextual: group helpers (PROC/NET), BT sparkline, or net chart
                            if (g_current_section == SEC_PROC) {
                                g_proc_group_mode = !g_proc_group_mode;
                                g_proc_selected = 0;
                                g_proc_scroll = 0;
                                g_proc_follow_sel = true;
                                apply_process_filter();
                                save_xnutop_config_if_persisted();
                            } else if (g_current_section == SEC_NET_PROC) {
                                netmon_toggle_grouping();
                                g_net_proc_scroll = 0;
                                g_net_follow_sel = true;
                                save_xnutop_config_if_persisted();
                            } else if (g_current_section == SEC_BT_DEVICES) {
                                bluetooth_toggle_sparkline();
                                save_xnutop_config_if_persisted();
                            } else {
                                netmon_toggle_chart();
                                save_xnutop_config_if_persisted();
                            }
                        } else if (ch == ' ') { // Expand / collapse selected process group
                            if (g_current_section == SEC_PROC && g_proc_group_mode) {
                                toggle_proc_selected_group_expand();
                            } else if (g_current_section == SEC_NET_PROC && netmon_is_grouping()) {
                                netmon_toggle_selected_group_expand();
                            }
                        } else if (ch == '\n' || ch == '\r') {
                            if (g_current_section == SEC_PROC &&
                                g_filtered_count > 0 && g_proc_selected >= 0 && g_proc_selected < g_filtered_count) {
                                if (g_filtered_procs[g_proc_selected].pid <= 0) {
                                    toggle_proc_selected_group_expand();
                                } else {
                                    open_proc_detail(&g_filtered_procs[g_proc_selected], currMem.total);
                                    last_detail_poll = now;
                                    last_detail_ps_poll = now;
                                }
                            } else if (g_current_section == SEC_NET_PROC) {
                                if (netmon_is_selected_group_parent()) {
                                    netmon_toggle_selected_group_expand();
                                } else {
                                    NetProcessRecord sel_np;
                                    if (netmon_get_selected_proc(&sel_np)) {
                                        open_net_detail(&sel_np);
                                    }
                                }
                            } else if (g_current_section == SEC_BT_DEVICES) {
                                BtDeviceRecord sel_bt;
                                if (bluetooth_get_selected_device(&sel_bt)) {
                                    open_bt_detail(&sel_bt);
                                }
                            }
                        } else if (ch == '?' || ch == 'h' || ch == 'H') {
                            g_show_hint = !g_show_hint;
                        } else if (ch == 27) { // Escape sequence
                            struct pollfd pfd2 = { STDIN_FILENO, POLLIN, 0 };
                            if (poll(&pfd2, 1, 25) > 0) {
                                char seq[32];
                                int n = (int)read(STDIN_FILENO, seq, sizeof(seq) - 1);
                                if (n > 0) {
                                    seq[n] = '\0';
                                    if (seq[0] == '[' && seq[1] == 'Z') { // Shift+Tab
                                        g_current_section = prev_visible_section(g_current_section);
                                    } else if (seq[0] == '[' && seq[1] == 'A') { // Up arrow
                                        if (g_current_section == SEC_PROC) {
                                            g_proc_follow_sel = true;
                                            if (g_proc_selected > 0) g_proc_selected--;
                                        } else if (g_current_section == SEC_NET_PROC) {
                                            g_net_follow_sel = true;
                                            netmon_select_prev();
                                        } else if (g_current_section == SEC_BT_DEVICES) {
                                            g_bt_follow_sel = true;
                                            bluetooth_select_prev();
                                        }
                                    } else if (seq[0] == '[' && seq[1] == 'B') { // Down arrow
                                        if (g_current_section == SEC_PROC) {
                                            g_proc_follow_sel = true;
                                            if (g_proc_selected < g_filtered_count - 1) g_proc_selected++;
                                        } else if (g_current_section == SEC_NET_PROC) {
                                            g_net_follow_sel = true;
                                            netmon_select_next();
                                        } else if (g_current_section == SEC_BT_DEVICES) {
                                            g_bt_follow_sel = true;
                                            bluetooth_select_next();
                                        }
                                    } else if (seq[0] == '[' && seq[1] == 'C') { // Right arrow (Option A carousel)
                                        if (!g_zoomed) {
                                            if (g_current_section < SEC_PROC) {
                                                g_current_section = SEC_PROC;
                                            } else {
                                                if (!g_info_prewarmed) start_info_collection();
                                                g_workspace_page = 1;
                                                g_info_scroll = 0;
                                                g_drag_target = DRAG_NONE;
                                                g_need_render = 1;
                                            }
                                        }
                                    } else if (seq[0] == '[' && seq[1] == 'D') { // Left arrow (Option A)
                                        if (!g_zoomed && g_current_section >= SEC_PROC) {
                                            g_current_section = SEC_CPU_CORES;
                                        }
                                    } else if (seq[0] == '[' && seq[1] == '<') { // SGR Mouse
                                        int btn = 0, px = 0, py = 0;
                                        char mode = 0;
                                        if (sscanf(seq + 2, "%d;%d;%d%c", &btn, &px, &py, &mode) == 4) {
                                            int cur_left_w = g_last_left_w;
                                            int cur_right_w = g_last_right_w;
                                            int cur_peek_r = g_last_right_peek;
                                            int right_sb_max = cols - cur_peek_r;
                                            if (mode == 'm') {
                                                g_drag_target = DRAG_NONE;
                                            } else if (mode == 'M' && (btn == 64 || btn == 65)) {
                                                // Mouse wheel scroll up (-3) / down (+3)
                                                int delta = (btn == 64) ? -3 : 3;
                                                if (g_zoomed) {
                                                    if (g_zoom_section == SEC_PROC) {
                                                        int max_s = (g_filtered_count > g_last_proc_avail) ? (g_filtered_count - g_last_proc_avail) : 0;
                                                        g_proc_follow_sel = false;
                                                        g_proc_scroll += delta;
                                                        if (g_proc_scroll < 0) g_proc_scroll = 0;
                                                        if (g_proc_scroll > max_s) g_proc_scroll = max_s;
                                                    } else if (g_zoom_section == SEC_NET_PROC) {
                                                        int tot = netmon_get_proc_count();
                                                        int max_s = (tot > g_last_net_visible) ? (tot - g_last_net_visible) : 0;
                                                        g_net_follow_sel = false;
                                                        g_net_proc_scroll += delta;
                                                        if (g_net_proc_scroll < 0) g_net_proc_scroll = 0;
                                                        if (g_net_proc_scroll > max_s) g_net_proc_scroll = max_s;
                                                    } else if (g_zoom_section == SEC_BT_DEVICES) {
                                                        int tot = bluetooth_get_count();
                                                        int max_s = (tot > g_last_bt_visible) ? (tot - g_last_bt_visible) : 0;
                                                        g_bt_follow_sel = false;
                                                        g_bt_scroll += delta;
                                                        if (g_bt_scroll < 0) g_bt_scroll = 0;
                                                        if (g_bt_scroll > max_s) g_bt_scroll = max_s;
                                                    }
                                                } else if (cols >= 120 && px > cur_left_w + 1) {
                                                    if (py >= g_sec_start[SEC_PROC] - g_view_scroll + 1 && py <= g_sec_end[SEC_PROC] - g_view_scroll + 1) {
                                                        int max_s = (g_filtered_count > g_last_proc_avail) ? (g_filtered_count - g_last_proc_avail) : 0;
                                                        g_proc_follow_sel = false;
                                                        g_proc_scroll += delta;
                                                        if (g_proc_scroll < 0) g_proc_scroll = 0;
                                                        if (g_proc_scroll > max_s) g_proc_scroll = max_s;
                                                    } else if (py >= g_sec_start[SEC_NET_PROC] - g_view_scroll + 1) {
                                                        int tot = netmon_get_proc_count();
                                                        int max_s = (tot > g_last_net_visible) ? (tot - g_last_net_visible) : 0;
                                                        g_net_follow_sel = false;
                                                        g_net_proc_scroll += delta;
                                                        if (g_net_proc_scroll < 0) g_net_proc_scroll = 0;
                                                        if (g_net_proc_scroll > max_s) g_net_proc_scroll = max_s;
                                                    }
                                                } else if (cols >= 120) {
                                                    if (py >= g_sec_start[SEC_BT_DEVICES] - g_view_scroll + 1) {
                                                        int tot = bluetooth_get_count();
                                                        int max_s = (tot > g_last_bt_visible) ? (tot - g_last_bt_visible) : 0;
                                                        g_bt_follow_sel = false;
                                                        g_bt_scroll += delta;
                                                        if (g_bt_scroll < 0) g_bt_scroll = 0;
                                                        if (g_bt_scroll > max_s) g_bt_scroll = max_s;
                                                    }
                                                } else {
                                                    if (py >= g_sec_start[SEC_BT_DEVICES] - g_view_scroll + 1 && py <= g_sec_end[SEC_BT_DEVICES] - g_view_scroll + 1) {
                                                        int tot = bluetooth_get_count();
                                                        int max_s = (tot > g_last_bt_visible) ? (tot - g_last_bt_visible) : 0;
                                                        g_bt_follow_sel = false;
                                                        g_bt_scroll += delta;
                                                        if (g_bt_scroll < 0) g_bt_scroll = 0;
                                                        if (g_bt_scroll > max_s) g_bt_scroll = max_s;
                                                    } else if (py >= g_sec_start[SEC_PROC] - g_view_scroll + 1 && py <= g_sec_end[SEC_PROC] - g_view_scroll + 1) {
                                                        int max_s = (g_filtered_count > g_last_proc_avail) ? (g_filtered_count - g_last_proc_avail) : 0;
                                                        g_proc_follow_sel = false;
                                                        g_proc_scroll += delta;
                                                        if (g_proc_scroll < 0) g_proc_scroll = 0;
                                                        if (g_proc_scroll > max_s) g_proc_scroll = max_s;
                                                    } else if (py >= g_sec_start[SEC_NET_PROC] - g_view_scroll + 1) {
                                                        int tot = netmon_get_proc_count();
                                                        int max_s = (tot > g_last_net_visible) ? (tot - g_last_net_visible) : 0;
                                                        g_net_follow_sel = false;
                                                        g_net_proc_scroll += delta;
                                                        if (g_net_proc_scroll < 0) g_net_proc_scroll = 0;
                                                        if (g_net_proc_scroll > max_s) g_net_proc_scroll = max_s;
                                                    }
                                                }
                                            } else if (mode == 'M' && btn == 0) {
                                                if (!g_zoomed && cur_peek_r > 0 && px >= cols - 6) {
                                                    if (!g_info_prewarmed) start_info_collection();
                                                    g_workspace_page = 1;
                                                    g_info_scroll = 0;
                                                    g_drag_target = DRAG_NONE;
                                                    g_need_render = 1;
                                                } else if (g_zoomed) {
                                                    if (g_zoom_section == SEC_PROC) {
                                                        int row_idx = py - 4;
                                                        if (row_idx >= 0) {
                                                            if (px >= cols - 1 && g_last_proc_avail > 1) {
                                                                int max_s = (g_filtered_count > g_last_proc_avail) ? (g_filtered_count - g_last_proc_avail) : 0;
                                                                g_drag_target = DRAG_PROC;
                                                                g_proc_follow_sel = false;
                                                                g_proc_scroll = (row_idx * max_s) / (g_last_proc_avail - 1);
                                                                if (g_proc_scroll > max_s) g_proc_scroll = max_s;
                                                            } else if (g_proc_scroll + row_idx < g_filtered_count) {
                                                                g_proc_follow_sel = true;
                                                                g_proc_selected = g_proc_scroll + row_idx;
                                                            }
                                                        }
                                                    } else if (g_zoom_section == SEC_NET_PROC) {
                                                        int row_idx = py - 4;
                                                        if (row_idx >= 0) {
                                                            if (px >= cols - 1 && g_last_net_visible > 1) {
                                                                int tot = netmon_get_proc_count();
                                                                int max_s = (tot > g_last_net_visible) ? (tot - g_last_net_visible) : 0;
                                                                g_drag_target = DRAG_NET_PROC;
                                                                g_net_follow_sel = false;
                                                                g_net_proc_scroll = (row_idx * max_s) / (g_last_net_visible - 1);
                                                                if (g_net_proc_scroll > max_s) g_net_proc_scroll = max_s;
                                                            } else {
                                                                g_net_follow_sel = true;
                                                                netmon_select_index(g_net_proc_scroll + row_idx);
                                                            }
                                                        }
                                                    } else if (g_zoom_section == SEC_BT_DEVICES) {
                                                        if (py == 2) {
                                                            BtSortColumn click_col;
                                                            if (bluetooth_sort_col_at_x(cols, px, &click_col)) {
                                                                bluetooth_set_sort(click_col);
                                                                save_xnutop_config_if_persisted();
                                                            }
                                                        } else {
                                                            int row_idx = py - 4;
                                                            if (row_idx >= 0) {
                                                                if (px >= cols - 1 && g_last_bt_visible > 1) {
                                                                    int tot = bluetooth_get_count();
                                                                    int max_s = (tot > g_last_bt_visible) ? (tot - g_last_bt_visible) : 0;
                                                                    g_drag_target = DRAG_BT;
                                                                    g_bt_follow_sel = false;
                                                                    g_bt_scroll = (row_idx * max_s) / (g_last_bt_visible - 1);
                                                                    if (g_bt_scroll > max_s) g_bt_scroll = max_s;
                                                                } else {
                                                                    g_bt_follow_sel = true;
                                                                    bluetooth_select_index(g_bt_scroll + row_idx);
                                                                }
                                                            }
                                                        }
                                                    }
                                                } else if (cols >= 120 && px > cur_left_w + 1) {
                                                    // Click on Right pane (PROC 50%, NET_PROC 50%)
                                                    if (py >= g_sec_start[SEC_PROC] - g_view_scroll + 1 && py <= g_sec_end[SEC_PROC] - g_view_scroll + 1) {
                                                        g_current_section = SEC_PROC;
                                                        int proc_hdr_row = g_sec_start[SEC_PROC] - g_view_scroll + 2;
                                                        if (py == proc_hdr_row) {
                                                            int right_w = cur_right_w;
                                                            int rx = px - (cur_left_w + 3);
                                                            int pid_col_w = 6, name_col_w = 16, cpu_col_w = 7, gpu_col_w = 7, mem_col_w = 7, bytes_col_w = 11;
                                                            proc_compute_col_widths(right_w, &pid_col_w, &name_col_w, &cpu_col_w, &gpu_col_w, &mem_col_w, &bytes_col_w);
                                                            int p_pid_end  = 2 + pid_col_w;
                                                            int p_name_end = p_pid_end + 1 + name_col_w;
                                                            int p_cpu_end  = p_name_end + 1 + cpu_col_w;
                                                            int p_gpu_end  = p_cpu_end + 1 + gpu_col_w;
                                                            int p_mem_end  = p_gpu_end + 1 + mem_col_w;

                                                            if (rx >= 2 && rx <= p_pid_end) {
                                                                if (g_proc_sort_col == 2) g_proc_sort_asc = !g_proc_sort_asc;
                                                                else { g_proc_sort_col = 2; g_proc_sort_asc = 0; }
                                                            } else if (rx > p_pid_end && rx <= p_name_end) {
                                                                if (g_proc_sort_col == 3) g_proc_sort_asc = !g_proc_sort_asc;
                                                                else { g_proc_sort_col = 3; g_proc_sort_asc = 0; }
                                                            } else if (rx > p_name_end && rx <= p_cpu_end) {
                                                                if (g_proc_sort_col == 0) g_proc_sort_asc = !g_proc_sort_asc;
                                                                else { g_proc_sort_col = 0; g_proc_sort_asc = 0; }
                                                            } else if (rx > p_cpu_end && rx <= p_gpu_end) {
                                                                if (g_proc_sort_col == 4) g_proc_sort_asc = !g_proc_sort_asc;
                                                                else { g_proc_sort_col = 4; g_proc_sort_asc = 0; }
                                                            } else if (rx > p_gpu_end && rx <= p_mem_end) {
                                                                if (g_proc_sort_col == 1) g_proc_sort_asc = !g_proc_sort_asc;
                                                                else { g_proc_sort_col = 1; g_proc_sort_asc = 0; }
                                                            }
                                                            qsort(g_filtered_procs, (size_t)g_filtered_count, sizeof(ProcessEntry), proc_compare);
                                                            save_xnutop_config_if_persisted();
                                                        } else {
                                                            int row_idx = py - (g_sec_start[SEC_PROC] - g_view_scroll + 4);
                                                            if (row_idx >= 0) {
                                                                if (px >= right_sb_max - 1 && px <= right_sb_max && g_last_proc_avail > 1) {
                                                                    int max_s = (g_filtered_count > g_last_proc_avail) ? (g_filtered_count - g_last_proc_avail) : 0;
                                                                    g_drag_target = DRAG_PROC;
                                                                    g_proc_follow_sel = false;
                                                                    g_proc_scroll = (row_idx * max_s) / (g_last_proc_avail - 1);
                                                                    if (g_proc_scroll > max_s) g_proc_scroll = max_s;
                                                                } else if (g_proc_scroll + row_idx < g_filtered_count) {
                                                                    g_proc_follow_sel = true;
                                                                    g_proc_selected = g_proc_scroll + row_idx;
                                                                }
                                                            }
                                                        }
                                                    } else if (py >= g_sec_start[SEC_NET_PROC] - g_view_scroll + 1) {
                                                        g_current_section = SEC_NET_PROC;
                                                        int net_hdr_row = g_sec_start[SEC_NET_PROC] - g_view_scroll + 2;
                                                        if (py == net_hdr_row) {
                                                            int rx = px - (cur_left_w + 3);
                                                            int pid_w = 6, conn_w = 4, down_w = 10, up_w = 10, rx_w = 8, tx_w = 8, meter_w = 8;
                                                            int fixed = 2 + pid_w + 1 + 1 + conn_w + 1 + down_w + 1 + up_w + 1 + rx_w + 1 + tx_w + 2 + meter_w + 2;
                                                            int right_w = cur_right_w;
                                                            int name_w = right_w - fixed;
                                                            if (name_w < 14) name_w = 14;

                                                            int c_pid_start = 2;
                                                            int c_pid_end   = c_pid_start + pid_w;
                                                            int c_name_start = c_pid_end + 1;
                                                            int c_name_end   = c_name_start + name_w;
                                                            int c_conn_start = c_name_end + 1;
                                                            int c_conn_end   = c_conn_start + conn_w;
                                                            int c_down_start = c_conn_end + 1;
                                                            int c_down_end   = c_down_start + down_w;
                                                            int c_up_start   = c_down_end + 1;
                                                            int c_up_end     = c_up_start + up_w;
                                                            int c_rx_start   = c_up_end + 1;
                                                            int c_rx_end     = c_rx_start + rx_w;
                                                            int c_tx_start   = c_rx_end + 1;
                                                            int c_tx_end     = c_tx_start + tx_w;

                                                            if (rx >= c_pid_start && rx <= c_pid_end) {
                                                                netmon_set_sort(NET_SORT_PID);
                                                            } else if (rx >= c_name_start && rx <= c_name_end) {
                                                                netmon_set_sort(NET_SORT_NAME);
                                                            } else if (rx >= c_conn_start && rx <= c_conn_end) {
                                                                netmon_set_sort(NET_SORT_CONNS);
                                                            } else if (rx >= c_down_start && rx <= c_down_end) {
                                                                netmon_set_sort(NET_SORT_DOWN_RATE);
                                                            } else if (rx >= c_up_start && rx <= c_up_end) {
                                                                netmon_set_sort(NET_SORT_UP_RATE);
                                                            } else if (rx >= c_rx_start && rx <= c_rx_end) {
                                                                netmon_set_sort(NET_SORT_TOTAL_RX);
                                                            } else if (rx >= c_tx_start && rx <= c_tx_end) {
                                                                netmon_set_sort(NET_SORT_TOTAL_TX);
                                                            }
                                                            save_xnutop_config_if_persisted();
                                                        } else {
                                                            int row_idx = py - (g_sec_start[SEC_NET_PROC] - g_view_scroll + 4);
                                                            if (row_idx >= 0) {
                                                                if (px >= right_sb_max - 1 && px <= right_sb_max && g_last_net_visible > 1) {
                                                                    int tot = netmon_get_proc_count();
                                                                    int max_s = (tot > g_last_net_visible) ? (tot - g_last_net_visible) : 0;
                                                                    g_drag_target = DRAG_NET_PROC;
                                                                    g_net_follow_sel = false;
                                                                    g_net_proc_scroll = (row_idx * max_s) / (g_last_net_visible - 1);
                                                                    if (g_net_proc_scroll > max_s) g_net_proc_scroll = max_s;
                                                                } else {
                                                                    g_net_follow_sel = true;
                                                                    netmon_select_index(g_net_proc_scroll + row_idx);
                                                                }
                                                            }
                                                        }
                                                    }
                                                } else {
                                                    // Click on Left pane (VOLUMES, MEMORY, CPU_CORES, CPU_GRAPH, NET_CHART, BLUETOOTH)
                                                    if (py >= g_sec_start[SEC_VOLUMES] - g_view_scroll + 1 && py <= g_sec_end[SEC_VOLUMES] - g_view_scroll + 1) {
                                                        g_current_section = SEC_VOLUMES;
                                                    } else if (py >= g_sec_start[SEC_MEMORY] - g_view_scroll + 1 && py <= g_sec_end[SEC_MEMORY] - g_view_scroll + 1) {
                                                        g_current_section = SEC_MEMORY;
                                                    } else if (py >= g_sec_start[SEC_CPU_CORES] - g_view_scroll + 1 && py <= g_sec_end[SEC_CPU_CORES] - g_view_scroll + 1) {
                                                        g_current_section = SEC_CPU_CORES;
                                                    } else if (g_show_cpu_graph && g_sec_start[SEC_CPU_GRAPH] >= 0 &&
                                                               py >= g_sec_start[SEC_CPU_GRAPH] - g_view_scroll + 1 && py <= g_sec_end[SEC_CPU_GRAPH] - g_view_scroll + 1) {
                                                        g_current_section = SEC_CPU_GRAPH;
                                                    } else if (py >= g_sec_start[SEC_NET_CHART] - g_view_scroll + 1 && py <= g_sec_end[SEC_NET_CHART] - g_view_scroll + 1) {
                                                        g_current_section = SEC_NET_CHART;
                                                        int net_chart_hdr_row = g_sec_start[SEC_NET_CHART] - g_view_scroll + 1;
                                                        if (py == net_chart_hdr_row && px > cur_left_w - 20) {
                                                            netmon_next_interface();
                                                            save_xnutop_config_if_persisted();
                                                        }
                                                    } else if (py >= g_sec_start[SEC_BT_DEVICES] - g_view_scroll + 1) {
                                                        g_current_section = SEC_BT_DEVICES;
                                                        int bt_hdr_row = g_sec_start[SEC_BT_DEVICES] - g_view_scroll + 2;
                                                        if (py == bt_hdr_row) {
                                                            BtSortColumn click_col;
                                                            if (bluetooth_sort_col_at_x(cur_left_w, px, &click_col)) {
                                                                bluetooth_set_sort(click_col);
                                                                save_xnutop_config_if_persisted();
                                                            }
                                                        } else {
                                                            int row_idx = py - (g_sec_start[SEC_BT_DEVICES] - g_view_scroll + 4);
                                                            if (row_idx >= 0) {
                                                                if (px >= cur_left_w - 1 && g_last_bt_visible > 1) {
                                                                    int tot = bluetooth_get_count();
                                                                    int max_s = (tot > g_last_bt_visible) ? (tot - g_last_bt_visible) : 0;
                                                                    g_drag_target = DRAG_BT;
                                                                    g_bt_follow_sel = false;
                                                                    g_bt_scroll = (row_idx * max_s) / (g_last_bt_visible - 1);
                                                                    if (g_bt_scroll > max_s) g_bt_scroll = max_s;
                                                                } else {
                                                                    g_bt_follow_sel = true;
                                                                    bluetooth_select_index(g_bt_scroll + row_idx);
                                                                }
                                                            }
                                                        }
                                                    }
                                                }
                                            } else if (mode == 'M' && btn == 32 && g_drag_target != DRAG_NONE) {
                                                // Continuous scrollbar drag (?1002h button-event motion)
                                                if (g_drag_target == DRAG_PROC && g_last_proc_avail > 1) {
                                                    int top_row = g_zoomed ? 4 : (g_sec_start[SEC_PROC] - g_view_scroll + 4);
                                                    int row_idx = py - top_row;
                                                    if (row_idx < 0) row_idx = 0;
                                                    if (row_idx >= g_last_proc_avail) row_idx = g_last_proc_avail - 1;
                                                    int max_s = (g_filtered_count > g_last_proc_avail) ? (g_filtered_count - g_last_proc_avail) : 0;
                                                    g_proc_follow_sel = false;
                                                    g_proc_scroll = (row_idx * max_s) / (g_last_proc_avail - 1);
                                                    if (g_proc_scroll > max_s) g_proc_scroll = max_s;
                                                } else if (g_drag_target == DRAG_NET_PROC && g_last_net_visible > 1) {
                                                    int top_row = g_zoomed ? 4 : (g_sec_start[SEC_NET_PROC] - g_view_scroll + 4);
                                                    int row_idx = py - top_row;
                                                    if (row_idx < 0) row_idx = 0;
                                                    if (row_idx >= g_last_net_visible) row_idx = g_last_net_visible - 1;
                                                    int tot = netmon_get_proc_count();
                                                    int max_s = (tot > g_last_net_visible) ? (tot - g_last_net_visible) : 0;
                                                    g_net_follow_sel = false;
                                                    g_net_proc_scroll = (row_idx * max_s) / (g_last_net_visible - 1);
                                                    if (g_net_proc_scroll > max_s) g_net_proc_scroll = max_s;
                                                } else if (g_drag_target == DRAG_BT && g_last_bt_visible > 1) {
                                                    int top_row = g_zoomed ? 4 : (g_sec_start[SEC_BT_DEVICES] - g_view_scroll + 4);
                                                    int row_idx = py - top_row;
                                                    if (row_idx < 0) row_idx = 0;
                                                    if (row_idx >= g_last_bt_visible) row_idx = g_last_bt_visible - 1;
                                                    int tot = bluetooth_get_count();
                                                    int max_s = (tot > g_last_bt_visible) ? (tot - g_last_bt_visible) : 0;
                                                    g_bt_follow_sel = false;
                                                    g_bt_scroll = (row_idx * max_s) / (g_last_bt_visible - 1);
                                                    if (g_bt_scroll > max_s) g_bt_scroll = max_s;
                                                }
                                            }
                                        }
                                    }
                                }
                            } else {
                                if (g_show_hint) {
                                    g_show_hint = false;
                                } else if (get_active_filter_text(g_current_section)[0] != '\0') {
                                    apply_active_filter_text(g_current_section, "");
                                } else if (g_search_query[0] != '\0') {
                                    apply_active_filter_text(SEC_PROC, "");
                                } else if (netmon_get_filter()[0] != '\0') {
                                    apply_active_filter_text(SEC_NET_PROC, "");
                                } else if (bluetooth_get_filter()[0] != '\0') {
                                    apply_active_filter_text(SEC_BT_DEVICES, "");
                                } else {
                                    g_menu_active = true;
                                    g_menu_selected = 0;
                                }
                            }
                        }
                    }
                    } else if (netmon_consume_dirty() || bluetooth_consume_dirty()) {
                        need_redraw = true;
                    }
                } else {
                    usleep(50000);
                    need_redraw = true;
                }
            } // @autoreleasepool
        }

        if (g_net_running) {
            g_net_running = false;
            pthread_join(g_net_thread, NULL);
        }
        netmon_cleanup();
        bluetooth_cleanup();
        cleanup_hardware_monitors();

        restore_terminal();
        free_volumes(prevVols, prevVolCount);
        free(g_prev_cpu_ticks);
        free(g_prev_procs);
        free(g_filtered_procs);
    }
    return 0;
}
