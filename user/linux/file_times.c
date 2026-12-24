/* Linux timestamps through retained descriptors, relative names and statx.
 * Probes create their own directories and never replace a preexisting file. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "file times line %d failed (%s), pid=%d errno=%d\n", \
                __LINE__, #expr, getpid(), errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, code) CHECK((expr) == -1 && errno == (code))
#define SAME(a,b) ((a).tv_sec == (b).tv_sec && (a).tv_nsec == (b).tv_nsec)

static const struct timespec pair_a[2] = { {-42, 123456789}, {2147483649LL, 987654321} };
static const struct timespec pair_b[2] = { {951782400, 222222222}, {1709208007, 333333333} };

static struct statx snapshot(int fd) {
    struct statx sx;
    memset(&sx, 0xff, sizeof sx);
    CHECK(!statx(fd, "", AT_EMPTY_PATH, STATX_BASIC_STATS | STATX_BTIME, &sx));
    CHECK((sx.stx_mask & STATX_BASIC_STATS) == STATX_BASIC_STATS);
    CHECK(!sx.stx_attributes && !sx.stx_attributes_mask && !sx.stx_uid && !sx.stx_gid);
    CHECK(sx.stx_atime.tv_nsec < 1000000000u && sx.stx_mtime.tv_nsec < 1000000000u);
    CHECK(sx.stx_ctime.tv_nsec < 1000000000u && sx.stx_btime.tv_nsec < 1000000000u);
    return sx;
}

static int directory(const char *path) {
    CHECK(!mkdir(path, 0700));
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    CHECK(fd >= 0);
    return fd;
}

static int newfile(int dir, const char *name) {
    int fd = openat(dir, name, O_CREAT | O_EXCL | O_RDWR, 0644);
    CHECK(fd >= 0);
    return fd;
}

int test_file_times(void) {
    const char *path = "/tmp/file-times-test";
    const int dir = directory(path);
    CHECK(!futimens(dir, pair_b));
    const int fd = newfile(dir, "probe");
    const struct statx born = snapshot(fd);
    CHECK(born.stx_blocks == 0);
    CHECK(S_ISREG(born.stx_mode) && born.stx_nlink == 1 && (born.stx_mask & STATX_BTIME));
    CHECK(SAME(born.stx_mtime, born.stx_btime) && SAME(born.stx_ctime, born.stx_btime));
    const struct statx parent = snapshot(dir);
    CHECK(!SAME(parent.stx_mtime, pair_b[1]) && SAME(parent.stx_ctime, parent.stx_mtime));
    CHECK(write(fd, "abc", 3) == 3);
    CHECK(!utimensat(dir, "probe", pair_a, AT_SYMLINK_NOFOLLOW));
    struct stat st;
    CHECK(!fstatat(dir, "probe", &st, 0) && st.st_size == 3);
    CHECK(SAME(st.st_atim, pair_a[0]) && SAME(st.st_mtim, pair_a[1]));
    struct statx sx = snapshot(fd);
    /* Volatile ext2 allocates one 4 KiB block. Both Linux interfaces
     * count the actual allocation in units of 512 bytes. */
    CHECK(sx.stx_ino == st.st_ino && sx.stx_size == 3);
    CHECK(st.st_blocks == 8 && sx.stx_blocks == 8);
    CHECK(SAME(sx.stx_atime, st.st_atim) && SAME(sx.stx_mtime, st.st_mtim));
    CHECK(SAME(sx.stx_ctime, st.st_ctim) && SAME(sx.stx_btime, born.stx_btime));
    CHECK(!syscall(SYS_statx, fd, NULL, AT_EMPTY_PATH, 0, &sx) && sx.stx_ino == st.st_ino);
    CHECK(!statx(-1, "/tmp/file-times-test/probe", AT_NO_AUTOMOUNT | AT_STATX_DONT_SYNC, STATX_BTIME, &sx));
    CHECK(SAME(sx.stx_btime, born.stx_btime));
    char c;
    CHECK(pread(fd, &c, 1, 0) == 1 && c == 'a');
    sx = snapshot(fd);
    CHECK(sx.stx_atime.tv_sec >= 0 && SAME(sx.stx_mtime, pair_a[1]));
    const struct timespec omit[] = {{ LONG_MIN, UTIME_OMIT }, { LONG_MAX, UTIME_NOW }};
    CHECK(!utimensat(fd, "", omit, AT_EMPTY_PATH));
    struct statx newer = snapshot(fd);
    CHECK(SAME(newer.stx_atime, sx.stx_atime) && SAME(newer.stx_mtime, newer.stx_ctime));
    CHECK(!futimens(fd, pair_a) && pwrite(fd, "Z", 1, 1) == 1);
    sx = snapshot(fd);
    CHECK(SAME(sx.stx_atime, pair_a[0]) && SAME(sx.stx_mtime, sx.stx_ctime));
    CHECK(!futimens(fd, pair_a) && !ftruncate(fd, 1));
    sx = snapshot(fd);
    CHECK(SAME(sx.stx_mtime, sx.stx_ctime) && sx.stx_size == 1);
    CHECK(!futimens(fd, pair_a));
    CHECK(!renameat(dir, "probe", dir, "renamed"));
    sx = snapshot(fd);
    CHECK(SAME(sx.stx_mtime, pair_a[1]) && SAME(sx.stx_btime, born.stx_btime));
    CHECK(!unlinkat(dir, "renamed", 0));
    CHECK(!futimens(fd, pair_b));
    sx = snapshot(fd);
    CHECK(!sx.stx_nlink && SAME(sx.stx_mtime, pair_b[1]));
    CHECK(!close(fd) && !close(dir) && !rmdir(path));
    puts("musl file times, relative paths, read, write, truncate and unlink passed");
    return 0;
}

