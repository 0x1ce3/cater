/* Advisory lock probes for both musl runtimes. Each invocation owns
 * its files and children. Synchronize on observable wait records. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "lock line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, code) CHECK((expr) == -1 && errno == (code))

_Static_assert(sizeof(struct flock) == 32 && __builtin_offsetof(struct flock, l_pid) == 24,
               "RISC-V lock layout");
static const char path[] = "/tmp/lock-probe";

static void drop(int fd) {
    CHECK(!close(fd));
}

static void files(int *a, int *b) {
    *a = open(path, O_CREAT | O_EXCL | O_RDWR, 0600);
    *b = open(path, O_RDWR);
    CHECK(*a >= 0 && *b >= 0 && !unlink(path));
}

static void reap(pid_t child) {
    int status;
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && !WEXITSTATUS(status));
}

static int change(int fd, int cmd, int type, off_t start, off_t len) {
    struct flock lock = { .l_type = type, .l_whence = SEEK_SET, .l_start = start, .l_len = len };
    return fcntl(fd, cmd, &lock);
}

static struct flock query(int fd, int cmd, int type, off_t start, off_t len) {
    struct flock lock = { .l_type = type, .l_whence = SEEK_SET, .l_start = start, .l_len = len };
    CHECK(!fcntl(fd, cmd, &lock));
    return lock;
}

static void expect(int fd, int cmd, off_t at, int type, off_t start, off_t len, pid_t pid) {
    struct flock r = query(fd, cmd, F_WRLCK, at, 1);
    CHECK(r.l_type == type && r.l_whence == SEEK_SET && r.l_start == start);
    CHECK(r.l_len == len && r.l_pid == pid);
}

int test_locks_ranges(void) {
    int a, b;
    files(&a, &b);
    CHECK(write(a, "0123456789", 10) == 10 && lseek(a, 4, SEEK_SET) == 4);
    struct flock r = { .l_type = F_WRLCK, .l_whence = SEEK_END, .l_start = -1, .l_len = -7 };
    CHECK(!fcntl(a, F_SETLK, &r));
    expect(b, F_OFD_GETLK, 2, F_WRLCK, 2, 7, getpid());
    CHECK(query(b, F_GETLK, F_WRLCK, 0, 0).l_type == F_UNLCK);
    CHECK(query(b, F_OFD_GETLK, F_WRLCK, 9, 1).l_type == F_UNLCK);
    r = (struct flock){ .l_type = F_RDLCK, .l_whence = SEEK_CUR, .l_len = 3 };
    CHECK(!fcntl(a, F_SETLK, &r));
    expect(b, F_OFD_GETLK, 3, F_WRLCK, 2, 2, getpid());
    expect(b, F_OFD_GETLK, 4, F_RDLCK, 4, 3, getpid());
    expect(b, F_OFD_GETLK, 8, F_WRLCK, 7, 2, getpid());
    CHECK(!change(b, F_OFD_SETLK, F_RDLCK, 4, 3));
    FAILS(change(a, F_SETLK, F_WRLCK, 4, 3), EAGAIN);
    CHECK(!change(b, F_OFD_SETLK, F_UNLCK, 0, 0));
    CHECK(!change(a, F_SETLK, F_WRLCK, 4, 3));
    expect(b, F_OFD_GETLK, 6, F_WRLCK, 2, 7, getpid());
    CHECK(!change(a, F_SETLK, F_UNLCK, 4, 3));
    CHECK(query(b, F_OFD_GETLK, F_WRLCK, 4, 3).l_type == F_UNLCK);
    CHECK(!change(a, F_SETLK, F_WRLCK, 9, 0));
    expect(b, F_OFD_GETLK, INT64_MAX, F_WRLCK, 7, 0, getpid());
    CHECK(lseek(a, 0, SEEK_CUR) == 4 && pwrite(b, "!", 1, 15) == 1);
    FAILS(change(a, F_SETLK, F_WRLCK, INT64_MAX, 2), EOVERFLOW);
    FAILS(change(a, F_SETLK, F_RDLCK, 1, -2), EINVAL);
    FAILS(change(a, F_SETLK, F_RDLCK, -1, 0), EINVAL);
    FAILS(change(a, F_GETLK, F_UNLCK, 0, 0), EINVAL);
    r.l_pid = 9;
    FAILS(fcntl(b, F_OFD_GETLK, &r), EINVAL);
    FAILS(fcntl(b, F_OFD_SETLK, &r), EINVAL);
    r.l_pid = 0;
    r.l_whence = 15;
    FAILS(fcntl(b, F_SETLK, &r), EINVAL);
    FAILS(syscall(SYS_fcntl, a, F_SETLK, (void *)1), EFAULT);
    FAILS(syscall(SYS_fcntl, b, F_GETLK, (void *)1), EFAULT);
    drop(a);
    drop(b);
    int rd = open(path, O_CREAT | O_RDONLY, 0600), wr = open(path, O_WRONLY);
    CHECK(rd >= 0 && wr >= 0 && !unlink(path));
    FAILS(change(rd, F_SETLK, F_WRLCK, 0, 0), EBADF);
    FAILS(change(wr, F_OFD_SETLK, F_RDLCK, 0, 0), EBADF);
    CHECK(!change(rd, F_SETLK, F_RDLCK, 0, 0));
    drop(rd);
    drop(wr);
    puts("locks ranges passed");
    return 0;
}

int test_locks_process(void) {
    int a, b;
    files(&a, &b);
    CHECK(!change(a, F_SETLK, F_WRLCK, 1, 0));
    pid_t parent = getpid(), child = fork();
    CHECK(child >= 0);
    if (!child) {
        expect(a, F_GETLK, 7, F_WRLCK, 1, 0, parent);
        FAILS(change(b, F_SETLK, F_RDLCK, 2, 9), EAGAIN);
        CHECK(!change(b, F_SETLK, F_UNLCK, 0, 0));
        drop(a);
        _exit(0);
    }
    reap(child);
    expect(b, F_OFD_GETLK, 1, F_WRLCK, 1, 0, parent);
    int alias = dup(a);
    CHECK(alias >= 0);
    drop(b);
    CHECK(query(alias, F_OFD_GETLK, F_WRLCK, 0, 0).l_type == F_UNLCK);
    CHECK(!change(alias, F_SETLK, F_WRLCK, 0, 0));
    int other = open("/dev/null", O_RDONLY);
    CHECK(other >= 0 && dup3(other, alias, O_CLOEXEC) == alias);
    CHECK(query(a, F_OFD_GETLK, F_WRLCK, 0, 0).l_type == F_UNLCK);
    drop(other);
    drop(alias);
    CHECK(!lockf(a, F_TLOCK, 7));
    expect(a, F_OFD_GETLK, 4, F_WRLCK, 0, 7, parent);
    CHECK(!lockf(a, F_ULOCK, 0));
    drop(a);
    puts("locks process passed");
    return 0;
}

static void pass_fd(int sock, int fd) {
    char mark = 'x';
    struct iovec vec = { .iov_base = &mark, .iov_len = 1 };
    union { struct cmsghdr align; unsigned char data[CMSG_SPACE(sizeof(int))]; } control = {0};
    struct msghdr msg = {
        .msg_iov = &vec, .msg_iovlen = 1,
        .msg_control = control.data, .msg_controllen = sizeof control.data,
    };
    struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
    c->cmsg_level = SOL_SOCKET;
    c->cmsg_type = SCM_RIGHTS;
    c->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(c), &fd, sizeof fd);
    CHECK(sendmsg(sock, &msg, 0) == 1);
}

static int get_fd(int sock) {
    int fd;
    char mark;
    struct iovec vec = { .iov_base = &mark, .iov_len = 1 };
    union { struct cmsghdr align; unsigned char data[CMSG_SPACE(sizeof(int))]; } control = {0};
    struct msghdr msg = {
        .msg_iov = &vec, .msg_iovlen = 1,
        .msg_control = control.data, .msg_controllen = sizeof control.data,
    };
    CHECK(recvmsg(sock, &msg, 0) == 1 && mark == 'x' && !(msg.msg_flags & MSG_CTRUNC));
    struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
    CHECK(c && c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_RIGHTS);
    CHECK(c->cmsg_len == CMSG_LEN(sizeof fd));
    memcpy(&fd, CMSG_DATA(c), sizeof fd);
    return fd;
}

int test_locks_descriptions(void) {
    int a, b, sock[2];
    files(&a, &b);
    FAILS(flock(a, LOCK_SH | LOCK_EX), EINVAL);
    CHECK(!flock(a, LOCK_SH) && !flock(b, LOCK_SH));
    FAILS(flock(a, LOCK_EX | LOCK_NB), EAGAIN);
    CHECK(!flock(b, LOCK_EX | LOCK_NB));
    CHECK(!flock(b, LOCK_UN) && !flock(a, LOCK_EX));
    CHECK(!change(a, F_OFD_SETLK, F_WRLCK, 5, 0));
    CHECK(!change(b, F_SETLK, F_WRLCK, 0, 5));
    expect(b, F_GETLK, 5, F_WRLCK, 5, 0, -1);
    int alias = dup(a);
    CHECK(alias >= 0 && !change(alias, F_OFD_SETLK, F_WRLCK, 6, 5));
    CHECK(!flock(alias, LOCK_EX | LOCK_NB));
    CHECK(!socketpair(AF_UNIX, SOCK_STREAM, 0, sock));
    pass_fd(sock[0], alias);
    drop(a);
    drop(alias);
    FAILS(flock(b, LOCK_EX | LOCK_NB), EAGAIN);
    expect(b, F_GETLK, 5, F_WRLCK, 5, 0, -1);
    a = get_fd(sock[1]);
    CHECK(!flock(a, LOCK_EX | LOCK_NB));
    CHECK(query(a, F_OFD_GETLK, F_WRLCK, 0, 0).l_type == F_UNLCK);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        CHECK(!change(a, F_OFD_SETLK, F_UNLCK, 6, 1));
        CHECK(!flock(a, LOCK_UN));
        _exit(0);
    }
    reap(child);
    CHECK(!flock(b, LOCK_EX | LOCK_NB));
    expect(b, F_GETLK, 5, F_WRLCK, 5, 1, -1);
    expect(b, F_GETLK, 7, F_WRLCK, 7, 0, -1);
    CHECK(!flock(b, LOCK_UN) && !flock(a, LOCK_EX));
    pass_fd(sock[0], a);
    drop(a);
    drop(sock[1]);
    CHECK(!flock(b, LOCK_SH | LOCK_NB));
    CHECK(query(b, F_GETLK, F_WRLCK, 0, 0).l_type == F_UNLCK);
    drop(sock[0]);
    drop(b);
    puts("locks descriptions passed");
    return 0;
}

static size_t snapshot(char *buf, size_t size) {
    int fd = open("/proc/locks", O_RDONLY | O_CLOEXEC);
    CHECK(fd >= 0);
    size_t used = 0;
    while (used + 1 < size) {
        ssize_t n = read(fd, buf + used, size - used - 1);
        if (n < 0 && errno == EINTR) continue;
        CHECK(n >= 0);
        if (!n) break;
        used += n;
    }
    drop(fd);
    buf[used] = 0;
    return used;
}

static void blocked(const char *kind) {
    char rows[2048];
    for (int i = 0; i < 3000; ++i) {
        snapshot(rows, sizeof rows);
        if (strstr(rows, kind)) return;
        usleep(1000);
    }
    fprintf(stderr, "no %s in %s\n", kind, rows);
    _exit(1);
}

int test_locks_wait(void) {
    int a, b, c, d;
    files(&a, &b);
    files(&c, &d);
    CHECK(!change(a, F_SETLK, F_WRLCK, 0, 0));
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        CHECK(!change(c, F_SETLK, F_WRLCK, 0, 0));
        CHECK(!change(b, F_SETLKW, F_RDLCK, 0, 1));
        CHECK(!change(c, F_SETLK, F_UNLCK, 0, 0));
        _exit(0);
    }
    blocked("-> POSIX ADVISORY READ");
    expect(d, F_GETLK, 7, F_WRLCK, 0, 0, child);
    FAILS(change(d, F_SETLKW, F_WRLCK, 0, 0), EDEADLK);
    drop(b);
    CHECK(!change(d, F_SETLKW, F_WRLCK, 0, 0));
    reap(child);
    drop(c);
    drop(d);
    drop(a);

    files(&a, &b);
    CHECK(!flock(a, LOCK_EX));
    child = fork();
    CHECK(child >= 0);
    if (!child) {
        drop(a);
        CHECK(!flock(b, LOCK_SH));
        drop(b);
        _exit(0);
    }
    blocked("-> FLOCK ADVISORY READ");
    drop(a);
    reap(child);
    drop(b);
    char rows[2048];
    CHECK(snapshot(rows, sizeof rows) == 0);
    puts("locks wait passed");
    return 0;
}

static _Atomic int delivered;

static void on_signal(int sig) {
    if (sig == SIGUSR1) atomic_store(&delivered, 1);
}

enum lock_kind { whole, ofd, traditional };
struct interruption {
    pthread_t caller;
    int owner;
    int target;
    enum lock_kind kind;
    int restart;
    int replace;
};

static void *interrupter(void *arg) {
    const struct interruption *test = arg;
    blocked(test->kind == whole ? "-> FLOCK ADVISORY WRITE" :
            test->kind == ofd ? "-> OFDLCK ADVISORY WRITE" : "-> POSIX ADVISORY WRITE");
    if (test->replace) {
        int replacement = open("/dev/null", O_RDONLY);
        CHECK(replacement >= 0 && dup2(replacement, test->target) == test->target);
        drop(replacement);
        return NULL;
    }
    CHECK(!pthread_kill(test->caller, SIGUSR1));
    if (test->restart) {
        for (int i = 0; i < 3000 && !atomic_load(&delivered); ++i) usleep(1000);
        CHECK(atomic_load(&delivered));
        if (test->kind == whole) CHECK(!flock(test->owner, LOCK_UN));
        else CHECK(!change(test->owner, F_OFD_SETLK, F_UNLCK, 0, 0));
    }
    return NULL;
}

static void interrupted(enum lock_kind kind, int restart, int replace) {
    int a, b;
    files(&a, &b);
    if (kind == whole) CHECK(!flock(a, LOCK_SH));
    else CHECK(!change(a, F_OFD_SETLK, F_RDLCK, 0, 0));
    atomic_store(&delivered, 0);
    struct sigaction action = { .sa_handler = on_signal, .sa_flags = restart ? SA_RESTART : 0 };
    CHECK(!sigemptyset(&action.sa_mask) && !sigaction(SIGUSR1, &action, NULL));
    struct interruption test = { pthread_self(), a, b, kind, restart, replace };
    pthread_t thread;
    CHECK(!pthread_create(&thread, NULL, interrupter, &test));
    int result = kind == whole ? flock(b, LOCK_EX) :
        change(b, kind == ofd ? F_OFD_SETLKW : F_SETLKW, F_WRLCK, 7, 9);
    if (restart) CHECK(!result);
    else CHECK(result == -1 && errno == (replace ? EBADF : EINTR));
    CHECK(!pthread_join(thread, NULL));
    CHECK(atomic_load(&delivered) == !replace);
    char rows[2048];
    snapshot(rows, sizeof rows);
    CHECK(!strstr(rows, "->"));
    drop(a);
    drop(b);
    CHECK(!snapshot(rows, sizeof rows));
}

int test_locks_signals(void) {
    for (int i = whole; i <= traditional; ++i) {
        interrupted(i, 0, 0);
        interrupted(i, 1, 0);
    }
    interrupted(traditional, 0, 1);
    puts("locks signals passed");
    return 0;
}

enum { writers = 6, rounds = 32 };
struct contender {
    pthread_barrier_t *start;
    int fd;
    int whole;
};

static void *contend(void *arg) {
    const struct contender *worker = arg;
    pthread_barrier_wait(worker->start);
    for (int i = 0; i < rounds; ++i) {
        if (worker->whole) CHECK(!flock(worker->fd, LOCK_EX));
        else CHECK(!change(worker->fd, F_OFD_SETLKW, F_WRLCK, 0, sizeof(int)));
        int value = -1;
        CHECK(pread(worker->fd, &value, sizeof value, 0) == sizeof value);
        if (!(i % 4)) sched_yield();
        ++value;
        CHECK(pwrite(worker->fd, &value, sizeof value, 0) == sizeof value);
        if (worker->whole) CHECK(!flock(worker->fd, LOCK_UN));
        else CHECK(!change(worker->fd, F_OFD_SETLK, F_UNLCK, 0, 0));
    }
    return NULL;
}

int test_locks_race(void) {
    int owner = open(path, O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(owner >= 0);
    for (int mode = 0; mode < 2; ++mode) {
        pthread_barrier_t start;
        CHECK(!pthread_barrier_init(&start, NULL, writers + 1));
        pthread_t threads[writers];
        struct contender workers[writers];
        int value = 0;
        CHECK(pwrite(owner, &value, sizeof value, 0) == sizeof value);
        for (int i = 0; i < writers; ++i) {
            int fd = open(path, O_RDWR);
            CHECK(fd >= 0);
            workers[i] = (struct contender){ &start, fd, mode };
            CHECK(!pthread_create(&threads[i], NULL, contend, &workers[i]));
        }
        pthread_barrier_wait(&start);
        for (int i = 0; i < writers; ++i) {
            CHECK(!pthread_join(threads[i], NULL));
            drop(workers[i].fd);
        }
        CHECK(!pthread_barrier_destroy(&start));
        CHECK(pread(owner, &value, sizeof value, 0) == sizeof value && value == writers * rounds);
    }
    drop(owner);
    CHECK(!unlink(path));
    puts("locks race passed");
    return 0;
}

int test_locks_capacity(void) {
    int a, b;
    files(&a, &b);
    for (int i = 0; i < 256; ++i) CHECK(!change(a, F_SETLK, F_WRLCK, i * 4, 3));
    FAILS(change(a, F_SETLK, F_RDLCK, 1024, 1), ENOLCK);
    FAILS(change(a, F_SETLK, F_UNLCK, 1, 1), ENOLCK);
    expect(b, F_OFD_GETLK, 1, F_WRLCK, 0, 3, getpid());
    int old = open("/proc/locks", O_RDONLY);
    CHECK(old >= 0);
    CHECK(!change(a, F_SETLK, F_UNLCK, 4, 3));
    CHECK(!change(a, F_SETLK, F_UNLCK, 1, 1));
    CHECK(query(b, F_OFD_GETLK, F_WRLCK, 1, 1).l_type == F_UNLCK);
    expect(b, F_OFD_GETLK, 0, F_WRLCK, 0, 1, getpid());
    expect(b, F_OFD_GETLK, 2, F_WRLCK, 2, 1, getpid());
    CHECK(!change(a, F_SETLK, F_WRLCK, 0, 0));
    expect(b, F_OFD_GETLK, 1024, F_WRLCK, 0, 0, getpid());
    drop(a);
    drop(b);
    char chunk[137];
    CHECK(!snapshot(chunk, sizeof chunk));
    int lines = 0;
    for (;;) {
        ssize_t n = read(old, chunk, sizeof chunk);
        CHECK(n >= 0);
        if (!n) break;
        for (ssize_t i = 0; i < n; ++i) lines += chunk[i] == '\n';
    }
    CHECK(lines == 256);
    drop(old);
    puts("locks capacity passed");
    return 0;
}

int test_locks_after_exec(char **args) {
    int a = atoi(args[0]), b = atoi(args[1]), gone = atoi(args[2]), cleared = atoi(args[3]);
    FAILS(fcntl(gone, F_GETFD), EBADF);
    CHECK(!flock(a, LOCK_EX | LOCK_NB));
    FAILS(flock(b, LOCK_SH | LOCK_NB), EAGAIN);
    expect(b, F_GETLK, 14, F_WRLCK, 10, 8, -1);
    if (cleared) CHECK(query(b, F_OFD_GETLK, F_WRLCK, 0, 10).l_type == F_UNLCK);
    else expect(b, F_OFD_GETLK, 0, F_RDLCK, 0, 10, getpid());
    return 0;
}

int test_locks_lifetime(const char *image) {
    for (int clear = 0; clear < 2; ++clear) {
        pid_t child = fork();
        CHECK(child >= 0);
        if (!child) {
            int a, b;
            files(&a, &b);
            int gone = clear ? fcntl(a, F_DUPFD_CLOEXEC, 7) : open("/dev/null", O_RDONLY | O_CLOEXEC);
            CHECK(gone >= 0 && !flock(a, LOCK_EX));
            CHECK(!change(a, F_SETLK, F_RDLCK, 0, 10));
            CHECK(!change(a, F_OFD_SETLK, F_WRLCK, 10, 8));
            char left[16], right[16], close_fd[16];
            CHECK(snprintf(left, sizeof left, "%d", a) > 0);
            CHECK(snprintf(right, sizeof right, "%d", b) > 0);
            CHECK(snprintf(close_fd, sizeof close_fd, "%d", gone) > 0);
            execl(image, image, "--locks-after-exec", left, right, close_fd, clear ? "1" : "0", (char *)NULL);
            _exit(127);
        }
        reap(child);
        char buf[512];
        CHECK(!snapshot(buf, sizeof buf));
    }
    puts("locks lifetime passed");
    return 0;
}
