/* Linux event descriptor probes shared by the two musl executables.
 * All created files, workers and timers belong to this probe. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/timerfd.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "events line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        _exit(1); \
    } \
} while (0)

static void ready(int fd, short mask, short expected, int timeout) {
    struct pollfd p = { .fd = fd, .events = mask };
    CHECK(poll(&p, 1, timeout) == !!expected && p.revents == expected);
}

static void wait_ok(pid_t pid) {
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
}

static void delay(long ms) {
    const struct timespec ts = { .tv_sec = ms / 1000, .tv_nsec = (ms % 1000) * 1000000 };
    CHECK(!nanosleep(&ts, NULL));
}

static void counter_io(void) {
    CHECK(eventfd(0, O_APPEND) == -1 && errno == EINVAL);
    int fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    CHECK(fd >= 0 && fcntl(fd, F_GETFD) == FD_CLOEXEC);
    CHECK((fcntl(fd, F_GETFL) & (O_NONBLOCK | O_ACCMODE)) == (O_NONBLOCK | O_RDWR));
    struct stat st;
    CHECK(!fstat(fd, &st) && (st.st_mode & 0777) == 0600 && st.st_size == 0);
    CHECK(lseek(fd, 0, SEEK_SET) < 0 && errno == ESPIPE);
    int alias = dup(fd);
    CHECK(alias >= 0 && !fcntl(alias, F_GETFD));
    ready(fd, POLLIN | POLLOUT, POLLOUT, 0);
    eventfd_t value;
    CHECK(eventfd_read(alias, &value) < 0 && errno == EAGAIN);
    CHECK(!eventfd_write(fd, 0));
    CHECK(read(fd, &value, 7) < 0 && errno == EINVAL);
    CHECK(write(fd, &value, 1) < 0 && errno == EINVAL);
    CHECK(!eventfd_write(fd, UINT64_MAX - 1));
    ready(alias, POLLIN | POLLOUT, POLLIN, 0);
    CHECK(eventfd_write(alias, 1) == -1 && errno == EAGAIN);
    CHECK(eventfd_write(fd, UINT64_MAX) == -1 && errno == EINVAL);
    CHECK(syscall(SYS_read, fd, 1, 8) < 0 && errno == EFAULT);
    CHECK(!eventfd_read(alias, &value) && value == UINT64_MAX - 1);
    ready(fd, POLLOUT, POLLOUT, 0);
    CHECK(!eventfd_write(fd, 9) && !eventfd_write(alias, 16));
    CHECK(!close(fd) && !eventfd_read(alias, &value) && value == 25);
    value = 0x8100001122334455ULL;
    struct iovec parts[] = {{&value, 3}, {(char *)&value + 3, 5}};
    CHECK(writev(alias, parts, 2) == 8);
    value = 0;
    parts[1].iov_base = (void *)1;
    CHECK(readv(alias, parts, 2) < 0 && errno == EFAULT);
    parts[1].iov_base = (char *)&value + 3;
    CHECK(readv(alias, parts, 2) == 8 && value == 0x8100001122334455ULL);
    CHECK(!close(alias));

    fd = eventfd(3, EFD_SEMAPHORE | EFD_NONBLOCK);
    CHECK(fd >= 0);
    for (int i = 0; i < 3; ++i) CHECK(!eventfd_read(fd, &value) && value == 1);
    CHECK(eventfd_read(fd, &value) < 0 && errno == EAGAIN);
    CHECK(!close(fd));
}

static void counter_waits(void) {
    int fd = eventfd(0, 0), ack = eventfd(0, EFD_CLOEXEC);
    CHECK(fd >= 0 && ack >= 0);
    CHECK(!eventfd_write(fd, UINT64_MAX - 1));
    pid_t pid = fork();
    CHECK(pid >= 0);
    eventfd_t value;
    if (!pid) {
        CHECK(!eventfd_write(ack, 1));
        CHECK(!eventfd_write(fd, 123456));
        CHECK(!eventfd_write(ack, 2));
        _exit(0);
    }
    CHECK(!eventfd_read(ack, &value) && value == 1);
    delay(15);
    ready(ack, POLLIN, 0, 0);
    CHECK(!eventfd_read(fd, &value) && value == UINT64_MAX - 1);
    ready(ack, POLLIN, POLLIN, 2000);
    CHECK(!eventfd_read(ack, &value) && value == 2);
    CHECK(!eventfd_read(fd, &value) && value == 123456);
    wait_ok(pid);
    CHECK(!close(fd) && !close(ack));
}

int test_eventfd(void) {
    counter_io();
    counter_waits();
    puts("musl eventfd passed");
    return 0;
}

static void arm(int fd, long ns, long interval) {
    const struct itimerspec spec = {{0, interval}, {0, ns}};
    CHECK(!timerfd_settime(fd, 0, &spec, NULL));
}

static void timer_errors(void) {
    CHECK(timerfd_create(CLOCK_PROCESS_CPUTIME_ID, 0) < 0 && errno == EINVAL);
    CHECK(timerfd_create(CLOCK_MONOTONIC, O_APPEND) < 0 && errno == EINVAL);
    int t = timerfd_create(CLOCK_MONOTONIC, TFD_NONBLOCK | TFD_CLOEXEC);
    CHECK(t >= 0 && fcntl(t, F_GETFD) == FD_CLOEXEC);
    CHECK(fcntl(t, F_GETFL) & O_NONBLOCK);
    struct itimerspec spec = {0};
    CHECK(!timerfd_gettime(t, &spec) && !spec.it_value.tv_sec && !spec.it_value.tv_nsec);
    CHECK(timerfd_settime(t, 8, &spec, NULL) < 0 && errno == EINVAL);
    spec.it_interval.tv_nsec = 1000000000;
    CHECK(timerfd_settime(t, 0, &spec, NULL) < 0 && errno == EINVAL);
    spec.it_interval.tv_nsec = 0;
    spec.it_value.tv_sec = -1;
    CHECK(timerfd_settime(t, 0, &spec, NULL) < 0 && errno == EINVAL);
    CHECK(syscall(SYS_timerfd_settime, t, 0, 1, 0) == -1 && errno == EFAULT);
    CHECK(syscall(SYS_timerfd_gettime, t, 1) == -1 && errno == EFAULT);
    CHECK(timerfd_gettime(-1, &spec) < 0 && errno == EBADF);
    int wrong = eventfd(1, 0);
    CHECK(wrong >= 0 && timerfd_gettime(wrong, &spec) < 0 && errno == EINVAL);
    CHECK(!close(wrong));
    uint64_t n = 1;
    CHECK(write(t, &n, sizeof n) < 0 && errno == EINVAL);
    CHECK(read(t, &n, 7) < 0 && errno == EINVAL);
    CHECK(read(t, &n, sizeof n) == -1 && errno == EAGAIN);
    ready(t, POLLIN | POLLOUT, 0, 5);
    CHECK(!close(t));
}

static void timers(void) {
    uint64_t n;
    const int clocks[] = { CLOCK_MONOTONIC, CLOCK_REALTIME, CLOCK_BOOTTIME };
    for (size_t i = 0; i < sizeof clocks / sizeof *clocks; ++i) {
        int t = timerfd_create(clocks[i], 0);
        CHECK(t >= 0);
        struct timespec before, after;
        CHECK(!clock_gettime(clocks[i], &before));
        arm(t, 13000000, 0);
        CHECK(read(t, &n, sizeof n) == 8 && n == 1);
        CHECK(!clock_gettime(clocks[i], &after));
        CHECK((after.tv_sec - before.tv_sec) * 1000000000LL + after.tv_nsec - before.tv_nsec >= 13000000);
        ready(t, POLLIN, 0, 0);
        const struct itimerspec past = { .it_value = {0, 1} };
        CHECK(!timerfd_settime(t, TFD_TIMER_ABSTIME, &past, NULL));
        ready(t, POLLIN, POLLIN, 0);
        CHECK(syscall(SYS_read, t, 1, 8) == -1 && errno == EFAULT);
        CHECK(read(t, &n, 8) == 8 && n == 1);
        CHECK(!close(t));
    }
    int t = timerfd_create(CLOCK_MONOTONIC, TFD_NONBLOCK);
    int copy = dup(t);
    CHECK(t >= 0 && copy >= 0);
    arm(t, 5000000, 5000000);
    delay(45);
    struct itimerspec current, old;
    CHECK(!timerfd_gettime(t, &current));
    CHECK(current.it_interval.tv_nsec == 5000000 && current.it_value.tv_nsec <= 5000000);
    CHECK(read(copy, &n, 8) == 8 && n >= 9);
    struct itimerspec zero = {0};
    CHECK(!timerfd_settime(copy, 0, &zero, &old));
    CHECK(old.it_interval.tv_nsec == 5000000);
    ready(t, POLLIN, 0, 10);
    CHECK(!close(t) && !close(copy));
}

static void rearm_wait(void) {
    int t = timerfd_create(CLOCK_MONOTONIC, 0);
    CHECK(t >= 0);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        delay(15);
        arm(t, 20000000, 0);
        _exit(0);
    }
    ready(t, POLLIN, POLLIN, 2000);
    uint64_t n;
    CHECK(read(t, &n, 8) == 8 && n == 1);
    wait_ok(pid);
    CHECK(!close(t));
}

int test_timerfd(void) {
    timer_errors();
    timers();
    rearm_wait();
    puts("musl timerfd passed");
    return 0;
}

#if defined(__x86_64__)
_Static_assert(sizeof(struct epoll_event) == 12, "Linux epoll layout");
#else
_Static_assert(sizeof(struct epoll_event) == 16, "Linux epoll layout");
#endif

static void watch(int set, int op, int fd, uint32_t events, uint64_t data) {
    struct epoll_event e = { .events = events, .data.u64 = data };
    CHECK(!epoll_ctl(set, op, fd, &e));
}

static void only(int set, int ms, uint32_t events, uint64_t data) {
    struct epoll_event e[2];
    int n = epoll_wait(set, e, 2, ms);
    CHECK(n == !!events);
    if (n) CHECK(e[0].events == events && e[0].data.u64 == data);
}

static void epoll_errors(void) {
    struct epoll_event e = { .events = EPOLLIN };
    CHECK(epoll_create1(O_NONBLOCK) < 0 && errno == EINVAL);
    int set = epoll_create1(EPOLL_CLOEXEC);
    CHECK(set >= 0 && fcntl(set, F_GETFD) == FD_CLOEXEC);
    int fd = eventfd(0, EFD_NONBLOCK), plain = open("/etc/motd", O_RDONLY);
    CHECK(fd >= 0 && plain >= 0);
    CHECK(epoll_ctl(set, EPOLL_CTL_ADD, plain, &e) < 0 && errno == EPERM);
    CHECK(epoll_ctl(set, EPOLL_CTL_ADD, set, &e) < 0 && errno == EINVAL);
    CHECK(epoll_ctl(set, 45, fd, &e) < 0 && errno == EINVAL);
    CHECK(epoll_ctl(set, EPOLL_CTL_ADD, -1, &e) < 0 && errno == EBADF);
    CHECK(epoll_ctl(fd, EPOLL_CTL_ADD, set, &e) < 0 && errno == EINVAL);
    CHECK(epoll_ctl(set, EPOLL_CTL_MOD, fd, &e) < 0 && errno == ENOENT);
    CHECK(epoll_ctl(set, EPOLL_CTL_DEL, fd, NULL) < 0 && errno == ENOENT);
    CHECK(syscall(SYS_epoll_ctl, set, EPOLL_CTL_ADD, fd, 1) < 0 && errno == EFAULT);
    CHECK(epoll_wait(set, &e, 0, 0) < 0 && errno == EINVAL);
    CHECK(epoll_wait(fd, &e, 1, 0) < 0 && errno == EINVAL);
    CHECK(epoll_wait(-1, &e, 1, 0) < 0 && errno == EBADF);
    CHECK(read(set, &e, sizeof e) < 0 && errno == EINVAL);
    CHECK(write(set, &e, sizeof e) < 0 && errno == EINVAL);
    CHECK(syscall(SYS_epoll_pwait, set, &e, 1, 0, &e, 4) < 0 && errno == EINVAL);
    CHECK(syscall(SYS_epoll_pwait, set, &e, 1, 0, 1, 8) < 0 && errno == EFAULT);
    struct timespec ts = { .tv_nsec = 1000000000 };
    CHECK(syscall(SYS_epoll_pwait2, set, &e, 1, &ts, 0, 8) < 0 && errno == EINVAL);
    ts.tv_nsec = 6000000;
    struct timespec start, end;
    CHECK(!clock_gettime(CLOCK_MONOTONIC, &start));
    CHECK(!syscall(SYS_epoll_pwait2, set, &e, 1, &ts, 0, 8));
    CHECK(!clock_gettime(CLOCK_MONOTONIC, &end));
    CHECK((end.tv_sec - start.tv_sec) * 1000000000LL + end.tv_nsec - start.tv_nsec >= ts.tv_nsec);
    CHECK(!close(fd) && !close(plain) && !close(set));
}

static void epoll_delivery(void) {
    const uint64_t tag = 0xabcde01234567890ULL;
    int set = epoll_create(1), fd = eventfd(2, EFD_SEMAPHORE | EFD_NONBLOCK);
    CHECK(set >= 0 && fd >= 0);
    watch(set, EPOLL_CTL_ADD, fd, EPOLLIN | EPOLLONESHOT, tag);
    struct epoll_event e = { .events = EPOLLIN };
    CHECK(epoll_ctl(set, EPOLL_CTL_ADD, fd, &e) < 0 && errno == EEXIST);
    ready(set, POLLIN | POLLOUT, POLLIN, 0);
    CHECK(syscall(SYS_epoll_pwait, set, 1, 1, 0, 0, 8) < 0 && errno == EFAULT);
    ready(set, POLLIN, POLLIN, 0);
    only(set, 0, EPOLLIN, tag);
    ready(set, POLLIN, 0, 0);
    only(set, 0, 0, 0);
    watch(set, EPOLL_CTL_MOD, fd, EPOLLIN | EPOLLET, tag + 1);
    only(set, 0, EPOLLIN, tag + 1);
    eventfd_t n;
    CHECK(!eventfd_read(fd, &n) && n == 1);
    only(set, 5, 0, 0);
    CHECK(!eventfd_read(fd, &n) && n == 1);
    CHECK(!eventfd_write(fd, 7));
    only(set, 0, EPOLLIN, tag + 1);
    only(set, 0, 0, 0);
    CHECK(!eventfd_write(fd, 1));
    only(set, 0, EPOLLIN, tag + 1);
    CHECK(!syscall(SYS_epoll_ctl, set, EPOLL_CTL_DEL, fd, 1));
    only(set, 0, 0, 0);
    CHECK(!close(fd) && !close(set));
}

static void epoll_reuse(void) {
    int set = epoll_create1(0), fd = eventfd(1, 0), alias = dup(fd);
    CHECK(set >= 0 && fd >= 0 && alias >= 0);
    watch(set, EPOLL_CTL_ADD, fd, EPOLLIN, 0);
    watch(set, EPOLL_CTL_ADD, alias, EPOLLIN, 1);
    CHECK(!close(fd));
    int replacement = eventfd(5, 0);
    CHECK(replacement == fd);
    CHECK(epoll_ctl(set, EPOLL_CTL_DEL, replacement, NULL) < 0 && errno == ENOENT);
    watch(set, EPOLL_CTL_ADD, replacement, EPOLLIN, 2);
    struct epoll_event e[4];
    int seen = 0;
    for (int i = 0; i < 3; ++i) {
        CHECK(epoll_wait(set, e, 1, 0) == 1 && e[0].data.u64 < 3);
        seen |= 1 << e[0].data.u64;
    }
    CHECK(seen == 7);
    CHECK(epoll_wait(set, e, 4, 0) == 3);
    CHECK(!close(alias));
    only(set, 0, EPOLLIN, 2);
    CHECK(!close(replacement));
    only(set, 0, 0, 0);
    int p[2];
    CHECK(!pipe(p));
    watch(set, EPOLL_CTL_ADD, p[1], EPOLLOUT, 4);
    only(set, 0, EPOLLOUT, 4);
    CHECK(!close(p[0]));
    only(set, 0, EPOLLERR, 4);
    CHECK(!close(p[1]) && !close(set));
}

static void epoll_streams(void) {
    int set = epoll_create1(0), p[2], s[2];
    CHECK(set >= 0 && !pipe(p) && !socketpair(AF_UNIX, SOCK_STREAM, 0, s));
    watch(set, EPOLL_CTL_ADD, p[0], EPOLLIN | EPOLLET, 10);
    watch(set, EPOLL_CTL_ADD, s[0], EPOLLIN | EPOLLET | EPOLLRDHUP, 11);
    only(set, 0, 0, 0);
    CHECK(write(p[1], "ab", 2) == 2 && write(s[1], "cd", 2) == 2);
    struct epoll_event e[2];
    CHECK(epoll_wait(set, e, 2, 0) == 2);
    CHECK(e[0].events == EPOLLIN && e[1].events == EPOLLIN && e[0].data.u64 + e[1].data.u64 == 21);
    char ch;
    CHECK(read(p[0], &ch, 1) == 1 && ch == 'a');
    CHECK(recv(s[0], &ch, 1, MSG_PEEK) == 1 && ch == 'c');
    CHECK(read(s[0], &ch, 1) == 1 && ch == 'c');
    only(set, 5, 0, 0);
    CHECK(read(p[0], &ch, 1) == 1 && ch == 'b');
    CHECK(read(s[0], &ch, 1) == 1 && ch == 'd');
    CHECK(write(p[1], "e", 1) == 1);
    only(set, 0, EPOLLIN, 10);
    CHECK(read(p[0], &ch, 1) == 1 && ch == 'e');
    CHECK(!close(p[1]));
    only(set, 0, EPOLLHUP, 10);
    CHECK(write(s[1], "f", 1) == 1);
    only(set, 0, EPOLLIN, 11);
    CHECK(read(s[0], &ch, 1) == 1 && ch == 'f');
    CHECK(!shutdown(s[1], SHUT_WR));
    only(set, 0, EPOLLIN | EPOLLRDHUP, 11);
    CHECK(!close(s[0]) && !close(s[1]) && !close(p[0]) && !close(set));
}

static void epoll_capacity(void) {
    int set = epoll_create1(0), alias[32];
    CHECK(set >= 0);
    for (int i = 0; i < 32; ++i) {
        int fd = eventfd(1, 0);
        alias[i] = dup(fd);
        CHECK(fd >= 0 && alias[i] >= 0);
        watch(set, EPOLL_CTL_ADD, fd, EPOLLIN, i * 2);
        watch(set, EPOLL_CTL_ADD, alias[i], EPOLLIN, i * 2 + 1);
        CHECK(!close(fd));
    }
    int extra = eventfd(1, 0);
    struct epoll_event e[64] = {{ .events = EPOLLIN }};
    CHECK(extra >= 0 && epoll_ctl(set, EPOLL_CTL_ADD, extra, e) < 0 && errno == ENOSPC);
    CHECK(epoll_wait(set, e, 64, 0) == 64);
    uint64_t seen = 0;
    for (int i = 0; i < 64; ++i) {
        CHECK(e[i].events == EPOLLIN && e[i].data.u64 < 64);
        seen |= 1ULL << e[i].data.u64;
    }
    CHECK(seen == UINT64_MAX);
    for (int i = 0; i < 32; ++i) CHECK(!close(alias[i]));
    watch(set, EPOLL_CTL_ADD, extra, EPOLLIN, 65);
    only(set, 0, EPOLLIN, 65);
    CHECK(!close(extra) && !close(set));
}

int test_epoll(void) {
    epoll_errors();
    epoll_delivery();
    epoll_reuse();
    epoll_capacity();
    epoll_streams();
    puts("musl epoll passed");
    return 0;
}

static void epoll_nested(void) {
    int outer = epoll_create1(0), inner = epoll_create1(0), child = epoll_create1(0);
    int t = timerfd_create(CLOCK_MONOTONIC, TFD_NONBLOCK);
    CHECK(outer >= 0 && inner >= 0 && child >= 0 && t >= 0);
    watch(inner, EPOLL_CTL_ADD, t, EPOLLIN | EPOLLET, 12);
    watch(outer, EPOLL_CTL_ADD, inner, EPOLLIN, 13);
    struct epoll_event e = { .events = EPOLLIN };
    CHECK(epoll_ctl(inner, EPOLL_CTL_ADD, outer, &e) < 0 && errno == ELOOP);
    CHECK(epoll_ctl(inner, EPOLL_CTL_ADD, child, &e) < 0 && errno == ELOOP);
    CHECK(epoll_ctl(child, EPOLL_CTL_ADD, outer, &e) < 0 && errno == ELOOP);
    only(outer, 0, 0, 0);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        delay(12);
        arm(t, 12000000, 0);
        _exit(0);
    }
    ready(outer, POLLIN, POLLIN, 2000);
    only(outer, 0, EPOLLIN, 13);
    only(inner, 0, EPOLLIN, 12);
    only(outer, 0, 0, 0);
    uint64_t ticks;
    CHECK(read(t, &ticks, 8) == 8 && ticks == 1);
    wait_ok(pid);
    arm(t, 12000000, 12000000);
    const struct timespec timeout = { .tv_sec = 2 };
    for (int i = 0; i < 3; ++i) {
        CHECK(syscall(SYS_epoll_pwait2, outer, &e, 1, &timeout, 0, 8) == 1);
        CHECK(e.events == EPOLLIN && e.data.u64 == 13);
        only(inner, 0, EPOLLIN, 12);
        CHECK(read(t, &ticks, 8) == 8 && ticks >= 1);
    }
    CHECK(!close(inner) && !close(t));
    only(outer, 0, 0, 0);
    watch(child, EPOLL_CTL_ADD, outer, EPOLLIN, 14);
    CHECK(!close(child) && !close(outer));
}

static void epoll_wakeup(void) {
    int set = epoll_create1(0), fd = eventfd(0, EFD_NONBLOCK);
    CHECK(set >= 0 && fd >= 0);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        delay(10);
        watch(set, EPOLL_CTL_ADD, fd, EPOLLIN | EPOLLONESHOT, 3);
        delay(10);
        CHECK(!eventfd_write(fd, 88));
        _exit(0);
    }
    only(set, 2000, EPOLLIN, 3);
    wait_ok(pid);
    only(set, 0, 0, 0);
    eventfd_t n;
    CHECK(!eventfd_read(fd, &n) && n == 88);
    int p[2];
    CHECK(!pipe(p));
    watch(set, EPOLL_CTL_ADD, p[0], EPOLLIN, 4);
    pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        delay(10);
        CHECK(write(p[1], "A", 1) == 1);
        _exit(0);
    }
    ready(set, POLLIN, POLLIN, 2000);
    only(set, 0, EPOLLIN, 4);
    wait_ok(pid);
    CHECK(!close(p[0]) && !close(p[1]) && !close(fd) && !close(set));
}

static volatile sig_atomic_t caught;

static void handle_signal(int sig) {
    caught = sig;
}

static void epoll_signal(void) {
    int set = epoll_create1(0);
    CHECK(set >= 0);
    sigset_t block, old, current;
    sigemptyset(&block);
    sigaddset(&block, SIGUSR1);
    struct sigaction sa = { .sa_handler = handle_signal }, saved;
    CHECK(!sigaction(SIGUSR1, &sa, &saved));
    CHECK(!sigprocmask(SIG_BLOCK, &block, &old));
    CHECK(!kill(getpid(), SIGUSR1));
    CHECK(!caught);
    struct epoll_event e;
    CHECK(epoll_pwait(set, &e, 1, 1000, &old) == -1 && errno == EINTR);
    CHECK(caught == SIGUSR1);
    CHECK(!sigprocmask(SIG_SETMASK, NULL, &current) && sigismember(&current, SIGUSR1) == 1);
    CHECK(!sigprocmask(SIG_SETMASK, &old, NULL) && !sigaction(SIGUSR1, &saved, NULL));
    CHECK(!close(set));
}

struct wait_arg {
    int set;
    pthread_barrier_t *barrier;
    uint64_t data;
};

static void *one_waiter(void *opaque) {
    struct wait_arg *w = opaque;
    pthread_barrier_wait(w->barrier);
    struct epoll_event e;
    CHECK(epoll_wait(w->set, &e, 1, 2000) == 1 && e.events == EPOLLIN);
    w->data = e.data.u64;
    return NULL;
}

static void epoll_compete(void) {
    enum { total = 4 };
    int set = epoll_create1(0), fds[total];
    CHECK(set >= 0);
    pthread_barrier_t barrier;
    CHECK(!pthread_barrier_init(&barrier, NULL, total + 1));
    struct wait_arg args[total];
    pthread_t threads[total];
    for (int i = 0; i < total; ++i) {
        fds[i] = eventfd(0, EFD_NONBLOCK);
        CHECK(fds[i] >= 0);
        watch(set, EPOLL_CTL_ADD, fds[i], EPOLLIN | EPOLLONESHOT, i);
        args[i] = (struct wait_arg){ .set = set, .barrier = &barrier };
        CHECK(!pthread_create(&threads[i], NULL, one_waiter, &args[i]));
    }
    pthread_barrier_wait(&barrier);
    delay(10);
    for (int i = 0; i < total; ++i) CHECK(!eventfd_write(fds[i], 1));
    int seen = 0;
    for (int i = 0; i < total; ++i) {
        CHECK(!pthread_join(threads[i], NULL));
        CHECK(args[i].data < total);
        seen |= 1 << args[i].data;
    }
    CHECK(seen == (1 << total) - 1);
    only(set, 0, 0, 0);
    for (int i = 0; i < total; ++i) CHECK(!close(fds[i]));
    CHECK(!pthread_barrier_destroy(&barrier) && !close(set));
}

int test_epoll_wait(void) {
    epoll_nested();
    epoll_wakeup();
    epoll_signal();
    epoll_compete();
    puts("musl epoll wait passed");
    return 0;
}

static void select_sets(void) {
    const int counter = eventfd(3, EFD_NONBLOCK), hi = fcntl(counter, F_DUPFD_CLOEXEC, 63);
    CHECK(counter >= 0 && hi == 63);
    fd_set reads, writes, except;
    FD_ZERO(&reads);
    FD_SET(counter, &reads);
    FD_SET(hi, &reads);
    writes = except = reads;
    struct timespec ts = { .tv_sec = 2 };
    CHECK(pselect(FD_SETSIZE, &reads, &writes, &except, &ts, NULL) == 4);
    CHECK(ts.tv_sec == 2 && ts.tv_nsec == 0);
    CHECK(FD_ISSET(hi, &reads) && FD_ISSET(hi, &writes) && !FD_ISSET(hi, &except));
    CHECK(FD_ISSET(counter, &reads) && FD_ISSET(counter, &writes) && !FD_ISSET(counter, &except));
    struct timeval zero = {0};
    CHECK(select(counter + 1, &reads, &writes, NULL, &zero) == 2);
    CHECK(FD_ISSET(counter, &reads) && !FD_ISSET(hi, &reads));
    eventfd_t value;
    CHECK(!eventfd_read(hi, &value) && value == 3);
    CHECK(!select(counter + 1, &reads, NULL, NULL, &zero));
    CHECK(!FD_ISSET(counter, &reads));
    CHECK(!close(hi));
    FD_SET(hi, &reads);
    CHECK(pselect(hi + 1, &reads, NULL, NULL, &ts, NULL) < 0 && errno == EBADF);
    CHECK(FD_ISSET(hi, &reads));
    FD_ZERO(&reads);
    FD_SET(65, &reads);
    CHECK(pselect(66, &reads, NULL, NULL, &ts, NULL) < 0 && errno == EBADF);
    CHECK(!close(counter));

    int pipefd[2];
    CHECK(!pipe(pipefd));
    CHECK(!close(pipefd[1]));
    FD_ZERO(&reads);
    FD_SET(pipefd[0], &reads);
    writes = except = reads;
    CHECK(pselect(pipefd[0] + 1, &reads, &writes, &except, &ts, NULL) == 1);
    CHECK(FD_ISSET(pipefd[0], &reads) && !FD_ISSET(pipefd[0], &except) && !FD_ISSET(pipefd[0], &writes));
    CHECK(!close(pipefd[0]));
    CHECK(!pipe(pipefd));
    CHECK(!close(pipefd[0]));
    FD_ZERO(&writes);
    FD_SET(pipefd[1], &writes);
    reads = except = writes;
    CHECK(pselect(pipefd[1] + 1, &reads, &writes, &except, &ts, NULL) == 2);
    CHECK(FD_ISSET(pipefd[1], &reads) && FD_ISSET(pipefd[1], &writes) && !FD_ISSET(pipefd[1], &except));
    CHECK(!close(pipefd[1]));
}

static void select_timer(void) {
    int fd = timerfd_create(CLOCK_MONOTONIC, TFD_NONBLOCK);
    CHECK(fd >= 0);
    arm(fd, 13000000, 0);
    fd_set set;
    FD_ZERO(&set);
    FD_SET(fd, &set);
    struct timespec wait = { .tv_sec = 2 };
    CHECK(syscall(SYS_pselect6, fd + 1, &set, 0, 0, &wait, 0) == 1);
    CHECK(FD_ISSET(fd, &set) && wait.tv_sec < 2 && wait.tv_nsec >= 0);
    uint64_t ticks;
    CHECK(read(fd, &ticks, 8) == 8 && ticks == 1);
    CHECK(!close(fd));
    wait = (struct timespec){ .tv_nsec = 1000000 };
    CHECK(syscall(SYS_pselect6, 0, 1, 1, 1, &wait, 0) == 0 && !wait.tv_sec && !wait.tv_nsec);
    wait.tv_nsec = 1000000000;
    CHECK(syscall(SYS_pselect6, 0, 0, 0, 0, &wait, 0) < 0 && errno == EINVAL);
    CHECK(syscall(SYS_pselect6, -1, 0, 0, 0, 0, 0) < 0 && errno == EINVAL);
    CHECK(syscall(SYS_pselect6, 1, 1, 0, 0, 0, 0) < 0 && errno == EFAULT);
    CHECK(syscall(SYS_pselect6, 0, 0, 0, 0, 1, 0) < 0 && errno == EFAULT);
    CHECK(syscall(SYS_pselect6, 0, 0, 0, 0, 0, 1) < 0 && errno == EFAULT);
    long mask[2] = {1, 4};
    CHECK(syscall(SYS_pselect6, 0, 0, 0, 0, 0, mask) < 0 && errno == EINVAL);
    mask[1] = 8;
    CHECK(syscall(SYS_pselect6, 0, 0, 0, 0, 0, mask) < 0 && errno == EFAULT);
}

static void select_signal(void) {
    sigset_t mask, old, current;
    sigemptyset(&mask);
    sigaddset(&mask, SIGUSR1);
    struct sigaction sa = { .sa_handler = handle_signal }, saved;
    CHECK(!sigaction(SIGUSR1, &sa, &saved));
    CHECK(!sigprocmask(SIG_BLOCK, &mask, &old));
    const struct timespec zero = {0}, second = { .tv_sec = 1 };
    CHECK(pselect(0, NULL, NULL, NULL, &zero, &old) == 0);
    CHECK(!sigprocmask(SIG_SETMASK, NULL, &current) && sigismember(&current, SIGUSR1) == 1);
    fd_set bad;
    FD_ZERO(&bad);
    FD_SET(63, &bad);
    CHECK(pselect(64, &bad, NULL, NULL, &second, &old) < 0 && errno == EBADF);
    CHECK(!sigprocmask(SIG_SETMASK, NULL, &current) && sigismember(&current, SIGUSR1) == 1);
    caught = 0;
    CHECK(!kill(getpid(), SIGUSR1) && !caught);
    CHECK(pselect(0, NULL, NULL, NULL, &second, &old) == -1 && errno == EINTR);
    CHECK(caught == SIGUSR1);
    CHECK(!sigprocmask(SIG_SETMASK, NULL, &current) && sigismember(&current, SIGUSR1) == 1);
    CHECK(!sigprocmask(SIG_SETMASK, &old, NULL) && !sigaction(SIGUSR1, &saved, NULL));
}

int test_pselect(void) {
    select_sets();
    select_timer();
    select_signal();
    puts("musl pselect passed");
    return 0;
}
