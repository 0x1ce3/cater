/* Layer 3 NTFS-3G import bridge. One VFS mutex serializes the device
 * cursor, library state and errno. No host paths or writable device access. */
#include "config.h"
#include "volume.h"
#include "device.h"
#include "inode.h"
#include "attrib.h"
#include "dir.h"
#include "unistr.h"
#include "logging.h"
#include "cater_media.h"

int cater_ntfs_errno;

/* The VFS reports mount and read errors at its own boundary. The library
 * must not try to print untrusted names or invoke a firmware service. */
void ntfs_log_early_error(const char *format, ...) {}

int ntfs_log_redirect(const char *function, const char *file, int line,
                      u32 level, void *data, const char *format, ...) {
    return 0;
}

typedef struct {
    ntfs_volume *volume;
    void *port;
    s64 size;
    s64 position;
} Media;

typedef struct ntfs_device Device;

static int open_device(Device *dev, int flags) {
    if (flags != O_RDONLY) {
        errno = EROFS;
        return -1;
    }
    NDevSetReadOnly(dev);
    NDevSetOpen(dev);
    return 0;
}

static int close_device(Device *dev) {
    NDevClearOpen(dev);
    return 0;
}

static s64 seek_device(Device *dev, s64 offset, int whence) {
    Media *media = dev->d_private;
    s64 base;
    switch (whence) {
        case SEEK_SET: base = 0; break;
        case SEEK_CUR: base = media->position; break;
        case SEEK_END: base = media->size; break;
        default: errno = EINVAL; return -1;
    }
    if (offset < -base || offset > media->size - base) {
        errno = EINVAL;
        return -1;
    }
    media->position = base + offset;
    return media->position;
}

static s64 pread_device(Device *dev, void *data, s64 count, s64 offset) {
    Media *media = dev->d_private;
    if (offset < 0 || offset > media->size || count < 0) {
        errno = EINVAL;
        return -1;
    }
    if (count > media->size - offset) count = media->size - offset;
    if (count && !cater_media_bytes(media->port, offset, data, count)) {
        errno = EIO;
        return -1;
    }
    return count;
}

static s64 read_device(Device *dev, void *data, s64 count) {
    Media *media = dev->d_private;
    s64 actual = pread_device(dev, data, count, media->position);
    if (actual > 0) media->position += actual;
    return actual;
}

static s64 reject_write(Device *dev, const void *data, s64 count, s64 offset) {
    errno = EROFS;
    return -1;
}

static s64 write_device(Device *dev, const void *data, s64 count) {
    return reject_write(dev, data, count, 0);
}

static int sync_device(Device *dev) { return 0; }
static int stat_device(Device *dev, struct stat *buf) {
    errno = ENOTSUP;
    return -1;
}
static int ioctl_device(Device *dev, unsigned long request, void *data) {
    errno = ENOTTY;
    return -1;
}

static void *mount_ntfs(void *port, uint64_t capacity, CaterItem *root) {
    static struct ntfs_device_operations operations = {
        .open = open_device, .close = close_device, .seek = seek_device,
        .read = read_device, .pread = pread_device,
        .write = write_device, .pwrite = reject_write,
        .sync = sync_device, .stat = stat_device, .ioctl = ioctl_device,
    };
    if (capacity > INT64_MAX) return NULL;
    Media *media = cater_fs_calloc(1, sizeof(*media));
    if (!media) return NULL;
    media->port = port;
    media->size = (s64)capacity;
    Device *device = ntfs_device_alloc("media", 0, &operations, media);
    if (!device) goto fail;
    media->volume = ntfs_device_mount(device, NTFS_MNT_RDONLY | NTFS_MNT_FORENSIC);
    if (!media->volume) {
        ntfs_device_free(device);
        goto fail;
    }
    NVolClearShowSysFiles(media->volume);
    *root = (CaterItem){FILE_root, 0};
    return media;
fail:
    cater_fs_free(media);
    return NULL;
}

static void close_ntfs(void *state) {
    Media *media = state;
    ntfs_umount(media->volume, TRUE);
    cater_fs_free(media);
}

typedef struct {
    Media *media;
    void *sink;
} Scan;

static int emit_entry(void *arg, const ntfschar *name, int length, int type,
                      s64 position, MFT_REF ref, unsigned kind) {
    Scan *scan = arg;
    if (position < 2 || MREF(ref) < FILE_first_user || type == FILE_NAME_DOS ||
        (kind != NTFS_DT_DIR && kind != NTFS_DT_REG)) return 0;
    ntfs_inode *inode = ntfs_inode_open(scan->media->volume, ref);
    if (!inode) return -1;
    bool hidden = (inode->flags & (FILE_ATTR_REPARSE_POINT | FILE_ATTR_ENCRYPTED)) != 0;
    s64 size = kind == NTFS_DT_DIR ? 0 : inode->data_size;
    if (ntfs_inode_close(inode) || size < 0) return -1;
    if (hidden) return 0;
    char utf8[3 * 255 + 1], *out = utf8;
    int count = ntfs_ucstombs(name, length, &out, sizeof(utf8));
    if (count <= 0 || count >= (int)sizeof(utf8)) return -1;
    return cater_media_add(scan->sink, ref, size, kind == NTFS_DT_DIR, utf8, count) ? 0 : -1;
}

static bool list_ntfs(void *state, const CaterItem *dir, void *sink) {
    Media *media = state;
    ntfs_inode *inode = ntfs_inode_open(media->volume, dir->key);
    if (!inode) return false;
    Scan scan = {media, sink};
    s64 position = 0;
    int result = ntfs_readdir(inode, &position, &scan, emit_entry);
    return ntfs_inode_close(inode) == 0 && result == 0 && position == -1;
}

static bool read_ntfs(void *state, const CaterItem *item, uint64_t offset, void *data, size_t size) {
    Media *media = state;
    ntfs_inode *inode = ntfs_inode_open(media->volume, item->key);
    if (!inode) return false;
    ntfs_attr *attr = ntfs_attr_open(inode, AT_DATA, AT_UNNAMED, 0);
    bool ok = attr && ntfs_attr_pread(attr, offset, size, data) == (s64)size;
    if (attr) ntfs_attr_close(attr);
    return ntfs_inode_close(inode) == 0 && ok;
}

const CaterReader cater_ntfs_reader = {mount_ntfs, close_ntfs, list_ntfs, read_ntfs};
