//
//  main.m
//  xnumemtop — live volume & memory usage monitor for macOS
//
//  A terminal UI dashboard building on xnuvolumes. Displays attached volumes
//  and system memory (TOTAL, USED, AVAILABLE, CACHED, FREE) using live
//  progress graphs with trend flashing (green for growing, red for shrinking,
//  cyan for stable).
//
//  Usage:
//    xnumemtop [--interval SECONDS] [--help]
//
//  Options:
//    --interval, -i SECONDS   Refresh rate in seconds (default: 5)
//    --help, -h               Show this help message and exit
//
//  Interactive Controls:
//    ? or h                   Toggle memory explanation hint
//    q or Q                   Quit
//    Space / Enter            Force immediate refresh
//    Ctrl+C                   Quit
//

#import <Foundation/Foundation.h>
#import <CoreServices/CoreServices.h>
#import <sys/statvfs.h>
#import <sys/stat.h>
#import <sys/attr.h>
#import <sys/mount.h>
#import <sys/ioctl.h>
#import <sys/sysctl.h>
#import <mach/mach.h>
#import <mach/mach_host.h>
#import <dirent.h>
#import <signal.h>
#import <unistd.h>
#import <termios.h>
#import <poll.h>
#import <time.h>

// ---------------------------------------------------------------------------
// Global state
// ---------------------------------------------------------------------------

static volatile sig_atomic_t g_running = 1;
static volatile sig_atomic_t g_need_render = 0;
static double g_interval = 5.0;
static bool g_show_hint = false;
static bool g_once = false;

static struct termios g_orig_termios;
static bool g_termios_saved = false;

// ---------------------------------------------------------------------------
// Terminal management
// ---------------------------------------------------------------------------

static void restore_terminal(void) {
    if (g_termios_saved) {
        tcsetattr(STDIN_FILENO, TCSANOW, &g_orig_termios);
        g_termios_saved = false;
    }
    // Show cursor, reset attributes
    fputs("\033[?25h\033[0m", stdout);
    fflush(stdout);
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

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

static void ansi(const char *s) { fputs(s, stdout); }

static int get_terminal_width(void) {
    struct winsize ws;
    if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0) {
        return ws.ws_col;
    }
    const char *colStr = getenv("COLUMNS");
    if (colStr) {
        int c = atoi(colStr);
        if (c > 0) return c;
    }
    return 80;
}

static void print_usage(const char *prog) {
    printf(
        "%s — live volume & memory monitor for macOS\n"
        "\n"
        "USAGE:\n"
        "    %s [--interval SECONDS] [--help]\n"
        "\n"
        "OPTIONS:\n"
        "    --interval, -i SECONDS Refresh rate in seconds (default: 5)\n"
        "    --help, -h             Show this help message and exit\n"
        "\n"
        "CONTROLS:\n"
        "    ? or h                 Toggle memory guide (Available vs Cached vs Free)\n"
        "    q or Q                 Quit\n"
        "    Space / Enter          Force immediate refresh\n"
        "    Ctrl+C                 Quit\n"
        "\n"
        "MEMORY CONCEPTS:\n"
        "    AVAILABLE              RAM immediately ready for apps without disk paging.\n"
        "                           Formula: AVAILABLE = FREE + CACHED.\n"
        "    CACHED                 Files and purgeable data kept in RAM for speed;\n"
        "                           reclaimed instantly when applications request memory.\n"
        "    FREE                   Completely unallocated RAM. macOS deliberately keeps\n"
        "                           this low because unused RAM is wasted RAM.\n"
        "\n"
        "GRAPH BLOCKS FLASH: green = growing, red = shrinking, cyan = stable\n",
        prog, prog);
}

static NSString *humanBytes(uint64_t bytes) {
    return [NSByteCountFormatter stringFromByteCount:bytes countStyle:NSByteCountFormatterCountStyleFile];
}

static NSString *humanMemBytes(uint64_t bytes) {
    return [NSByteCountFormatter stringFromByteCount:bytes countStyle:NSByteCountFormatterCountStyleMemory];
}

// ---------------------------------------------------------------------------
// Volume Data Model
// ---------------------------------------------------------------------------

