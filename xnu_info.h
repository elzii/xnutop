#ifndef XNU_INFO_H
#define XNU_INFO_H

#include <stddef.h>

typedef void (*XnuInfoProgressCb)(const char *text, void *ctx);
typedef void (*XnuInfoDualProgressCb)(const char *left_text, const char *right_text, void *ctx);
typedef void (*XnuInfoTriProgressCb)(const char *col1_text, const char *col2_text, const char *col3_text, void *ctx);

/* Collects xnu_info sections sequentially into an allocated text buffer,
 * invoking cb after each section update so interactive UIs can render live progress.
 * Caller does NOT free the string passed to cb; cb should copy it if needed. */
void xnu_info_run_with_callback(XnuInfoProgressCb cb, void *ctx);

/* Collects xnu_info into separate left (RAM, GPU, CPU, NETWORK) and right
 * (USB, BATTERY, SYSTEM) column buffers for dual-column dashboard rendering. */
void xnu_info_run_dual_with_callback(XnuInfoDualProgressCb cb, void *ctx);

/* Collects xnu_info into 3 column buffers:
 * col1: RAM, GPU, CPU, NETWORK
 * col2: BATTERY, SYSTEM
 * col3: USB */
void xnu_info_run_tri_with_callback(XnuInfoTriProgressCb cb, void *ctx);

#endif /* XNU_INFO_H */