int test_file_time_errors(void) {
    const char *path = "/tmp/file-time-errors";
    int fd = newfile(AT_FDCWD, path);
    CHECK(!futimens(fd, pair_a));
    struct statx old = snapshot(fd), sx;
    FAILS(syscall(SYS_statx, fd, "", AT_EMPTY_PATH, STATX_ALL, 1), EFAULT);
    FAILS(syscall(SYS_statx, AT_FDCWD, 1, 0, STATX_ALL, &sx), EFAULT);
    FAILS(syscall(SYS_statx, fd, "", AT_EMPTY_PATH, 0x80000000U, &sx), EINVAL);
    FAILS(statx(fd, "", AT_EMPTY_PATH | AT_STATX_SYNC_TYPE, 0, &sx), EINVAL);
    FAILS(statx(fd, "", AT_EMPTY_PATH | 1, 0, &sx), EINVAL);
    FAILS(statx(fd, "bogus", 0, 0, &sx), ENOTDIR);
    FAILS(statx(fd, "", 0, 0, &sx), ENOENT);
    FAILS(statx(-1, "", AT_EMPTY_PATH, 0, &sx), EBADF);
    CHECK(!statx(AT_FDCWD, "", AT_EMPTY_PATH, 0, &sx) && S_ISDIR(sx.stx_mode));
    CHECK(!statx(AT_FDCWD, "/proc/self", AT_SYMLINK_NOFOLLOW, 0, &sx) && S_ISLNK(sx.stx_mode));
    CHECK(!(sx.stx_mask & STATX_BTIME));
    CHECK(!statx(AT_FDCWD, "/proc/self", AT_STATX_FORCE_SYNC, 0, &sx) && S_ISDIR(sx.stx_mode));
    FAILS(utimensat(AT_FDCWD, "/etc/motd", pair_a, 0), EROFS);
    FAILS(utimensat(AT_FDCWD, "/proc/self", pair_b, AT_SYMLINK_NOFOLLOW), EROFS);
    FAILS(syscall(SYS_utimensat, fd, NULL, 1, 0), EFAULT);
    FAILS(syscall(SYS_utimensat, -1, NULL, pair_b, 0), EBADF);
    FAILS(syscall(SYS_utimensat, fd, NULL, pair_b, AT_SYMLINK_NOFOLLOW), EINVAL);
    FAILS(syscall(SYS_utimensat, fd, 1, pair_b, 0), EFAULT);
    FAILS(utimensat(fd, "", pair_a, 0), ENOENT);
    FAILS(utimensat(AT_FDCWD, path, pair_a, AT_NO_AUTOMOUNT), EINVAL);
    FAILS(utimensat(fd, "child", NULL, 0), ENOTDIR);
    struct timespec invalid[2] = {{3, 4}, {2, -1}};
    FAILS(futimens(fd, invalid), EINVAL);
    invalid[1].tv_nsec = 1000000000L;
    FAILS(futimens(fd, invalid), EINVAL);
    const struct timespec omitted[2] = {{123, UTIME_OMIT}, {-9, UTIME_OMIT}};
    CHECK(!syscall(SYS_utimensat, -1, "missing", omitted, 0));
    CHECK(!futimens(fd, omitted));
    sx = snapshot(fd);
    CHECK(SAME(old.stx_ctime, sx.stx_ctime) && SAME(old.stx_atime, sx.stx_atime) && SAME(old.stx_mtime, sx.stx_mtime));
    CHECK(!futimens(fd, NULL));
    sx = snapshot(fd);
    CHECK(SAME(sx.stx_ctime, sx.stx_mtime) && SAME(sx.stx_mtime, sx.stx_atime));
    CHECK(!close(fd) && !unlink(path));
    puts("musl timestamp omissions, statx flags, links, faults and read-only files passed");
    return 0;
}

