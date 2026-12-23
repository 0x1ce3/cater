/* Private FatFs R0.16 bridge. The volume mutex protects each active slot.
 * Zig serializes registration and assigns a distinct drive to every live
 * volume. The only persistent library object is FATFS. All file handles
 * are closed before the sector transaction is committed or abandoned. */
#include <stdbool.h>
#include <stdlib.h>
#include <ff.c>

typedef struct {
    FATFS fs;
    FATFS saved;
    void *port;
    uint32_t sectors;
    char root[4];
} Session;

extern bool cater_fat_io(void *port, uint32_t sector, uint32_t count,
                         uint8_t *data, bool write);

void *ff_memalloc(UINT size) {
    return cater_fs_malloc(size);
}

void ff_memfree(void *p) {
    cater_fs_free(p);
}

static Session *device(BYTE id) {
    return id < FF_VOLUMES ? (Session *)FatFs[id] : NULL;
}

DSTATUS disk_status(BYTE id) {
    return device(id) ? 0 : STA_NOINIT;
}

DSTATUS disk_initialize(BYTE id) {
    return disk_status(id);
}

static DRESULT transfer(BYTE id, BYTE *data, LBA_t lba, UINT count, bool write) {
    Session *s = device(id);
    if (!s || lba >= s->sectors || count > s->sectors - lba) return RES_PARERR;
    return cater_fat_io(s->port, lba, count, data, write) ? RES_OK : RES_ERROR;
}

DRESULT disk_read(BYTE id, BYTE *data, LBA_t lba, UINT count) {
    return transfer(id, data, lba, count, false);
}

DRESULT disk_write(BYTE id, const BYTE *data, LBA_t lba, UINT count) {
    return transfer(id, (BYTE *)data, lba, count, true);
}

DRESULT disk_ioctl(BYTE id, BYTE cmd, void *out) {
    Session *s = device(id);
    if (!s) return RES_NOTRDY;
    switch (cmd) {
    case CTRL_SYNC: return RES_OK; /* The caller commits after releasing FatFs. */
    case GET_SECTOR_COUNT: *(LBA_t *)out = s->sectors; return RES_OK;
    case GET_SECTOR_SIZE: *(WORD *)out = FF_MAX_SS; return RES_OK;
    case GET_BLOCK_SIZE: *(DWORD *)out = 1; return RES_OK;
    default: return RES_PARERR;
    }
}

void cater_fat_close(Session *s) {
    f_mount(NULL, s->root, 0);
    ff_memfree(s);
}

typedef struct {
    uint32_t kind, unit, free, clusters, fat_sectors;
} Geometry;

int cater_fat_open(Session **out, void *port, uint32_t sectors, BYTE drive,
                   BYTE format, Geometry *info) {
    if (drive >= FF_VOLUMES || device(drive)) return FR_INVALID_DRIVE;
    Session *s = ff_memalloc(sizeof(*s));
    if (!s) return FR_NOT_ENOUGH_CORE;
    memset(s, 0, sizeof(*s));
    s->port = port;
    s->sectors = sectors;
    s->root[0] = '0' + drive;
    s->root[1] = ':';
    s->root[2] = '/';
    FRESULT rc = f_mount(&s->fs, s->root, format ? 0 : 1);
    if (!rc && format) {
        MKFS_PARM options = {
            .fmt = FM_SFD | (format == FS_EXFAT ? FM_EXFAT :
                             format == FS_FAT32 ? FM_FAT32 : FM_FAT),
            .n_fat = format == FS_EXFAT ? 1 : 2,
            .align = 1,
            .au_size = format == FS_EXFAT ? 4096 : 512,
        };
        rc = f_mkfs(s->root, &options, NULL, 4096);
        if (!rc) rc = f_mount(&s->fs, s->root, 1);
        if (!rc && s->fs.fs_type != format) rc = FR_MKFS_ABORTED;
    }
    if (!rc && s->fs.volbase != 0) rc = FR_NO_FILESYSTEM;
    if (!rc) {
        FATFS *fs;
        rc = f_getfree(s->root, &info->free, &fs);
        if (!rc) {
            info->kind = fs->fs_type;
            info->unit = fs->csize;
            info->clusters = fs->n_fatent - 2;
            info->fat_sectors = fs->fsize;
        }
    }
    if (rc) {
        cater_fat_close(s);
        return rc;
    }
    *out = s;
    return FR_OK;
}

