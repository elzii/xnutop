#ifndef BLUETOOTH_H
#define BLUETOOTH_H

#include <stdbool.h>
#include <sys/types.h>

#define MAX_BT_DEVICES 64
#define BT_RSSI_HIST_LEN 64

typedef enum {
    BT_SORT_STATUS = 0,
    BT_SORT_NAME,
    BT_SORT_TYPE,
    BT_SORT_RSSI,
    BT_SORT_ADDR,
    BT_SORT_BATTERY,
    BT_SORT_COUNT
} BtSortColumn;

typedef struct {
    char name[64];
    char address[24];
    char type[16];
    bool connected;
    bool in_range;
    bool is_paired;
    int rssi; // negative dBm (e.g. -68), 0 if unknown
    double last_seen;
    double first_seen;
    unsigned int class_of_device;
    int battery_percent; // -1 if unknown
    int battery_left;    // -1 if unknown (e.g. AirPods L)
    int battery_right;   // -1 if unknown (e.g. AirPods R)
    int battery_case;    // -1 if unknown (e.g. AirPods Case)
    unsigned int vendor_id;
    unsigned int product_id;
    unsigned int hci_handle;
    char services[256];
    int rssi_hist[BT_RSSI_HIST_LEN];
    int rssi_hist_count;
    int rssi_min;
    int rssi_max;
} BtDeviceRecord;

/* Lifecycle */
void bluetooth_set_background(bool enabled);
void bluetooth_init(void);
void bluetooth_poll(void);
void bluetooth_cleanup(void);
bool bluetooth_consume_dirty(void);

/* State & Counts */
int  bluetooth_get_count(void);
int  bluetooth_get_selected_index(void);
bool bluetooth_is_powered_on(void);
bool bluetooth_get_selected_device(BtDeviceRecord *out);
bool bluetooth_get_device_by_addr(const char *addr, BtDeviceRecord *out);

/* Navigation */
void bluetooth_select_prev(void);
void bluetooth_select_next(void);
void bluetooth_select_index(int idx);

/* Sorting & Options */
void bluetooth_cycle_sort(void);
void bluetooth_set_sort(BtSortColumn col);
void bluetooth_set_sort_state(BtSortColumn col, bool desc);
void bluetooth_toggle_sort_dir(void);
BtSortColumn bluetooth_get_sort_col(void);
bool bluetooth_get_sort_desc(void);
bool bluetooth_sort_col_at_x(int width, int px, BtSortColumn *out_col);
void bluetooth_set_filter(const char *query);
const char *bluetooth_get_filter(void);
void bluetooth_toggle_sparkline(void);
void bluetooth_set_sparkline(bool enabled);
bool bluetooth_is_sparkline(void);
void bluetooth_set_fade_enabled(bool enabled);
bool bluetooth_is_fade_enabled(void);

/* Rendering */
int bluetooth_render_lines(char lines[][1024], int max_lines, int width, int scroll_offset, bool is_active);

#endif /* BLUETOOTH_H */
