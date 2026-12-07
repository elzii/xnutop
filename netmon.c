#define _DARWIN_C_SOURCE 1

#include "netmon.h"

#include <sys/types.h>
#include <sys/param.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/proc_info.h>
#include <libproc.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/if_media.h>
#include <sys/ioctl.h>

#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdarg.h>
#include <string.h>
#include <strings.h>
#include <ctype.h>
#include <unistd.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <time.h>
#include <math.h>
#include <pthread.h>
#include <wchar.h>

extern char **environ;

#define CHART_MIN_SCALE 65536.0

/* Colors matching our dashboard theme */
#define CLR_RESET       "\033[0m"
#define CLR_BORDER      "\033[0;38;5;242m"
#define CLR_MUTED       "\033[0;38;5;245m"
#define CLR_BOLD_WHITE  "\033[1;37m"
#define CLR_DIM_WHITE   "\033[0;37m"
#define CLR_GREEN       "\033[1;38;2;45;255;105m"
#define CLR_RED         "\033[1;38;2;255;55;65m"
#define CLR_CYAN        "\033[1;36m"
#define CLR_SEL_BG      "\033[48;5;238m\033[1m"

static pthread_mutex_t g_mutex = PTHREAD_MUTEX_INITIALIZER;

static const char *BRAILLE_UP[25] = {
    " ", "⢀", "⢠", "⢰", "⢸",
    "⡀", "⣀", "⣠", "⣰", "⣸",
    "⡄", "⣄", "⣤", "⣴", "⣼",
    "⡆", "⣆", "⣦", "⣶", "⣾",
    "⡇", "⣇", "⣧", "⣷", "⣿"
};

static const char *BRAILLE_DOWN[25] = {
    " ", "⠈", "⠘", "⠸", "⢸",
    "⠁", "⠉", "⠙", "⠹", "⢹",
    "⠃", "⠋", "⠛", "⠻", "⢻",
    "⠇", "⠏", "⠟", "⠿", "⢿",
    "⡇", "⡏", "⡟", "⡿", "⣿"
};

typedef struct {
    pid_t pid;
    char name[128];
    char remote_addrs[192];
    int conns;
    uint64_t total_rx;
    uint64_t total_tx;
    uint64_t session_rx;
    uint64_t session_tx;
    uint64_t last_raw_rx;
    uint64_t last_raw_tx;
    double rate_rx;
    double rate_tx;
    double last_update;
    double first_seen;
    bool has_baseline;
    bool active;
    double hist_rx[NETMON_PROC_HIST_LEN];
    double hist_tx[NETMON_PROC_HIST_LEN];
    int hist_idx;
    int hist_count;
} InternalProcessRecord;

typedef struct {
    pid_t pid;
    char name[128];
    int conns;
    uint64_t total_rx;
    uint64_t total_tx;
    uint64_t session_rx;
    uint64_t session_tx;
    double rate_rx;
    double rate_tx;
    double first_seen;
    int group_count;
    bool is_group_parent;
    bool is_expanded;
    bool is_group_child;
} NetViewRow;

static InternalProcessRecord g_procs[NETMON_MAX_PROCS];
static size_t g_proc_count = 0;

static NetViewRow g_view[NETMON_MAX_PROCS];
static int g_view_count = 0;
static char g_filter_query[128] = {0};
static bool g_group_procs = false;
static bool g_fade_enabled = true;
static double g_netmon_start_time = 0.0;
static char g_expanded_groups[32][128];
static int g_expanded_group_count = 0;

static NetSocketDetail g_sockets[NETMON_MAX_SOCKETS];
static size_t g_socket_count = 0;
static pid_t g_inspected_pid = 0;

static double g_history_rx[NETMON_CHART_HISTORY_LEN] = {0};
static double g_history_tx[NETMON_CHART_HISTORY_LEN] = {0};
static size_t g_history_idx = 0;
static size_t g_history_count = 0;

static double g_peak_rx = CHART_MIN_SCALE;
static double g_peak_tx = CHART_MIN_SCALE;

static uint64_t g_session_rx = 0;
static uint64_t g_session_tx = 0;
static uint64_t g_lifetime_rx = 0;
static uint64_t g_lifetime_tx = 0;

static int g_selected_index = 0;
static NetSortColumn g_sort_by = NET_SORT_DOWN_RATE;
static bool g_sort_descending = true;
static bool g_detail_open = false;
static bool g_show_lifetime_totals = false;
static bool g_show_chart = true;

#define MAX_NET_IFS 32

typedef struct {
    char name[IFNAMSIZ];
    uint64_t total_rx;
    uint64_t total_tx;
    uint64_t session_rx;
    uint64_t session_tx;
    uint64_t last_raw_rx;
    uint64_t last_raw_tx;
    double rate_rx;
    double rate_tx;
    double last_update;
    bool has_baseline;
    bool active;
} NetInterfaceRecord;

static NetInterfaceRecord g_interfaces[MAX_NET_IFS];
static int g_if_count = 0;
static int g_current_if_idx = 0;
static bool g_user_selected_if = false;
static char g_preferred_ifname[IFNAMSIZ] = {0};

static double get_time_sec(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (double)tv.tv_sec + (double)tv.tv_usec / 1000000.0;
}

void utf8_char_step(const char *s, int *out_bytes, int *out_width) {
    const unsigned char *u = (const unsigned char *)s;
    unsigned char c = u[0];
    if (c == 0) {
        *out_bytes = 0;
        *out_width = 0;
        return;
    }
    if (c < 0x80) {
        *out_bytes = 1;
        *out_width = (c >= 0x20 && c != 0x7F) ? 1 : 0;
        return;
    }
    uint32_t cp = 0;
    int len = 1;
    if ((c & 0xE0) == 0xC0 && u[1]) {
        cp = ((uint32_t)(c & 0x1F) << 6) | (uint32_t)(u[1] & 0x3F);
        len = 2;
    } else if ((c & 0xF0) == 0xE0 && u[1] && u[2]) {
        cp = ((uint32_t)(c & 0x0F) << 12) | ((uint32_t)(u[1] & 0x3F) << 6) | (uint32_t)(u[2] & 0x3F);
        len = 3;
    } else if ((c & 0xF8) == 0xF0 && u[1] && u[2] && u[3]) {
        cp = ((uint32_t)(c & 0x07) << 18) | ((uint32_t)(u[1] & 0x3F) << 12) | ((uint32_t)(u[2] & 0x3F) << 6) | (uint32_t)(u[3] & 0x3F);
        len = 4;
    } else {
        *out_bytes = 1;
        *out_width = 0;
        return;
    }
    int w = wcwidth((wchar_t)cp);
    if (w < 0) {
        w = (cp >= 0x1F000) ? 2 : 1;
    }
    // Emoji Variation Selector-16 (U+FE0F = EF B8 8F) forces 2-cell emoji presentation
    // in Kitty/modern terminals when immediately following a base symbol (e.g. ⏏️, 🅰️, ℹ️).
    if ((unsigned char)u[len] == 0xEF && (unsigned char)u[len + 1] == 0xB8 && (unsigned char)u[len + 2] == 0x8F) {
        len += 3;
        if (w == 1) w = 2;
    }
    *out_bytes = len;
    *out_width = w;
}

int term_display_width(const char *s) {
    int width = 0;
    while (*s) {
        unsigned char uc = (unsigned char)*s;
        if (uc >= 0x20 && uc < 0x7F) {
            width++;
            s++;
            continue;
        }
        if (uc == '\033') {
            s++;
            if (*s == '[') {
                s++;
                while (*s && !((*s >= 'a' && *s <= 'z') || (*s >= 'A' && *s <= 'Z'))) {
                    s++;
                }
                if (*s) s++;
            }
            continue;
        }
        if (uc < 0x80) {
            s++;
            continue;
        }
        int bytes = 1, w = 0;
        utf8_char_step(s, &bytes, &w);
        if (bytes <= 0) break;
        width += w;
        s += bytes;
    }
    return width;
}

static int utf8_display_width(const char *s) {
    return term_display_width(s);
}

int ansi_table_fade_step(int row_idx, int visible_rows, int scroll_offset, int total_rows) {
    if (visible_rows < 7 || row_idx < 0 || row_idx >= visible_rows) return -1;
    int depth = (visible_rows - 4) / 3;
    if (depth > 6) depth = 6;
    if (depth < 1) return -1;

    bool fade_top = (scroll_offset > 0 && row_idx < depth);
    bool fade_bot = (scroll_offset + visible_rows < total_rows && row_idx >= visible_rows - depth);
    if (!fade_top && !fade_bot) return -1;

    int dist = depth;
    if (fade_top && row_idx < dist) dist = row_idx;
    if (fade_bot) {
        int db = (visible_rows - 1) - row_idx;
        if (db < dist) dist = db;
    }
    int step = (depth >= 6) ? dist : (dist * 5) / depth;
    if (step < 0) step = 0;
    if (step > 5) step = 5;
    return step;
}

static void ansi_16_to_rgb(int code, int *r, int *g, int *b) {
    static const int kPal[16][3] = {
        {  30,  30,  30 }, { 205,  49,  49 }, {  13, 188, 121 }, { 229, 229,  16 },
        {  36, 114, 200 }, { 188,  63, 188 }, {  17, 168, 205 }, { 215, 215, 215 },
        { 102, 102, 102 }, { 241,  76,  76 }, {  35, 209, 139 }, { 245, 245,  67 },
        {  59, 142, 234 }, { 214, 112, 214 }, {  41, 184, 219 }, { 245, 245, 245 }
    };
    if (code < 0) code = 7;
    if (code > 15) code = 15;
    *r = kPal[code][0];
    *g = kPal[code][1];
    *b = kPal[code][2];
}

void ansi_xterm256_to_rgb(int idx, int *r, int *g, int *b) {
    static const int kCube[6] = { 0, 95, 135, 175, 215, 255 };
    if (idx < 16) {
        ansi_16_to_rgb(idx, r, g, b);
    } else if (idx < 232) {
        int c = idx - 16;
        *r = kCube[c / 36];
        *g = kCube[(c / 6) % 6];
        *b = kCube[c % 6];
    } else {
        int v = 8 + (idx - 232) * 10;
        *r = v; *g = v; *b = v;
    }
}

static int append_blended_fg(char *dst, size_t dst_cap, size_t off, int r, int g, int b, int fade_step, bool truecolor_blend) {
    static const int kGray256[6] = { 250, 251, 252, 253, 254, 255 };
    static const double kAlpha[6] = { 0.36, 0.48, 0.60, 0.72, 0.84, 0.93 };
    if (off >= dst_cap) return 0;
    if (!truecolor_blend) {
        return snprintf(dst + off, dst_cap - off, "\033[38;5;%dm", kGray256[fade_step]);
    }
    const double bg = 28.0;
    double a = kAlpha[fade_step];
    int br = (int)llround(bg + ((double)r - bg) * a);
    int bg_c = (int)llround(bg + ((double)g - bg) * a);
    int bb = (int)llround(bg + ((double)b - bg) * a);
    if (br < 0) br = 0; if (br > 255) br = 255;
    if (bg_c < 0) bg_c = 0; if (bg_c > 255) bg_c = 255;
    if (bb < 0) bb = 0; if (bb > 255) bb = 255;
    return snprintf(dst + off, dst_cap - off, "\033[38;2;%d;%d;%dm", br, bg_c, bb);
}

