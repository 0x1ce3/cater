/* Linux wall clocks and clock-specific deadlines. Each probe owns its
 * descriptors and wait queues. Only time differences use the elapsed clock. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/rtc.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <sys/timerfd.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "clock line %d failed (%s), pid=%d errno=%d\n", \
                __LINE__, #expr, getpid(), errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, code) CHECK((expr) == -1 && errno == (code))

static int64_t nanos(struct timespec t) {
    CHECK(t.tv_sec >= 0 && t.tv_nsec >= 0 && t.tv_nsec < 1000000000L);
    return t.tv_sec * 1000000000LL + t.tv_nsec;
}

static int64_t now(clockid_t clock) {
    struct timespec t;
    CHECK(!clock_gettime(clock, &t));
    return nanos(t);
}

static struct timespec split(int64_t ns) {
    return (struct timespec){ ns / 1000000000LL, ns % 1000000000LL };
}

static long boot_seconds(void) {
    FILE *file = fopen("/proc/stat", "r");
    CHECK(file);
    char line[256];
    long start = -1;
    while (fgets(line, sizeof line, file))
        if (sscanf(line, "btime %ld", &start) == 1) break;
    CHECK(!fclose(file) && start >= 0);
    return start;
}

int test_wall_clock(void) {
    long boot = boot_seconds();
    struct timespec resolution;
    CHECK(!clock_getres(CLOCK_REALTIME, &resolution) && nanos(resolution) == 1000);
    CHECK(!clock_getres(CLOCK_REALTIME, NULL));
    FAILS(syscall(SYS_clock_gettime, CLOCK_REALTIME, 1), EFAULT);
    FAILS(syscall(SYS_gettimeofday, 1, 0), EFAULT);
    FAILS(syscall(SYS_gettimeofday, 0, 1), EFAULT);
    CHECK(!syscall(SYS_gettimeofday, 0, 0));
    for (int i = 0; i < 32; i++) {
        struct timeval tv;
        int zone[] = { -1, -1 };
        int64_t start = now(CLOCK_MONOTONIC);
        int64_t wall = now(CLOCK_REALTIME);
        CHECK(!syscall(SYS_gettimeofday, &tv, zone));
        int64_t finish = now(CLOCK_REALTIME);
        int64_t elapsed = now(CLOCK_BOOTTIME);
        CHECK(start <= elapsed && wall <= finish && wall % 1000 == 0);
        CHECK(boot * 1000000000LL + start <= wall);
        CHECK(finish < (boot + 1) * 1000000000LL + elapsed);
        CHECK(tv.tv_usec >= 0 && tv.tv_usec < 1000000 && !zone[0] && !zone[1]);
        int64_t sample = tv.tv_sec * 1000000000LL + 1000 * tv.tv_usec;
        CHECK(wall <= sample && sample <= finish);
        if (!boot) CHECK(start <= wall && finish <= elapsed);
    }
    time_t t;
    CHECK(time(&t) >= boot && t >= boot);
    struct tm tm;
    CHECK(gmtime_r(&t, &tm) && timegm(&tm) == t);
    puts("musl Unix time, boot epoch and elapsed clocks passed");
    return 0;
}

static void rtc_snapshot(int fd) {
    const time_t before = time(NULL);
    struct rtc_time record;
    CHECK(!ioctl(fd, RTC_RD_TIME, &record));
    const time_t after = time(NULL);
    struct tm tm = {
        .tm_sec = record.tm_sec, .tm_min = record.tm_min, .tm_hour = record.tm_hour,
        .tm_mday = record.tm_mday, .tm_mon = record.tm_mon, .tm_year = record.tm_year,
    };
    time_t device = timegm(&tm);
    CHECK(device >= before - 2 && device <= after + 2);
    CHECK(!record.tm_isdst && record.tm_wday == tm.tm_wday && record.tm_yday == tm.tm_yday + 1);
    CHECK(record.tm_year == tm.tm_year && record.tm_mon == tm.tm_mon && record.tm_mday == tm.tm_mday);
}

static void *sample_thread(void *ctx) {
    int fd = *(int *)ctx;
    for (int i = 0; i < 48; i++) rtc_snapshot(fd);
    return NULL;
}

int test_rtc(void) {
    int fd = open("/dev/rtc0", O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        CHECK(errno == ENOENT);
        FAILS(open("/dev/rtc", O_RDONLY), ENOENT);
    } else {
        int alias = open("/dev/rtc", O_RDONLY);
        struct stat st;
        CHECK(alias >= 0 && !fstat(alias, &st) && S_ISCHR(st.st_mode));
        CHECK((st.st_mode & 0777) == 0444);
        rtc_snapshot(alias);
        CHECK(!close(alias));
        CHECK(open("/dev/rtc", O_WRONLY) < 0 && (errno == EPERM || errno == EACCES));
        FAILS(syscall(SYS_ioctl, fd, RTC_RD_TIME, 1), EFAULT);
        struct rtc_time record;
        CHECK(!syscall(SYS_ioctl, fd, (long)(int)RTC_RD_TIME, &record));
        FAILS(ioctl(fd, RTC_SET_TIME, &record), ENOTTY);
        FAILS(ioctl(fd, RTC_ALM_READ, &record), ENOTTY);
        pthread_t workers[4];
        for (int i = 0; i < 4; i++) CHECK(!pthread_create(&workers[i], NULL, sample_thread, &fd));
        for (int i = 0; i < 4; i++) CHECK(!pthread_join(workers[i], NULL));
        CHECK(!close(fd));
    }
    puts("musl hardware clock presence, register reads and ioctl bounds passed");
    return 0;
}

int test_wall_wait(void) {
    enum { wait_bitset = 9, private = 128, realtime = 256 };
    int word = 7;
    for (int wall = 0; wall < 2; wall++) {
        const clockid_t id = wall ? CLOCK_REALTIME : CLOCK_MONOTONIC;
        const int op = wait_bitset | private | (wall ? realtime : 0);
        struct timespec start = split(now(id) + 9000000);
        struct timespec rem = { 9, 8 };
        CHECK(!clock_nanosleep(id, TIMER_ABSTIME, &start, &rem));
        CHECK(now(id) >= nanos(start) && rem.tv_sec == 9 && rem.tv_nsec == 8);
        CHECK(!clock_nanosleep(id, TIMER_ABSTIME, &start, NULL));
        start = split(now(id) + 9000000);
        FAILS(syscall(SYS_futex, &word, op, 7, &start, NULL, 1), ETIMEDOUT);
        CHECK(now(id) >= nanos(start));
        FAILS(syscall(SYS_futex, &word, op, 8, &start, NULL, 1), EAGAIN);
        FAILS(syscall(SYS_futex, &word, op, 7, &start, NULL, 0), EINVAL);
    }
    const int64_t start = now(CLOCK_MONOTONIC);
    struct timespec duration = {0, 7000000};
    CHECK(!clock_nanosleep(CLOCK_REALTIME, 0, &duration, NULL));
    CHECK(now(CLOCK_MONOTONIC) - start >= nanos(duration));
    pthread_cond_t cond = PTHREAD_COND_INITIALIZER;
    pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    CHECK(!pthread_mutex_lock(&lock));
    struct timespec deadline = split(now(CLOCK_REALTIME) + 10000000);
    CHECK(pthread_cond_timedwait(&cond, &lock, &deadline) == ETIMEDOUT);
    CHECK(now(CLOCK_REALTIME) >= nanos(deadline));
    CHECK(!pthread_mutex_unlock(&lock));
    CHECK(!pthread_mutex_destroy(&lock) && !pthread_cond_destroy(&cond));
    puts("musl real and monotonic sleeps, futex and condition deadlines passed");
    return 0;
}

static uint64_t read_ticks(int fd) {
    struct pollfd poller = { .fd = fd, .events = POLLIN };
    uint64_t ticks;
    CHECK(poll(&poller, 1, 3000) == 1 && poller.revents == POLLIN);
    CHECK(read(fd, &ticks, sizeof ticks) == sizeof ticks);
    return ticks;
}

int test_wall_timers(void) {
    struct itimerspec arm = {0}, current;
    int fd = timerfd_create(CLOCK_REALTIME, TFD_NONBLOCK);
    CHECK(fd >= 0);
    int copy = dup(fd);
    CHECK(copy >= 0);
    arm.it_value = split(now(CLOCK_REALTIME) + 18000000);
    CHECK(!timerfd_settime(fd, TFD_TIMER_ABSTIME, &arm, NULL));
    CHECK(!timerfd_gettime(copy, &current) && nanos(current.it_value) <= 18000000);
    CHECK(read_ticks(copy) == 1 && now(CLOCK_REALTIME) >= nanos(arm.it_value));
    /* A nonzero deadline before boot is due. Do not clamp away its phase. */
    arm.it_value = split(1);
    arm.it_interval = split(1000000000LL);
    int64_t before = now(CLOCK_REALTIME);
    CHECK(!timerfd_settime(copy, TFD_TIMER_ABSTIME, &arm, NULL));
    uint64_t ticks = read_ticks(fd);
    int64_t after = now(CLOCK_REALTIME);
    CHECK(ticks >= (uint64_t)((before - 1) / 1000000000LL + 1));
    CHECK(ticks <= (uint64_t)((after - 1) / 1000000000LL + 1));
    arm.it_interval = split(0);
    arm.it_value = split(8000000);
    before = now(CLOCK_MONOTONIC);
    CHECK(!timerfd_settime(copy, 0, &arm, &current) && current.it_interval.tv_sec == 1);
    CHECK(read_ticks(fd) == 1 && now(CLOCK_MONOTONIC) - before >= 8000000);
    CHECK(!close(copy) && !close(fd));

    const int sig = SIGUSR1;
    sigset_t mask, prior;
    CHECK(!sigemptyset(&mask) && !sigaddset(&mask, sig) && !sigprocmask(SIG_BLOCK, &mask, &prior));
    struct sigevent event = { .sigev_notify = SIGEV_SIGNAL, .sigev_signo = sig, .sigev_value.sival_int = 79 };
    timer_t timer;
    CHECK(!timer_create(CLOCK_REALTIME, &event, &timer));
    for (int i = 0; i < 2; i++) {
        arm.it_value = split(i ? 1 : now(CLOCK_REALTIME) + 19000000);
        CHECK(!timer_settime(timer, TIMER_ABSTIME, &arm, NULL));
        CHECK(!timer_gettime(timer, &current) && nanos(current.it_value) <= 19000000);
        struct timespec limit = {3, 0};
        siginfo_t info;
        CHECK(sigtimedwait(&mask, &info, &limit) == sig && info.si_code == SI_TIMER);
        CHECK(info.si_value.sival_int == 79 && now(CLOCK_REALTIME) >= nanos(arm.it_value));
    }
    CHECK(!timer_delete(timer) && !sigprocmask(SIG_SETMASK, &prior, NULL));
    puts("musl absolute timerfd, pre-boot overruns and POSIX timers passed");
    return 0;
}
