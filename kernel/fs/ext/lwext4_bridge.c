/* Private lwext4 bridge. The VFS holds its volume mutex across every call.
 * Include the pinned implementation units to use the inode helpers directly.
 * No call goes through the process-global path or device registries. */
#include <stdlib.h>
#include <ext4.c>
/* A foreign journal needing replay or an active multi-mount guard may
 * never be ignored. A stored metadata seed can be admitted only when
 * equal to lwext4's UUID-derived seed (checked before any inode access). */
#undef EXT_FINCOM_IGNORED
#if CONFIG_EXT_FEATURE_SET_LVL == F_SET_EXT4
#define EXT_FINCOM_IGNORED EXT4_FINCOM_BG_USE_META_CSUM
#else
#define EXT_FINCOM_IGNORED 0
#endif
#include <ext4_fs.c>
#include <ext4_mkfs.h>
#include <ext4_bitmap.h>

typedef struct ext4_inode_ref Ref;
typedef struct ext4_blockdev Device;
typedef struct {
    struct ext4_mountpoint mp;
    struct ext4_blockdev_iface ports;
    Device disk;
    uint8_t scratch[512];
} Session;

extern int cater_ext_io(void *ctx, uint64_t first, uint32_t count,
                        void *buffer, bool write);

static int noop(Device *bd) {
    (void)bd;
    return EOK;
}

static int read_blocks(Device *bd, void *data, uint64_t index, uint32_t count) {
    return cater_ext_io(bd->bdif->p_user, index, count, data, false);
}

static int write_blocks(Device *bd, const void *data, uint64_t index, uint32_t count) {
    return cater_ext_io(bd->bdif->p_user, index, count, (void *)data, true);
}

static Session *session(void *ctx, uint64_t sectors) {
    Session *s = ext4_calloc(1, sizeof(*s));
    if (!s) return NULL;
    s->ports = (struct ext4_blockdev_iface) {
        .open = noop, .close = noop, .bread = read_blocks, .bwrite = write_blocks,
        .ph_bsize = 512, .ph_bcnt = sectors, .ph_bbuf = s->scratch, .p_user = ctx,
    };
    s->disk.bdif = &s->ports;
    s->disk.part_size = sectors * 512;
    return s;
}

int cater_ext_format(void *ctx, uint64_t sectors, const uint8_t *uuid, int type,
                     uint32_t inodes) {
    if (type < F_SET_EXT2 || type > CONFIG_EXT_FEATURE_SET_LVL) return ENOTSUP;
    Session *s = session(ctx, sectors);
    if (!s) return ENOMEM;
    struct ext4_mkfs_info info = {
        .block_size = 4096, .inodes = inodes, .journal = type != F_SET_EXT2,
        .label = "Cater",
    };
    memcpy(info.uuid, uuid, sizeof(info.uuid));
    int rc = ext4_mkfs(&s->mp.fs, &s->disk, &info, type);
    ext4_free(s);
    return rc;
}

void cater_ext_close(Session *s) {
    if (s->mp.mounted) {
        ext4_bcache_cleanup(&s->mp.bc);
        ext4_bcache_fini_dynamic(&s->mp.bc);
    }
    ext4_block_fini(&s->disk);
    ext4_free(s);
}

/* These newer superblock fields are still padding in the pinned headers.
 * Keep the offsets checked against that layout and use little-endian access. */
#define STORED_SEED padding[1]
#define ORPHAN_FILE padding[5]
#define HAS_ORPHAN_FILE 0x1000
_Static_assert(offsetof(struct ext4_sblock, STORED_SEED) == 0x270, "seed layout");
_Static_assert(offsetof(struct ext4_sblock, ORPHAN_FILE) == 0x280, "orphan layout");

