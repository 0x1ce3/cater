/* Linux ABI checks on a scratch volume. Only setup mutates the disk so
 * the dynamic client exercises independently reconstructed inode state. */
#define _GNU_SOURCE
#include "probes.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "ext failed at %d: %s (errno %d)\n", __LINE__, #expr, errno); \
        return 1; \
    } \
} while (0)

static const char target[] = "../tree/./././././././././././././././././././././././././././././text";
static const off_t offset = 12 * 4096 + 23;

static int create_tree(int root) {
    struct stat st;
    char buf[64];
    int fd = openat(root, "alias", O_RDWR);
    CHECK(fd >= 0);
    CHECK(fchmod(fd, 0400) == 0);
    CHECK(openat(root, "tree/text", O_WRONLY) == -1 && errno == EACCES);
    CHECK(truncate("/data/soft", 0) == -1 && errno == EACCES);
    CHECK(faccessat(root, "soft", W_OK, 0) == -1 && errno == EACCES);
    CHECK(pwrite(fd, "e", 1, 0) == 1);
    CHECK(fchmodat(root, "tree/text", 0640, 0) == 0 && close(fd) == 0);
    CHECK(fchmodat(root, "tree", 0600, 0) == 0);
    CHECK(openat(root, "soft", O_RDONLY) == -1 && errno == EACCES);
    CHECK(fchmodat(root, "tree", 0700, 0) == 0);
    CHECK(linkat(root, "soft", AT_FDCWD, "/tmp/no", 0) == -1 && errno == EXDEV);
    CHECK(linkat(AT_FDCWD, "/bin/ls", root, "no", 0) == -1 && errno == EXDEV);
    CHECK(linkat(root, "tree", root, "no", 0) == -1 && errno == EPERM);
    CHECK(linkat(root, "soft", root, "other", AT_SYMLINK_FOLLOW) == 0);
    CHECK(linkat(root, "soft", root, "copy", 0) == 0);
    CHECK(unlinkat(root, "tree", AT_REMOVEDIR) == -1 && errno == ENOTEMPTY);
    CHECK(openat(root, "soft", O_NOFOLLOW) == -1 && errno == ELOOP);
    CHECK(symlinkat("/data/soft", root, "abs") == 0);
    CHECK(symlinkat("two", root, "one") == 0 && symlinkat("one", root, "two") == 0);
    CHECK(openat(root, "one", O_RDONLY) == -1 && errno == ELOOP);
    CHECK(unlinkat(root, "one", 0) == 0 && unlinkat(root, "two", 0) == 0);
    CHECK(symlinkat("sparse", root, "tree/create") == 0);
    CHECK(openat(root, "tree/create", O_CREAT | O_EXCL, 0600) == -1 && errno == EEXIST);
    fd = openat(root, "tree/create", O_CREAT | O_RDWR, 0600);
    CHECK(fd >= 0);
    CHECK(pwrite(fd, "before", 6, offset) == 6);
    CHECK(ftruncate(fd, 32) == 0 && pwrite(fd, "after", 5, offset) == 5);
    CHECK(pwrite(fd, "double", 6, 9 * 1024 * 1024) == 6);
    CHECK(ftruncate(fd, 129 * 1024 * 1024) == -1 && errno == EFBIG);
    CHECK(fsync(fd) == 0 && close(fd) == 0);

    CHECK(mkdirat(root, "sub", 0700) == 0 && mkdirat(root, "sub/kid", 0700) == 0);
    int dir = openat(root, "sub/kid", O_RDONLY | O_DIRECTORY);
    CHECK(dir >= 0 && fchdir(dir) == 0);
    CHECK(renameat(root, "sub", dir, "cycle") == -1 && errno == EINVAL);
    CHECK(renameat(root, "sub/kid", root, "moved") == 0);
    CHECK(getcwd(buf, sizeof(buf)) && !strcmp(buf, "/data/moved"));
    CHECK(symlinkat(target, dir, "long") == 0);
    CHECK(chdir("..") == 0 && getcwd(buf, sizeof(buf)) && !strcmp(buf, "/data"));
    CHECK(close(dir) == 0 && unlinkat(root, "sub", AT_REMOVEDIR) == 0);

    fd = openat(root, "replaced", O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0 && write(fd, "old", 3) == 3);
    CHECK(renameat(root, "other", root, "replaced") == 0);
    CHECK(fstat(fd, &st) == 0 && st.st_nlink == 0);
    CHECK(pread(fd, buf, 3, 0) == 3 && !memcmp(buf, "old", 3));
    CHECK(pwrite(fd, "x", 1, 3) == 1 && close(fd) == 0);
    CHECK(renameat(root, "replaced", root, "alias") == 0);
    CHECK(unlinkat(root, "replaced", 0) == 0);
    return 0;
}

/* Each boot receives a new temporary volume. The directory entry for
 * a persistent socket survives its process and the guest restart. */
