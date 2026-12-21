/* Linux scheduler probes for both musl fixtures. Each disposable process
 * owns its limits. Updates to other tasks target only members of its own
 * test group. Raw scheduler calls avoid libc stubs in some musl builds. */
#define _GNU_SOURCE
#include <errno.h>
#include <limits.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "scheduling line %d failed (%s), tid=%ld errno=%d\n", \
                __LINE__, #expr, syscall(SYS_gettid), errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, code) CHECK((expr) == -1 && errno == (code))

static int policy(int tid) {
    return syscall(SYS_sched_getscheduler, tid);
}

static int apply(int tid, int class, int priority) {
    struct sched_param param = { .sched_priority = priority };
    return syscall(SYS_sched_setscheduler, tid, class, &param);
}

static long slice(int tid) {
    struct timespec ts = {0};
    CHECK(!sched_rr_get_interval(tid, &ts) && !ts.tv_sec);
    return ts.tv_nsec;
}

static void pin(unsigned id) {
    unsigned long mask = 1UL << id;
    CHECK(!syscall(SYS_sched_setaffinity, 0, sizeof mask, &mask));
    CHECK(sched_getcpu() == (int)id);
}

static void adjust(int soft, int hard) {
    CHECK(!setrlimit(RLIMIT_NICE, &(struct rlimit){soft, hard}));
}

static void reap(pid_t child, int code) {
    int status;
    CHECK(waitpid(child, &status, 0) == child);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == code);
}

int test_sched(void) {
    CHECK(policy(0) == SCHED_OTHER && slice(0) == 50000000);
    for (int i = 0; i <= SCHED_DEADLINE; i++) {
        if (i == 4) {
            FAILS(sched_get_priority_min(i), EINVAL);
            FAILS(sched_get_priority_max(i), EINVAL);
            continue;
        }
        int rt = i == SCHED_RR || i == SCHED_FIFO;
        CHECK(sched_get_priority_min(i) == rt);
        CHECK(sched_get_priority_max(i) == (rt ? 99 : 0));
    }
    FAILS(policy(-1), EINVAL);
    FAILS(policy(INT_MAX), ESRCH);
    FAILS(apply(0, 4, 0), EINVAL);
    FAILS(apply(0, SCHED_RR, 0), EINVAL);
    FAILS(apply(0, SCHED_FIFO, 100), EINVAL);
    FAILS(apply(0, SCHED_RR, 1), EPERM);
    FAILS(apply(0, SCHED_FIFO, 99), EPERM);
    FAILS(apply(0, SCHED_BATCH, 1), EINVAL);
    FAILS(apply(0, SCHED_DEADLINE, 0), EINVAL);
    FAILS(syscall(SYS_sched_setparam, 0, NULL), EINVAL);
    FAILS(syscall(SYS_sched_getparam, 0, NULL), EINVAL);
    FAILS(syscall(SYS_sched_getparam, 0, 1), EFAULT);
    FAILS(syscall(SYS_sched_setparam, 0, 1), EFAULT);
    FAILS(syscall(SYS_sched_rr_get_interval, 0, 1), EFAULT);
    struct sched_param param;
    memset(&param, 0x7f, sizeof param);
    CHECK(!syscall(SYS_sched_getparam, 0, &param) && param.sched_priority == 0);
    CHECK(((unsigned char *)&param)[sizeof(int)] == 0x7f);
    CHECK(!syscall(SYS_sched_setparam, 0, &param));
    param.sched_priority = -1;
    FAILS(syscall(SYS_sched_setparam, 0, &param), EINVAL);
    CHECK(!apply(getpid(), SCHED_BATCH, 0));
    int actual;
    CHECK(!pthread_getschedparam(pthread_self(), &actual, &param));
    CHECK(actual == SCHED_BATCH && !param.sched_priority);
    CHECK(!pthread_setschedparam(pthread_self(), SCHED_OTHER, &param));
    CHECK(!pthread_setschedprio(pthread_self(), 0));
    CHECK(pthread_setschedprio(pthread_self(), 1) == EINVAL);
    CHECK(!apply(0, SCHED_IDLE, 0) && policy(0) == SCHED_IDLE && slice(0) == 10000000);
    FAILS(apply(0, SCHED_OTHER, 0), EPERM);
    adjust(20, 20);
    CHECK(!apply(0, SCHED_BATCH | SCHED_RESET_ON_FORK, 0));
    CHECK(policy(0) == (SCHED_BATCH | SCHED_RESET_ON_FORK));
    FAILS(apply(0, SCHED_BATCH, 0), EPERM);
    CHECK(!syscall(SYS_sched_setparam, 0, &param));
    CHECK(policy(0) == (SCHED_BATCH | SCHED_RESET_ON_FORK));
    puts("musl scheduling policies passed");
    return 0;
}