void ansi_apply_vertical_fade(char *line, size_t maxlen, int fade_step, bool truecolor_blend) {
    if (!line || maxlen == 0 || fade_step < 0 || fade_step > 5) return;
    char out[2048];
    size_t cap = (maxlen < sizeof(out)) ? maxlen : sizeof(out);
    size_t oi = 0;

    int def_r = 220, def_g = 220, def_b = 220;
    int cur_r = def_r, cur_g = def_g, cur_b = def_b;
    bool cur_bold = false;

    oi += (size_t)append_blended_fg(out, cap, oi, cur_r, cur_g, cur_b, fade_step, truecolor_blend);

    const char *p = line;
    while (*p && oi < cap - 32) {
        if (*p == '\033' && p[1] == '[') {
            p += 2;
            const char *seq_start = p;
            while (*p && !((*p >= 'a' && *p <= 'z') || (*p >= 'A' && *p <= 'Z'))) p++;
            char term = *p ? *p++ : '\0';
            if (term != 'm') continue;

            int toks[16];
            int nt = 0;
            int val = 0;
            bool in_num = false;
            for (const char *q = seq_start; q < p - 1; q++) {
                if (*q >= '0' && *q <= '9') {
                    val = val * 10 + (*q - '0');
                    in_num = true;
                } else if (*q == ';' || *q == ':') {
                    if (nt < 16) toks[nt++] = in_num ? val : 0;
                    val = 0;
                    in_num = false;
                }
            }
            if (in_num && nt < 16) toks[nt++] = val;
            if (nt == 0) { toks[nt++] = 0; }

            bool saw_reset = false;
            bool fg_changed = false;
            char kept[64] = {0};
            int klen = 0;

            for (int ti = 0; ti < nt; ti++) {
                int code = toks[ti];
                if (code == 0) {
                    saw_reset = true;
                    cur_bold = false;
                    cur_r = def_r; cur_g = def_g; cur_b = def_b;
                    fg_changed = true;
                    klen += snprintf(kept + klen, sizeof(kept) - (size_t)klen, "%s0", klen ? ";" : "");
                } else if (code == 1) {
                    cur_bold = true;
                    klen += snprintf(kept + klen, sizeof(kept) - (size_t)klen, "%s1", klen ? ";" : "");
                } else if (code == 22) {
                    cur_bold = false;
                    klen += snprintf(kept + klen, sizeof(kept) - (size_t)klen, "%s22", klen ? ";" : "");
                } else if (code == 39) {
                    cur_r = def_r; cur_g = def_g; cur_b = def_b;
                    fg_changed = true;
                } else if (code >= 30 && code <= 37) {
                    ansi_16_to_rgb((code - 30) + (cur_bold ? 8 : 0), &cur_r, &cur_g, &cur_b);
                    fg_changed = true;
                } else if (code >= 90 && code <= 97) {
                    ansi_16_to_rgb(8 + (code - 90), &cur_r, &cur_g, &cur_b);
                    fg_changed = true;
                } else if (code == 38 && ti + 2 < nt && toks[ti + 1] == 5) {
                    ansi_xterm256_to_rgb(toks[ti + 2], &cur_r, &cur_g, &cur_b);
                    fg_changed = true;
                    ti += 2;
                } else if (code == 38 && ti + 4 < nt && toks[ti + 1] == 2) {
                    cur_r = toks[ti + 2]; cur_g = toks[ti + 3]; cur_b = toks[ti + 4];
                    fg_changed = true;
                    ti += 4;
                } else if (code == 48 && ti + 2 < nt && toks[ti + 1] == 5) {
                    klen += snprintf(kept + klen, sizeof(kept) - (size_t)klen, "%s48;5;%d", klen ? ";" : "", toks[ti + 2]);
                    ti += 2;
                } else if (code == 48 && ti + 4 < nt && toks[ti + 1] == 2) {
                    klen += snprintf(kept + klen, sizeof(kept) - (size_t)klen, "%s48;2;%d;%d;%d", klen ? ";" : "",
                                     toks[ti + 2], toks[ti + 3], toks[ti + 4]);
                    ti += 4;
                } else {
                    klen += snprintf(kept + klen, sizeof(kept) - (size_t)klen, "%s%d", klen ? ";" : "", code);
                }
            }

            if (klen > 0) {
                oi += (size_t)snprintf(out + oi, cap - oi, "\033[%sm", kept);
            }
            if ((fg_changed || saw_reset) && *p != '\0') {
                oi += (size_t)append_blended_fg(out, cap, oi, cur_r, cur_g, cur_b, fade_step, truecolor_blend);
            }
        } else {
            out[oi++] = *p++;
        }
    }
    out[oi] = '\0';
    snprintf(line, maxlen, "%s", out);
}

static void format_iec_rate(char *out, size_t out_len, double bytes_per_sec) {
    if (bytes_per_sec < 1024.0) {
        snprintf(out, out_len, "%.1f B/s", bytes_per_sec);
    } else if (bytes_per_sec < 1048576.0) {
        snprintf(out, out_len, "%.1f KB/s", bytes_per_sec / 1024.0);
    } else if (bytes_per_sec < 1073741824.0) {
        snprintf(out, out_len, "%.2f MB/s", bytes_per_sec / 1048576.0);
    } else {
        snprintf(out, out_len, "%.2f GB/s", bytes_per_sec / 1073741824.0);
    }
}

static void format_bits_rate(char *out, size_t out_len, double bytes_per_sec) {
    double bits = bytes_per_sec * 8.0;
    if (bits < 1000.0) {
        snprintf(out, out_len, "(%.0f bps)", bits);
    } else if (bits < 1000000.0) {
        double k = bits / 1024.0;
        if (k >= 100.0) snprintf(out, out_len, "(%.0f Kbps)", k);
        else snprintf(out, out_len, "(%.1f Kbps)", k);
    } else if (bits < 1000000000.0) {
        double m = bits / 1048576.0;
        if (m >= 100.0) snprintf(out, out_len, "(%.0f Mbps)", m);
        else snprintf(out, out_len, "(%.1f Mbps)", m);
    } else {
        double g = bits / 1073741824.0;
        snprintf(out, out_len, "(%.1f Gbps)", g);
    }
}

static void format_iec_bytes(char *out, size_t out_len, double bytes) {
    if (bytes < 1024.0) {
        snprintf(out, out_len, "%.0f B", bytes);
    } else if (bytes < 1048576.0) {
        snprintf(out, out_len, "%.1f KB", bytes / 1024.0);
    } else if (bytes < 1073741824.0) {
        snprintf(out, out_len, "%.1f MB", bytes / 1048576.0);
    } else if (bytes < 1099511627776.0) {
        snprintf(out, out_len, "%.2f GB", bytes / 1073741824.0);
    } else {
        snprintf(out, out_len, "%.2f TB", bytes / 1099511627776.0);
    }
}

static bool is_ignored_name(const char *name) {
    if (!name) return false;
    char lower[128];
    size_t i = 0;
    while (name[i] && i < sizeof(lower) - 1) {
        lower[i] = (char)tolower((unsigned char)name[i]);
        i++;
    }
    lower[i] = '\0';
    return (strstr(lower, "mdns") != NULL || strstr(lower, "responder") != NULL);
}

static bool is_loopback(const char *addr) {
    if (!addr) return false;
    return (strstr(addr, "127.0.0.") != NULL ||
            strncmp(addr, "127.", 4) == 0 ||
            strstr(addr, "::1") != NULL ||
            strstr(addr, "localhost") != NULL ||
            strstr(addr, "lo0") != NULL);
}

static const char *tcp_state_to_str(int state) {
    switch (state) {
        case 0: return "CLOSED";
        case 1: return "LISTEN";
        case 2: return "SYN_SENT";
        case 3: return "SYN_RCVD";
        case 4: return "ESTABLISHED";
        case 5: return "CLOSE_WAIT";
        case 6: return "FIN_WAIT_1";
        case 7: return "CLOSING";
        case 8: return "LAST_ACK";
        case 9: return "FIN_WAIT_2";
        case 10: return "TIME_WAIT";
        default: return "UNKNOWN";
    }
}

static void resolve_proc_name(pid_t pid, char *out, size_t out_len) {
    int mib_args[3] = { CTL_KERN, KERN_PROCARGS2, pid };
    char arg_buf[2048];
    size_t size = sizeof(arg_buf);

    if (sysctl(mib_args, 3, arg_buf, &size, NULL, 0) == 0 && size > sizeof(int)) {
        char *exec_path = arg_buf + sizeof(int);
        char *base = strrchr(exec_path, '/');
        const char *name = base ? base + 1 : exec_path;
        if (*name != '\0') {
            snprintf(out, out_len, "%s", name);
            return;
        }
    }

    char p_name[256];
    if (proc_name(pid, p_name, sizeof(p_name)) > 0) {
        snprintf(out, out_len, "%s", p_name);
        return;
    }
    snprintf(out, out_len, "PID %d", pid);
}

static InternalProcessRecord *find_or_create_proc(pid_t pid) {
    for (size_t i = 0; i < g_proc_count; i++) {
        if (g_procs[i].pid == pid) {
            return &g_procs[i];
        }
    }
    if (g_proc_count >= NETMON_MAX_PROCS) return NULL;
    InternalProcessRecord *rec = &g_procs[g_proc_count++];
    memset(rec, 0, sizeof(*rec));
    rec->pid = pid;
    resolve_proc_name(pid, rec->name, sizeof(rec->name));
    double now = get_time_sec();
    rec->last_update = now;
    rec->first_seen = now;
    return rec;
}

static pid_t *g_sock_pids = NULL;
static int    g_sock_pids_cap = 0;
static struct proc_fdinfo *g_sock_fds = NULL;
static int    g_sock_fds_cap = 0;
static volatile sig_atomic_t g_net_dirty = 0;

