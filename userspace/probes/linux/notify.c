/* File notification tests shared by the static and dynamic musl programs.
 * Isolate each directory so only changes made by this test are observed. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/inotify.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "inotify line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, code) CHECK((expr) == -1 && errno == (code))
#include "pass_fd.h"
#define ROOT "/tmp/notify"
#define PATH ROOT "/input"
#define OTHER ROOT "/output"
#ifndef IN_MASK_CREATE
#define IN_MASK_CREATE 0x10000000
#endif

_Static_assert(sizeof(struct inotify_event) == 16, "Linux event size");

static int instance(void) {
    int fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    CHECK(fd >= 0);
    return fd;
}

static int watch(int fd, const char *path, uint32_t mask) {
    int wd = inotify_add_watch(fd, path, mask);
    CHECK(wd > 0);
    return wd;
}

static int create(const char *path) {
    int fd = open(path, O_RDWR | O_CREAT | O_EXCL, 0600);
    CHECK(fd >= 0);
    return fd;
}

static void drop(int fd) {
    CHECK(!close(fd));
}

static void empty(int fd) {
    char buf[272];
    int available = -1;
    CHECK(!ioctl(fd, FIONREAD, &available) && !available);
    struct pollfd p = {fd, POLLIN, 0};
    CHECK(!poll(&p, 1, 0));
    FAILS(read(fd, buf, sizeof buf), EAGAIN);
}

static uint32_t event(int fd, int wd, uint32_t mask, const char *name) {
    _Alignas(struct inotify_event) char buf[272];
    memset(buf, 0xa5, sizeof buf);
    size_t len = name ? (strlen(name) + 16) & ~(size_t)15 : 0;
    size_t size = sizeof(struct inotify_event) + len;
    CHECK(size <= sizeof buf);
    ssize_t count = read(fd, buf, size);
    struct inotify_event *e = (void *)buf;
    if (count != (ssize_t)size || e->wd != wd || e->mask != mask || e->len != len) {
        fprintf(stderr, "expected wd %d mask %x size %zu, got %d %x %zd\n",
                wd, mask, size, e->wd, e->mask, count);
        _exit(1);
    }
    if (name) {
        CHECK(!memcmp(e->name, name, strlen(name)));
        for (size_t i = strlen(name); i < len; ++i) CHECK(!e->name[i]);
    }
    CHECK(!!e->cookie == !!(mask & IN_MOVE));
    return e->cookie;
}

int test_notify_api(void) {
    FAILS(inotify_init1(O_RDWR), EINVAL);
    int fd = instance();
    CHECK(fcntl(fd, F_GETFD) == FD_CLOEXEC && (fcntl(fd, F_GETFL) & O_NONBLOCK));
    empty(fd);
    FAILS(inotify_add_watch(-1, "/tmp", IN_OPEN), EBADF);
    FAILS(inotify_add_watch(1, "/tmp", IN_OPEN), EINVAL);
    FAILS(inotify_add_watch(fd, "", IN_OPEN), ENOENT);
    FAILS(inotify_add_watch(fd, PATH, IN_CREATE), ENOENT);
    FAILS(inotify_add_watch(fd, "/tmp", 0x1000 | IN_OPEN), EINVAL);
    FAILS(inotify_add_watch(fd, "/tmp", 0), EINVAL);
    FAILS(inotify_add_watch(fd, "/tmp", IN_MASK_ADD | IN_MASK_CREATE | IN_OPEN), EINVAL);
    FAILS(inotify_add_watch(fd, "/etc/motd", IN_ONLYDIR | IN_OPEN), ENOTDIR);
    FAILS(inotify_add_watch(fd, "/dev/null", IN_OPEN), EOPNOTSUPP);
    FAILS(inotify_rm_watch(fd, 1), EINVAL);
    FAILS(syscall(SYS_inotify_add_watch, fd, 1L, IN_OPEN), EFAULT);
    FAILS(write(fd, "a", 1), EBADF);
    int only = watch(fd, "/tmp", IN_ONLYDIR);
    CHECK(!inotify_rm_watch(fd, only));
    event(fd, only, IN_IGNORED, NULL);
    int wd = watch(fd, "/etc/motd", IN_OPEN | IN_ISDIR | IN_IGNORED);
    FAILS(inotify_add_watch(fd, "/etc/motd", IN_MASK_CREATE | IN_OPEN), EEXIST);
    CHECK(watch(fd, "/etc/motd", IN_MASK_ADD | IN_ACCESS) == wd);
    int file = open("/etc/motd", O_RDONLY);
    char c;
    CHECK(file >= 0 && read(file, &c, 1) == 1);
    drop(file);
    event(fd, wd, IN_OPEN, NULL);
    event(fd, wd, IN_ACCESS, NULL);
    empty(fd);
    CHECK(watch(fd, "/etc/motd", IN_CLOSE_NOWRITE | IN_ONESHOT) == wd);
    drop(open("/etc/motd", O_RDONLY));
    event(fd, wd, IN_CLOSE_NOWRITE, NULL);
    event(fd, wd, IN_IGNORED, NULL);
    FAILS(inotify_rm_watch(fd, wd), EINVAL);
    empty(fd);
    drop(fd);
    puts("notify api passed");
    return 0;
}

int test_notify_moves(void) {
    CHECK(!mkdir(ROOT, 0700) && !mkdir(OTHER, 0700));
    int a = create(PATH);
    drop(create(OTHER "/new"));
    int fd = instance(), peer = instance();
    int d = watch(fd, ROOT, IN_MOVE | IN_DELETE);
    int sub = watch(fd, OTHER, IN_MOVE | IN_DELETE | IN_MODIFY | IN_CLOSE);
    int w = watch(fd, PATH, IN_MOVE_SELF | IN_DELETE_SELF | IN_ATTRIB);
    int victim = watch(fd, OTHER "/new", IN_DELETE_SELF);
    int pd = watch(peer, ROOT, IN_MOVE);
    int ps = watch(peer, OTHER, IN_MOVE | IN_MODIFY | IN_CLOSE | IN_EXCL_UNLINK);
    CHECK(!rename(PATH, PATH));
    FAILS(rename(PATH, OTHER "/absent/file"), ENOENT);
    empty(fd);
    CHECK(!rename(PATH, OTHER "/new"));
    uint32_t cookie = event(fd, d, IN_MOVED_FROM, "input");
    CHECK(event(fd, sub, IN_MOVED_TO, "new") == cookie);
    CHECK(event(peer, pd, IN_MOVED_FROM, "input") == cookie);
    CHECK(event(peer, ps, IN_MOVED_TO, "new") == cookie);
    event(fd, w, IN_MOVE_SELF, NULL);
    event(fd, victim, IN_DELETE_SELF, NULL);
    event(fd, victim, IN_IGNORED, NULL);
    CHECK(watch(fd, OTHER "/new", IN_MASK_ADD | IN_ACCESS) == w);
    CHECK(write(a, "x", 1) == 1);
    event(fd, sub, IN_MODIFY, "new");
    event(peer, ps, IN_MODIFY, "new");
    CHECK(!unlink(OTHER "/new"));
    event(fd, w, IN_ATTRIB, NULL);
    event(fd, sub, IN_DELETE, "new");
    empty(fd);
    CHECK(write(a, "y", 1) == 1);
    drop(a);
    event(fd, sub, IN_MODIFY, "new");
    event(fd, sub, IN_CLOSE_WRITE, "new");
    event(fd, w, IN_DELETE_SELF, NULL);
    event(fd, w, IN_IGNORED, NULL);
    empty(fd);
    empty(peer);
    CHECK(!rename(OTHER, PATH));
    uint32_t dir = event(fd, d, IN_MOVED_FROM | IN_ISDIR, "output");
    CHECK(dir != cookie && event(fd, d, IN_MOVED_TO | IN_ISDIR, "input") == dir);
    drop(peer);
    drop(fd);
    CHECK(!rmdir(PATH) && !rmdir(ROOT));
    puts("notify moves passed");
    return 0;
}

int test_notify_io(void) {
    CHECK(!mkdir(ROOT, 0700));
    int fd = instance();
    int d = watch(fd, ROOT, IN_ALL_EVENTS | IN_ONLYDIR);
    int a = open(PATH, O_RDWR | O_CREAT | O_EXCL | O_TRUNC, 0600);
    CHECK(a >= 0);
    event(fd, d, IN_CREATE, "input");
    event(fd, d, IN_OPEN, "input");
    int directory = open(ROOT, O_DIRECTORY | O_RDONLY);
    char entries[512];
    CHECK(directory >= 0 && syscall(SYS_getdents64, directory, entries, sizeof entries) > 0);
    drop(directory);
    event(fd, d, IN_OPEN | IN_ISDIR, NULL);
    event(fd, d, IN_ACCESS | IN_ISDIR, NULL);
    event(fd, d, IN_CLOSE_NOWRITE | IN_ISDIR, NULL);
    int w = watch(fd, PATH, IN_MODIFY | IN_ATTRIB | IN_DELETE_SELF | IN_CLOSE_WRITE);
    int alias = dup(a);
    CHECK(alias >= 0);
    CHECK(write(a, "", 0) == 0);
    char c;
    CHECK(read(a, &c, 1) == 0);
    FAILS(syscall(SYS_write, a, 1L, 1L), EFAULT);
    FAILS(open(PATH, O_CREAT | O_EXCL | O_RDWR, 0600), EEXIST);
    empty(fd);
    CHECK(write(a, "a", 1) == 1);
    event(fd, d, IN_MODIFY, "input");
    event(fd, w, IN_MODIFY, NULL);
    CHECK(pread(a, &c, 1, 0) == 1 && c == 'a');
    event(fd, d, IN_ACCESS, "input");
    CHECK(!ftruncate(a, 0));
    event(fd, d, IN_MODIFY, "input");
    event(fd, w, IN_MODIFY, NULL);
    struct timespec ts[2] = {{0, UTIME_OMIT}, {0, UTIME_OMIT}};
    CHECK(!futimens(a, ts));
    empty(fd);
    ts[1] = (struct timespec){1700000000, 0};
    CHECK(!futimens(a, ts));
    event(fd, d, IN_ATTRIB, "input");
    event(fd, w, IN_ATTRIB, NULL);
    drop(a);
    empty(fd);
    drop(alias);
    event(fd, d, IN_CLOSE_WRITE, "input");
    event(fd, w, IN_CLOSE_WRITE, NULL);
    CHECK(!unlink(PATH));
    event(fd, w, IN_ATTRIB, NULL);
    event(fd, d, IN_DELETE, "input");
    event(fd, w, IN_DELETE_SELF, NULL);
    event(fd, w, IN_IGNORED, NULL);
    CHECK(!mkdir(OTHER, 0700) && !rmdir(OTHER));
    event(fd, d, IN_CREATE | IN_ISDIR, "output");
    event(fd, d, IN_DELETE | IN_ISDIR, "output");
    CHECK(!rmdir(ROOT));
    event(fd, d, IN_ATTRIB | IN_ISDIR, NULL);
    event(fd, d, IN_DELETE_SELF, NULL);
    event(fd, d, IN_IGNORED, NULL);
    empty(fd);
    drop(fd);
    puts("notify io passed");
    return 0;
}

int test_notify_records(void) {
    CHECK(!mkdir(ROOT, 0700));
    int fd = instance(), alias = dup(fd);
    CHECK(alias >= 0);
    int wd = watch(fd, ROOT, IN_CREATE | IN_DELETE);
    const char *path = ROOT "/abcdefghijklmnop";
    drop(create(path));
    CHECK(!unlink(path));
    int bytes;
    CHECK(!ioctl(alias, FIONREAD, &bytes) && bytes == 96);
    _Alignas(struct inotify_event) char buf[128];
    FAILS(read(fd, buf, 47), EINVAL);
    FAILS(syscall(SYS_read, alias, 1L, 96L), EFAULT);
    struct iovec bad[] = {{buf, 47}, {(void *)1, 1}};
    FAILS(readv(fd, bad, 2), EFAULT);
    CHECK(!ioctl(fd, FIONREAD, &bytes) && bytes == 96);
    struct iovec good[] = {{buf, 7}, {NULL, 0}, {buf + 7, 25}, {buf + 32, 17}};
    CHECK(readv(alias, good, 4) == 48);
    struct inotify_event *e = (void *)buf;
    CHECK(e->wd == wd && e->mask == IN_CREATE && e->len == 32 && !e->cookie);
    CHECK(!strcmp(e->name, "abcdefghijklmnop"));
    drop(create(path));
    struct iovec partial[] = {{buf, 48}, {(void *)1, 48}};
    CHECK(readv(fd, partial, 2) == 48 && e->mask == IN_DELETE);
    event(alias, wd, IN_CREATE, "abcdefghijklmnop");
    CHECK(!unlink(path));
    char info[64], description[1024];
    snprintf(info, sizeof info, "/proc/self/fd/%d", alias);
    ssize_t n = readlink(info, description, sizeof description);
    CHECK(n == 18 && !memcmp(description, "anon_inode:inotify", 18));
    snprintf(info, sizeof info, "/proc/self/fdinfo/%d", alias);
    int snapshot = open(info, O_RDONLY);
    CHECK(snapshot >= 0);
    n = read(snapshot, description, sizeof description - 1);
    CHECK(n > 0);
    description[n] = 0;
    CHECK(strstr(description, "inotify-bytes:\t48\n"));
    CHECK(strstr(description, "inotify wd:1 ino:") && strstr(description, "mask:300 ignored_mask:0\n"));
    drop(snapshot);
    CHECK(!inotify_rm_watch(fd, wd));
    drop(fd);
    event(alias, wd, IN_DELETE, "abcdefghijklmnop");
    event(alias, wd, IN_IGNORED, NULL);
    empty(alias);
    drop(alias);
    CHECK(!rmdir(ROOT));
    puts("notify records passed");
    return 0;
}

int test_notify_handoff(void) {
    CHECK(!mkdir(ROOT, 0700));
    int sock[2];
    CHECK(!socketpair(AF_UNIX, SOCK_STREAM, 0, sock));
    int fd = instance();
    int wd = watch(fd, ROOT, IN_CREATE | IN_DELETE);
    pass_fd(sock[0], fd);
    drop(fd);
    drop(create(PATH));
    fd = get_fd(sock[1]);
    drop(sock[0]);
    drop(sock[1]);
    event(fd, wd, IN_CREATE, "input");
    int ep = epoll_create1(EPOLL_CLOEXEC);
    CHECK(ep >= 0);
    struct epoll_event ev = {.events = EPOLLIN | EPOLLONESHOT, .data.u64 = 0x123456789abcULL};
    CHECK(!epoll_ctl(ep, EPOLL_CTL_ADD, fd, &ev));
    struct epoll_event out;
    CHECK(!epoll_wait(ep, &out, 1, 0));
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        drop(ep);
        CHECK(!unlink(PATH));
        CHECK(!inotify_rm_watch(fd, wd));
        _exit(0);
    }
    CHECK(epoll_wait(ep, &out, 1, 3000) == 1);
    CHECK(out.events == EPOLLIN && out.data.u64 == ev.data.u64);
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(!epoll_wait(ep, &out, 1, 0));
    event(fd, wd, IN_DELETE, "input");
    CHECK(!epoll_ctl(ep, EPOLL_CTL_MOD, fd, &ev));
    CHECK(epoll_wait(ep, &out, 1, 0) == 1);
    event(fd, wd, IN_IGNORED, NULL);
    empty(fd);
    drop(ep);
    drop(fd);
    CHECK(!rmdir(ROOT));
    puts("notify handoff passed");
    return 0;
}

int test_notify_capacity(void) {
    int slots[32];
    for (int i = 0; i < 32; ++i) slots[i] = instance();
    FAILS(inotify_init(), EMFILE);
    for (int i = 0; i < 32; ++i) drop(slots[i]);
    CHECK(!mkdir(ROOT, 0700));
    int fd = instance();
    int wd = watch(fd, ROOT, IN_CREATE | IN_DELETE);
    char path[64];
    for (int i = 0; i < 65; ++i) {
        snprintf(path, sizeof path, ROOT "/file%02d", i);
        drop(create(path));
        if (i < 63) CHECK(watch(fd, path, IN_OPEN) == i + 2);
        else FAILS(inotify_add_watch(fd, path, IN_OPEN), ENOSPC);
    }
    CHECK(watch(fd, ROOT, IN_CREATE | IN_DELETE) == wd);
    for (int i = 0; i < 65; ++i) {
        snprintf(path, sizeof path, ROOT "/file%02d", i);
        CHECK(!unlink(path));
    }
    int n;
    CHECK(!ioctl(fd, FIONREAD, &n) && n == 65 * 32 + 32 * 32 + 31 * 16 + 16);
    for (int i = 0; i < 65; ++i) {
        snprintf(path, sizeof path, "file%02d", i);
        event(fd, wd, IN_CREATE, path);
    }
    for (int i = 0; i < 32; ++i) {
        snprintf(path, sizeof path, "file%02d", i);
        event(fd, wd, IN_DELETE, path);
        if (i < 31) event(fd, i + 2, IN_IGNORED, NULL);
    }
    event(fd, -1, IN_Q_OVERFLOW, NULL);
    empty(fd);
    for (int i = 0; i < 2; ++i) {
        for (int j = 0; j < 70; ++j) {
            drop(create(PATH));
            CHECK(!unlink(PATH));
        }
        for (int j = 0; j < 64; ++j) {
            event(fd, wd, IN_CREATE, "input");
            event(fd, wd, IN_DELETE, "input");
        }
        event(fd, -1, IN_Q_OVERFLOW, NULL);
        empty(fd);
    }
    int file = create(PATH);
    int w = watch(fd, PATH, IN_MODIFY);
    for (int i = 0; i < 50; ++i) CHECK(write(file, "x", 1) == 1);
    drop(file);
    event(fd, wd, IN_CREATE, "input");
    event(fd, w, IN_MODIFY, NULL);
    empty(fd);
    drop(fd);
    CHECK(!unlink(PATH) && !rmdir(ROOT));
    puts("notify capacity passed");
    return 0;
}

struct readers {
    int fd;
    _Atomic int finished;
    _Atomic int seen[96];
};

static void *drain(void *opaque) {
    struct readers *r = opaque;
    _Alignas(struct inotify_event) char buf[32];
    for (;;) {
        ssize_t n = read(r->fd, buf, sizeof buf);
        if (n == -1 && errno == EAGAIN) {
            if (atomic_load(&r->finished) == 96) return NULL;
            sched_yield();
            continue;
        }
        struct inotify_event *e = (void *)buf;
        CHECK(n == 32 && e->wd == 1 && e->mask == IN_CREATE && e->len == 16);
        int index = -1;
        CHECK(sscanf(e->name, "f%d", &index) == 1 && index >= 0 && index < 96);
        CHECK(!atomic_exchange(&r->seen[index], 1));
        atomic_fetch_add(&r->finished, 1);
    }
}

int test_notify_race(void) {
    CHECK(!mkdir(ROOT, 0700));
    struct readers r = {.fd = instance()};
    CHECK(watch(r.fd, ROOT, IN_CREATE) == 1);
    pthread_t readers[4];
    for (int i = 0; i < 4; ++i) CHECK(!pthread_create(&readers[i], NULL, drain, &r));
    char path[64];
    for (int i = 0; i < 96; ++i) {
        snprintf(path, sizeof path, ROOT "/f%d", i);
        drop(create(path));
        CHECK(!unlink(path));
    }
    for (int i = 0; i < 3000 && atomic_load(&r.finished) != 96; ++i) usleep(1000);
    CHECK(atomic_load(&r.finished) == 96);
    for (int i = 0; i < 4; ++i) CHECK(!pthread_join(readers[i], NULL));
    for (int i = 0; i < 96; ++i) CHECK(atomic_load(&r.seen[i]) == 1);
    empty(r.fd);
    drop(r.fd);
    CHECK(!rmdir(ROOT));
    puts("notify race passed");
    return 0;
}

static _Atomic int handled;

static void receive_signal(int sig) {
    if (sig == SIGUSR1) atomic_store(&handled, 1);
}

struct interrupt {
    pthread_t caller;
    int restart;
    _Atomic int done;
};

static void *interrupt_reader(void *arg) {
    struct interrupt *test = arg;
    for (int i = 0; i < 100 && !atomic_load(&test->done); ++i) {
        usleep(2000);
        if (atomic_load(&test->done)) break;
        CHECK(!pthread_kill(test->caller, SIGUSR1));
        if (test->restart) {
            for (int j = 0; j < 3000 && !atomic_load(&handled); ++j) usleep(1000);
            CHECK(atomic_load(&handled));
            drop(create(PATH));
            return NULL;
        }
    }
    CHECK(atomic_load(&test->done));
    return NULL;
}

int test_notify_signals(void) {
    CHECK(!mkdir(ROOT, 0700));
    int fd = inotify_init();
    CHECK(fd >= 0 && !fcntl(fd, F_GETFD) && !(fcntl(fd, F_GETFL) & O_NONBLOCK));
    int wd = watch(fd, ROOT, IN_CREATE);
    for (int restart = 0; restart <= 1; ++restart) {
        atomic_store(&handled, 0);
        struct sigaction sa = {.sa_handler = receive_signal, .sa_flags = restart ? SA_RESTART : 0};
        CHECK(!sigemptyset(&sa.sa_mask) && !sigaction(SIGUSR1, &sa, NULL));
        struct interrupt test = {.caller = pthread_self(), .restart = restart};
        pthread_t thread;
        CHECK(!pthread_create(&thread, NULL, interrupt_reader, &test));
        if (restart) event(fd, wd, IN_CREATE, "input");
        else {
            char buf[64];
            FAILS(read(fd, buf, sizeof buf), EINTR);
        }
        atomic_store(&test.done, 1);
        CHECK(!pthread_join(thread, NULL) && atomic_load(&handled));
    }
    int alias = dup(fd);
    CHECK(alias >= 0 && !fcntl(alias, F_SETFL, O_NONBLOCK));
    empty(fd);
    drop(alias);
    drop(fd);
    CHECK(!unlink(PATH) && !rmdir(ROOT));
    puts("notify signals passed");
    return 0;
}

int test_notify_exec(const char *keep, const char *closed) {
    int fd = atoi(keep);
    FAILS(fcntl(atoi(closed), F_GETFD), EBADF);
    event(fd, 1, IN_CREATE, "input");
    CHECK(!inotify_rm_watch(fd, 1));
    return 0;
}

int test_notify_lifetime(const char *image) {
    CHECK(!mkdir(ROOT, 0700));
    int fd = instance();
    CHECK(watch(fd, ROOT, IN_CREATE) == 1);
    int alias = dup(fd);
    CHECK(alias >= 0);
    drop(create(PATH));
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        char keep[16], closed[16];
        snprintf(keep, sizeof keep, "%d", alias);
        snprintf(closed, sizeof closed, "%d", fd);
        execl(image, image, "--notify-exec", keep, closed, (char *)NULL);
        _exit(2);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    event(fd, 1, IN_IGNORED, NULL);
    empty(alias);
    drop(alias);
    drop(fd);
    CHECK(!unlink(PATH) && !rmdir(ROOT));
    puts("notify lifetime passed");
    return 0;
}