typedef struct {
    NSString *name;
    uint64_t total;
    uint64_t used;
    uint64_t freeSpace;
    double pctUsed;
    int trend; // -1 = shrinking, 0 = stable, +1 = growing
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

        // If this is the root volume (Macintosh HD), add /System/Volumes/Data used space
        char resolved[PATH_MAX];
        if (realpath(path, resolved) && strcmp(resolved, "/") == 0) {
            VolSpaceInfo data_vi;
            if (getattrlist("/System/Volumes/Data", &al, &data_vi, sizeof(data_vi), 0) == 0) {
                used += (uint64_t)data_vi.used;
            }
        }

        // If used is 0 (e.g. non-APFS that doesn't report SPACEUSED), fallback to total - free
        if (used == 0 && vi.size >= vi.avail) {
            used = (uint64_t)(vi.size - vi.avail);
        }

        *out_used = used;
        return 0;
    }

    // Fallback: statfs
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
    if (dir == NULL) {
        return -1;
    }

    NSMutableArray *names = [NSMutableArray array];
    struct dirent *ent;
    while ((ent = readdir(dir)) != NULL) {
        const char *nm = ent->d_name;
        if (nm[0] == '.') {
            continue;
        }
        NSString *path = [NSString stringWithFormat:@"/Volumes/%@", [NSString stringWithUTF8String:nm]];

        uint64_t total = 0, used = 0, freeSpace = 0;
        if (get_volume_stats([path UTF8String], &total, &used, &freeSpace) != 0) {
            continue;
        }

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

    // Compact out any entries that failed to stat.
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
    int trend; // -1 = shrinking, 0 = stable, +1 = growing
} MemoryRow;

static int collect_memory(MemoryStats *out) {
    if (!out) return -1;

    uint64_t total_mem = 0;
    size_t len = sizeof(total_mem);
    if (sysctlbyname("hw.memsize", &total_mem, &len, NULL, 0) != 0 || total_mem == 0) {
        return -1;
    }

    mach_port_t host = mach_host_self();
    vm_size_t page_size = 0;
    if (host_page_size(host, &page_size) != KERN_SUCCESS || page_size == 0) {
        return -1;
    }

    vm_statistics64_data_t vm_stat;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    kern_return_t kr = host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm_stat, &count);
    if (kr != KERN_SUCCESS) {
        return -1;
    }

    // Activity Monitor standard breakdown:
    // app = internal_page_count - purgeable_count
    // wired = wire_count
    // compressed = compressor_page_count
    // used = app + wired + compressed
    // cached = purgeable_count + external_page_count (file cache)
    // free = free_count
    // available = free + cached
    uint64_t app = (vm_stat.internal_page_count > vm_stat.purgeable_count)
                 ? (uint64_t)(vm_stat.internal_page_count - vm_stat.purgeable_count) * page_size
                 : 0;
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
    // 1. TOTAL
    rows[0].name = "TOTAL";
    rows[0].size = curr->total;
    rows[0].total = curr->total;
    rows[0].pct = 100.0;
    rows[0].trend = 0;

    // 2. USED
    rows[1].name = "USED";
    rows[1].size = curr->used;
    rows[1].total = curr->total;
    rows[1].pct = (curr->total > 0) ? ((double)curr->used / (double)curr->total) * 100.0 : 0.0;
    if (prev) {
        int64_t d = (int64_t)curr->used - (int64_t)prev->used;
        rows[1].trend = (d > 0) ? +1 : ((d < 0) ? -1 : 0);
    } else {
        rows[1].trend = 0;
    }

    // 3. AVAILABLE
    rows[2].name = "AVAILABLE";
    rows[2].size = curr->available;
    rows[2].total = curr->total;
    rows[2].pct = (curr->total > 0) ? ((double)curr->available / (double)curr->total) * 100.0 : 0.0;
    if (prev) {
        int64_t d = (int64_t)curr->available - (int64_t)prev->available;
        rows[2].trend = (d > 0) ? +1 : ((d < 0) ? -1 : 0);
    } else {
        rows[2].trend = 0;
    }

    // 4. CACHED
    rows[3].name = "CACHED";
    rows[3].size = curr->cached;
    rows[3].total = curr->total;
    rows[3].pct = (curr->total > 0) ? ((double)curr->cached / (double)curr->total) * 100.0 : 0.0;
    if (prev) {
        int64_t d = (int64_t)curr->cached - (int64_t)prev->cached;
        rows[3].trend = (d > 0) ? +1 : ((d < 0) ? -1 : 0);
    } else {
        rows[3].trend = 0;
    }

    // 5. FREE
    rows[4].name = "FREE";
    rows[4].size = curr->freeMem;
    rows[4].total = curr->total;
    rows[4].pct = (curr->total > 0) ? ((double)curr->freeMem / (double)curr->total) * 100.0 : 0.0;
    if (prev) {
        int64_t d = (int64_t)curr->freeMem - (int64_t)prev->freeMem;
        rows[4].trend = (d > 0) ? +1 : ((d < 0) ? -1 : 0);
    } else {
        rows[4].trend = 0;
    }
}

