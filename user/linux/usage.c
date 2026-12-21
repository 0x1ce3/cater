/* CPU time and resource usage checks for both musl runtimes. Sample
 * worker clocks at barriers to keep their thread IDs alive during reads. */
#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/signalfd.h>
#include <sys/syscall.h>
#include <sys/times.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "usage line %d failed (%s), pid=%d errno=%d\n", \
                __LINE__, #expr, getpid(), errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, error) CHECK((expr) == -1 && errno == (error))

static long micros(struct timeval tv) {
    CHECK(tv.tv_sec >= 0 && tv.tv_usec >= 0 && tv.tv_usec < 1000000);
    return tv.tv_sec * 1000000 + tv.tv_usec;
}

static long sample(clockid_t id) {
    struct timespec ts;
    CHECK(!clock_gettime(id, &ts));
    CHECK(ts.tv_sec >= 0 && ts.tv_nsec >= 0 && ts.tv_nsec < 1000000000);
    return ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}

static long cpu(const struct rusage *r) {
    return micros(r->ru_utime) + micros(r->ru_stime);
}

static void burn(long duration) {
    // A virtual thread clock excludes syscall overhead and preemption.
    const clockid_t user = -3;
    const long target = sample(user) + duration;
    const long limit = sample(CLOCK_MONOTONIC) + 5000000;
    volatile unsigned value = 1;
    do {
        for (int i = 0; i < 10000; i++) value = value * 1664525u + 1013904223u;
        CHECK(sample(CLOCK_MONOTONIC) < limit);
    } while (sample(user) < target);
}

struct worker_clock {
    pthread_barrier_t *ready;
    struct rusage r;
    clockid_t id;
};

static void *measure(void *arg) {
    struct worker_clock *worker = arg;
    CHECK(!pthread_getcpuclockid(pthread_self(), &worker->id));
    pthread_barrier_wait(worker->ready);
    burn(12000);
    CHECK(!getrusage(RUSAGE_THREAD, &worker->r));
    CHECK(micros(worker->r.ru_utime) >= 12000);
    CHECK(sample(worker->id) >= cpu(&worker->r));
    pthread_barrier_wait(worker->ready);
    pthread_barrier_wait(worker->ready);
    return NULL;
}

static void check_threads(clockid_t process) {
    enum { count = 4 };
    pthread_t threads[count];
    struct worker_clock workers[count];
    pthread_barrier_t ready;
    CHECK(!pthread_barrier_init(&ready, NULL, count + 1));
    for (int i = 0; i < count; i++) {
        workers[i].ready = &ready;
        CHECK(!pthread_create(threads + i, NULL, measure, workers + i));
    }
    pthread_barrier_wait(&ready);
    pthread_barrier_wait(&ready);
    long total = sample(CLOCK_THREAD_CPUTIME_ID);
    for (int i = 0; i < count; i++) {
        clockid_t id;
        CHECK(!pthread_getcpuclockid(threads[i], &id) && id == workers[i].id);
        for (int j = 0; j < i; j++) CHECK(id != workers[j].id);
        const long used = sample(id);
        CHECK(used >= cpu(&workers[i].r));
        total += used;
    }
    const long live = sample(process);
    CHECK(live >= total);
    pthread_barrier_wait(&ready);
    for (int i = 0; i < count; i++) CHECK(!pthread_join(threads[i], NULL));
    CHECK(!pthread_barrier_destroy(&ready));
    struct rusage exited;
    CHECK(!getrusage(RUSAGE_SELF, &exited));
    CHECK(cpu(&exited) >= live && sample(process) >= cpu(&exited));
    // clear_child_tid wakes joiners just before the task leaves its list.
    // No assumption about the exact timing of a just-retired TID is needed.
    for (int i = 0; i < count; i++) {
        for (int n = 0; n < 100 && !clock_getres(workers[i].id, NULL); n++) usleep(1000);
        FAILS(clock_getres(workers[i].id, NULL), EINVAL);
    }
}