static void poll_libproc_sockets(void) {
    for (size_t i = 0; i < g_proc_count; i++) {
        g_procs[i].conns = 0;
        g_procs[i].active = false;
        g_procs[i].remote_addrs[0] = '\0';
    }
    g_socket_count = 0;

    int num_pids = proc_listpids(PROC_ALL_PIDS, 0, NULL, 0);
    if (num_pids <= 0) return;

    if (num_pids > g_sock_pids_cap) {
        int new_cap = num_pids + 64;
        pid_t *np = realloc(g_sock_pids, (size_t)new_cap * sizeof(pid_t));
        if (!np) return;
        g_sock_pids = np;
        g_sock_pids_cap = new_cap;
    }

    int bytes = proc_listpids(PROC_ALL_PIDS, 0, g_sock_pids, (int)((size_t)g_sock_pids_cap * sizeof(pid_t)));
    int actual_pids = bytes / (int)sizeof(pid_t);

    for (int i = 0; i < actual_pids; i++) {
        pid_t pid = g_sock_pids[i];
        if (pid <= 0) continue;

        int fds_size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
        if (fds_size <= 0) continue;

        int need_fds = (fds_size / (int)sizeof(struct proc_fdinfo)) + 16;
        if (need_fds > g_sock_fds_cap) {
            int new_cap = need_fds + 64;
            struct proc_fdinfo *nf = realloc(g_sock_fds, (size_t)new_cap * sizeof(struct proc_fdinfo));
            if (!nf) continue;
            g_sock_fds = nf;
            g_sock_fds_cap = new_cap;
        }

        int fds_count = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, g_sock_fds,
                                     (int)((size_t)g_sock_fds_cap * sizeof(struct proc_fdinfo))) / (int)sizeof(struct proc_fdinfo);
        int non_loopback_conns = 0;
        char rem_summary[192] = {0};
        size_t rem_off = 0;

        for (int j = 0; j < fds_count; j++) {
            if (g_sock_fds[j].proc_fdtype == PROX_FDTYPE_SOCKET) {
                struct socket_fdinfo si;
                int sz = proc_pidfdinfo(pid, g_sock_fds[j].proc_fd, PROC_PIDFDSOCKETINFO, &si, sizeof(si));
                if (sz == (int)sizeof(si)) {
                    int family = si.psi.soi_family;
                    int proto = si.psi.soi_protocol;

                    if (family != AF_INET && family != AF_INET6) continue;
                    if (proto != IPPROTO_TCP && proto != IPPROTO_UDP) continue;

                    struct in_sockinfo *ini = &si.psi.soi_proto.pri_in;
                    char laddr[INET6_ADDRSTRLEN] = {0};
                    char raddr[INET6_ADDRSTRLEN] = {0};
                    int lport = 0, rport = 0;

                    if (family == AF_INET) {
                        inet_ntop(AF_INET, &ini->insi_laddr.ina_46.i46a_addr4, laddr, sizeof(laddr));
                        inet_ntop(AF_INET, &ini->insi_faddr.ina_46.i46a_addr4, raddr, sizeof(raddr));
                        lport = ntohs(ini->insi_lport);
                        rport = ntohs(ini->insi_fport);
                    } else {
                        inet_ntop(AF_INET6, &ini->insi_laddr.ina_6, laddr, sizeof(laddr));
                        inet_ntop(AF_INET6, &ini->insi_faddr.ina_6, raddr, sizeof(raddr));
                        lport = ntohs(ini->insi_lport);
                        rport = ntohs(ini->insi_fport);
                    }

                    if (is_loopback(laddr) || is_loopback(raddr)) continue;
                    non_loopback_conns++;

                    if (rem_off < sizeof(rem_summary) - 24) {
                        char ep[80];
                        snprintf(ep, sizeof(ep), "%s:%d", raddr, rport);
                        if (!strstr(rem_summary, ep)) {
                            rem_off += (size_t)snprintf(rem_summary + rem_off, sizeof(rem_summary) - rem_off,
                                                        "%s%s", rem_off > 0 ? " " : "", ep);
                        }
                    }

                    if (g_detail_open && pid == g_inspected_pid && g_socket_count < NETMON_MAX_SOCKETS) {
                        NetSocketDetail *sd = &g_sockets[g_socket_count++];
                        snprintf(sd->proto, sizeof(sd->proto), "%s", (proto == IPPROTO_TCP) ? "tcp" : "udp");
                        snprintf(sd->local, sizeof(sd->local), "%s:%d", laddr, lport);
                        snprintf(sd->remote, sizeof(sd->remote), "%s:%d", raddr, rport);

                        const char *st_str = "ESTABLISHED";
                        if (proto == IPPROTO_TCP) {
                            st_str = tcp_state_to_str(si.psi.soi_proto.pri_tcp.tcpsi_state);
                        }
                        snprintf(sd->state, sizeof(sd->state), "%s", st_str);
                        sd->bytes_in = si.psi.soi_rcv.sbi_cc;
                        sd->bytes_out = si.psi.soi_snd.sbi_cc;
                    }
                }
            }
        }

        if (non_loopback_conns > 0) {
            InternalProcessRecord *rec = find_or_create_proc(pid);
            if (rec && !is_ignored_name(rec->name)) {
                rec->conns = non_loopback_conns;
                rec->active = true;
                snprintf(rec->remote_addrs, sizeof(rec->remote_addrs), "%s", rem_summary);
            }
        }
    }
}

static void collect_sockets_for_pid(pid_t pid) {
    g_socket_count = 0;
    if (pid <= 0) return;

    int fds_size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
    if (fds_size <= 0) return;

    struct proc_fdinfo *fds = malloc((size_t)fds_size);
    if (!fds) return;

    int fds_count = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, fds_size) / (int)sizeof(struct proc_fdinfo);
    for (int j = 0; j < fds_count && g_socket_count < NETMON_MAX_SOCKETS; j++) {
        if (fds[j].proc_fdtype == PROX_FDTYPE_SOCKET) {
            struct socket_fdinfo si;
            int sz = proc_pidfdinfo(pid, fds[j].proc_fd, PROC_PIDFDSOCKETINFO, &si, sizeof(si));
            if (sz == (int)sizeof(si)) {
                int family = si.psi.soi_family;
                int proto = si.psi.soi_protocol;

                if (family != AF_INET && family != AF_INET6) continue;
                if (proto != IPPROTO_TCP && proto != IPPROTO_UDP) continue;

                struct in_sockinfo *ini = &si.psi.soi_proto.pri_in;
                char laddr[INET6_ADDRSTRLEN] = {0};
                char raddr[INET6_ADDRSTRLEN] = {0};
                int lport = 0, rport = 0;

                if (family == AF_INET) {
                    inet_ntop(AF_INET, &ini->insi_laddr.ina_46.i46a_addr4, laddr, sizeof(laddr));
                    inet_ntop(AF_INET, &ini->insi_faddr.ina_46.i46a_addr4, raddr, sizeof(raddr));
                    lport = ntohs(ini->insi_lport);
                    rport = ntohs(ini->insi_fport);
                } else {
                    inet_ntop(AF_INET6, &ini->insi_laddr.ina_6, laddr, sizeof(laddr));
                    inet_ntop(AF_INET6, &ini->insi_faddr.ina_6, raddr, sizeof(raddr));
                    lport = ntohs(ini->insi_lport);
                    rport = ntohs(ini->insi_fport);
                }

                if (is_loopback(laddr) || is_loopback(raddr)) continue;

                NetSocketDetail *sd = &g_sockets[g_socket_count++];
                snprintf(sd->proto, sizeof(sd->proto), "%s", (proto == IPPROTO_TCP) ? "tcp" : "udp");
                snprintf(sd->local, sizeof(sd->local), "%s:%d", laddr, lport);
                snprintf(sd->remote, sizeof(sd->remote), "%s:%d", raddr, rport);

                const char *st_str = "ESTABLISHED";
                if (proto == IPPROTO_TCP) {
                    st_str = tcp_state_to_str(si.psi.soi_proto.pri_tcp.tcpsi_state);
                }
                snprintf(sd->state, sizeof(sd->state), "%s", st_str);
                sd->bytes_in = si.psi.soi_rcv.sbi_cc;
                sd->bytes_out = si.psi.soi_snd.sbi_cc;
            }
        }
    }
    free(fds);
}

static int parse_csv_line(char *line, char **fields, int max_fields) {
    int count = 0;
    char *p = line;
    while (*p && count < max_fields) {
        fields[count++] = p;
        while (*p && *p != ',' && *p != '\r' && *p != '\n') p++;
        if (*p == ',') {
            *p = '\0';
            p++;
        } else if (*p == '\r' || *p == '\n') {
            *p = '\0';
            break;
        }
    }
    return count;
}

static void collect_nettop_bandwidth(void) {
    // Spawn /usr/bin/nettop directly via posix_spawn (avoids /bin/sh wrapper overhead of popen)
    int pipefd[2];
    if (pipe(pipefd) != 0) return;

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, pipefd[1], STDOUT_FILENO);
    posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addclose(&fa, pipefd[0]);
    posix_spawn_file_actions_addclose(&fa, pipefd[1]);

    char *const argv[] = { "nettop", "-n", "-P", "-L", "1", NULL };
    pid_t pid = -1;
    int rc = posix_spawn(&pid, "/usr/bin/nettop", &fa, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    close(pipefd[1]);
    if (rc != 0 || pid <= 0) {
        close(pipefd[0]);
        return;
    }

    FILE *fp = fdopen(pipefd[0], "r");
    if (!fp) {
        close(pipefd[0]);
        waitpid(pid, NULL, 0);
        return;
    }

    char line[4096];
    char *fields[64];
    int col_in = -1, col_out = -1;
    double now = get_time_sec();

    while (fgets(line, sizeof(line), fp)) {
        char copy[4096];
        strlcpy(copy, line, sizeof(copy));
        int nfields = parse_csv_line(copy, fields, 64);
        if (nfields < 2) continue;

        if (strstr(line, "bytes_in") || strstr(line, "bytes in") || strstr(line, "bytes_out")) {
            for (int i = 0; i < nfields; i++) {
                char *f = fields[i];
                while (*f == ' ') f++;
                if (strcasecmp(f, "bytes_in") == 0 || strcasecmp(f, "bytes in") == 0) col_in = i;
                else if (strcasecmp(f, "bytes_out") == 0 || strcasecmp(f, "bytes out") == 0) col_out = i;
            }
            continue;
        }

        if (nfields <= 1) continue;
        char *proc_field = fields[1];
        if (is_ignored_name(proc_field)) continue;

        char *dot = strrchr(proc_field, '.');
        if (!dot || *(dot + 1) == '\0') continue;

        char *endptr = NULL;
        long val = strtol(dot + 1, &endptr, 10);
        if (!endptr || *endptr != '\0' || val <= 0 || val >= 1000000) continue;

        pid_t pid = (pid_t)val;
        uint64_t rx = 0, tx = 0;
        int target_in = (col_in >= 0) ? col_in : 2;
        int target_out = (col_out >= 0) ? col_out : 3;

        if (target_in < nfields) rx = strtoull(fields[target_in], NULL, 10);
        if (target_out < nfields) tx = strtoull(fields[target_out], NULL, 10);

        InternalProcessRecord *rec = find_or_create_proc(pid);
        if (!rec || is_ignored_name(rec->name)) continue;

        if (!rec->has_baseline) {
            rec->total_rx = rx;
            rec->total_tx = tx;
            rec->last_raw_rx = rx;
            rec->last_raw_tx = tx;
            rec->session_rx = 0;
            rec->session_tx = 0;
            rec->rate_rx = 0.0;
            rec->rate_tx = 0.0;
            rec->last_update = now;
            rec->has_baseline = true;
        } else {
            double dt = now - rec->last_update;
            if (dt > 0.05) {
                if (rx >= rec->last_raw_rx) {
                    uint64_t diff_rx = rx - rec->last_raw_rx;
                    rec->rate_rx = (double)diff_rx / dt;
                    rec->session_rx += diff_rx;
                    g_session_rx += diff_rx;
                }
                if (tx >= rec->last_raw_tx) {
                    uint64_t diff_tx = tx - rec->last_raw_tx;
                    rec->rate_tx = (double)diff_tx / dt;
                    rec->session_tx += diff_tx;
                    g_session_tx += diff_tx;
                }
                rec->total_rx = rx;
                rec->total_tx = tx;
                rec->last_raw_rx = rx;
                rec->last_raw_tx = tx;
                rec->last_update = now;
            }
        }
    }
    fclose(fp);
    waitpid(pid, NULL, 0);
}

static int compare_view_rows(const void *a, const void *b) {
    const NetViewRow *pa = (const NetViewRow *)a;
    const NetViewRow *pb = (const NetViewRow *)b;
    int res = 0;

    switch (g_sort_by) {
        case NET_SORT_DOWN_RATE:
            if (pa->rate_rx < pb->rate_rx) res = -1;
            else if (pa->rate_rx > pb->rate_rx) res = 1;
            else res = (pa->conns - pb->conns);
            break;
        case NET_SORT_UP_RATE:
            if (pa->rate_tx < pb->rate_tx) res = -1;
            else if (pa->rate_tx > pb->rate_tx) res = 1;
            else res = (pa->conns - pb->conns);
            break;
        case NET_SORT_CONNS:
            res = (pa->conns - pb->conns);
            break;
        case NET_SORT_TOTAL_RX: {
            uint64_t rxa = g_show_lifetime_totals ? pa->total_rx : pa->session_rx;
            uint64_t rxb = g_show_lifetime_totals ? pb->total_rx : pb->session_rx;
            if (rxa < rxb) res = -1;
            else if (rxa > rxb) res = 1;
            break;
        }
        case NET_SORT_TOTAL_TX: {
            uint64_t txa = g_show_lifetime_totals ? pa->total_tx : pa->session_tx;
            uint64_t txb = g_show_lifetime_totals ? pb->total_tx : pb->session_tx;
            if (txa < txb) res = -1;
            else if (txa > txb) res = 1;
            break;
        }
        case NET_SORT_PID:
            res = (pa->pid - pb->pid);
            break;
        case NET_SORT_NAME:
            res = strcasecmp(pa->name, pb->name);
            break;
        default:
            break;
    }
    return g_sort_descending ? -res : res;
}