/* The host fixture uses the mounted layout to select replay targets. */
void cater_fat_metadata(Session *s, uint32_t *sectors) {
    FATFS *fs = &s->fs;
    sectors[0] = fs->fatbase;
    sectors[1] = fs->fs_type < FS_FAT32 ? fs->dirbase : clst2sect(fs, fs->dirbase);
}

/* The sector overlay handles on-disk rollback. Restore the library's
 * allocation hints and window too if a transaction cannot be committed. */
void cater_fat_begin(Session *s, uint32_t available) {
    s->saved = s->fs;
    s->fs.free_clst = available;
}

void cater_fat_abort(Session *s) {
    s->fs = s->saved;
}

int cater_fat_finish(Session *s, uint32_t *available) {
    FRESULT rc = sync_fs(&s->fs);
    if (!rc) *available = s->fs.free_clst;
    return rc;
}

typedef struct {
    uint64_t size, allocation;
    uint32_t index, first;
    uint8_t directory, flags, readonly, has_long_name;
    uint8_t dates[32];
    char name[FF_LFN_BUF + 1];
    char alias[FF_SFN_BUF + 1];
} Entry;

/* Ask FatFs for every successor, including contiguous exFAT runs. Track
 * ownership independently so a cycle or a shared cluster terminates the
 * walk before its directory is enqueued. The caller owns the bitset. */
static FRESULT claim(FFOBJID *obj, BYTE *owners, DWORD *count, bool fixed) {
    FATFS *fs = obj->fs;
    const DWORD bytes = fs->csize * SS(fs);
    if (obj->objsize > (QWORD)(fs->n_fatent - 2) * bytes) return FR_INT_ERR;
    DWORD expected = (DWORD)((obj->objsize + bytes - 1) / bytes);
    DWORD current = obj->sclust;
    if (!current) return fixed && !expected ? FR_OK : FR_INT_ERR;
    const DWORD end = fs->fs_type == FS_FAT12 ? 0xff8 :
                      fs->fs_type == FS_FAT16 ? 0xfff8 :
                      fs->fs_type == FS_FAT32 ? 0xffffff8 : 0x7ffffff8;
    DWORD length = 0;
    while (current < end) {
        if (current < 2 || current >= fs->n_fatent) return FR_INT_ERR;
        DWORD i = current - 2;
        BYTE mask = 1u << (i % 8);
        if (owners[i/8] & mask) return FR_INT_ERR;
        owners[i/8] |= mask;
        ++length;
        current = get_fat(obj, current);
        if (current == 0xffffffff) return FR_DISK_ERR;
    }
    if (!length || (fixed && length != expected)) return FR_INT_ERR;
    *count += length;
    return FR_OK;
}

int cater_fat_claim(Session *s, const Entry *entry, BYTE *owners, DWORD *count) {
    FATFS *fs = &s->fs;
    FFOBJID obj = {.fs = fs};
    if (entry) {
        obj.sclust = entry->first;
        obj.objsize = entry->allocation;
        obj.stat = entry->flags;
        return claim(&obj, owners, count, !entry->directory || fs->fs_type == FS_EXFAT);
    }
    if (fs->fs_type < FS_FAT32) return FR_OK; /* Fixed root outside the data area. */
    obj.sclust = fs->dirbase;
    FRESULT rc = claim(&obj, owners, count, false);
    if (rc || fs->fs_type != FS_EXFAT) return rc;

    /* Metadata streams are hidden by f_readdir. Include both in the
     * allocation census before comparing it with the volume bitmap. */
    DIR root = {.obj = {.fs = fs}};
    rc = dir_sdi(&root, 0);
    unsigned seen = 0;
    while (!rc) {
        rc = move_window(fs, root.sect);
        if (rc) return rc;
        BYTE type = root.dir[0];
        if (!type) break;
        if (type == ET_BITMAP || type == ET_UPCASE) {
            unsigned bit = type == ET_BITMAP ? 1 : 2;
            if (seen & bit) return FR_INT_ERR;
            seen |= bit;
            obj.sclust = ld_32(root.dir + 20);
            obj.objsize = ld_64(root.dir + 24);
            if (!obj.objsize || (type == ET_BITMAP && obj.objsize < (fs->n_fatent + 5) / 8)) return FR_INT_ERR;
            rc = claim(&obj, owners, count, true);
            if (rc) return rc;
        }
        rc = dir_next(&root, 0);
    }
    if (rc && rc != FR_NO_FILE) return rc;
    return seen == 3 ? FR_OK : FR_INT_ERR;
}