int cater_ext_open(void *ctx, uint64_t sectors, Session **out) {
    Session *s = session(ctx, sectors);
    if (!s) return ENOMEM;
    struct ext4_fs *fs = &s->mp.fs;
    int rc = ext4_block_init(&s->disk);
    /* Cater owns the dirty boundary and defers all disk writes to commit.
     * Even read-only inspection must refuse features unsafe for writing. */
    if (!rc) rc = ext4_fs_init(fs, &s->disk, true);
    bool readonly = true;
    if (!rc) rc = ext4_fs_check_features(fs, &readonly);
    if (!rc && readonly) rc = ENOTSUP;
    if (!rc && ext4_sb_feature_incom(&fs->sb, EXT4_FINCOM_BG_USE_META_CSUM)) {
        if (!ext4_sb_feature_ro_com(&fs->sb, EXT4_FRO_COM_METADATA_CSUM) ||
            to_le32(fs->sb.STORED_SEED) != ext4_crc32c(EXT4_CRC32_INIT,
                fs->sb.uuid, sizeof(fs->sb.uuid))) rc = ENOTSUP;
    }
    if (!rc && ext4_get32(&fs->sb, last_orphan)) rc = EINVAL;
    if (!rc && (ext4_get16(&fs->sb, state) != EXT4_SUPERBLOCK_STATE_VALID_FS ||
                ext4_sb_feature_incom(&fs->sb, EXT4_FINCOM_RECOVER))) rc = EINVAL;
    if (!rc && ext4_sb_get_blocks_cnt(&fs->sb) * ext4_sb_get_block_size(&fs->sb)
                   != s->disk.part_size) rc = EINVAL;
    if (!rc) {
        uint32_t size = ext4_sb_get_block_size(&fs->sb);
        rc = ext4_block_set_lb_size(&s->disk, size);
        if (!rc) rc = ext4_bcache_init_dynamic(&s->mp.bc, CONFIG_BLOCK_DEV_CACHE_SIZE, size);
        if (!rc) {
            s->mp.mounted = true;
            rc = ext4_block_bind_bcache(&s->disk, &s->mp.bc);
        }
    }
    if (rc) {
        cater_ext_close(s);
        return rc;
    }
    s->disk.fs = fs;
    fs->read_only = false;
    *out = s;
    return EOK;
}

/* A volatile volume has one group, one bit per 4 KiB backing block.
 * Only accept the geometry produced by the private formatter. */
int cater_ext_memory_bitmap(Session *s, uint32_t *out) {
    struct ext4_sblock *sb = &s->mp.fs.sb;
    if (ext4_block_group_cnt(sb) != 1 || ext4_get32(sb, first_data_block) ||
        ext4_sb_get_block_size(sb) != 4096) return EINVAL;
    struct ext4_block_group_ref ref;
    int rc = ext4_fs_get_block_group_ref(&s->mp.fs, 0, &ref);
    if (rc) return rc;
    uint64_t index = ext4_bg_get_block_bitmap(ref.block_group, sb);
    rc = ext4_fs_put_block_group_ref(&ref);
    if (rc) return rc;
    if (!index || index >= ext4_sb_get_blocks_cnt(sb)) return EINVAL;
    *out = (uint32_t)index;
    return EOK;
}

int cater_ext_flush(Session *s) {
    int rc = ext4_block_cache_flush(&s->disk);
    return rc ? rc : ext4_fs_fini(&s->mp.fs);
}

static int release_ref(Ref *ref, int rc) {
    int result = ext4_fs_put_inode_ref(ref);
    return rc ? rc : result;
}

typedef struct {
    uint16_t mode, links;
    uint32_t size, sectors, access, modify, change;
} Info;