static bool is_net_group_expanded(const char *name) {
    for (int i = 0; i < g_expanded_group_count; i++) {
        if (strcasecmp(g_expanded_groups[i], name) == 0) return true;
    }
    return false;
}

static bool net_proc_matches_filter(const InternalProcessRecord *p) {
    if (g_filter_query[0] == '\0') return true;
    char pidbuf[24];
    snprintf(pidbuf, sizeof(pidbuf), "%d", (int)p->pid);
    if (strcasestr(p->name, g_filter_query) != NULL) return true;
    if (strstr(pidbuf, g_filter_query) != NULL) return true;
    if (p->remote_addrs[0] && strcasestr(p->remote_addrs, g_filter_query) != NULL) return true;
    return false;
}

static void netmon_rebuild_view(void) {
    g_view_count = 0;

    InternalProcessRecord *filtered[NETMON_MAX_PROCS];
    int fcnt = 0;
    for (size_t i = 0; i < g_proc_count && fcnt < NETMON_MAX_PROCS; i++) {
        if (net_proc_matches_filter(&g_procs[i])) {
            filtered[fcnt++] = &g_procs[i];
        }
    }

    if (!g_group_procs) {
        for (int i = 0; i < fcnt; i++) {
            InternalProcessRecord *p = filtered[i];
            NetViewRow *vr = &g_view[g_view_count++];
            memset(vr, 0, sizeof(*vr));
            vr->pid = p->pid;
            snprintf(vr->name, sizeof(vr->name), "%s", p->name);
            vr->conns = p->conns;
            vr->total_rx = p->total_rx;
            vr->total_tx = p->total_tx;
            vr->session_rx = p->session_rx;
            vr->session_tx = p->session_tx;
            vr->rate_rx = p->rate_rx;
            vr->rate_tx = p->rate_tx;
            vr->first_seen = p->first_seen;
            vr->group_count = 1;
        }
        qsort(g_view, (size_t)g_view_count, sizeof(NetViewRow), compare_view_rows);
    } else {
        NetViewRow parents[NETMON_MAX_PROCS];
        int pcnt = 0;
        for (int i = 0; i < fcnt; i++) {
            InternalProcessRecord *p = filtered[i];
            int found = -1;
            for (int k = 0; k < pcnt; k++) {
                if (strcasecmp(parents[k].name, p->name) == 0) {
                    found = k;
                    break;
                }
            }
            if (found < 0) {
                NetViewRow *pr = &parents[pcnt++];
                memset(pr, 0, sizeof(*pr));
                pr->pid = p->pid;
                snprintf(pr->name, sizeof(pr->name), "%s", p->name);
                pr->conns = p->conns;
                pr->total_rx = p->total_rx;
                pr->total_tx = p->total_tx;
                pr->session_rx = p->session_rx;
                pr->session_tx = p->session_tx;
                pr->rate_rx = p->rate_rx;
                pr->rate_tx = p->rate_tx;
                pr->first_seen = p->first_seen;
                pr->group_count = 1;
                pr->is_group_parent = true;
                pr->is_expanded = is_net_group_expanded(p->name);
            } else {
                NetViewRow *pr = &parents[found];
                pr->conns += p->conns;
                pr->total_rx += p->total_rx;
                pr->total_tx += p->total_tx;
                pr->session_rx += p->session_rx;
                pr->session_tx += p->session_tx;
                pr->rate_rx += p->rate_rx;
                pr->rate_tx += p->rate_tx;
                if (p->first_seen > pr->first_seen) pr->first_seen = p->first_seen;
                pr->group_count++;
            }
        }
        qsort(parents, (size_t)pcnt, sizeof(NetViewRow), compare_view_rows);

        for (int k = 0; k < pcnt && g_view_count < NETMON_MAX_PROCS; k++) {
            if (parents[k].group_count == 1) parents[k].is_group_parent = false;
            g_view[g_view_count++] = parents[k];
            if (parents[k].is_group_parent && parents[k].is_expanded) {
                NetViewRow children[128];
                int ccnt = 0;
                for (int i = 0; i < fcnt && ccnt < 128; i++) {
                    if (strcasecmp(filtered[i]->name, parents[k].name) == 0) {
                        InternalProcessRecord *p = filtered[i];
                        NetViewRow *cr = &children[ccnt++];
                        memset(cr, 0, sizeof(*cr));
                        cr->pid = p->pid;
                        snprintf(cr->name, sizeof(cr->name), "%s", p->name);
                        cr->conns = p->conns;
                        cr->total_rx = p->total_rx;
                        cr->total_tx = p->total_tx;
                        cr->session_rx = p->session_rx;
                        cr->session_tx = p->session_tx;
                        cr->rate_rx = p->rate_rx;
                        cr->rate_tx = p->rate_tx;
                        cr->first_seen = p->first_seen;
                        cr->group_count = 1;
                        cr->is_group_child = true;
                    }
                }
                qsort(children, (size_t)ccnt, sizeof(NetViewRow), compare_view_rows);
                for (int c = 0; c < ccnt && g_view_count < NETMON_MAX_PROCS; c++) {
                    g_view[g_view_count++] = children[c];
                }
            }
        }
    }

    if (g_view_count > 0) {
        if (g_selected_index >= g_view_count) g_selected_index = g_view_count - 1;
        if (g_selected_index < 0) g_selected_index = 0;
        g_inspected_pid = g_view[g_selected_index].pid;
    } else {
        g_selected_index = 0;
    }
}

void netmon_init(void) {
    pthread_mutex_lock(&g_mutex);
    memset(g_procs, 0, sizeof(g_procs));
    memset(g_view, 0, sizeof(g_view));
    g_proc_count = 0;
    g_view_count = 0;
    g_selected_index = 0;
    g_session_rx = 0;
    g_session_tx = 0;
    g_lifetime_rx = 0;
    g_lifetime_tx = 0;
    g_netmon_start_time = get_time_sec();
    pthread_mutex_unlock(&g_mutex);
}

void netmon_cleanup(void) {
    free(g_sock_pids);
    g_sock_pids = NULL;
    g_sock_pids_cap = 0;
    free(g_sock_fds);
    g_sock_fds = NULL;
    g_sock_fds_cap = 0;
}

bool netmon_consume_dirty(void) {
    if (g_net_dirty) {
        g_net_dirty = 0;
        return true;
    }
    return false;
}

static bool is_interface_active(int sock, const char *ifname) {
    if (!ifname || !ifname[0]) return false;
    struct ifmediareq ifmr;
    memset(&ifmr, 0, sizeof(ifmr));
    strncpy(ifmr.ifm_name, ifname, sizeof(ifmr.ifm_name) - 1);
    if (sock >= 0 && ioctl(sock, SIOCGIFMEDIA, &ifmr) == 0) {
        if ((ifmr.ifm_status & IFM_AVALID) && !(ifmr.ifm_status & IFM_ACTIVE)) {
            return false;
        }
    }
    return true;
}

static int compare_net_interfaces(const void *a, const void *b) {
    const NetInterfaceRecord *ia = (const NetInterfaceRecord *)a;
    const NetInterfaceRecord *ib = (const NetInterfaceRecord *)b;
    return strcmp(ia->name, ib->name);
}

static void poll_interface_stats(void) {
    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) != 0 || !ifap) return;

    int media_sock = socket(AF_INET, SOCK_DGRAM, 0);
    double now = get_time_sec();

    bool seen[MAX_NET_IFS] = {false};
    bool added_any = false;

    for (struct ifaddrs *ifa = ifap; ifa; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_LINK) continue;
        if (!(ifa->ifa_flags & IFF_UP) || !(ifa->ifa_flags & IFF_RUNNING)) continue;
        if (!is_interface_active(media_sock, ifa->ifa_name)) continue;

        struct if_data *ifd = (struct if_data *)ifa->ifa_data;
        if (!ifd) continue;

        int idx = -1;
        for (int i = 0; i < g_if_count; i++) {
            if (strcmp(g_interfaces[i].name, ifa->ifa_name) == 0) {
                idx = i;
                break;
            }
        }
        if (idx == -1 && g_if_count < MAX_NET_IFS) {
            idx = g_if_count++;
            memset(&g_interfaces[idx], 0, sizeof(NetInterfaceRecord));
            snprintf(g_interfaces[idx].name, sizeof(g_interfaces[idx].name), "%s", ifa->ifa_name);
            added_any = true;
        }
        if (idx == -1) continue;

        seen[idx] = true;
        NetInterfaceRecord *rec = &g_interfaces[idx];
        rec->active = true;
        uint64_t rx = ifd->ifi_ibytes;
        uint64_t tx = ifd->ifi_obytes;

        if (!rec->has_baseline) {
            rec->total_rx = rx;
            rec->total_tx = tx;
            rec->last_raw_rx = rx;
            rec->last_raw_tx = tx;
            rec->session_rx = 0;
            rec->session_tx = 0;
            rec->rate_rx = 0.0;
            rec->rate_tx = 0.0;
            rec->last_update = now;
            rec->has_baseline = true;
        } else {
            double dt = now - rec->last_update;
            if (dt > 0.05) {
                if (rx >= rec->last_raw_rx) {
                    uint64_t diff_rx = rx - rec->last_raw_rx;
                    rec->rate_rx = (double)diff_rx / dt;
                    rec->session_rx += diff_rx;
                }
                if (tx >= rec->last_raw_tx) {
                    uint64_t diff_tx = tx - rec->last_raw_tx;
                    rec->rate_tx = (double)diff_tx / dt;
                    rec->session_tx += diff_tx;
                }
                rec->total_rx = rx;
                rec->total_tx = tx;
                rec->last_raw_rx = rx;
                rec->last_raw_tx = tx;
                rec->last_update = now;
            }
        }
    }
    if (media_sock >= 0) close(media_sock);
    freeifaddrs(ifap);

    char current_name[32] = {0};
    if (g_if_count > 0 && g_current_if_idx >= 0 && g_current_if_idx < g_if_count) {
        snprintf(current_name, sizeof(current_name), "%s", g_interfaces[g_current_if_idx].name);
    }
    int write_i = 0;
    for (int i = 0; i < g_if_count; i++) {
        if (seen[i]) {
            if (write_i != i) {
                g_interfaces[write_i] = g_interfaces[i];
            }
            write_i++;
        }
    }
    bool count_changed = (write_i != g_if_count);
    g_if_count = write_i;

    if (added_any || count_changed) {
        qsort(g_interfaces, (size_t)g_if_count, sizeof(NetInterfaceRecord), compare_net_interfaces);
    }

    if (g_user_selected_if && (current_name[0] || g_preferred_ifname[0])) {
        const char *target = g_preferred_ifname[0] ? g_preferred_ifname : current_name;
        int new_sel = -1;
        for (int i = 0; i < g_if_count; i++) {
            if (strcmp(g_interfaces[i].name, target) == 0) {
                new_sel = i;
                break;
            }
        }
        if (new_sel != -1) {
            g_current_if_idx = new_sel;
            g_preferred_ifname[0] = '\0';
        } else if (current_name[0]) {
            for (int i = 0; i < g_if_count; i++) {
                if (strcmp(g_interfaces[i].name, current_name) == 0) {
                    g_current_if_idx = i;
                    break;
                }
            }
        }
    } else {
        int en0_idx = 0;
        for (int i = 0; i < g_if_count; i++) {
            if (strcmp(g_interfaces[i].name, "en0") == 0) {
                en0_idx = i;
                break;
            }
        }
        g_current_if_idx = en0_idx;
    }
}

