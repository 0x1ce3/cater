/* Startup dependency for the Linux runtime linker checks. */
#include <unistd.h>

static _Thread_local int value = 10;
static int initialized;
static int *reference = &initialized;

__attribute__((constructor)) static void start(void) {
    initialized = getpid() > 0;
}

int counter_add(int n) {
    if (!*reference) return -1;
    return value += n;
}