struct attrs {
    uint32_t size, policy;
    uint64_t flags;
    int32_t nice;
    uint32_t priority;
    uint64_t runtime, deadline, period;
    uint32_t util_min, util_max;
};
_Static_assert(sizeof(struct attrs) == 56, "Linux sched_attr layout");

static int write_attrs(void *attrs) {
    return syscall(SYS_sched_setattr, 0, attrs, 0);
}

int test_sched_attr(void) {
    enum { reset = 1, keep_policy = 8, keep_params = 16 };
    struct {
        struct attrs value;
        uint64_t tail;
    } extended;
    memset(&extended, 0xff, sizeof extended);
    struct attrs *a = &extended.value;
    CHECK(!syscall(SYS_sched_getattr, 0, a, 48, 0));
    CHECK(a->size == 48 && a->policy == SCHED_OTHER && !a->nice && !a->flags && !a->priority);
    CHECK(a->util_min == UINT32_MAX && a->util_max == UINT32_MAX);
    CHECK(!syscall(SYS_sched_getattr, 0, a, sizeof extended, 0));
    CHECK(a->size == sizeof *a && !a->util_min && a->util_max == 1024 && !extended.tail);
    FAILS(syscall(SYS_sched_getattr, 0, a, 47, 0), EINVAL);
    FAILS(syscall(SYS_sched_getattr, 0, a, 4097, 0), EINVAL);
    FAILS(syscall(SYS_sched_getattr, 0, a, 56, 1), EINVAL);
    FAILS(syscall(SYS_sched_getattr, 0, 1, 56, 0), EFAULT);
    FAILS(syscall(SYS_sched_getattr, INT_MAX, a, 56, 0), ESRCH);
    FAILS(syscall(SYS_sched_setattr, 0, a, 1), EINVAL);
    FAILS(write_attrs((void *)1), EFAULT);
    a->size = 4;
    FAILS(write_attrs(a), E2BIG);
    CHECK(a->size == sizeof *a);
    a->size = sizeof extended;
    extended.tail = 1;
    FAILS(write_attrs(a), E2BIG);
    CHECK(a->size == sizeof *a);
    a->size = sizeof extended;
    extended.tail = 0;
    a->policy = SCHED_BATCH;
    a->nice = 4;
    CHECK(!write_attrs(a));
    CHECK(policy(0) == SCHED_BATCH && getpriority(PRIO_PROCESS, 0) == 4);
    a->flags = 1ULL << 63;
    FAILS(write_attrs(a), EINVAL);
    a->flags = keep_policy;
    a->policy = SCHED_OTHER;
    a->nice = 2;
    FAILS(write_attrs(a), EPERM);
    a->nice = INT_MAX;
    CHECK(!write_attrs(a));
    CHECK(policy(0) == SCHED_BATCH && getpriority(PRIO_PROCESS, 0) == 19);
    a->flags = keep_params;
    a->nice = 0;
    CHECK(!write_attrs(a));
    CHECK(policy(0) == SCHED_OTHER && getpriority(PRIO_PROCESS, 0) == 19);
    a->flags = 0;
    a->policy = SCHED_DEADLINE;
    FAILS(write_attrs(a), EINVAL);
    a->runtime = 1000000;
    a->deadline = a->period = 5000000;
    FAILS(write_attrs(a), EPERM);
    a->policy = SCHED_BATCH;
    FAILS(write_attrs(a), EOPNOTSUPP);
    unsigned char *pages = mmap(NULL, 8192, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK(pages != MAP_FAILED && !mprotect(pages + 4096, 4096, PROT_NONE));
    struct attrs *short_record = (void *)(pages + 4096 - 48);
    CHECK(!syscall(SYS_sched_getattr, 0, short_record, 48, 0));
    short_record->size = 56;
    FAILS(write_attrs(short_record), EFAULT);
    FAILS(syscall(SYS_sched_getattr, 0, short_record, 56, 0), EFAULT);
    short_record->size = 0;
    short_record->flags = reset | keep_params | keep_policy;
    CHECK(!write_attrs(short_record));
    CHECK(policy(0) == (SCHED_OTHER | SCHED_RESET_ON_FORK));
    CHECK(!munmap(pages, 8192));
    puts("musl extended scheduling attributes passed");
    return 0;
}

int sched_after_exec(void) {
    CHECK(policy(0) == (SCHED_BATCH | SCHED_RESET_ON_FORK));
    CHECK(getpriority(PRIO_PROCESS, 0) == 6 && sched_getcpu() == 2);
    struct rlimit limit;
    CHECK(!getrlimit(RLIMIT_NICE, &limit) && limit.rlim_cur == 16 && limit.rlim_max == 18);
    return 48;
}

static void *inherited_policy(void *arg) {
    CHECK(policy(0) == SCHED_BATCH);
    CHECK(getpriority(PRIO_PROCESS, 0) == 6 && sched_getcpu() == 2);
    pin(3);
    CHECK(!setpriority(PRIO_PROCESS, 0, 9));
    CHECK(!apply(0, SCHED_OTHER, 0));
    CHECK(policy(0) == SCHED_OTHER && getpriority(PRIO_PROCESS, 0) == 9);
    return arg;
}

int test_sched_life(const char *image) {
    alarm(15);
    pin(1);
    adjust(16, 18);
    CHECK(!setpriority(PRIO_PROCESS, 0, 6));
    CHECK(!apply(0, SCHED_BATCH | SCHED_RESET_ON_FORK, 0));
    pin(2);
    pthread_t worker;
    CHECK(!pthread_create(&worker, NULL, inherited_policy, NULL));
    CHECK(!pthread_join(worker, NULL));
    CHECK(policy(0) == (SCHED_BATCH | SCHED_RESET_ON_FORK));
    CHECK(getpriority(PRIO_PROCESS, 0) == 6 && sched_getcpu() == 2);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        CHECK(policy(0) == SCHED_BATCH && getpriority(PRIO_PROCESS, 0) == 6);
        CHECK(!apply(0, SCHED_BATCH | SCHED_RESET_ON_FORK, 0));
        char *args[] = { (char *)image, "--sched-exec", NULL };
        execve(image, args, environ);
        _exit(127);
    }
    reap(child, 48);
    FAILS(apply(child, SCHED_OTHER, 0), ESRCH);
    FAILS(getpriority(PRIO_PROCESS, child), ESRCH);
    CHECK(policy(0) == (SCHED_BATCH | SCHED_RESET_ON_FORK));
    alarm(0);
    puts("musl scheduling inheritance passed");
    return 0;
}