void netmon_next_interface(void) {
    pthread_mutex_lock(&g_mutex);
    if (g_if_count > 0) {
        g_user_selected_if = true;
        g_preferred_ifname[0] = '\0';
        g_current_if_idx = (g_current_if_idx + 1) % g_if_count;
    }
    pthread_mutex_unlock(&g_mutex);
}

void netmon_prev_interface(void) {
    pthread_mutex_lock(&g_mutex);
    if (g_if_count > 0) {
        g_user_selected_if = true;
        g_preferred_ifname[0] = '\0';
        g_current_if_idx = (g_current_if_idx + g_if_count - 1) % g_if_count;
    }
    pthread_mutex_unlock(&g_mutex);
}

void netmon_set_interface(const char *ifname) {
    if (!ifname || !ifname[0]) return;
    pthread_mutex_lock(&g_mutex);
    g_user_selected_if = true;
    snprintf(g_preferred_ifname, sizeof(g_preferred_ifname), "%s", ifname);
    for (int i = 0; i < g_if_count; i++) {
        if (strcmp(g_interfaces[i].name, ifname) == 0) {
            g_current_if_idx = i;
            g_preferred_ifname[0] = '\0';
            break;
        }
    }
    pthread_mutex_unlock(&g_mutex);
}

const char *netmon_get_current_ifname(void) {
    if (g_preferred_ifname[0]) return g_preferred_ifname;
    if (g_if_count > 0 && g_current_if_idx >= 0 && g_current_if_idx < g_if_count) {
        return g_interfaces[g_current_if_idx].name;
    }
    return "en0";
}

void netmon_poll(void) {
    pthread_mutex_lock(&g_mutex);

    poll_libproc_sockets();
    collect_nettop_bandwidth();
    poll_interface_stats();

    size_t active_cnt = 0;
    double sum_down = 0.0, sum_up = 0.0;
    uint64_t cur_life_rx = 0, cur_life_tx = 0;

    for (size_t i = 0; i < g_proc_count; i++) {
        if (g_procs[i].active && !is_ignored_name(g_procs[i].name)) {
            if (active_cnt != i) {
                g_procs[active_cnt] = g_procs[i];
            }
            InternalProcessRecord *p = &g_procs[active_cnt];
            p->hist_rx[p->hist_idx] = p->rate_rx;
            p->hist_tx[p->hist_idx] = p->rate_tx;
            p->hist_idx = (p->hist_idx + 1) % NETMON_PROC_HIST_LEN;
            if (p->hist_count < NETMON_PROC_HIST_LEN) p->hist_count++;

            sum_down += p->rate_rx;
            sum_up += p->rate_tx;
            cur_life_rx += p->total_rx;
            cur_life_tx += p->total_tx;
            active_cnt++;
        }
    }
    g_proc_count = active_cnt;

    if (cur_life_rx > g_lifetime_rx) g_lifetime_rx = cur_life_rx;
    if (cur_life_tx > g_lifetime_tx) g_lifetime_tx = cur_life_tx;

    double cur_rx = (g_if_count > 0 && g_current_if_idx >= 0 && g_current_if_idx < g_if_count) ?
                    g_interfaces[g_current_if_idx].rate_rx : sum_down;
    double cur_tx = (g_if_count > 0 && g_current_if_idx >= 0 && g_current_if_idx < g_if_count) ?
                    g_interfaces[g_current_if_idx].rate_tx : sum_up;

    g_history_rx[g_history_idx] = cur_rx;
    g_history_tx[g_history_idx] = cur_tx;
    g_history_idx = (g_history_idx + 1) % NETMON_CHART_HISTORY_LEN;
    if (g_history_count < NETMON_CHART_HISTORY_LEN) g_history_count++;

    netmon_rebuild_view();
    g_net_dirty = 1;

    pthread_mutex_unlock(&g_mutex);
}

int netmon_get_proc_count(void) {
    return g_view_count;
}

int netmon_get_selected_index(void) {
    return g_selected_index;
}

void netmon_select_prev(void) {
    pthread_mutex_lock(&g_mutex);
    if (g_selected_index > 0) {
        g_selected_index--;
        if (g_selected_index < g_view_count) {
            g_inspected_pid = g_view[g_selected_index].pid;
            if (g_detail_open) collect_sockets_for_pid(g_inspected_pid);
        }
    }
    pthread_mutex_unlock(&g_mutex);
}

void netmon_select_next(void) {
    pthread_mutex_lock(&g_mutex);
    if (g_selected_index < g_view_count - 1) {
        g_selected_index++;
        if (g_selected_index < g_view_count) {
            g_inspected_pid = g_view[g_selected_index].pid;
            if (g_detail_open) collect_sockets_for_pid(g_inspected_pid);
        }
    }
    pthread_mutex_unlock(&g_mutex);
}

void netmon_select_index(int idx) {
    pthread_mutex_lock(&g_mutex);
    if (idx >= 0 && idx < g_view_count) {
        g_selected_index = idx;
        g_inspected_pid = g_view[g_selected_index].pid;
        if (g_detail_open) collect_sockets_for_pid(g_inspected_pid);
    }
    pthread_mutex_unlock(&g_mutex);
}

void netmon_cycle_sort(void) {
    pthread_mutex_lock(&g_mutex);
    g_sort_by = (NetSortColumn)((g_sort_by + 1) % NET_SORT_COUNT);
    netmon_rebuild_view();
    pthread_mutex_unlock(&g_mutex);
}

void netmon_set_sort(NetSortColumn col) {
    pthread_mutex_lock(&g_mutex);
    if (g_sort_by == col) {
        g_sort_descending = !g_sort_descending;
    } else {
        g_sort_by = col;
        g_sort_descending = true;
    }
    netmon_rebuild_view();
    pthread_mutex_unlock(&g_mutex);
}

void netmon_set_sort_state(NetSortColumn col, bool desc) {
    if (col < 0 || col >= NET_SORT_COUNT) return;
    pthread_mutex_lock(&g_mutex);
    g_sort_by = col;
    g_sort_descending = desc;
    netmon_rebuild_view();
    pthread_mutex_unlock(&g_mutex);
}

void netmon_toggle_sort_dir(void) {
    pthread_mutex_lock(&g_mutex);
    g_sort_descending = !g_sort_descending;
    netmon_rebuild_view();
    pthread_mutex_unlock(&g_mutex);
}

void netmon_toggle_totals(void) {
    pthread_mutex_lock(&g_mutex);
    g_show_lifetime_totals = !g_show_lifetime_totals;
    netmon_rebuild_view();
    pthread_mutex_unlock(&g_mutex);
}

void netmon_set_totals(bool lifetime) {
    pthread_mutex_lock(&g_mutex);
    g_show_lifetime_totals = lifetime;
    netmon_rebuild_view();
    pthread_mutex_unlock(&g_mutex);
}

void netmon_toggle_drawer(void) {
    pthread_mutex_lock(&g_mutex);
    g_detail_open = !g_detail_open;
    if (g_detail_open && g_view_count > 0 && g_selected_index < g_view_count) {
        g_inspected_pid = g_view[g_selected_index].pid;
        collect_sockets_for_pid(g_inspected_pid);
    }
    pthread_mutex_unlock(&g_mutex);
}

void netmon_set_fade_enabled(bool enabled) {
    pthread_mutex_lock(&g_mutex);
    g_fade_enabled = enabled;
    pthread_mutex_unlock(&g_mutex);
}

bool netmon_is_fade_enabled(void) {
    return g_fade_enabled;
}

void netmon_set_filter(const char *query) {
    pthread_mutex_lock(&g_mutex);
    if (query) {
        snprintf(g_filter_query, sizeof(g_filter_query), "%s", query);
    } else {
        g_filter_query[0] = '\0';
    }
    g_selected_index = 0;
    netmon_rebuild_view();
    pthread_mutex_unlock(&g_mutex);
}

const char *netmon_get_filter(void) {
    return g_filter_query;
}

void netmon_toggle_grouping(void) {
    pthread_mutex_lock(&g_mutex);
    g_group_procs = !g_group_procs;
    netmon_rebuild_view();
    pthread_mutex_unlock(&g_mutex);
}

void netmon_set_grouping(bool enabled) {
    pthread_mutex_lock(&g_mutex);
    g_group_procs = enabled;
    netmon_rebuild_view();
    pthread_mutex_unlock(&g_mutex);
}

bool netmon_is_grouping(void) {
    return g_group_procs;
}

bool netmon_is_selected_group_parent(void) {
    bool res = false;
    pthread_mutex_lock(&g_mutex);
    if (g_selected_index >= 0 && g_selected_index < g_view_count) {
        res = g_view[g_selected_index].is_group_parent;
    }
    pthread_mutex_unlock(&g_mutex);
    return res;
}

bool netmon_toggle_selected_group_expand(void) {
    bool toggled = false;
    pthread_mutex_lock(&g_mutex);
    if (g_group_procs && g_selected_index >= 0 && g_selected_index < g_view_count) {
        const char *gname = g_view[g_selected_index].name;
        if (g_view[g_selected_index].is_group_parent || g_view[g_selected_index].is_group_child) {
            int found = -1;
            for (int i = 0; i < g_expanded_group_count; i++) {
                if (strcasecmp(g_expanded_groups[i], gname) == 0) { found = i; break; }
            }
            if (found >= 0) {
                for (int i = found; i < g_expanded_group_count - 1; i++) {
                    snprintf(g_expanded_groups[i], sizeof(g_expanded_groups[i]), "%s", g_expanded_groups[i + 1]);
                }
                g_expanded_group_count--;
            } else if (g_expanded_group_count < 32) {
                snprintf(g_expanded_groups[g_expanded_group_count++], sizeof(g_expanded_groups[0]), "%s", gname);
            }
            netmon_rebuild_view();
            toggled = true;
        }
    }
    pthread_mutex_unlock(&g_mutex);
    return toggled;
}

void netmon_toggle_chart(void) {
    pthread_mutex_lock(&g_mutex);
    g_show_chart = !g_show_chart;
    pthread_mutex_unlock(&g_mutex);
}

void netmon_set_chart_shown(bool shown) {
    pthread_mutex_lock(&g_mutex);
    g_show_chart = shown;
    pthread_mutex_unlock(&g_mutex);
}

bool netmon_is_drawer_open(void) { return g_detail_open; }
bool netmon_is_chart_shown(void) { return g_show_chart; }
bool netmon_is_lifetime_totals(void) { return g_show_lifetime_totals; }
NetSortColumn netmon_get_sort_col(void) { return g_sort_by; }
bool netmon_get_sort_desc(void) { return g_sort_descending; }

double netmon_get_curr_rx(void) {
    if (g_if_count > 0 && g_current_if_idx >= 0 && g_current_if_idx < g_if_count) {
        return g_interfaces[g_current_if_idx].rate_rx;
    }
    size_t last_idx = (g_history_idx + NETMON_CHART_HISTORY_LEN - 1) % NETMON_CHART_HISTORY_LEN;
    return g_history_rx[last_idx];
}

double netmon_get_curr_tx(void) {
    if (g_if_count > 0 && g_current_if_idx >= 0 && g_current_if_idx < g_if_count) {
        return g_interfaces[g_current_if_idx].rate_tx;
    }
    size_t last_idx = (g_history_idx + NETMON_CHART_HISTORY_LEN - 1) % NETMON_CHART_HISTORY_LEN;
    return g_history_tx[last_idx];
}

uint64_t netmon_get_disp_rx(void) {
    if (g_if_count > 0 && g_current_if_idx >= 0 && g_current_if_idx < g_if_count) {
        return g_show_lifetime_totals ? g_interfaces[g_current_if_idx].total_rx : g_interfaces[g_current_if_idx].session_rx;
    }
    return g_show_lifetime_totals ? g_lifetime_rx : g_session_rx;
}

