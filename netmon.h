#ifndef NETMON_H
#define NETMON_H

#include <stdint.h>
#include <stdbool.h>
#include <sys/types.h>

#define NETMON_MAX_PROCS 2048
#define NETMON_MAX_SOCKETS 64
#define NETMON_CHART_HISTORY_LEN 1024
#define NETMON_PROC_HIST_LEN 128

typedef enum {
    NET_SORT_DOWN_RATE,
    NET_SORT_UP_RATE,
    NET_SORT_CONNS,
    NET_SORT_TOTAL_RX,
    NET_SORT_TOTAL_TX,
    NET_SORT_PID,
    NET_SORT_NAME,
    NET_SORT_COUNT
} NetSortColumn;

typedef struct {
    char proto[16];
    char local[64];
    char remote[64];
    char state[24];
    uint64_t bytes_in;
    uint64_t bytes_out;
} NetSocketDetail;

typedef struct {
    pid_t pid;
    char name[128];
    int conns;
    uint64_t total_rx;
    uint64_t total_tx;
    uint64_t session_rx;
    uint64_t session_tx;
    double rate_rx; // bytes per second
    double rate_tx; // bytes per second
} NetProcessRecord;

/* Initialization and Polling */
void netmon_init(void);
void netmon_poll(void);
void netmon_cleanup(void);
bool netmon_consume_dirty(void);

/* Navigation and Selection */
int  netmon_get_proc_count(void);
int  netmon_get_selected_index(void);
void netmon_select_prev(void);
void netmon_select_next(void);
void netmon_select_index(int idx);
void netmon_scroll_by(int delta);

/* Toggles & Options */
void netmon_cycle_sort(void);
void netmon_set_sort(NetSortColumn col);
void netmon_set_sort_state(NetSortColumn col, bool desc);
void netmon_toggle_sort_dir(void);
void netmon_toggle_totals(void);
void netmon_set_totals(bool lifetime);
void netmon_toggle_drawer(void);
void netmon_toggle_chart(void);
void netmon_set_chart_shown(bool shown);
void netmon_set_fade_enabled(bool enabled);
bool netmon_is_fade_enabled(void);
void netmon_set_filter(const char *query);
const char *netmon_get_filter(void);
void netmon_toggle_grouping(void);
void netmon_set_grouping(bool enabled);
bool netmon_is_grouping(void);
bool netmon_toggle_selected_group_expand(void);
bool netmon_is_selected_group_parent(void);

bool netmon_is_drawer_open(void);
bool netmon_is_chart_shown(void);
bool netmon_is_lifetime_totals(void);
NetSortColumn netmon_get_sort_col(void);
bool netmon_get_sort_desc(void);

/* Interface Selection */
void netmon_next_interface(void);
void netmon_prev_interface(void);
void netmon_set_interface(const char *ifname);
const char *netmon_get_current_ifname(void);

/* Current Rates & Totals */
double   netmon_get_curr_rx(void);
double   netmon_get_curr_tx(void);
uint64_t netmon_get_disp_rx(void);
uint64_t netmon_get_disp_tx(void);

int  term_display_width(const char *s);
void utf8_char_step(const char *s, int *out_bytes, int *out_width);
void format_display_col(const char *src, int width, char *out, size_t out_len);
void ansi_xterm256_to_rgb(int idx, int *r, int *g, int *b);
int  ansi_table_fade_step(int row_idx, int visible_rows, int scroll_offset, int total_rows);
void ansi_apply_vertical_fade(char *line, size_t maxlen, int fade_step, bool truecolor_blend);

/* Process & Socket Inspection */
bool netmon_get_selected_proc(NetProcessRecord *out);
bool netmon_get_proc_by_pid(pid_t pid, NetProcessRecord *out);
int  netmon_get_sockets_for_pid(pid_t pid, NetSocketDetail *out, int max_out);

/* Renderers into line buffers */
int  netmon_render_chart_lines(char lines[7][1024], int width);
int  netmon_render_pid_chart_lines(pid_t pid, char lines[7][1024], int width);
int  netmon_render_proc_lines(char lines[][1024], int max_lines, int width, int scroll_offset, bool is_active);
int  netmon_render_socket_drawer(char lines[][1024], int max_lines, int width);

#endif /* NETMON_H */