int cater_ext_stat(Session *s, uint32_t id, Info *out) {
    Ref ref;
    int rc = ext4_fs_get_inode_ref(&s->mp.fs, id, &ref);
    if (rc) return rc;
    struct ext4_sblock *sb = &s->mp.fs.sb;
    if (!ext4_fs_verify_inode_csum(&ref)) return release_ref(&ref, EINVAL);
    uint64_t size = ext4_inode_get_size(sb, ref.inode);
    if (size > UINT32_MAX) return release_ref(&ref, EFBIG);
    if (size && ext4_inode_is_type(sb, ref.inode, EXT4_INODE_MODE_SOCKET))
        return release_ref(&ref, EINVAL);
    *out = (Info) {
        .mode = ext4_inode_get_mode(sb, ref.inode),
        .links = ext4_inode_get_links_cnt(ref.inode),
        .size = (uint32_t)size,
        .sectors = ext4_inode_get_blocks_count(sb, ref.inode),
        .access = ext4_inode_get_access_time(ref.inode),
        .modify = ext4_inode_get_modif_time(ref.inode),
        .change = ext4_inode_get_change_inode_time(ref.inode),
    };
    return release_ref(&ref, EOK);
}

static void touch(Ref *ref, uint32_t now, bool modified) {
    ext4_inode_set_change_inode_time(ref->inode, now);
    if (modified) ext4_inode_set_modif_time(ref->inode, now);
    ref->dirty = true;
}

int cater_ext_metadata(Session *s, uint32_t id, int mode, uint32_t atime,
                       uint32_t mtime, uint32_t now) {
    Ref ref;
    int rc = ext4_fs_get_inode_ref(&s->mp.fs, id, &ref);
    if (rc) return rc;
    if (mode >= 0) {
        struct ext4_sblock *sb = &s->mp.fs.sb;
        uint32_t type = ext4_inode_type(sb, ref.inode);
        ext4_inode_set_mode(sb, ref.inode, type | (mode & 07777));
    } else {
        ext4_inode_set_access_time(ref.inode, atime);
        ext4_inode_set_modif_time(ref.inode, mtime);
    }
    touch(&ref, now, false);
    return release_ref(&ref, EOK);
}

int cater_ext_lookup(Session *s, uint32_t dir, const char *name, uint32_t len,
                     uint32_t *out) {
    Ref parent;
    int rc = ext4_fs_get_inode_ref(&s->mp.fs, dir, &parent);
    if (rc) return rc;
    struct ext4_dir_search_result found;
    rc = ext4_dir_find_entry(&found, &parent, name, len);
    if (!rc) {
        *out = ext4_dir_en_get_inode(found.dentry);
        rc = ext4_dir_destroy_result(&parent, &found);
    }
    return release_ref(&parent, rc);
}

typedef struct {
    uint64_t offset;
    uint32_t id;
    uint16_t len;
    uint8_t kind, name[255];
} Entry;

int cater_ext_next(Session *s, uint32_t dir, Entry *out) {
    Ref parent;
    int rc = ext4_fs_get_inode_ref(&s->mp.fs, dir, &parent);
    if (rc) return rc;
    struct ext4_dir_iter it;
    rc = ext4_dir_iterator_init(&it, &parent, out->offset);
    if (rc) return release_ref(&parent, rc);
    out->id = 0;
    while (it.curr) {
        uint32_t id = ext4_dir_en_get_inode(it.curr);
        uint16_t step = ext4_dir_en_get_entry_len(it.curr);
        if (!step) { rc = EINVAL; break; }
        if (id) {
            uint16_t n = ext4_dir_en_get_name_len(&s->mp.fs.sb, it.curr);
            if (!n || n > sizeof(out->name) || n + 8 > step) {
                rc = EINVAL;
                break;
            }
            out->id = id;
            out->offset = it.curr_off + step;
            out->len = n;
            out->kind = ext4_dir_en_get_inode_type(&s->mp.fs.sb, it.curr);
            memcpy(out->name, it.curr->name, n);
            break;
        }
        rc = ext4_dir_iterator_next(&it);
        if (rc) break;
    }
    int done = ext4_dir_iterator_fini(&it);
    return release_ref(&parent, rc ? rc : done);
}

/* A nonzero child id adds an alias. Rename links the destination before
 * dropping the source, all in the same private transaction. */