int test_cpu_clocks(void) {
    clockid_t process, self;
    CHECK(!clock_getcpuclockid(getpid(), &process));
    CHECK(!pthread_getcpuclockid(pthread_self(), &self));
    const clockid_t clocks[] = { CLOCK_REALTIME, CLOCK_MONOTONIC, CLOCK_BOOTTIME,
        CLOCK_PROCESS_CPUTIME_ID, CLOCK_THREAD_CPUTIME_ID, process, self, -8, -7, -6, -4, -3, -2 };
    for (size_t i = 0; i < sizeof clocks / sizeof *clocks; ++i) {
        struct timespec res;
        CHECK(!clock_getres(clocks[i], &res) && !res.tv_sec && res.tv_nsec == 1000);
        CHECK(!clock_getres(clocks[i], NULL));
        const long before = sample(clocks[i]);
        CHECK(sample(clocks[i]) >= before);
    }
    struct timespec ts;
    FAILS(clock_gettime(-1, &ts), EINVAL);
    FAILS(clock_getres(77, NULL), EINVAL);
    FAILS(syscall(SYS_clock_gettime, process, (void *)1), EFAULT);
    FAILS(syscall(SYS_clock_getres, self, (void *)1), EFAULT);
    CHECK(clock_getcpuclockid(123456, &process) == ESRCH);
    CHECK(!clock_getcpuclockid(0, &process));
    const clock_t start = clock();
    CHECK(start >= 0 && CLOCKS_PER_SEC == 1000000);
    burn(15000);
    CHECK(clock() - start >= 15000);
    const long wall = sample(CLOCK_MONOTONIC);
    const long running = sample(self);
    CHECK(!usleep(40000));
    const long charged = sample(self) - running;
    CHECK(sample(CLOCK_MONOTONIC) - wall - charged >= 20000);
    check_threads(process);
    puts("musl CPU clocks passed");
    return 0;
}

enum { bytes = 2 * 1024 * 1024 };