static int check_socket(int restore) {
    const struct sockaddr_un path = { .sun_family = AF_UNIX, .sun_path = "/data/control.sock" };
    const struct sockaddr_un temporary = { .sun_family = AF_UNIX, .sun_path = "/tmp/control.sock" };
    struct stat st;
    CHECK(lstat(temporary.sun_path, &st) == -1 && errno == ENOENT);
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    CHECK(fd >= 0);
    if (restore) {
        CHECK(bind(fd, (const struct sockaddr *)&path, sizeof(path)) == -1 && errno == EADDRINUSE);
    } else {
        CHECK(bind(fd, (const struct sockaddr *)&path, sizeof(path)) == 0);
        CHECK(chmod(path.sun_path, 0660) == 0);
    }
    CHECK(close(fd) == 0);
    CHECK(lstat(path.sun_path, &st) == 0 && S_ISSOCK(st.st_mode) && (st.st_mode & 0777) == 0660);
    CHECK(st.st_size == 0 && st.st_nlink == 1);
    fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    CHECK(fd >= 0 && bind(fd, (const struct sockaddr *)&temporary, sizeof(temporary)) == 0);
    CHECK(close(fd) == 0);
    CHECK(lstat(temporary.sun_path, &st) == 0 && S_ISSOCK(st.st_mode));
    return 0;
}

static int check_tmp(void) {
    int tmp = open("/tmp", O_RDONLY | O_DIRECTORY);
    CHECK(tmp >= 0);
    int file = openat(tmp, "live", O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(file >= 0 && write(file, "ram", 3) == 3);
    CHECK(mkdirat(tmp, "names", 0700) == 0);
    CHECK(linkat(tmp, "live", tmp, "names/alias", 0) == 0);
    CHECK(linkat(tmp, "live", tmp, "third", 0) == 0);
    CHECK(renameat(tmp, "third", tmp, "names/new") == 0);
    CHECK(renameat(tmp, "names/new", tmp, "live") == 0);
    CHECK(symlinkat("../live", tmp, "names/soft") == 0);
    CHECK(fchmodat(tmp, "names/soft", 0400, 0) == 0);
    CHECK(openat(tmp, "names/new", O_WRONLY) == -1 && errno == EACCES);
    struct stat st, soft;
    CHECK(fstat(file, &st) == 0 && st.st_nlink == 3);
    CHECK(fstatat(tmp, "names/soft", &soft, 0) == 0 && st.st_ino == soft.st_ino);
    CHECK(unlinkat(tmp, "live", 0) == 0);
    CHECK(fstatat(tmp, "names/soft", &soft, 0) == -1 && errno == ENOENT);
    CHECK(renameat(tmp, "names/soft", tmp, "names/new") == 0);
    CHECK(fstat(file, &st) == 0 && st.st_nlink == 1);
    CHECK(unlinkat(tmp, "names/alias", 0) == 0 && fstat(file, &st) == 0 && !st.st_nlink);
    char data[3];
    CHECK(pread(file, data, 3, 0) == 3 && !memcmp(data, "ram", 3));
    CHECK(unlinkat(tmp, "names/new", 0) == 0 && unlinkat(tmp, "names", AT_REMOVEDIR) == 0);
    CHECK(close(file) == 0 && close(tmp) == 0);
    return 0;
}

int test_ext(int restore) {
    if (check_tmp() || check_socket(restore)) return 1;
    struct stat text, st;
    char buf[sizeof(target)];
    int root = open("/data", O_RDONLY | O_DIRECTORY);
    CHECK(root >= 0);
    if (!restore && create_tree(root)) return 1;

    CHECK(fstatat(root, "tree/text", &text, 0) == 0 && text.st_nlink == 2);
    CHECK((text.st_mode & 0777) == 0640 && S_ISREG(text.st_mode));
    const char *names[] = {"alias", "soft", "copy", "abs", "moved/long"};
    for (size_t i = 0; i < sizeof(names) / sizeof(*names); i++) {
        CHECK(fstatat(root, names[i], &st, 0) == 0 && st.st_ino == text.st_ino);
    }
    CHECK(fstatat(root, "copy", &st, AT_SYMLINK_NOFOLLOW) == 0 && S_ISLNK(st.st_mode));
    CHECK(st.st_nlink == 2 && st.st_size == 9);
    CHECK(readlinkat(root, "soft", buf, 4) == 4 && !memcmp(buf, "tree", 4));
    CHECK(readlinkat(root, "moved/long", buf, sizeof(buf)) == sizeof(target) - 1);
    CHECK(!memcmp(buf, target, sizeof(target) - 1));
    int fd = openat(root, "tree/sparse", O_RDONLY);
    CHECK(fd >= 0 && fstat(fd, &st) == 0 && st.st_blocks > 0 && st.st_blocks <= 64);
    printf("sparse sectors=%lld end\n", (long long)st.st_blocks);
    CHECK(pread(fd, buf, 6, 9 * 1024 * 1024) == 6 && !memcmp(buf, "double", 6));
    CHECK(pread(fd, buf, 12, offset - 7) == 12);
    CHECK(!memcmp(buf, "\0\0\0\0\0\0\0after", 12) && close(fd) == 0);
    CHECK(openat(root, "run", O_RDONLY) == -1 && errno == EACCES);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        execl("/data/run", "run", "executed from ext", (char *)NULL);
        _exit(127);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    DIR *dir = fdopendir(root);
    CHECK(dir != NULL);
    int dot = 0, up = 0, link = 0;
    struct dirent *entry;
    while ((entry = readdir(dir))) {
        if (!strcmp(entry->d_name, ".")) dot++;
        if (!strcmp(entry->d_name, "..")) up++;
        if (!strcmp(entry->d_name, "soft") && entry->d_type == DT_LNK) link++;
    }
    CHECK(dot == 1 && up == 1 && link == 1 && closedir(dir) == 0);
    puts(restore ? "ext restore passed" : "ext setup passed");
    return 0;
}