int test_priority(void) {
    alarm(15);
    struct rlimit limit;
    CHECK(!getrlimit(RLIMIT_NICE, &limit) && limit.rlim_cur == 0 && limit.rlim_max == 20);
    CHECK(!getpriority(PRIO_PROCESS, 0) && !getpriority(PRIO_USER, 0));
    CHECK(syscall(SYS_getpriority, PRIO_PROCESS, getpid()) == 20);
    FAILS(getpriority(3, 0), EINVAL);
    FAILS(setpriority(-1, 0, 1), EINVAL);
    FAILS(getpriority(PRIO_USER, 1), ESRCH);
    FAILS(getpriority(PRIO_PGRP, INT_MAX), ESRCH);
    FAILS(setpriority(PRIO_PROCESS, INT_MAX, 0), ESRCH);
    FAILS(setpriority(PRIO_PROCESS, 0, INT_MIN), EACCES);
    CHECK(!setpriority(PRIO_PROCESS, getpid(), INT_MAX));
    CHECK(syscall(SYS_getpriority, PRIO_PROCESS, 0) == 1);
    CHECK(getpriority(PRIO_PROCESS, 0) == 19 && slice(0) == 10000000);
    FAILS(setpriority(PRIO_PROCESS, 0, 18), EACCES);
    FAILS(setrlimit(RLIMIT_NICE, &(struct rlimit){21, 21}), EPERM);
    adjust(20, 20);
    CHECK(!setpriority(PRIO_PROCESS, 0, 0));
    CHECK(!setpgid(0, 0));
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        adjust(0, 0);
        CHECK(!setpriority(PRIO_PROCESS, 0, 10));
        CHECK(!raise(SIGSTOP));
        CHECK(getpriority(PRIO_PROCESS, 0) == 14 && policy(0) == SCHED_BATCH);
        _exit(48);
    }
    int status;
    CHECK(waitpid(child, &status, WUNTRACED) == child && WIFSTOPPED(status));
    CHECK(!getpriority(PRIO_PGRP, getpid()));
    FAILS(setpriority(PRIO_PGRP, 0, 4), EACCES);
    CHECK(getpriority(PRIO_PROCESS, child) == 10 && getpriority(PRIO_PROCESS, 0) == 4);
    CHECK(getpriority(PRIO_PGRP, 0) == 4 && !getpriority(PRIO_USER, 0));
    CHECK(!setpriority(PRIO_PGRP, getpid(), 14));
    CHECK(getpriority(PRIO_PGRP, 0) == 14 && getpriority(PRIO_PROCESS, child) == 14);
    CHECK(!apply(child, SCHED_BATCH, 0));
    CHECK(!kill(child, SIGCONT));
    reap(child, 48);
    alarm(0);
    puts("musl nice limits and groups passed");
    return 0;
}