int cater_fat_verify(Session *s, const BYTE *owners, DWORD count) {
    FATFS *fs = &s->fs;
    DWORD total = fs->n_fatent - 2;
    if (count != total - fs->free_clst) return FR_INT_ERR;
    if (fs->fs_type == FS_EXFAT) {
        for (DWORD i = 0; i < total; i += 8) {
            FRESULT rc = move_window(fs, fs->bitbase + i / 8 / SS(fs));
            if (rc) return rc;
            BYTE mask = total - i < 8 ? (1u << (total - i)) - 1 : 0xff;
            if ((fs->win[(i/8) % SS(fs)] ^ owners[i/8]) & mask) return FR_INT_ERR;
        }
    } else if (fs->n_fats == 2) {
        BYTE mirror[FF_MAX_SS];
        for (DWORD i = 0; i < fs->fsize; ++i) {
            FRESULT rc = move_window(fs, fs->fatbase + i);
            if (rc) return rc;
            if (disk_read(fs->pdrv, mirror, fs->fatbase + fs->fsize + i, 1)) return FR_DISK_ERR;
            if (memcmp(fs->win, mirror, sizeof mirror)) return FR_INT_ERR;
        }
    }
    return FR_OK;
}

static FRESULT describe(DIR *dir, Entry *out) {
    FILINFO info = {0};
    get_fileinfo(dir, &info);
    if (!info.fname[0] || !strcmp(info.fname, "?")) return FR_INVALID_NAME;
    memset(out, 0, sizeof(*out));
    out->size = info.fsize;
    out->directory = !!(info.fattrib & AM_DIR);
    out->readonly = !!(info.fattrib & AM_RDO);
    out->index = dir->dptr / SZDIRE;
    out->has_long_name = dir->blk_ofs != 0xffffffff;
    strcpy(out->name, info.fname);
    strcpy(out->alias, info.altname);
    /* Normalize just the timestamps for the guest's UTC calendar policy. */
    FATFS *fs = dir->obj.fs;
    if (fs->fs_type == FS_EXFAT) {
        BYTE *e = fs->dirbuf;
        FFOBJID obj = {.fs = fs};
        init_alloc_info(&obj, dir);
        /* FatFs reads to data length. Reject uninitialized tails imported
         * from another implementation before exposing their contents. */
        if (ld_64(e + XDIR_ValidFileSize) != obj.objsize) return FR_NO_FILESYSTEM;
        out->first = obj.sclust;
        out->allocation = obj.objsize;
        out->flags = obj.stat;
        memcpy(out->dates + DIR_CrtTime, e + XDIR_CrtTime, 4);
        out->dates[DIR_CrtTime10] = e[XDIR_CrtTime10];
        memcpy(out->dates + DIR_LstAccDate, e + XDIR_AccTime + 2, 2);
        memcpy(out->dates + DIR_ModTime, e + XDIR_ModTime, 4);
    } else {
        out->first = ld_clust(fs, dir->dir);
        out->allocation = out->size;
        memcpy(out->dates, dir->dir, SZDIRE);
    }
    return FR_OK;
}

int cater_fat_next(const char *path, uint32_t *cursor, Entry *out) {
    if (*cursor == UINT32_MAX) return FR_NO_FILE;
    DIR dir;
    FRESULT rc = f_opendir(&dir, path);
    if (rc) return rc;
    FATFS *fs = dir.obj.fs;
    DEF_NAMEBUFF
    INIT_NAMEBUFF(fs);
    if (*cursor) rc = dir_sdi(&dir, *cursor);
    if (!rc) rc = DIR_READ_FILE(&dir);
    if (!rc) {
        rc = describe(&dir, out);
        if (!rc) {
            FRESULT next = dir_next(&dir, 0);
            if (next == FR_NO_FILE) *cursor = UINT32_MAX;
            else if (next) rc = next;
            else *cursor = dir.dptr;
        }
    }
    FREE_NAMEBUFF();
    f_closedir(&dir);
    return rc;
}

/* FatFs exposes creation and modification but omits the access date and
 * hundredths from f_utime. Use its own path walker and checksum writer to
 * update all selected fields before the transaction ends. */
