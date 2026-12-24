/* NTFS-3G portability profile. Use the library's embedded code paths with
 * Cater allocation and block callbacks, without firmware or host services. */
#ifndef CATER_NTFS_CONFIG_H
#define CATER_NTFS_CONFIG_H
#include <stdint.h>
#include <stddef.h>
#include <stdarg.h>
#include <limits.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>

#define UEFI_DRIVER 1
#define _NTFS_COMPAT_UEFI_H 1
#define EFIAPI
#define VA_LIST va_list
#define NO_NTFS_DEVICE_DEFAULT_IO_OPS 1
#define HAVE_STDINT_H 1
#define HAVE_STDDEF_H 1
#define HAVE_STDARG_H 1
#define HAVE_ERRNO_H 1
#define HAVE_FFS 1
#define DISABLE_PLUGINS 1
#define IGNORE_MTAB 1
#define FORCE_UTF8 1
#define WORDS_LITTLEENDIAN 1

typedef int64_t time_t;
typedef int64_t off_t;
typedef int64_t ssize_t;
typedef uint32_t uid_t;
typedef uint32_t gid_t;
typedef uint32_t mode_t;
typedef uint64_t dev_t;
typedef int32_t pid_t;
struct stat {
    uid_t st_uid;
    gid_t st_gid;
    mode_t st_mode;
};
#define S_IREAD 0400
#define S_IWRITE 0200
#define S_IEXEC 0100
#define S_IXOTH 0001
#define S_IWOTH 0002
#define S_IROTH 0004
#define S_IXGRP 0010
#define S_IWGRP 0020
#define S_IRGRP 0040
#define S_IXUSR 0100
#define S_IWUSR 0200
#define S_IRUSR 0400
#define S_ISVTX 01000
#define S_ISGID 02000
#define S_ISUID 04000
#define SEEK_SET 0
#define SEEK_CUR 1
#define SEEK_END 2
#define O_RDONLY 0
#define O_WRONLY 1
#define O_RDWR 2
#define S_IFMT 0170000
#define S_IFIFO 0010000
#define S_IFCHR 0020000
#define S_IFDIR 0040000
#define S_IFBLK 0060000
#define S_IFREG 0100000
#define S_IFLNK 0120000
#define S_IFSOCK 0140000
#define S_ISDIR(m) (((m) & S_IFMT) == S_IFDIR)
#define S_ISLNK(m) (((m) & S_IFMT) == S_IFLNK)
#define S_ISREG(m) (((m) & S_IFMT) == S_IFREG)
#define S_ISCHR(m) (((m) & S_IFMT) == S_IFCHR)
#define S_ISBLK(m) (((m) & S_IFMT) == S_IFBLK)

#define malloc cater_fs_malloc
#define calloc cater_fs_calloc
#define realloc cater_fs_realloc
#define free cater_fs_free
#define ffs __builtin_ffs
#define strdup cater_ntfs_strdup
#define strrchr cater_ntfs_strrchr
#define strcat cater_ntfs_strcat
static inline char *strdup(const char *s) {
    size_t n = strlen(s) + 1;
    void *p = malloc(n);
    if (!p) errno = ENOMEM;
    return p ? memcpy(p, s, n) : NULL;
}
static inline char *strrchr(const char *s, int ch) {
    char *last = NULL;
    do {
        if ((unsigned char)*s == (unsigned char)ch) last = (char *)s;
    } while (*s++);
    return last;
}
static inline char *strcat(char *dst, const char *src) {
    strcpy(dst + strlen(dst), src);
    return dst;
}

/* No atime writes, host filesystem lookups or formatted log output. */
/* Only volume creation references the userspace random seed. */
#define random() 0
#define srandom(seed) ((void)(seed))
/* No user or group mapping database exists on the import device. */
struct group { char **gr_mem; };
struct passwd { char *pw_name; };
#define getgrgid(id) ((struct group *)0)
#define getpwuid(id) ((struct passwd *)0)
#define atoi(s) 0
#define snprintf cater_ntfs_snprintf
static inline int snprintf(char *dst, size_t n, const char *fmt, ...) {
    if (n) dst[0] = 0;
    errno = ENOSYS;
    return -1;
}
#define getuid() 0
#define getgid() 0
#define getpid() 1
static inline int open(const char *path, int flags) { errno = ENOSYS; return -1; }
static inline int close(int fd) { errno = ENOSYS; return -1; }
static inline int read(int fd, void *buf, size_t n) { errno = ENOSYS; return -1; }
#define time(out) ((time_t)-1)
#define strerror(e) "NTFS error"
#define makedev(a, b) (((dev_t)(a) << 32) | (uint32_t)(b))
#define major(v) ((uint32_t)((dev_t)(v) >> 32))
#define minor(v) ((uint32_t)(v))
#endif
