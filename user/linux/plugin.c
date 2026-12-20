/* Late-loaded Linux library with a BSS longer than one hardware page. */
#include <stddef.h>

static _Thread_local int factor = 3;
static volatile unsigned char buffer[12345];

int plugin_apply(int value) {
    for (size_t i = 0; i < sizeof buffer; i++)
        if (buffer[i] != 0) return -1;
    buffer[sizeof buffer - 1] = 1;
    return value * factor++;
}