uint64_t netmon_get_disp_tx(void) {
    if (g_if_count > 0 && g_current_if_idx >= 0 && g_current_if_idx < g_if_count) {
        return g_show_lifetime_totals ? g_interfaces[g_current_if_idx].total_tx : g_interfaces[g_current_if_idx].session_tx;
    }
    return g_show_lifetime_totals ? g_lifetime_tx : g_session_tx;
}

static void make_box_row(char *out, size_t out_len, const char *content, int content_display_w, int target_inner_w) {
    int pad = target_inner_w - content_display_w;
    if (pad < 0) pad = 0;
    snprintf(out, out_len, "%s│ %s%*s %s│%s", CLR_BORDER, content, pad, "", CLR_BORDER, CLR_RESET);
}

static void make_box_top(char *out, size_t out_len, const char *title, int title_display_w, const char *title_color, int target_inner_w) {
    int dashes = target_inner_w - title_display_w - 2;
    if (dashes < 0) dashes = 0;
    char dash_buf[64] = {0};
    int doff = 0;
    for (int i = 0; i < dashes && doff < (int)sizeof(dash_buf) - 4; i++) {
        doff += snprintf(dash_buf + doff, sizeof(dash_buf) - doff, "─");
    }
    snprintf(out, out_len, "%s╭─ %s%s%s %s─╮%s", CLR_BORDER, title_color, title, CLR_BORDER, dash_buf, CLR_RESET);
}

static void make_box_bottom(char *out, size_t out_len, const char *title, int title_display_w, const char *title_color, int target_inner_w) {
    int dashes = target_inner_w - title_display_w - 2;
    if (dashes < 0) dashes = 0;
    char dash_buf[64] = {0};
    int doff = 0;
    for (int i = 0; i < dashes && doff < (int)sizeof(dash_buf) - 4; i++) {
        doff += snprintf(dash_buf + doff, sizeof(dash_buf) - doff, "─");
    }
    snprintf(out, out_len, "%s╰─ %s%s%s %s─╯%s", CLR_BORDER, title_color, title, CLR_BORDER, dash_buf, CLR_RESET);
}

static void smooth_series(double *arr, int len, int passes) {
    if (len < 3) return;
    double *temp = malloc(sizeof(double) * (size_t)len);
    if (!temp) return;

    for (int p = 0; p < passes; p++) {
        memcpy(temp, arr, sizeof(double) * (size_t)len);
        for (int i = 0; i < len; i++) {
            double prev = (i > 0) ? temp[i - 1] : temp[i];
            double next = (i < len - 1) ? temp[i + 1] : temp[i];
            arr[i] = 0.25 * prev + 0.50 * temp[i] + 0.25 * next;
        }
    }
    free(temp);
}

/* Rate meter generator */
static const char *get_rate_block(double ratio) {
    if (ratio <= 0.001) return " ";
    if (ratio < 0.25)   return "▄";
    if (ratio < 0.50)   return "▅";
    if (ratio < 0.75)   return "▆";
    if (ratio < 0.90)   return "▇";
    return "█";
}

static void pad_to_width(char *line, size_t maxlen, int width) {
    int cur = utf8_display_width(line);
    if (cur < width) {
        int off = (int)strlen(line);
        int needed = width - cur;
        for (int i = 0; i < needed && off < (int)maxlen - 1; i++) {
            line[off++] = ' ';
        }
        line[off] = '\0';
    }
}

void format_display_col(const char *src, int width, char *out, size_t out_len) {
    if (!out || out_len == 0) return;
    if (width <= 0) {
        out[0] = '\0';
        return;
    }
    size_t ooff = 0;
    int col = 0;
    const char *s = src ? src : "";
    while (*s && col < width) {
        int clen = 1, cw = 1;
        utf8_char_step(s, &clen, &cw);
        if (col + cw > width) break;
        if (ooff + (size_t)clen >= out_len) break;
        memcpy(out + ooff, s, (size_t)clen);
        ooff += (size_t)clen;
        col += cw;
        s += clen;
    }
    while (col < width && ooff + 1 < out_len) {
        out[ooff++] = ' ';
        col++;
    }
    out[ooff] = '\0';
}

int netmon_render_chart_lines(char lines[7][1024], int width) {
    pthread_mutex_lock(&g_mutex);

    const int BOX_INNER_W = 26;
    const int BOX_TOTAL_W = BOX_INNER_W + 4; // 30
    int graph_w = width - (BOX_TOTAL_W + 5);
    if (graph_w < 10) graph_w = 10;

    double curr_rx = netmon_get_curr_rx();
    double curr_tx = netmon_get_curr_tx();
    uint64_t disp_rx = netmon_get_disp_rx();
    uint64_t disp_tx = netmon_get_disp_tx();

    char down_rate[32], up_rate[32];
    char down_bits[32], up_bits[32];
    char down_tot[32], up_tot[32];

    format_iec_rate(down_rate, sizeof(down_rate), curr_rx);
    format_bits_rate(down_bits, sizeof(down_bits), curr_rx);
    format_iec_bytes(down_tot, sizeof(down_tot), (double)disp_rx);

    format_iec_rate(up_rate, sizeof(up_rate), curr_tx);
    format_bits_rate(up_bits, sizeof(up_bits), curr_tx);
    format_iec_bytes(up_tot, sizeof(up_tot), (double)disp_tx);

    char info_lines[7][256];
    make_box_top(info_lines[0], sizeof(info_lines[0]), "△ upload", 8, CLR_RED, BOX_INNER_W);

    char row1[128], raw1[128];
    snprintf(row1, sizeof(row1), "%s▲%s %-9s %s%-13s%s", CLR_RED, CLR_RESET, up_rate, CLR_MUTED, up_bits, CLR_RESET);
    snprintf(raw1, sizeof(raw1), "▲ %-9s %-13s", up_rate, up_bits);
    make_box_row(info_lines[1], sizeof(info_lines[1]), row1, term_display_width(raw1), BOX_INNER_W);

    char row2[128], raw2[128];
    snprintf(row2, sizeof(row2), "%sTotal:%s %s%-18s%s", CLR_MUTED, CLR_RESET, CLR_BOLD_WHITE, up_tot, CLR_RESET);
    snprintf(raw2, sizeof(raw2), "Total: %-18s", up_tot);
    make_box_row(info_lines[2], sizeof(info_lines[2]), row2, term_display_width(raw2), BOX_INNER_W);

    make_box_row(info_lines[3], sizeof(info_lines[3]), "", 0, BOX_INNER_W);

    char row4[128], raw4[128];
    snprintf(row4, sizeof(row4), "%s▼%s %-9s %s%-13s%s", CLR_GREEN, CLR_RESET, down_rate, CLR_MUTED, down_bits, CLR_RESET);
    snprintf(raw4, sizeof(raw4), "▼ %-9s %-13s", down_rate, down_bits);
    make_box_row(info_lines[4], sizeof(info_lines[4]), row4, term_display_width(raw4), BOX_INNER_W);

    char row5[128], raw5[128];
    snprintf(row5, sizeof(row5), "%sTotal:%s %s%-18s%s", CLR_MUTED, CLR_RESET, CLR_BOLD_WHITE, down_tot, CLR_RESET);
    snprintf(raw5, sizeof(raw5), "Total: %-18s", down_tot);
    make_box_row(info_lines[5], sizeof(info_lines[5]), row5, term_display_width(raw5), BOX_INNER_W);

    make_box_bottom(info_lines[6], sizeof(info_lines[6]), "▽ download", 10, CLR_GREEN, BOX_INNER_W);

    int samples = graph_w * 2;
    double *data_rx = calloc((size_t)samples, sizeof(double));
    double *data_tx = calloc((size_t)samples, sizeof(double));

    if (data_rx && data_tx) {
        int num_valid = (int)g_history_count;
        if (num_valid > samples) num_valid = samples;
        int empty_lead = samples - num_valid;

        for (int i = empty_lead; i < samples; i++) {
            int steps_from_latest = (num_valid - 1) - (i - empty_lead);
            int h_idx = ((int)g_history_idx - 1 - steps_from_latest + NETMON_CHART_HISTORY_LEN * 2) % NETMON_CHART_HISTORY_LEN;
            data_rx[i] = g_history_rx[h_idx];
            data_tx[i] = g_history_tx[h_idx];
        }

        smooth_series(data_rx, samples, 2);
        smooth_series(data_tx, samples, 2);

        double max_seen_rx = 0.0, max_seen_tx = 0.0;
        for (int i = 0; i < samples; i++) {
            if (data_rx[i] > max_seen_rx) max_seen_rx = data_rx[i];
            if (data_tx[i] > max_seen_tx) max_seen_tx = data_tx[i];
        }

        if (max_seen_rx > g_peak_rx) g_peak_rx = max_seen_rx;
        else {
            g_peak_rx = g_peak_rx * 0.95 + max_seen_rx * 0.05;
            if (g_peak_rx < CHART_MIN_SCALE) g_peak_rx = CHART_MIN_SCALE;
        }

        if (max_seen_tx > g_peak_tx) g_peak_tx = max_seen_tx;
        else {
            g_peak_tx = g_peak_tx * 0.95 + max_seen_tx * 0.05;
            if (g_peak_tx < CHART_MIN_SCALE) g_peak_tx = CHART_MIN_SCALE;
        }
    }

    double peak_rx = g_peak_rx;
    double peak_tx = g_peak_tx;

    for (int r = 0; r < 7; r++) {
        char buf[1024];
        int off = snprintf(buf, sizeof(buf), "  ");

        if (r < 3) {
            int horizon = r;
            int cur_high = (int)round(100.0 * (3 - horizon) / 3.0);
            int cur_low  = (int)round(100.0 * (3 - (horizon + 1)) / 3.0);
            int clamp_min = (horizon == 2) ? 1 : 0;

            off += snprintf(buf + off, sizeof(buf) - off, "%s", CLR_RED);
            for (int col = 0; col < graph_w && data_tx; col++) {
                double vl = (data_tx[col * 2] / peak_tx) * 100.0;
                double vr = (data_tx[col * 2 + 1] / peak_tx) * 100.0;
                int res[2];
                for (int a = 0; a < 2; a++) {
                    double v = (a == 0) ? vl : vr;
                    if (v >= cur_high) res[a] = 4;
                    else if (v <= cur_low) res[a] = clamp_min;
                    else {
                        int lvl = (int)round((v - cur_low) * 4.0 / (cur_high - cur_low) + 0.1);
                        if (lvl < clamp_min) lvl = clamp_min;
                        if (lvl > 4) lvl = 4;
                        res[a] = lvl;
                    }
                }
                off += snprintf(buf + off, sizeof(buf) - off, "%s", BRAILLE_UP[res[0] * 5 + res[1]]);
            }
        } else {
            int horizon = 3 - (r - 3);
            int cur_high = (int)round(100.0 * (4 - horizon) / 4.0);
            int cur_low  = (int)round(100.0 * (4 - (horizon + 1)) / 4.0);
            int clamp_min = (horizon == 3) ? 1 : 0;

            off += snprintf(buf + off, sizeof(buf) - off, "%s", CLR_GREEN);
            for (int col = 0; col < graph_w && data_rx; col++) {
                double vl = (data_rx[col * 2] / peak_rx) * 100.0;
                double vr = (data_rx[col * 2 + 1] / peak_rx) * 100.0;
                int res[2];
                for (int a = 0; a < 2; a++) {
                    double v = (a == 0) ? vl : vr;
                    if (v >= cur_high) res[a] = 4;
                    else if (v <= cur_low) res[a] = clamp_min;
                    else {
                        int lvl = (int)round((v - cur_low) * 4.0 / (cur_high - cur_low) + 0.1);
                        if (lvl < clamp_min) lvl = clamp_min;
                        if (lvl > 4) lvl = 4;
                        res[a] = lvl;
                    }
                }
                off += snprintf(buf + off, sizeof(buf) - off, "%s", BRAILLE_DOWN[res[0] * 5 + res[1]]);
            }
        }

        off += snprintf(buf + off, sizeof(buf) - off, "%s  %s", CLR_RESET, info_lines[r]);
        snprintf(lines[r], sizeof(lines[r]), "%s", buf);
        pad_to_width(lines[r], sizeof(lines[r]), width);
    }

    free(data_rx);
    free(data_tx);

    pthread_mutex_unlock(&g_mutex);
    return 7;
}