struct load {
    pthread_barrier_t *ready;
    atomic_int *done;
    int tid, nice;
    clockid_t clock;
};

static void *compete(void *arg) {
    struct load *job = arg;
    pin(2);
    job->tid = syscall(SYS_gettid);
    CHECK(!pthread_getcpuclockid(pthread_self(), &job->clock));
    CHECK(!setpriority(PRIO_PROCESS, 0, job->nice));
    if (job->nice) CHECK(!apply(0, SCHED_BATCH, 0));
    pthread_barrier_wait(job->ready);
    // Timer interrupts alone must share the CPU. Neither thread enters
    // the kernel voluntarily during the two measurement periods.
    while (!atomic_load_explicit(job->done, memory_order_acquire)) {}
    CHECK(sched_getcpu() == 2);
    return NULL;
}

static long service_us(clockid_t clock) {
    struct timespec ts;
    CHECK(!clock_gettime(clock, &ts));
    return ts.tv_sec * 1000000L + ts.tv_nsec / 1000;
}

static void measure(struct load *normal, struct load *low, int verbose) {
    long start = service_us(normal->clock), other = service_us(low->clock);
    long a, b;
    do {
        CHECK(!usleep(10000));
        a = service_us(normal->clock) - start;
        b = service_us(low->clock) - other;
    } while (a + b < (verbose ? 3000000 : 600000));
    // This spans twelve or more nominal dispatches. Allow timer jitter,
    // partial slices and host descheduling around the ideal 3.05 ratio.
    int fair = b > 0 && 2 * a > 3 * b && a < 7 * b;
    if (verbose || !fair)
        printf("cpu 2  nice 0 tid %d %ld us  nice 5 tid %d %ld us\n",
               normal->tid, a, low->tid, b);
    CHECK(fair);
}

