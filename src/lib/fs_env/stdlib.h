/* Narrow freestanding runtime used only by the storage libraries. */
#ifndef CATER_FS_STDLIB_H
#define CATER_FS_STDLIB_H
#include <stddef.h>
void *ext4_user_malloc(size_t size);
void *ext4_user_calloc(size_t count, size_t size);
void *ext4_user_realloc(void *ptr, size_t size);
void ext4_user_free(void *ptr);
#define qsort cater_fs_sort
void cater_fs_sort(void *buf, size_t count, size_t width,
                   int (*compare)(const void *, const void *));
#endif