int cater_ext_link(Session *s, uint32_t dir, const char *name, uint32_t len,
                   uint32_t *id, uint8_t kind, uint32_t mode, uint32_t now,
                   bool moving) {
    struct ext4_fs *fs = &s->mp.fs;
    Ref parent, child;
    int rc = ext4_fs_get_inode_ref(fs, dir, &parent);
    if (rc) return rc;
    bool fresh = !*id;
    rc = fresh ? ext4_fs_alloc_inode(fs, &child, kind) :
                 ext4_fs_get_inode_ref(fs, *id, &child);
    if (rc) return release_ref(&parent, rc);
    if (fresh) {
        *id = child.index;
        ext4_fs_inode_blocks_init(fs, &child);
        ext4_inode_set_mode(&fs->sb, child.inode,
                            ext4_inode_type(&fs->sb, child.inode) | (mode & 07777));
        ext4_inode_set_access_time(child.inode, now);
    }
    if (!moving && ext4_inode_get_links_cnt(child.inode) >= EXT4_LINK_MAX)
        rc = EMLINK;
    else
        rc = ext4_link(&s->mp, &parent, &child, name, len, moving);
    if (!rc) {
        touch(&child, now, fresh);
        touch(&parent, now, true);
    }
    return release_ref(&parent, release_ref(&child, rc));
}

int cater_ext_symlink(Session *s, uint32_t id, const void *target, uint32_t len) {
    ext4_file file = { .mp = &s->mp, .inode = id, .flags = O_RDWR };
    return ext4_fsymlink_set(&file, target, len);
}

int cater_ext_drop(Session *s, uint32_t dir, const char *name, uint32_t len,
                   uint32_t id, uint32_t now, bool moved) {
    struct ext4_fs *fs = &s->mp.fs;
    Ref parent, child;
    int rc = ext4_fs_get_inode_ref(fs, dir, &parent);
    if (rc) return rc;
    rc = ext4_fs_get_inode_ref(fs, id, &child);
    if (rc) return release_ref(&parent, rc);
    bool directory = ext4_inode_is_type(&fs->sb, child.inode, EXT4_INODE_MODE_DIRECTORY);
    if (moved) {
        rc = ext4_dir_remove_entry(&parent, name, len);
        if (!rc && directory) ext4_fs_inode_links_count_dec(&parent);
    } else {
        rc = ext4_unlink(&s->mp, &parent, &child, name, len);
        if (!rc && (directory || !ext4_inode_get_links_cnt(child.inode))) {
            /* Socket inodes have no data. lwext4 permits truncation only
             * for regular files, symbolic links and directories. */
            if (!ext4_inode_is_type(&fs->sb, child.inode, EXT4_INODE_MODE_SOCKET))
                rc = ext4_fs_truncate_inode(&child, 0);
            if (!rc) {
                ext4_inode_set_links_cnt(child.inode, 0);
                ext4_inode_set_del_time(child.inode, now);
                rc = ext4_fs_free_inode(&child);
            }
        }
    }
    if (!rc) {
        touch(&parent, now, true);
        touch(&child, now, false);
    }
    return release_ref(&parent, release_ref(&child, rc));
}

int cater_ext_read(Session *s, uint32_t id, uint64_t pos, void *dst,
                   size_t size, size_t *read) {
    ext4_file file = { .mp = &s->mp, .inode = id, .flags = O_RDONLY, .fpos = pos };
    return ext4_fread(&file, dst, size, read);
}

/* Use the same mapping lookup as ext4_fread. A retained open file only
 * needs storage for mapped blocks, even near the logical length limit. */
int cater_ext_next_data(Session *s, uint32_t id, uint32_t *index, uint32_t end) {
    Ref ref;
    int rc = ext4_fs_get_inode_ref(&s->mp.fs, id, &ref);
    if (rc) return rc;
    while (*index < end) {
        ext4_fsblk_t address = 0;
        rc = ext4_fs_get_inode_dblk_idx(&ref, *index, &address, true);
        if (rc || address) break;
        ++*index;
    }
    return release_ref(&ref, rc);
}

/* The path API clamps writes past EOF. Use the library's inode allocator
 * and mapping routines so sparse writes need no intermediate data blocks. */
