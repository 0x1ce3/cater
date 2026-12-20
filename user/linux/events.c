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