// ---------------------------------------------------------------------------
// Rendering
// ---------------------------------------------------------------------------

// Draw a filled/empty progress bar with trend-based flash colors on filled blocks.
static void draw_bar(double pct, int width, int trend) {
    int filled = (int)((pct / 100.0) * width + 0.5);
    if (filled > width) filled = width;
    if (filled < 0) filled = 0;

    if (trend == +1) {
        ansi("\033[5;1;92m"); // flashing bright green for growing
    } else if (trend == -1) {
        ansi("\033[5;1;91m"); // flashing bright red for shrinking
    } else {
        ansi("\033[1;36m");   // neutral cyan
    }

    for (int i = 0; i < filled; i++) fputs("█", stdout);
    ansi("\033[0m");

    ansi("\033[38;5;240m");
    for (int i = filled; i < width; i++) fputs("░", stdout);
    ansi("\033[0m");
}

static void draw_box_line(const char *label, const char *desc, int sepWidth) {
    int visLen = (int)strlen(desc);
    if (label && label[0]) {
        int labelCols = (int)strlen(label);
        if (strstr(label, "•")) {
            labelCols -= 2; // "•" is 3 bytes in UTF-8 but 1 display column
        }
        visLen += labelCols;
    }

    int innerSpace = sepWidth - 2;
    int pad = innerSpace - visLen;
    if (pad < 1) pad = 1;

    printf("  \033[1;36m│\033[0m \033[1;37m%s\033[0m\033[38;5;250m%s\033[0m", label ? label : "", desc ? desc : "");
    for (int i = 0; i < pad - 1; i++) putchar(' ');
    printf("\033[1;36m│\033[0m\n");
}

static void draw_hint_box(int sepWidth) {
    // Top border: "  ┌── Memory Breakdown Guide ('?' to hide) " + '─' + "┐\n"
    printf("  \033[1;36m┌── Memory Breakdown Guide ('?' to hide) ");
    for (int i = 41; i < sepWidth; i++) fputs("─", stdout);
    fputs("┐\033[0m\n", stdout);

    draw_box_line("• AVAILABLE: ", "Memory ready for apps without disk paging.", sepWidth);
    draw_box_line("             ", "Formula: AVAILABLE = FREE + CACHED", sepWidth);
    draw_box_line("• CACHED:    ", "Files and purgeable data kept in RAM for speed.", sepWidth);
    draw_box_line("             ", "macOS frees this instantaneously when apps need memory.", sepWidth);
    draw_box_line("• FREE:      ", "Completely unallocated RAM with no data stored.", sepWidth);
    draw_box_line("             ", "macOS keeps this low (unused RAM is wasted RAM).", sepWidth);

    // Bottom border
    printf("  \033[1;36m└");
    for (int i = 1; i < sepWidth; i++) fputs("─", stdout);
    fputs("┘\033[0m\n", stdout);
}