static int allocate_block(Ref *ref, ext4_lblk_t index, ext4_fsblk_t *addr) {
#if CONFIG_EXTENT_ENABLE && CONFIG_EXTENTS_ENABLE
    if (ext4_inode_has_flag(ref->inode, EXT4_INODE_FLAG_EXTENTS))
        return ext4_extent_get_blocks(ref, index, 1, addr, true, NULL);
#endif
    ext4_fsblk_t goal;
    int rc = ext4_fs_indirect_find_goal(ref, &goal);
    if (!rc) rc = ext4_balloc_alloc_block(ref, goal, addr);
    if (!rc) rc = ext4_fs_set_inode_data_block_index(ref, index, *addr);
    return rc;
}

static int update_block(Ref *ref, uint64_t pos, const uint8_t *data, uint32_t len) {
    struct ext4_fs *fs = ref->fs;
    uint32_t size = ext4_sb_get_block_size(&fs->sb);
    ext4_lblk_t index = (ext4_lblk_t)(pos / size);
    ext4_fsblk_t addr = 0;
    int rc = ext4_fs_get_inode_dblk_idx(ref, index, &addr, true);
    if (rc || (!addr && !data)) return rc;
    bool fresh = !addr;
    if (fresh) {
        rc = allocate_block(ref, index, &addr);
        if (rc) return rc;
        if (!addr) return EIO;
    }
    struct ext4_block b;
    rc = fresh ? ext4_trans_block_get_noread(fs->bdev, &b, addr) :
                 ext4_trans_block_get(fs->bdev, &b, addr);
    if (rc) return rc;
    if (fresh) memset(b.data, 0, size);
    if (data) memcpy(b.data + pos % size, data, len);
    else memset(b.data + pos % size, 0, len);
    ext4_trans_set_block_dirty(b.buf);
    return ext4_block_set(fs->bdev, &b);
}

/* A NULL source requests truncate. Clear only the formerly visible partial
 * block, preserving holes and avoiding stale tail bytes on later growth. */
int cater_ext_write(Session *s, uint32_t id, uint64_t pos,
                    const uint8_t *data, size_t len, uint32_t now) {
    Ref ref;
    struct ext4_fs *fs = &s->mp.fs;
    int rc = ext4_fs_get_inode_ref(fs, id, &ref);
    if (rc) return rc;
    uint32_t size = ext4_sb_get_block_size(&fs->sb);
    uint64_t old = ext4_inode_get_size(&fs->sb, ref.inode);
    uint64_t edge = pos < old ? pos : old;
    if ((!data || pos > old) && edge % size)
        rc = update_block(&ref, edge, NULL, size - edge % size);
    if (!rc && !data && pos < old)
        rc = ext4_fs_truncate_inode(&ref, pos);
    while (!rc && len) {
        uint32_t chunk = size - pos % size;
        if (chunk > len) chunk = (uint32_t)len;
        rc = update_block(&ref, pos, data, chunk);
        len -= chunk;
        data += chunk;
        pos += chunk;
        if (!rc && pos > old) ext4_inode_set_size(ref.inode, pos);
    }
    if (!rc) {
        if (!data && pos > old) ext4_inode_set_size(ref.inode, pos);
        touch(&ref, now, true);
    }
    return release_ref(&ref, rc);
}

/* Before replay, only immutable geometry can be trusted. Full superblock
 * checks run on the projected device in cater_ext_open. */
typedef struct {
    uint64_t bytes;
    uint32_t inodes, block_size, family;
    uint8_t uuid[16];
} Geometry;

int cater_ext_probe(const void *raw, Geometry *out) {
    struct ext4_sblock sb;
    memcpy(&sb, raw, sizeof(sb));
    if (ext4_get16(&sb, magic) != EXT4_SUPERBLOCK_MAGIC) return EINVAL;
    if (ext4_get32(&sb, log_block_size) > 2 || ext4_sb_get_blocks_cnt(&sb) > UINT32_MAX)
        return ENOTSUP;
    out->block_size = ext4_sb_get_block_size(&sb);
    out->bytes = ext4_sb_get_blocks_cnt(&sb) * out->block_size;
    out->inodes = ext4_get32(&sb, inodes_count);
    out->family = ext4_sb_feature_incom(&sb, EXT4_FINCOM_EXTENTS) ? 4 :
                  ext4_sb_feature_com(&sb, EXT4_FCOM_HAS_JOURNAL) ? 3 : 2;
    memcpy(out->uuid, sb.uuid, sizeof(out->uuid));
    return EOK;
}