int cater_fat_entry(const char *path, Entry *out, const BYTE *dates, BYTE mask) {
    DIR dir;
    FATFS *fs;
    FRESULT rc = mount_volume(&path, &fs, mask ? FA_WRITE : 0);
    if (rc) return rc;
    dir.obj.fs = fs;
    DEF_NAMEBUFF
    INIT_NAMEBUFF(fs);
    rc = follow_path(&dir, path);
    if (!rc && (dir.fn[NSFLAG] & NS_NONAME)) rc = FR_INVALID_NAME;
    if (!rc && mask) {
        if (fs->fs_type == FS_EXFAT) {
            BYTE *e = fs->dirbuf;
            if (mask & 1) {
                memcpy(e + XDIR_CrtTime, dates + DIR_CrtTime, 4);
                e[XDIR_CrtTime10] = dates[DIR_CrtTime10];
                e[XDIR_CrtTZ] = 0x80;
            }
            if (mask & 2) {
                st_32(e + XDIR_AccTime, (DWORD)ld_16(dates + DIR_LstAccDate) << 16);
                e[XDIR_AccTZ] = 0x80;
            }
            if (mask & 4) {
                memcpy(e + XDIR_ModTime, dates + DIR_ModTime, 4);
                e[XDIR_ModTime10] = 0;
                e[XDIR_ModTZ] = 0x80;
            }
            rc = store_xdir(&dir);
        } else {
            if (mask & 1) memcpy(dir.dir + DIR_CrtTime10, dates + DIR_CrtTime10, 5);
            if (mask & 2) memcpy(dir.dir + DIR_LstAccDate, dates + DIR_LstAccDate, 2);
            if (mask & 4) memcpy(dir.dir + DIR_ModTime, dates + DIR_ModTime, 4);
            fs->wflag = 1;
        }
    }
    if (!rc && out) rc = describe(&dir, out);
    FREE_NAMEBUFF();
    return rc;
}

int cater_fat_create(const char *path, bool directory) {
    if (directory) return f_mkdir(path);
    FIL file;
    FRESULT rc = f_open(&file, path, FA_CREATE_NEW | FA_WRITE);
    return rc ? rc : f_close(&file);
}

int cater_fat_read(const char *path, uint64_t pos, BYTE *dst, UINT len, UINT *n) {
    FIL file;
    FRESULT rc = f_open(&file, path, FA_READ);
    if (rc) return rc;
    rc = f_lseek(&file, pos);
    if (!rc) rc = f_read(&file, dst, len, n);
    FRESULT done = f_close(&file);
    return rc ? rc : done;
}

/* Seeking beyond EOF leaves old media contents in FAT clusters. Zero
 * the gap explicitly for both sparse POSIX writes and truncate growth. */
int cater_fat_write(const char *path, uint64_t pos, const BYTE *src, UINT len) {
    static const BYTE zeros[4096] = {0};
    FIL file;
    FRESULT rc = f_open(&file, path, FA_WRITE);
    if (rc) return rc;
    rc = f_lseek(&file, pos < f_size(&file) ? pos : f_size(&file));
    UINT done = 0;
    while (!rc && f_tell(&file) < pos) {
        uint64_t gap = pos - f_tell(&file);
        UINT part = gap > sizeof(zeros) ? sizeof(zeros) : (UINT)gap;
        rc = f_write(&file, zeros, part, &done);
        if (!rc && done != part) rc = FR_DENIED;
    }
    if (!rc && !src) rc = f_truncate(&file);
    if (!rc && src) {
        rc = f_write(&file, src, len, &done);
        if (!rc && done != len) rc = FR_DENIED;
    }
    FRESULT result = f_close(&file);
    return rc ? rc : result;
}

/* Bound an optional Cater recovery tail without exposing it to FatFs. */
uint64_t cater_fat_geometry(const BYTE *sector, uint32_t *serial) {
    if (!memcmp(sector + 3, "EXFAT   ", 8)) {
        if (sector[BPB_BytsPerSecEx] != 9 || sector[BPB_SecPerClusEx] > 15 ||
            (ld_16(sector + BPB_VolFlagEx) & 6)) return 0;
        *serial = ld_32(sector + BPB_VolIDEx);
        return ld_64(sector + BPB_TotSecEx);
    }
    *serial = ld_32(sector + (ld_16(sector + BPB_FATSz16) ? BS_VolID : BS_VolID32));
    uint32_t sectors = ld_16(sector + BPB_TotSec16);
    return sectors ? sectors : ld_32(sector + BPB_TotSec32);
}
