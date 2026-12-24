/* Narrow freestanding runtime used only by the storage libraries. */
#ifndef CATER_FS_STDLIB_H
#define CATER_FS_STDLIB_H
#include <stddef.h>
void *cater_fs_malloc(size_t size);
void *cater_fs_calloc(size_t count, size_t size);
void *cater_fs_realloc(void *ptr, size_t size);
void cater_fs_free(void *ptr);
#define ext4_user_malloc cater_fs_malloc
#define ext4_user_calloc cater_fs_calloc
#define ext4_user_realloc cater_fs_realloc
#define ext4_user_free cater_fs_free
#define qsort cater_fs_sort
void cater_fs_sort(void *buf, size_t count, size_t width,
                   int (*compare)(const void *, const void *));
#endif