struct writer {
    int fd;
    const struct timespec *times;
    pthread_barrier_t *start;
};

static void paired(struct statx sx) {
    CHECK((SAME(sx.stx_atime, pair_a[0]) && SAME(sx.stx_mtime, pair_a[1])) ||
          (SAME(sx.stx_atime, pair_b[0]) && SAME(sx.stx_mtime, pair_b[1])));
}

static void *write_times(void *ptr) {
    struct writer *w = ptr;
    int result = pthread_barrier_wait(w->start);
    CHECK(result == 0 || result == PTHREAD_BARRIER_SERIAL_THREAD);
    for (int i = 0; i < 48; i++) {
        CHECK(!futimens(w->fd, w->times));
        paired(snapshot(w->fd));
    }
    return NULL;
}

int test_file_time_race(void) {
    const char *path = "/tmp/file-time-race";
    int fd = newfile(AT_FDCWD, path);
    CHECK(!futimens(fd, pair_a));
    pthread_barrier_t start;
    CHECK(!pthread_barrier_init(&start, NULL, 5));
    pthread_t threads[4];
    struct writer states[4];
    for (int i = 0; i < 4; i++) {
        states[i] = (struct writer){i % 2 ? dup(fd) : open(path, O_RDONLY), i < 2 ? pair_a : pair_b, &start};
        CHECK(states[i].fd >= 0);
        CHECK(!pthread_create(&threads[i], NULL, write_times, &states[i]));
    }
    int result = pthread_barrier_wait(&start);
    CHECK(result == 0 || result == PTHREAD_BARRIER_SERIAL_THREAD);
    for (int i = 0; i < 80; i++) {
        struct statx sx;
        CHECK(!statx(AT_FDCWD, path, 0, STATX_ALL, &sx));
        paired(sx);
    }
    for (int i = 0; i < 4; i++) {
        CHECK(!pthread_join(threads[i], NULL));
        CHECK(!close(states[i].fd));
    }
    CHECK(!pthread_barrier_destroy(&start));
    CHECK(!close(fd) && !unlink(path));
    puts("musl concurrent timestamp pairs across retained descriptions passed");
    return 0;
}

int test_fat_times(void) {
    const char *path = "/data/file times test";
    int dir = directory(path);
    const char *name = "calendar metadata sample.dat";
    int fd = newfile(dir, name);
    CHECK(!ftruncate(fd, 4096));
    int alias = openat(dir, name, O_RDONLY);
    CHECK(alias >= 0);
    struct statx born = snapshot(fd);
    CHECK(born.stx_mask & STATX_BTIME);
    CHECK(born.stx_btime.tv_nsec % 10000000 == 0);
    CHECK(!futimens(fd, pair_a));
    struct statx sx = snapshot(alias);
    CHECK(sx.stx_atime.tv_sec == 315532800 && !sx.stx_atime.tv_nsec);
    CHECK(sx.stx_mtime.tv_sec == 2147483648LL && !sx.stx_mtime.tv_nsec);
    const struct timespec beyond[] = {{0, UTIME_OMIT}, {LONG_MAX, 999999999}};
    CHECK(!futimens(fd, beyond));
    sx = snapshot(fd);
    CHECK(sx.stx_atime.tv_sec == 315532800 && sx.stx_mtime.tv_sec == 4354819198LL);
    unsigned char *map = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    CHECK(map != MAP_FAILED);
    map[123] = 42;
    CHECK(!futimens(alias, pair_b));
    CHECK(!msync(map, 4096, MS_SYNC));
    sx = snapshot(fd);
    CHECK(sx.stx_atime.tv_sec == 951782400 && sx.stx_mtime.tv_sec == 1709208006);
    CHECK(!renameat(dir, name, dir, "new.dat"));
    struct statx moved;
    CHECK(!statx(dir, "new.dat", 0, STATX_ALL, &moved));
    CHECK(moved.stx_ino == born.stx_ino && SAME(moved.stx_btime, born.stx_btime));
    CHECK(SAME(sx.stx_atime, moved.stx_atime) && SAME(sx.stx_mtime, moved.stx_mtime));
    CHECK(!futimens(fd, pair_a));
    map[124] = 43;
    CHECK(!msync(map, 4096, MS_SYNC));
    sx = snapshot(alias);
    CHECK(sx.stx_mtime.tv_sec != 2147483648LL && !(sx.stx_mtime.tv_sec & 1));
    CHECK(!munmap(map, 4096));
    unsigned char bytes[2];
    CHECK(pread(alias, bytes, 2, 123) == 2 && bytes[0] == 42 && bytes[1] == 43);
    CHECK(!close(alias) && !close(fd));
    CHECK(!unlinkat(dir, "new.dat", 0) && !close(dir) && !rmdir(path));
    puts("musl FAT32 granularity, range, mappings and stable timestamps passed");
    return 0;
}
