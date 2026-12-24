/* Read-only storage bridge. All handles and buffers stay inside one
 * serialized mount. The caller copies each name before the callback returns. */
#ifndef CATER_MEDIA_H
#define CATER_MEDIA_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    uint64_t key;
    uint64_t length;
} CaterItem;

typedef struct {
    void *(*open)(void *port, uint64_t capacity, CaterItem *root);
    void (*close)(void *volume);
    bool (*list)(void *volume, const CaterItem *dir, void *sink);
    bool (*read)(void *volume, const CaterItem *item, uint64_t offset, void *data, size_t size);
} CaterReader;

bool cater_media_bytes(void *port, uint64_t offset, void *data, size_t size);
bool cater_media_add(void *sink, uint64_t key, uint64_t length, bool directory,
                     const char *name, size_t size);
const CaterReader *cater_media_reader(bool ntfs);
#endif