static void render(VolumeInfo *vols, NSUInteger count, VolumeInfo *prev, NSUInteger prevCount,
                   const MemoryStats *mem, const MemoryStats *prevMem, double interval) {
    compute_volume_trends(vols, count, prev, prevCount);

    int cols = get_terminal_width();

    // Clear screen, hide cursor, move home.
    ansi("\033[2J\033[?25l\033[H");

    int barWidth = 28;

    // Full-width colored header bar
    printf("\x1b[48;5;240m\x1b[1m\x1b[38;5;220m %s  %s", "💽 🧠", "xnumemtop :: Live Volume & Memory Monitor");
    int headerLen = 1 + 5 + 2 + (int)strlen("xnumemtop :: Live Volume & Memory Monitor");
    for (int i = headerLen; i < cols; i++) {
        putchar(' ');
    }
    printf("\x1b[K\x1b[0m\n\n");

    int sepWidth = cols > 82 ? cols - 4 : 78;

    // -----------------------------------------------------------------------
    // Disks / Volumes Section
    // -----------------------------------------------------------------------
    ansi("\033[1;37m");
    printf("  %-20s %9s %9s %11s  %s\n", "VOLUME", "USED", "FREE", "TOTAL", "USAGE");
    ansi("\033[0m");
    printf("  ");
    for (int i = 0; i < sepWidth; i++) fputs("─", stdout);
    fputc('\n', stdout);

    if (count == 0) {
        ansi("\033[1;33m");
        printf("  No volumes found under /Volumes\n");
        ansi("\033[0m");
    } else {
        for (NSUInteger i = 0; i < count; i++) {
            VolumeInfo v = vols[i];

            NSString *shortName = v.name;
            if ([shortName length] > 20) {
                shortName = [shortName substringToIndex:20];
            }

            // Disk name: neutral white
            ansi("\033[1;37m");
            printf("  %-20s", [shortName UTF8String]);
            ansi("\033[0m");

            ansi("\033[0;37m");
            printf("%9s %9s %11s",
                   [[humanBytes(v.used) stringByAppendingString:@""] UTF8String],
                   [[humanBytes(v.freeSpace) stringByAppendingString:@""] UTF8String],
                   [[humanBytes(v.total) stringByAppendingString:@""] UTF8String]);
            ansi("\033[0m");

            char pct[16];
            snprintf(pct, sizeof(pct), "%5.1f%%", v.pctUsed);
            printf("  ");
            draw_bar(v.pctUsed, barWidth, v.trend);
            printf(" %s\n", pct);
        }
    }

    // Separator
    ansi("\033[0;37m");
    printf("  ");
    for (int i = 0; i < sepWidth; i++) fputs("─", stdout);
    fputc('\n', stdout);

    NSDate *now = [NSDate date];
    NSDateFormatter *fmt = [NSDateFormatter new];
    [fmt setDateFormat:@"yyyy-MM-dd HH:mm:ss"];
    NSString *ts = [fmt stringFromDate:now];

    char ivbuf[16];
    if ((double)(long long)interval == (double)interval) {
        snprintf(ivbuf, sizeof(ivbuf), "%llds", (long long)interval);
    } else {
        snprintf(ivbuf, sizeof(ivbuf), "%.1fs", interval);
    }

    ansi("\033[1;37m");
    printf("  Updated: %s     Refresh: %s     Volumes: %lu\n",
           [ts UTF8String], ivbuf, (unsigned long)count);
    printf("  \033[0;90mPress '?' for memory help | 'q' or Ctrl+C to quit\033[0m\n\n");

    // -----------------------------------------------------------------------
    // Memory Section (TOTAL, USED, AVAILABLE, CACHED, FREE)
    // -----------------------------------------------------------------------
    MemoryRow memRows[5];
    compute_memory_rows(mem, prevMem, memRows);

    ansi("\033[1;37m");
    printf("  %-20s %9s %9s %11s  %s\n", "MEMORY", "SIZE", "", "TOTAL", "USAGE");
    ansi("\033[0m");
    printf("  ");
    for (int i = 0; i < sepWidth; i++) fputs("─", stdout);
    fputc('\n', stdout);

    for (int i = 0; i < 5; i++) {
        MemoryRow r = memRows[i];

        ansi("\033[1;37m");
        printf("  %-20s", r.name);
        ansi("\033[0m");

        ansi("\033[0;37m");
        printf("%9s %9s %11s",
               [[humanMemBytes(r.size) stringByAppendingString:@""] UTF8String],
               "",
               [[humanMemBytes(r.total) stringByAppendingString:@""] UTF8String]);
        ansi("\033[0m");

        char pct[16];
        snprintf(pct, sizeof(pct), "%5.1f%%", r.pct);
        printf("  ");
        draw_bar(r.pct, barWidth, r.trend);
        printf(" %s\n", pct);
    }

    // Separator
    ansi("\033[0;37m");
    printf("  ");
    for (int i = 0; i < sepWidth; i++) fputs("─", stdout);
    fputc('\n', stdout);

    // -----------------------------------------------------------------------
    // Hint Section (Interactive '?' toggle)
    // -----------------------------------------------------------------------
    if (g_show_hint) {
        draw_hint_box(sepWidth);
    } else {
        printf("  \033[38;5;244mTip: Press '?' to explain the difference between Available, Cached, and Free.\033[0m\n");
    }

    ansi("\033[?25h");
    fflush(stdout);
}

