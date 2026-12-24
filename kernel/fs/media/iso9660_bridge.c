/* Layer 3 read-only ISO 9660 adapter. Use lib9660 for descriptor, directory
 * and file operations. The mount mutex protects one reusable sector buffer. */
#include "cater_media.h"
#include <stdlib.h>
#include "lib9660.c"

typedef struct {
    l9660_fs fs;
    l9660_dir cursor;
    void *port;
    uint64_t sectors;
    uint32_t previous;
    unsigned descriptor;
} Iso;

static bool read_sector(l9660_fs *fs, void *data, uint32_t sector) {
    Iso *iso = (Iso *)fs;
    /* The pinned library asks for sector 16 on each descriptor iteration.
     * Walk past boot records but never scan an unbounded descriptor chain. */
    if (iso->descriptor) {
        if (iso->descriptor >= 48) return false;
        sector = iso->descriptor++;
    }
    /* A zero first record in a directory sector cannot advance the cursor. */
    if (sector == iso->previous || sector >= iso->sectors) return false;
    iso->previous = sector;
    return cater_media_bytes(iso->port, (uint64_t)sector * 2048, data, 2048);
}

static bool valid_extent(Iso *iso, uint64_t sector, uint64_t length) {
    return sector <= iso->sectors && length <= (iso->sectors - sector) * 2048;
}

static void *iso_open(void *port, uint64_t capacity, CaterItem *root) {
    Iso *iso = cater_fs_calloc(1, sizeof(*iso));
    if (!iso) return NULL;
    iso->port = port;
    iso->sectors = capacity / 2048;
    iso->descriptor = 16;
    if (l9660_openfs(&iso->fs, read_sector) != L9660_OK) goto fail;
    const l9660_vdesc_primary *pvd = PVD(&iso->fs.pvd);
    uint32_t sectors = READ32(pvd->volume_space_size);
    if (pvd->hdr.version != 1 || READ16(pvd->logical_block_size) != 2048 ||
        sectors > iso->sectors || sectors < 17 || pvd->root_dir_ent.length != 34 ||
        !(pvd->root_dir_ent.flags & DENT_ISDIR) || pvd->root_dir_ent.xattr_length)
        goto fail;
    iso->descriptor = 0;
    iso->sectors = sectors;
    if (l9660_fs_open_root(&iso->cursor, &iso->fs) != L9660_OK) goto fail;
    root->key = iso->cursor.file.first_sector;
    root->length = iso->cursor.file.length;
    if (!root->length || !valid_extent(iso, root->key, root->length)) goto fail;
    return iso;
fail:
    cater_fs_free(iso);
    return NULL;
}

static l9660_file *select_item(Iso *iso, const CaterItem *item) {
    l9660_file *file = &iso->cursor.file;
    file->first_sector = (uint32_t)item->key;
    file->length = (uint32_t)item->length;
    file->position = 0;
    iso->previous = UINT32_MAX;
    return file;
}

static bool iso_list(void *state, const CaterItem *dir, void *sink) {
    Iso *iso = state;
    l9660_file *file = select_item(iso, dir);
    if (dir->length > UINT32_MAX - 2048) return false;
    for (;;) {
        l9660_dirent *entry;
        if (l9660_readdir(&iso->cursor, &entry) != L9660_OK) return false;
        if (!entry) return true;
        size_t left = sizeof(file->buf) - (size_t)((char *)entry - file->buf);
        if (left < sizeof(*entry) || entry->length > left ||
            entry->length < sizeof(*entry) + entry->name_len ||
            entry->name_len == 0 || file->position > file->length ||
            entry->unit_size || entry->gap_size || (entry->flags & 0x80)) return false;
        if (entry->name_len == 1 && (unsigned char)entry->name[0] < 2) continue;
        if (entry->flags & DENT_ASSOCIATED) continue;
        size_t n = entry->name_len;
        /* Hide the conventional version suffix but retain other versions. */
        if (n >= 2 && entry->name[n-2] == ';' && entry->name[n-1] == '1') {
            n -= 2;
            if (n && entry->name[n-1] == '.') --n;
        }
        uint64_t first = (uint64_t)(uint32_t)READ32(entry->sector) + entry->xattr_length;
        uint32_t size = READ32(entry->size);
        if (!valid_extent(iso, first, size) ||
            !cater_media_add(sink, first, size, (entry->flags & DENT_ISDIR) != 0, entry->name, n))
            return false;
    }
}

static bool iso_read(void *state, const CaterItem *item, uint64_t offset, void *data, size_t size) {
    Iso *iso = state;
    l9660_file *file = select_item(iso, item);
    /* Seek from outside the requested sector so a partial first read
     * always refills the buffer, even after a different file used it. */
    file->position = offset < 2048 ? 2048 : 0;
    if (l9660_seek(file, L9660_SEEK_SET, (int32_t)offset) != L9660_OK) return false;
    while (size) {
        size_t actual = 0;
        if (l9660_read(file, data, size, &actual) != L9660_OK || !actual || actual > size)
            return false;
        data = (uint8_t *)data + actual;
        size -= actual;
    }
    return true;
}

const CaterReader *cater_media_reader(bool ntfs) {
    static const CaterReader iso = {iso_open, cater_fs_free, iso_list, iso_read};
    if (!ntfs) return &iso;
#ifdef CATER_WITH_NTFS
    extern const CaterReader cater_ntfs_reader;
    return &cater_ntfs_reader;
#else
    return NULL;
#endif
}