int cater_ext_level(void) {
    return CONFIG_EXT_FEATURE_SET_LVL;
}

static int check_map(Device *disk, uint64_t addr, uint32_t count, uint32_t expected,
                     uint8_t *allocated) {
    struct ext4_block b;
    int rc = ext4_block_get(disk, &b, addr);
    if (rc) return rc;
    uint32_t unused = 0;
    for (uint32_t i = 0; i < count; ++i) {
        bool set = ext4_bmap_is_bit_set(b.data, i);
        if (allocated) allocated[i] = set;
        unused += !set;
    }
    rc = ext4_block_set(disk, &b);
    return rc ? rc : unused == expected ? EOK : EINVAL;
}

/* Compare bitmap populations with both levels of accounting before
 * admitting a volume or replaying a published transaction. */
int cater_ext_maps(Session *s, uint8_t *allocated, uint32_t count) {
    struct ext4_sblock *sb = &s->mp.fs.sb;
    if (ext4_get32(sb, inodes_count) != count) return EINVAL;
    uint32_t groups = ext4_block_group_cnt(sb);
    uint64_t free_blocks = 0, free_inodes = 0;
    uint32_t index = 1;
    for (uint32_t i = 0; i < groups; ++i) {
        struct ext4_block_group_ref ref;
        int rc = ext4_fs_get_block_group_ref(&s->mp.fs, i, &ref);
        if (rc) return rc;
        struct ext4_bgroup *bg = ref.block_group;
        if (!ref.dirty && !ext4_fs_verify_bg_csum(sb, i, bg)) rc = EINVAL;
        uint32_t blocks = ext4_bg_get_free_blocks_count(bg, sb);
        uint32_t inodes = ext4_bg_get_free_inodes_count(bg, sb);
        uint32_t ni = ext4_inodes_in_group_cnt(sb, i);
        uint32_t nb = ext4_blocks_in_group_cnt(sb, i);
        if (i + 1 == groups) nb -= ext4_get32(sb, first_data_block);
        if (index - 1 > count || ni > count - (index - 1) ||
            ni > 8 * s->disk.lg_bsize || nb > 8 * s->disk.lg_bsize)
            rc = EINVAL;
        if (!rc) rc = check_map(&s->disk, ext4_bg_get_block_bitmap(bg, sb), nb, blocks, NULL);
        if (!rc) rc = check_map(&s->disk, ext4_bg_get_inode_bitmap(bg, sb), ni, inodes, allocated + index);
        int done = ext4_fs_put_block_group_ref(&ref);
        if (rc || done) return rc ? rc : done;
        free_blocks += blocks;
        free_inodes += inodes;
        index += ni;
    }
    if (index != count + 1 || free_blocks != ext4_sb_get_free_blocks_cnt(sb) ||
        free_inodes != ext4_get32(sb, free_inodes_count)) return EINVAL;
    /* The orphan file is allocated but has no directory entry. A pending
     * orphan list sets an unsupported rocompat bit and fails open above. */
    if (ext4_sb_feature_com(sb, HAS_ORPHAN_FILE)) {
        uint32_t ino = to_le32(sb->ORPHAN_FILE);
        if (ino < ext4_get32(sb, first_inode) || ino > count || !allocated[ino])
            return EINVAL;
        Info info;
        int rc = cater_ext_stat(s, ino, &info);
        if (rc) return rc;
        if ((info.mode & 0170000) != EXT4_INODE_MODE_FILE || info.links != 1)
            return EINVAL;
        allocated[ino] = 0;
    }
    return EOK;
}