// ---------------------------------------------------------------------------
// Argument parsing
// ---------------------------------------------------------------------------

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
        } else if (strcmp(a, "--interval") == 0 || strcmp(a, "-i") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "error: %s requires a value\n", a);
                return 1;
            }
            char *end = NULL;
            double val = strtod(argv[i + 1], &end);
            if (end == argv[i + 1] || *end != '\0' || val <= 0.0 || val > 3600.0) {
                fprintf(stderr, "error: invalid interval '%s' (must be 0.1–3600)\n", argv[i + 1]);
                return 1;
            }
            g_interval = val;
            i++;
        } else if (strncmp(a, "--interval=", 11) == 0) {
            char *end = NULL;
            double val = strtod(a + 11, &end);
            if (end == a + 11 || *end != '\0' || val <= 0.0 || val > 3600.0) {
                fprintf(stderr, "error: invalid interval '%s' (must be 0.1–3600)\n", a + 11);
                return 1;
            }
            g_interval = val;
        } else {
            fprintf(stderr, "error: unknown argument '%s'\n\n", a);
            print_usage(argv[0]);
            return 1;
        }
    }
    return 0;
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

int main(int argc, char **argv) {
    @autoreleasepool {
        if (parse_args(argc, argv) != 0) {
            return 1;
        }

        signal(SIGINT, handle_int);
        signal(SIGTERM, handle_int);
        signal(SIGWINCH, handle_winch);

        setup_terminal();

        VolumeInfo *vols = NULL;
        VolumeInfo *prevVols = NULL;
        NSUInteger volCount = 0;
        NSUInteger prevVolCount = 0;

        MemoryStats currMem;
        memset(&currMem, 0, sizeof(currMem));
        MemoryStats prevMem;
        memset(&prevMem, 0, sizeof(prevMem));

        bool first = true;

        while (g_running) {
            // Collect volume data
            if (collect_volumes(&vols, &volCount) != 0) {
                vols = NULL;
                volCount = 0;
            }

            // Collect memory data
            if (collect_memory(&currMem) != 0) {
                memset(&currMem, 0, sizeof(currMem));
            }

            render(vols, volCount, first ? NULL : prevVols, prevVolCount,
                   &currMem, first ? NULL : &prevMem, g_interval);

            // Swap volumes
            free_volumes(prevVols, prevVolCount);
            prevVols = vols;
            prevVolCount = volCount;
            vols = NULL;
            volCount = 0;

            // Swap memory
            prevMem = currMem;
            first = false;

            if (g_once) {
                break;
            }

            // Wait for next refresh or user input
            int total_ms = (int)(g_interval * 1000.0);
            if (total_ms < 100) total_ms = 100;
            int elapsed_ms = 0;

            struct pollfd pfd;
            pfd.fd = STDIN_FILENO;
            pfd.events = POLLIN;

            while (elapsed_ms < total_ms && g_running && !g_need_render) {
                int chunk = 50;
                if (elapsed_ms + chunk > total_ms) {
                    chunk = total_ms - elapsed_ms;
                }

                if (isatty(STDIN_FILENO)) {
                    int pret = poll(&pfd, 1, chunk);
                    if (pret > 0 && (pfd.revents & POLLIN)) {
                        char ch = 0;
                        if (read(STDIN_FILENO, &ch, 1) == 1) {
                            if (ch == 'q' || ch == 'Q' || ch == 3) {
                                g_running = 0;
                                break;
                            } else if (ch == '?' || ch == 'h' || ch == 'H') {
                                g_show_hint = !g_show_hint;
                                break; // Trigger immediate re-render!
                            } else if (ch == 27) { // ESC
                                if (g_show_hint) {
                                    g_show_hint = false;
                                    break;
                                }
                            } else if (ch == ' ' || ch == '\n' || ch == '\r') {
                                break; // Immediate refresh
                            }
                        }
                    }
                } else {
                    usleep((useconds_t)chunk * 1000);
                }

                elapsed_ms += chunk;
            }

            if (g_need_render) {
                g_need_render = 0;
            }
        }

        restore_terminal();

        if (!g_once) {
            ansi("\033[2J\033[?25h\033[0m\033[H");
        } else {
            ansi("\033[?25h\033[0m");
            putchar('\n');
        }
        fflush(stdout);

        free_volumes(prevVols, prevVolCount);
    }
    return 0;
}