static void format_col_hdr(char *out, size_t out_len, const char *title, bool is_sorted, const char *ind, int width, bool align_right, bool is_active) {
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

int netmon_render_proc_lines(char lines[][1024], int max_lines, int width, int scroll_offset, bool is_active) {
    pthread_mutex_lock(&g_mutex);

    int line_idx = 0;
    const char *ind = g_sort_descending ? "▼" : "▲";

    // Column widths fitting width cleanly (down_w & up_w = 10 to fit 999.9 KB/s without shifting)
    int pid_w   = 6;
    int conn_w  = 4;
    int down_w  = 10;
    int up_w    = 10;
    int rx_w    = 8;
    int tx_w    = 8;
    int meter_w = 8;
    int fixed   = 2 + pid_w + 1 + 1 + conn_w + 1 + down_w + 1 + up_w + 1 + rx_w + 1 + tx_w + 2 + meter_w + 2; // 64 row + 2 scrollbar
    int name_w  = width - fixed;
    if (name_w < 14) name_w = 14;

    char h_pid[64], h_name[512], h_conn[64], h_down[64], h_up[64], h_rx[64], h_tx[64];
    format_col_hdr(h_pid, sizeof(h_pid), "PID", g_sort_by == NET_SORT_PID, ind, pid_w, false, is_active);
    format_col_hdr(h_name, sizeof(h_name), "PROCESS", g_sort_by == NET_SORT_NAME, ind, name_w, false, is_active);
    format_col_hdr(h_conn, sizeof(h_conn), "CONN", g_sort_by == NET_SORT_CONNS, ind, conn_w, true, is_active);
    format_col_hdr(h_down, sizeof(h_down), "DOWN/s", g_sort_by == NET_SORT_DOWN_RATE, ind, down_w, true, is_active);
    format_col_hdr(h_up, sizeof(h_up), "UP/s", g_sort_by == NET_SORT_UP_RATE, ind, up_w, true, is_active);
    format_col_hdr(h_rx, sizeof(h_rx), "TOT RX", g_sort_by == NET_SORT_TOTAL_RX, ind, rx_w, true, is_active);
    format_col_hdr(h_tx, sizeof(h_tx), "TOT TX", g_sort_by == NET_SORT_TOTAL_TX, ind, tx_w, true, is_active);

    // Header matching dashboard style
    snprintf(lines[line_idx++], 1024,
             "  %s %s %s %s %s %s %s  \033[1;37mIN ↹ OUT\033[0m",
             h_pid, h_name, h_conn, h_down, h_up, h_rx, h_tx);

    // Separator rule
    char sep[512] = {0};
    int soff = snprintf(sep, sizeof(sep), "  ");
    for (int i = 2; i < width - 2 && soff < (int)sizeof(sep) - 4; i++) {
        soff += snprintf(sep + soff, sizeof(sep) - soff, "─");
    }
    snprintf(lines[line_idx++], 1024, "%s%s\033[0m", is_active ? "\033[1;36m" : "\033[0;37m", sep);

    // Compute max rates for activity meter
    double max_rx = 1024.0, max_tx = 1024.0;
    for (int i = 0; i < g_view_count; i++) {
        if (g_view[i].rate_rx > max_rx) max_rx = g_view[i].rate_rx;
        if (g_view[i].rate_tx > max_tx) max_tx = g_view[i].rate_tx;
    }

    int visible = max_lines - 2;
    if (visible < 1) visible = 1;

    int thumb_top = -1, thumb_bot = -1;
    int total_procs = g_view_count;
    if (total_procs > 0) {
        if (total_procs <= visible) {
            thumb_top = 0;
            thumb_bot = visible - 1;
        } else {
            int thumb_h = (visible * visible) / total_procs;
            if (thumb_h < 1) thumb_h = 1;
            if (thumb_h > visible) thumb_h = visible;
            int max_scroll = total_procs - visible;
            int s = scroll_offset;
            if (s < 0) s = 0;
            if (s > max_scroll) s = max_scroll;
            thumb_top = (max_scroll > 0) ? (s * (visible - thumb_h) + max_scroll / 2) / max_scroll : 0;
            if (thumb_top < 0) thumb_top = 0;
            if (thumb_top > visible - thumb_h) thumb_top = visible - thumb_h;
            thumb_bot = thumb_top + thumb_h - 1;
        }
    }

    double now_sec = get_time_sec();
    bool warmup_done = (g_netmon_start_time > 0.0 && (now_sec - g_netmon_start_time) > 3.5);
    bool filtering = (g_filter_query[0] != '\0');
    int data_start_line = line_idx;
    for (int i = 0; i < visible; i++) {
        int idx = scroll_offset + i;
        int row_l = line_idx++;
        bool is_sel = false;
        bool is_new_pulse = false;
        if (idx < g_view_count) {
            NetViewRow *p = &g_view[idx];
            is_sel = (idx == g_selected_index && is_active);
            is_new_pulse = (warmup_done && p->first_seen > 0.0 && (now_sec - p->first_seen) <= 2.5);

            char s_down[32], s_up[32], s_rx[32], s_tx[32];
            format_iec_rate(s_down, sizeof(s_down), p->rate_rx);
            format_iec_rate(s_up, sizeof(s_up), p->rate_tx);

            uint64_t disp_r = g_show_lifetime_totals ? p->total_rx : p->session_rx;
            uint64_t disp_t = g_show_lifetime_totals ? p->total_tx : p->session_tx;
            format_iec_bytes(s_rx, sizeof(s_rx), (double)disp_r);
            format_iec_bytes(s_tx, sizeof(s_tx), (double)disp_t);

            int half_m = meter_w / 2;
            char meter_rx[32] = {0}, meter_tx[32] = {0};
            int rx_blocks = (int)round((p->rate_rx / max_rx) * half_m);
            int tx_blocks = (int)round((p->rate_tx / max_tx) * half_m);
            if (rx_blocks > half_m) rx_blocks = half_m;
            if (tx_blocks > half_m) tx_blocks = half_m;

            int mroff = 0;
            for (int k = 0; k < half_m - rx_blocks; k++) mroff += sprintf(meter_rx + mroff, " ");
            for (int k = 0; k < rx_blocks; k++) mroff += sprintf(meter_rx + mroff, "%s", get_rate_block(p->rate_rx / max_rx));

            int mtoff = 0;
            for (int k = 0; k < tx_blocks; k++) mtoff += sprintf(meter_tx + mtoff, "%s", get_rate_block(p->rate_tx / max_tx));
            for (int k = 0; k < half_m - tx_blocks; k++) mtoff += sprintf(meter_tx + mtoff, " ");

            char disp_name[192], col_name[256];
            if (p->is_group_parent) {
                snprintf(disp_name, sizeof(disp_name), "%s %s (%d)",
                         p->is_expanded ? "▾" : "▸", p->name, p->group_count);
            } else if (p->is_group_child) {
                snprintf(disp_name, sizeof(disp_name), "  └ %s", p->name);
            } else {
                snprintf(disp_name, sizeof(disp_name), "%s", p->name);
            }
            format_display_col(disp_name, name_w, col_name, sizeof(col_name));

            const char *bg = is_sel ? CLR_SEL_BG : "";
            const char *rst = is_sel ? ("\033[0m" CLR_SEL_BG) : "\033[0m";
            const char *name_clr = filtering ? "\033[1;31m" : (is_new_pulse ? "\033[1;32m" : "\033[38;5;221m");

            snprintf(lines[row_l], 1024,
                     "  %s\033[38;5;117m%-*d%s %s%s%s \033[38;5;152m%*d%s \033[1;32m%*s%s \033[1;91m%*s%s \033[38;5;114m%*s%s \033[38;5;203m%*s%s  \033[1;32m%s%s\033[1;91m%s\033[0m",
                     bg,
                     pid_w, p->pid, rst,
                     name_clr, col_name, rst,
                     conn_w, p->conns, rst,
                     down_w, s_down, rst,
                     up_w, s_up, rst,
                     rx_w, s_rx, rst,
                     tx_w, s_tx, rst,
                     meter_rx, rst,
                     meter_tx);
            if (g_fade_enabled && !is_sel && !filtering && !is_new_pulse) {
                int fstep = ansi_table_fade_step(i, visible, scroll_offset, g_view_count);
                if (fstep >= 0) {
                    ansi_apply_vertical_fade(lines[row_l], 1024, fstep, true);
                }
            }
        } else {
            snprintf(lines[row_l], 1024, "  \033[38;5;240m--\033[0m");
        }
        pad_to_width(lines[row_l], 1024, width - 2);
        bool has_thumb = (thumb_top >= 0 && i >= thumb_top && i <= thumb_bot);
        size_t cur_len = strlen(lines[row_l]);
        snprintf(lines[row_l] + cur_len, 1024 - cur_len, "%s",
                 has_thumb ? " \033[38;5;248m▐\033[0m" : "  ");
    }

    for (int k = 0; k < data_start_line && k < line_idx; k++) {
        pad_to_width(lines[k], 1024, width);
    }

    pthread_mutex_unlock(&g_mutex);
    return line_idx;
}

bool netmon_get_selected_proc(NetProcessRecord *out) {
    if (!out) return false;
    pthread_mutex_lock(&g_mutex);
    if (g_view_count == 0 || g_selected_index < 0 || g_selected_index >= g_view_count) {
        pthread_mutex_unlock(&g_mutex);
        return false;
    }
    NetViewRow *p = &g_view[g_selected_index];
    out->pid = p->pid;
    snprintf(out->name, sizeof(out->name), "%s", p->name);
    out->conns = p->conns;
    out->total_rx = p->total_rx;
    out->total_tx = p->total_tx;
    out->session_rx = p->session_rx;
    out->session_tx = p->session_tx;
    out->rate_rx = p->rate_rx;
    out->rate_tx = p->rate_tx;
    pthread_mutex_unlock(&g_mutex);
    return true;
}

bool netmon_get_proc_by_pid(pid_t pid, NetProcessRecord *out) {
    if (!out) return false;
    pthread_mutex_lock(&g_mutex);
    for (size_t i = 0; i < g_proc_count; i++) {
        if (g_procs[i].pid == pid) {
            InternalProcessRecord *p = &g_procs[i];
            out->pid = p->pid;
            snprintf(out->name, sizeof(out->name), "%s", p->name);
            out->conns = p->conns;
            out->total_rx = p->total_rx;
            out->total_tx = p->total_tx;
            out->session_rx = p->session_rx;
            out->session_tx = p->session_tx;
            out->rate_rx = p->rate_rx;
            out->rate_tx = p->rate_tx;
            pthread_mutex_unlock(&g_mutex);
            return true;
        }
    }
    pthread_mutex_unlock(&g_mutex);
    return false;
}

int netmon_get_sockets_for_pid(pid_t pid, NetSocketDetail *out, int max_out) {
    if (!out || max_out <= 0 || pid <= 0) return 0;
    pthread_mutex_lock(&g_mutex);
    collect_sockets_for_pid(pid);
    int n = (int)g_socket_count;
    if (n > max_out) n = max_out;
    for (int i = 0; i < n; i++) {
        out[i] = g_sockets[i];
    }
    pthread_mutex_unlock(&g_mutex);
    return n;
}

int netmon_render_pid_chart_lines(pid_t pid, char lines[7][1024], int width) {
    pthread_mutex_lock(&g_mutex);

    InternalProcessRecord *rec = NULL;
    for (size_t i = 0; i < g_proc_count; i++) {
        if (g_procs[i].pid == pid) {
            rec = &g_procs[i];
            break;
        }
    }

    const int BOX_INNER_W = 26;
    const int BOX_TOTAL_W = BOX_INNER_W + 4; // 30
    int graph_w = width - (BOX_TOTAL_W + 5);
    if (graph_w < 10) graph_w = 10;

    double curr_rx = rec ? rec->rate_rx : 0.0;
    double curr_tx = rec ? rec->rate_tx : 0.0;
    uint64_t disp_rx = rec ? (g_show_lifetime_totals ? rec->total_rx : rec->session_rx) : 0;
    uint64_t disp_tx = rec ? (g_show_lifetime_totals ? rec->total_tx : rec->session_tx) : 0;

    char down_rate[32], up_rate[32];
    char down_bits[32], up_bits[32];
    char down_tot[32], up_tot[32];

    format_iec_rate(down_rate, sizeof(down_rate), curr_rx);
    format_bits_rate(down_bits, sizeof(down_bits), curr_rx);
    format_iec_bytes(down_tot, sizeof(down_tot), (double)disp_rx);

    format_iec_rate(up_rate, sizeof(up_rate), curr_tx);
    format_bits_rate(up_bits, sizeof(up_bits), curr_tx);
    format_iec_bytes(up_tot, sizeof(up_tot), (double)disp_tx);

    char info_lines[7][256];
    make_box_top(info_lines[0], sizeof(info_lines[0]), "△ upload", 8, CLR_RED, BOX_INNER_W);

    char row1[128], raw1[128];
    snprintf(row1, sizeof(row1), "%s▲%s %-9s %s%-13s%s", CLR_RED, CLR_RESET, up_rate, CLR_MUTED, up_bits, CLR_RESET);
    snprintf(raw1, sizeof(raw1), "▲ %-9s %-13s", up_rate, up_bits);
    make_box_row(info_lines[1], sizeof(info_lines[1]), row1, term_display_width(raw1), BOX_INNER_W);

    char row2[128], raw2[128];
    snprintf(row2, sizeof(row2), "%sTotal:%s %s%-18s%s", CLR_MUTED, CLR_RESET, CLR_BOLD_WHITE, up_tot, CLR_RESET);
    snprintf(raw2, sizeof(raw2), "Total: %-18s", up_tot);
    make_box_row(info_lines[2], sizeof(info_lines[2]), row2, term_display_width(raw2), BOX_INNER_W);

    make_box_row(info_lines[3], sizeof(info_lines[3]), "", 0, BOX_INNER_W);

    char row4[128], raw4[128];
    snprintf(row4, sizeof(row4), "%s▼%s %-9s %s%-13s%s", CLR_GREEN, CLR_RESET, down_rate, CLR_MUTED, down_bits, CLR_RESET);
    snprintf(raw4, sizeof(raw4), "▼ %-9s %-13s", down_rate, down_bits);
    make_box_row(info_lines[4], sizeof(info_lines[4]), row4, term_display_width(raw4), BOX_INNER_W);

    char row5[128], raw5[128];
    snprintf(row5, sizeof(row5), "%sTotal:%s %s%-18s%s", CLR_MUTED, CLR_RESET, CLR_BOLD_WHITE, down_tot, CLR_RESET);
    snprintf(raw5, sizeof(raw5), "Total: %-18s", down_tot);
    make_box_row(info_lines[5], sizeof(info_lines[5]), row5, term_display_width(raw5), BOX_INNER_W);

    make_box_bottom(info_lines[6], sizeof(info_lines[6]), "▽ download", 10, CLR_GREEN, BOX_INNER_W);

    int samples = graph_w * 2;
    double *data_rx = calloc((size_t)samples, sizeof(double));
    double *data_tx = calloc((size_t)samples, sizeof(double));
    double peak_rx = 1024.0;
    double peak_tx = 1024.0;

    if (rec && data_rx && data_tx && rec->hist_count > 0) {
        int num_valid = rec->hist_count;
        if (num_valid > samples) num_valid = samples;
        int empty_lead = samples - num_valid;

        for (int i = empty_lead; i < samples; i++) {
            int steps_from_latest = (num_valid - 1) - (i - empty_lead);
            int h_idx = (rec->hist_idx - 1 - steps_from_latest + NETMON_PROC_HIST_LEN * 2) % NETMON_PROC_HIST_LEN;
            data_rx[i] = rec->hist_rx[h_idx];
            data_tx[i] = rec->hist_tx[h_idx];
        }

        smooth_series(data_rx, samples, 2);
        smooth_series(data_tx, samples, 2);

        for (int i = 0; i < samples; i++) {
            if (data_rx[i] > peak_rx) peak_rx = data_rx[i];
            if (data_tx[i] > peak_tx) peak_tx = data_tx[i];
        }
    }

    for (int r = 0; r < 7; r++) {
        char buf[1024];
        int off = snprintf(buf, sizeof(buf), "  ");

        if (r < 3) {
            int horizon = r;
            int cur_high = (int)round(100.0 * (3 - horizon) / 3.0);
            int cur_low  = (int)round(100.0 * (3 - (horizon + 1)) / 3.0);
            int clamp_min = (horizon == 2) ? 1 : 0;

            off += snprintf(buf + off, sizeof(buf) - off, "%s", CLR_RED);
            for (int col = 0; col < graph_w && data_tx; col++) {
                double vl = (data_tx[col * 2] / peak_tx) * 100.0;
                double vr = (data_tx[col * 2 + 1] / peak_tx) * 100.0;
                int res[2];
                for (int a = 0; a < 2; a++) {
                    double v = (a == 0) ? vl : vr;
                    if (v >= cur_high) res[a] = 4;
                    else if (v <= cur_low) res[a] = clamp_min;
                    else {
                        int lvl = (int)round((v - cur_low) * 4.0 / (cur_high - cur_low) + 0.1);
                        if (lvl < clamp_min) lvl = clamp_min;
                        if (lvl > 4) lvl = 4;
                        res[a] = lvl;
                    }
                }
                off += snprintf(buf + off, sizeof(buf) - off, "%s", BRAILLE_UP[res[0] * 5 + res[1]]);
            }
            off += snprintf(buf + off, sizeof(buf) - off, "%s", CLR_RESET);
        } else if (r >= 3 && r < 6) {
            int horizon = r - 3;
            int cur_high = (int)round(100.0 * (horizon + 1) / 3.0);
            int cur_low  = (int)round(100.0 * horizon / 3.0);
            int clamp_min = (horizon == 0) ? 1 : 0;

            off += snprintf(buf + off, sizeof(buf) - off, "%s", CLR_GREEN);
            for (int col = 0; col < graph_w && data_rx; col++) {
                double vl = (data_rx[col * 2] / peak_rx) * 100.0;
                double vr = (data_rx[col * 2 + 1] / peak_rx) * 100.0;
                int res[2];
                for (int a = 0; a < 2; a++) {
                    double v = (a == 0) ? vl : vr;
                    if (v >= cur_high) res[a] = 4;
                    else if (v <= cur_low) res[a] = clamp_min;
                    else {
                        int lvl = (int)round((v - cur_low) * 4.0 / (cur_high - cur_low) + 0.1);
                        if (lvl < clamp_min) lvl = clamp_min;
                        if (lvl > 4) lvl = 4;
                        res[a] = lvl;
                    }
                }
                off += snprintf(buf + off, sizeof(buf) - off, "%s", BRAILLE_DOWN[res[0] * 5 + res[1]]);
            }
            off += snprintf(buf + off, sizeof(buf) - off, "%s", CLR_RESET);
        } else {
            for (int col = 0; col < graph_w; col++) {
                off += snprintf(buf + off, sizeof(buf) - off, " ");
            }
        }

        snprintf(lines[r], 1024, "%s  %s", buf, info_lines[r]);
        pad_to_width(lines[r], 1024, width);
    }

    free(data_rx);
    free(data_tx);
    pthread_mutex_unlock(&g_mutex);
    return 7;
}

int netmon_render_socket_drawer(char lines[][1024], int max_lines, int width) {
    if (!g_detail_open) return 0;
    pthread_mutex_lock(&g_mutex);

    int line_idx = 0;
    const char *sel_name = (g_selected_index >= 0 && g_selected_index < g_view_count) ? g_view[g_selected_index].name : "";
    pid_t sel_pid = (g_selected_index >= 0 && g_selected_index < g_view_count) ? g_view[g_selected_index].pid : 0;

    char title[512];
    int toff = snprintf(title, sizeof(title), "  \033[1;36m┌── Sockets: %s (PID %d) ", sel_name, sel_pid);
    for (int i = term_display_width(title); i < width - 1 && toff < (int)sizeof(title) - 8; i++) {
        toff += snprintf(title + toff, sizeof(title) - toff, "─");
    }
    snprintf(title + toff, sizeof(title) - toff, "┐\033[0m");
    snprintf(lines[line_idx++], 1024, "%s", title);

    int visible_sockets = g_socket_count > 5 ? 5 : (int)g_socket_count;
    if (visible_sockets == 0) {
        char row[512];
        snprintf(row, sizeof(row), "  \033[1;36m│\033[0m \033[38;5;245mNo active external TCP/UDP connections reported.\033[0m");
        pad_to_width(row, sizeof(row), width - 1);
        int rlen = (int)strlen(row);
        snprintf(row + rlen, sizeof(row) - rlen, "\033[1;36m│\033[0m");
        snprintf(lines[line_idx++], 1024, "%s", row);
    } else {
        char hdr[512];
        snprintf(hdr, sizeof(hdr), "  \033[1;36m│\033[0m \033[1;37m%-4s %-24s %-24s %-12s\033[0m",
                 "PROT", "LOCAL", "REMOTE", "STATE");
        pad_to_width(hdr, sizeof(hdr), width - 1);
        int hlen = (int)strlen(hdr);
        snprintf(hdr + hlen, sizeof(hdr) - hlen, "\033[1;36m│\033[0m");
        snprintf(lines[line_idx++], 1024, "%s", hdr);

        for (int i = 0; i < visible_sockets && line_idx < max_lines - 1; i++) {
            NetSocketDetail *sd = &g_sockets[i];
            char loc[32], rem[32];
            snprintf(loc, sizeof(loc), "%s", sd->local);
            snprintf(rem, sizeof(rem), "%s", sd->remote);

            char row[512];
            snprintf(row, sizeof(row), "  \033[1;36m│\033[0m \033[38;5;250m%-4s %-24.24s %-24.24s %-12.12s\033[0m",
                     sd->proto, loc, rem, sd->state);
            pad_to_width(row, sizeof(row), width - 1);
            int rlen = (int)strlen(row);
            snprintf(row + rlen, sizeof(row) - rlen, "\033[1;36m│\033[0m");
            snprintf(lines[line_idx++], 1024, "%s", row);
        }
    }

    char bottom[512];
    int boff = snprintf(bottom, sizeof(bottom), "  \033[1;36m└");
    for (int i = 3; i < width - 1 && boff < (int)sizeof(bottom) - 8; i++) {
        boff += snprintf(bottom + boff, sizeof(bottom) - boff, "─");
    }
    snprintf(bottom + boff, sizeof(bottom) - boff, "┘\033[0m");
    snprintf(lines[line_idx++], 1024, "%s", bottom);

    for (int k = 0; k < line_idx; k++) {
        pad_to_width(lines[k], 1024, width);
    }

    pthread_mutex_unlock(&g_mutex);
    return line_idx;
}
