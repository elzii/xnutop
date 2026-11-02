#ifndef BLUETOOTH_H
#define BLUETOOTH_H

#include <stdbool.h>
#include <sys/types.h>

#define MAX_BT_DEVICES 64

typedef enum {
    BT_SORT_STATUS = 0,
    BT_SORT_NAME,
    BT_SORT_TYPE,
    BT_SORT_RSSI,
    BT_SORT_ADDR,
    BT_SORT_COUNT
} BtSortColumn;

typedef struct {
    char name[64];
    char address[24];
    char type[16];
    bool connected;
    bool in_range;
    int rssi; // negative dBm (e.g. -68), 0 if unknown
    double last_seen;
} BtDeviceRecord;

/* Lifecycle */
void bluetooth_init(void);
void bluetooth_poll(void);
void bluetooth_cleanup(void);

/* State & Counts */
int  bluetooth_get_count(void);
int  bluetooth_get_selected_index(void);
bool bluetooth_is_powered_on(void);

/* Navigation */
void bluetooth_select_prev(void);
void bluetooth_select_next(void);
void bluetooth_select_index(int idx);

/* Sorting */
void bluetooth_cycle_sort(void);
void bluetooth_set_sort(BtSortColumn col);
void bluetooth_toggle_sort_dir(void);
BtSortColumn bluetooth_get_sort_col(void);
bool bluetooth_get_sort_desc(void);

/* Rendering */
int bluetooth_render_lines(char lines[][1024], int max_lines, int width, int scroll_offset, bool is_active);

#endif /* BLUETOOTH_H */
