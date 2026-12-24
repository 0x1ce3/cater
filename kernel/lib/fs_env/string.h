/* Do not replace the host's libc or the kernel's libfdt symbols. */
#ifndef CATER_FS_STRING_H
#define CATER_FS_STRING_H
#include <stddef.h>
void *memcpy(void *, const void *, size_t);
void *memmove(void *, const void *, size_t);
void *memset(void *, int, size_t);
int memcmp(const void *, const void *, size_t);
#define strchr cater_fs_strchr
static inline char *strchr(const char *s, int ch) {
    do {
        if ((unsigned char)*s == (unsigned char)ch) return (char *)s;
    } while (*s++);
    return NULL;
}
#define strlen cater_fs_strlen
#define strcmp cater_fs_strcmp
#define strncmp cater_fs_strncmp
#define strcpy cater_fs_strcpy
#define strncpy cater_fs_strncpy
static inline size_t strlen(const char *s) {
    const char *p = s;
    while (*p) ++p;
    return (size_t)(p - s);
}
static inline int strncmp(const char *a, const char *b, size_t n) {
    for (size_t i = 0; i < n; ++i)
        if (!a[i] || a[i] != b[i]) return (unsigned char)a[i] - (unsigned char)b[i];
    return 0;
}
static inline int strcmp(const char *a, const char *b) {
    return strncmp(a, b, (size_t)-1);
}
static inline char *strncpy(char *dst, const char *src, size_t n) {
    size_t i = 0;
    for (; i < n && src[i]; ++i) dst[i] = src[i];
    if (i < n) memset(dst + i, 0, n - i);
    return dst;
}
static inline char *strcpy(char *dst, const char *src) {
    return memcpy(dst, src, strlen(src) + 1);
}
#endif