static void enlarge(void) {
    volatile unsigned char *region = mmap(NULL, bytes, PROT_READ | PROT_WRITE,
        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK(region != MAP_FAILED);
    for (size_t i = 0; i < bytes; i += 4096) region[i] = 42;
    struct rusage current;
    CHECK(!getrusage(RUSAGE_SELF, &current));
    CHECK(current.ru_maxrss >= bytes / 1024);
    CHECK(!munmap((void *)region, bytes));
    struct rusage after;
    CHECK(!getrusage(RUSAGE_THREAD, &after));
    CHECK(after.ru_maxrss == current.ru_maxrss);
}

int test_usage(void) {
    struct tms first, last;
    struct rusage a, b;
    FAILS(getrusage(44, &a), EINVAL);
    FAILS(syscall(SYS_getrusage, RUSAGE_SELF, (void *)1), EFAULT);
    FAILS(syscall(SYS_times, (void *)1), EFAULT);
    CHECK(sysconf(_SC_CLK_TCK) == 100);
    const clock_t start = times(&first);
    CHECK(start >= 0 && !getrusage(RUSAGE_SELF, &a));
    enlarge();
    burn(25000);
    CHECK(!usleep(20000));
    CHECK(!getrusage(RUSAGE_SELF, &b));
    CHECK(micros(b.ru_utime) >= micros(a.ru_utime) + 25000);
    CHECK(micros(b.ru_stime) > micros(a.ru_stime));
    CHECK(b.ru_nvcsw > a.ru_nvcsw && b.ru_nivcsw >= a.ru_nivcsw);
    CHECK(b.ru_maxrss > a.ru_maxrss && b.ru_maxrss >= bytes / 1024);
    CHECK(!b.ru_ixrss && !b.ru_idrss && !b.ru_isrss && !b.ru_nswap);
    const clock_t end = times(&last);
    CHECK(end >= start + 4 && times(NULL) >= end);
    CHECK(last.tms_utime >= first.tms_utime + 2 && last.tms_utime >= micros(b.ru_utime) / 10000);
    CHECK(last.tms_stime >= micros(b.ru_stime) / 10000);
    CHECK(!last.tms_cutime && !last.tms_cstime);
    puts("musl resource usage passed");
    return 0;
}

static void same(const struct rusage *a, const struct rusage *b) {
    CHECK(micros(a->ru_utime) == micros(b->ru_utime));
    CHECK(micros(a->ru_stime) == micros(b->ru_stime));
    CHECK(a->ru_maxrss == b->ru_maxrss);
    CHECK(a->ru_minflt == b->ru_minflt && a->ru_majflt == b->ru_majflt);
    CHECK(a->ru_nvcsw == b->ru_nvcsw && a->ru_nivcsw == b->ru_nivcsw);
}

static void children(const struct rusage *expected) {
    struct rusage totals;
    struct tms ticks;
    CHECK(!getrusage(RUSAGE_CHILDREN, &totals));
    same(&totals, expected);
    CHECK(times(&ticks) >= 0);
    CHECK(ticks.tms_cutime == micros(totals.ru_utime) / 10000);
    CHECK(ticks.tms_cstime == micros(totals.ru_stime) / 10000);
}

int usage_after_exec(void) {
    struct rusage r;
    CHECK(!getrusage(RUSAGE_SELF, &r));
    CHECK(micros(r.ru_utime) >= 15000 && r.ru_maxrss >= bytes / 1024);
    return 39;
}

static void descendants(const char *image, const struct rusage *initial) {
    pid_t branch = fork();
    CHECK(branch >= 0);
    if (!branch) {
        children(&(struct rusage){0});
        pid_t leaf = fork();
        CHECK(leaf >= 0);
        if (!leaf) {
            enlarge();
            burn(15000);
            execl(image, image, "--usage-exec", (char *)NULL);
            _exit(99);
        }
        int status;
        struct rusage leaf_usage;
        CHECK(wait4(leaf, &status, 0, &leaf_usage) == leaf && status == (39 << 8));
        children(&leaf_usage);
        burn(12000);
        _exit(17);
    }
    struct rusage result, sum;
    siginfo_t info;
    CHECK(!syscall(SYS_waitid, P_PID, branch, &info, WEXITED, &result));
    CHECK(info.si_pid == branch && info.si_status == 17 && info.si_code == CLD_EXITED);
    CHECK(micros(result.ru_utime) >= 27000 && result.ru_maxrss >= bytes / 1024);
    CHECK(!getrusage(RUSAGE_CHILDREN, &sum));
    CHECK(cpu(&sum) == cpu(initial) + cpu(&result));
    CHECK(sum.ru_minflt == initial->ru_minflt + result.ru_minflt);
    CHECK(sum.ru_maxrss == (initial->ru_maxrss > result.ru_maxrss ? initial->ru_maxrss : result.ru_maxrss));
    children(&sum);
}

int test_child_usage(const char *image) {
    sigset_t set;
    sigemptyset(&set);
    sigaddset(&set, SIGCHLD);
    CHECK(!sigprocmask(SIG_BLOCK, &set, NULL));
    int fd = signalfd(-1, &set, SFD_NONBLOCK | SFD_CLOEXEC);
    CHECK(fd >= 0);
    int gate[2];
    CHECK(!pipe(gate));
    volatile unsigned char *cow = mmap(NULL, 4096, PROT_READ | PROT_WRITE,
        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK(cow != MAP_FAILED);
    *cow = 1;
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        char c;
        CHECK(read(gate[0], &c, 1) == 1);
        struct rusage a, b;
        CHECK(!getrusage(RUSAGE_SELF, &a));
        *cow = 2;
        CHECK(!getrusage(RUSAGE_SELF, &b) && b.ru_minflt > a.ru_minflt);
        burn(20000);
        _exit(42);
    }
    clockid_t id;
    CHECK(!clock_getcpuclockid(pid, &id));
    const long start = sample(id);
    FAILS(clock_getres((clockid_t)((~(unsigned)pid << 3) | 6), NULL), EINVAL);
    struct rusage r = { .ru_maxrss = -11 };
    int status = -1;
    CHECK(!wait4(pid, &status, WNOHANG, &r) && status == -1 && r.ru_maxrss == -11);
    siginfo_t info;
    CHECK(!syscall(SYS_waitid, P_PID, pid, &info, WNOHANG | WEXITED, &r));
    CHECK(!info.si_pid && r.ru_maxrss == -11);
    CHECK(write(gate[1], "x", 1) == 1);
    CHECK(!syscall(SYS_waitid, P_PID, pid, &info, WEXITED | WNOWAIT, &r));
    CHECK(info.si_pid == pid && info.si_status == 42 && *cow == 1);
    CHECK(cpu(&r) >= start + 20000 && sample(id) == cpu(&r));
    CHECK(r.ru_maxrss > 0 && r.ru_minflt > 0);
    struct signalfd_siginfo event;
    CHECK(read(fd, &event, sizeof event) == sizeof event);
    CHECK(event.ssi_signo == SIGCHLD && event.ssi_pid == (uint32_t)pid && event.ssi_status == 42);
    CHECK(event.ssi_utime == (uint64_t)micros(r.ru_utime) / 10000 && event.ssi_stime == (uint64_t)micros(r.ru_stime) / 10000);
    struct rusage final;
    CHECK(!syscall(SYS_waitid, P_PID, pid, NULL, WEXITED | WNOWAIT, &final));
    same(&r, &final);
    children(&(struct rusage){0});
    CHECK(wait4(pid, &status, 0, &final) == pid && status == (42 << 8));
    same(&r, &final);
    CHECK(clock_getcpuclockid(pid, &id) == ESRCH);
    FAILS(wait4(pid, NULL, WNOHANG, &r), ECHILD);
    children(&final);
    CHECK(!munmap((void *)cow, 4096));
    CHECK(!close(gate[0]) && !close(gate[1]) && !close(fd));
    CHECK(!sigprocmask(SIG_UNBLOCK, &set, NULL));
    descendants(image, &final);
    puts("musl child usage passed");
    return 0;
}