int test_sched_shares(int verbose) {
    alarm(15);
    pin(0);
    adjust(20, 20);
    atomic_int done = 0;
    pthread_barrier_t ready;
    CHECK(!pthread_barrier_init(&ready, NULL, 3));
    pthread_t thread[2];
    struct load jobs[2] = {
        { .ready = &ready, .done = &done },
        { .ready = &ready, .done = &done, .nice = 5 },
    };
    for (int i = 0; i < 2; i++) CHECK(!pthread_create(&thread[i], NULL, compete, &jobs[i]));
    pthread_barrier_wait(&ready);
    measure(&jobs[0], &jobs[1], verbose);
    CHECK(!setpriority(PRIO_PROCESS, jobs[0].tid, 5));
    CHECK(!setpriority(PRIO_PROCESS, jobs[1].tid, 0));
    CHECK(policy(jobs[0].tid) == SCHED_OTHER && policy(jobs[1].tid) == SCHED_BATCH);
    measure(&jobs[1], &jobs[0], verbose);
    atomic_store_explicit(&done, 1, memory_order_release);
    for (int i = 0; i < 2; i++) CHECK(!pthread_join(thread[i], NULL));
    CHECK(!pthread_barrier_destroy(&ready));
    CHECK(!getpriority(PRIO_PROCESS, 0) && sched_getcpu() == 0);
    alarm(0);
    puts("musl weighted CPU shares passed");
    return 0;
}

struct handoff {
    int read_fd, report_fd;
};

static void *wait_for_update(void *arg) {
    struct handoff *fds = arg;
    int tid = syscall(SYS_gettid);
    CHECK(policy(0) == SCHED_BATCH && !getpriority(PRIO_PROCESS, 0));
    CHECK(write(fds->report_fd, &tid, sizeof tid) == sizeof tid);
    char c;
    CHECK(read(fds->read_fd, &c, 1) == 1 && c == 'r');
    CHECK(policy(0) == SCHED_IDLE && getpriority(PRIO_PROCESS, 0) == 7);
    return arg;
}

int test_sched_threads(void) {
    alarm(15);
    pthread_attr_t attr;
    pthread_t thread;
    int reply[2], gate[2], tid;
    CHECK(!pipe(reply) && !pipe(gate));
    struct handoff fds = { gate[0], reply[1] };
    CHECK(!pthread_attr_init(&attr));
    CHECK(!pthread_attr_setinheritsched(&attr, PTHREAD_EXPLICIT_SCHED));
    CHECK(!pthread_attr_setschedpolicy(&attr, SCHED_RR));
    CHECK(!pthread_attr_setschedparam(&attr, &(struct sched_param){.sched_priority = 1}));
    CHECK(pthread_create(&thread, &attr, wait_for_update, &fds) == EPERM);
    CHECK(!pthread_attr_setschedpolicy(&attr, SCHED_BATCH));
    CHECK(!pthread_attr_setschedparam(&attr, &(struct sched_param){0}));
    CHECK(!pthread_create(&thread, &attr, wait_for_update, &fds));
    CHECK(!pthread_attr_destroy(&attr));
    CHECK(read(reply[0], &tid, sizeof tid) == sizeof tid);
    int current;
    struct sched_param param = {0};
    CHECK(!pthread_getschedparam(thread, &current, &param) && current == SCHED_BATCH);
    CHECK(!setpriority(PRIO_PROCESS, tid, 7));
    CHECK(!pthread_setschedparam(thread, SCHED_IDLE, &param));
    CHECK(pthread_setschedparam(thread, SCHED_OTHER, &param) == EPERM);
    CHECK(!pthread_getschedparam(thread, &current, &param) && current == SCHED_IDLE);
    CHECK(slice(tid) == 10000000 && getpriority(PRIO_PROCESS, tid) == 7);
    CHECK(policy(0) == SCHED_OTHER && !getpriority(PRIO_PROCESS, 0));
    CHECK(write(gate[1], "r", 1) == 1);
    void *result;
    CHECK(!pthread_join(thread, &result) && result == &fds);
    FAILS(policy(tid), ESRCH);
    for (int i = 0; i < 2; i++) CHECK(!close(gate[i]) && !close(reply[i]));
    alarm(0);
    puts("musl explicit and remote scheduling passed");
    return 0;
}
