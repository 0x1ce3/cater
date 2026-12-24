/* Freestanding libfdt environment header for Cater kernel.
 *
 * Replaces dtc/libfdt/libfdt_env.h so libfdt compiles cleanly with
 * link_libc = false on freestanding 64-bit targets without pulling in
 * <stdlib.h> or <string.h>.
 */

#ifndef LIBFDT_ENV_H
#define LIBFDT_ENV_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <limits.h>

typedef uint16_t fdt16_t;
typedef uint32_t fdt32_t;
typedef uint64_t fdt64_t;

#define EXTRACT_BYTE(x, n) ((unsigned long long)((uint8_t *)&x)[n])
#define CPU_TO_FDT16(x) ((EXTRACT_BYTE(x, 0) << 8) | EXTRACT_BYTE(x, 1))
#define CPU_TO_FDT32(x) ((EXTRACT_BYTE(x, 0) << 24) | (EXTRACT_BYTE(x, 1) << 16) | \
                         (EXTRACT_BYTE(x, 2) << 8) | EXTRACT_BYTE(x, 3))
#define CPU_TO_FDT64(x) ((EXTRACT_BYTE(x, 0) << 56) | (EXTRACT_BYTE(x, 1) << 48) | \
                         (EXTRACT_BYTE(x, 2) << 40) | (EXTRACT_BYTE(x, 3) << 32) | \
                         (EXTRACT_BYTE(x, 4) << 24) | (EXTRACT_BYTE(x, 5) << 16) | \
                         (EXTRACT_BYTE(x, 6) << 8) | EXTRACT_BYTE(x, 7))

static inline uint16_t fdt16_to_cpu(fdt16_t x) { return (uint16_t)CPU_TO_FDT16(x); }
static inline fdt16_t cpu_to_fdt16(uint16_t x) { return (fdt16_t)CPU_TO_FDT16(x); }
static inline uint32_t fdt32_to_cpu(fdt32_t x) { return (uint32_t)CPU_TO_FDT32(x); }
static inline fdt32_t cpu_to_fdt32(uint32_t x) { return (fdt32_t)CPU_TO_FDT32(x); }
static inline uint64_t fdt64_to_cpu(fdt64_t x) { return (uint64_t)CPU_TO_FDT64(x); }
static inline fdt64_t cpu_to_fdt64(uint64_t x) { return (fdt64_t)CPU_TO_FDT64(x); }

#undef CPU_TO_FDT64
#undef CPU_TO_FDT32
#undef CPU_TO_FDT16
#undef EXTRACT_BYTE

/* Freestanding string/memory primitives supplied by compiler_rt and fdt_shim.zig. */
extern void *memcpy(void *dst, const void *src, size_t n);
extern void *memmove(void *dst, const void *src, size_t n);
extern void *memset(void *dst, int c, size_t n);
extern int memcmp(const void *a, const void *b, size_t n);
extern void *memchr(const void *s, int c, size_t n);
extern size_t strlen(const char *s);
extern size_t strnlen(const char *s, size_t maxlen);
extern int strcmp(const char *a, const char *b);
extern int strncmp(const char *a, const char *b, size_t n);
extern char *strchr(const char *s, int c);
extern char *strrchr(const char *s, int c);
extern unsigned long strtoul(const char *nptr, char **endptr, int base);

#endif /* LIBFDT_ENV_H */
