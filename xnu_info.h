#ifndef XNU_INFO_H
#define XNU_INFO_H

#include <stddef.h>

typedef void (*XnuInfoProgressCb)(const char *text, void *ctx);

/* Collects xnu_info sections sequentially into an allocated text buffer,
 * invoking cb after each section update so interactive UIs can render live progress.
 * Caller does NOT free the string passed to cb; cb should copy it if needed. */
void xnu_info_run_with_callback(XnuInfoProgressCb cb, void *ctx);

#endif /* XNU_INFO_H */
