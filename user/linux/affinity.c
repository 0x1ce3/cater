/* Linux task placement and migration. Each probe starts in a disposable
 * process with all four harts available. Synchronization bounds every wait. */
#define _GNU_SOURCE
#include <errno.h>
#include <fenv.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "affinity line %d failed (%s), tid=%ld errno=%d\n", \
                __LINE__, #expr, syscall(SYS_gettid), errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, code) CHECK((expr) == -1 && errno == (code))

static unsigned cpu(void) {
    unsigned id = 99, node = 99;
    CHECK(!syscall(SYS_getcpu, &id, &node, NULL) && node == 0 && id < 4);
    return id;
}

static unsigned long allowed(int tid) {
    unsigned long result = 0;
    CHECK(syscall(SYS_sched_getaffinity, tid, sizeof result, &result) == (long)sizeof result);
    return result;
}

static void assign(int tid, unsigned long mask) {
    CHECK(!syscall(SYS_sched_setaffinity, tid, sizeof mask, &mask));
    CHECK(allowed(tid) == mask);
}

static void reaped(pid_t child, int code) {
    int status;
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == code);
}

static void *inherited(void *arg) {
    unsigned long mask = (uintptr_t)arg;
    CHECK(allowed(0) == mask && (mask & (1UL << cpu())));
    assign(0, 1);
    CHECK(sched_getcpu() == 0);
    return arg;
}

int affinity_after_exec(void) {
    CHECK(allowed(0) == 4 && cpu() == 2);
    return 47;
}

int test_affinity(const char *image) {
    CHECK(allowed(0) == 15);
    unsigned long word = ~0UL;
    FAILS(syscall(SYS_sched_setaffinity, 0, 0, &word), EINVAL);
    FAILS(syscall(SYS_sched_setaffinity, 0, 8, (void *)1), EFAULT);
    FAILS(syscall(SYS_sched_getaffinity, 0, 8, (void *)1), EFAULT);
    FAILS(syscall(SYS_sched_getaffinity, 0, 9, &word), EINVAL);
    FAILS(syscall(SYS_sched_setaffinity, -1, 8, &word), ESRCH);
    FAILS(syscall(SYS_sched_setaffinity, INT_MAX, 8, &word), ESRCH);
    word = 0;
    FAILS(syscall(SYS_sched_setaffinity, 0, 8, &word), EINVAL);
    word = 1UL << 63;
    FAILS(syscall(SYS_sched_setaffinity, 0, 8, &word), EINVAL);
    CHECK(allowed(0) == 15);
    unsigned char one = 0x82;
    CHECK(!syscall(SYS_sched_setaffinity, 0, 1, &one));
    CHECK(allowed(0) == 2 && cpu() == 1);

    cpu_set_t mask;
    memset(&mask, 0xff, sizeof mask);
    CHECK(!sched_getaffinity(0, sizeof mask, &mask));
    CHECK(CPU_COUNT(&mask) == 1 && CPU_ISSET(1, &mask));
    CPU_ZERO(&mask);
    CPU_SET(3, &mask);
    CPU_SET(1023, &mask);
    CHECK(!sched_setaffinity(getpid(), sizeof mask, &mask));
    CHECK(cpu() == 3 && allowed(0) == 8);
    assign(0, 10);
    pthread_t thread;
    void *result = NULL;
    CHECK(!pthread_create(&thread, NULL, inherited, (void *)(uintptr_t)10));
    CHECK(!pthread_join(thread, &result) && (uintptr_t)result == 10);
    CHECK(allowed(0) == 10 && (cpu() & 1));

    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        CHECK(allowed(0) == 10 && (cpu() & 1));
        assign(0, 4);
        char *argv[] = { (char *)image, "--affinity-exec", NULL };
        execve(image, argv, environ);
        _exit(127);
    }
    reaped(child, 47);
    FAILS(syscall(SYS_sched_getaffinity, child, 8, &word), ESRCH);
    CHECK(allowed(0) == 10);
    assign(0, 4);
    char *args[] = { (char *)image, "--affinity-exec", NULL };
    child = vfork();
    if (!child) {
        execve(image, args, environ);
        _exit(127);
    }
    CHECK(child > 0);
    reaped(child, 47);
    CHECK(cpu() == 2 && allowed(0) == 4);
    puts("musl CPU affinity passed");
    return 0;
}

enum { cpus = 4, moves = 24 };
static _Thread_local volatile unsigned cookie;
static pthread_barrier_t together;

static uint64_t nanos(clockid_t clock) {
    struct timespec now;
    CHECK(!clock_gettime(clock, &now));
    return (uint64_t)now.tv_sec * 1000000000 + now.tv_nsec;
}

static void *rotate(void *arg) {
    const unsigned first = (uintptr_t)arg;
    const pid_t tid = syscall(SYS_gettid);
    const int mode = first & 1 ? FE_TOWARDZERO : FE_UPWARD;
    const unsigned value = tid + first;
    cookie = value;
    CHECK(!fesetround(mode));
    assign(0, 1UL << first);
    volatile unsigned *page = mmap(NULL, 4096, PROT_READ | PROT_WRITE,
        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK(page != MAP_FAILED);
    const int sig = SIGRTMIN;
    sigset_t set;
    CHECK(!sigemptyset(&set) && !sigaddset(&set, sig));
    CHECK(!pthread_sigmask(SIG_BLOCK, &set, NULL));
    struct sigevent ev = { .sigev_notify = SIGEV_THREAD_ID, .sigev_notify_thread_id = tid,
        .sigev_signo = sig, .sigev_value.sival_int = tid };
    timer_t timer;
    CHECK(!timer_create(CLOCK_THREAD_CPUTIME_ID, &ev, &timer));
    struct itimerspec once = { .it_value.tv_nsec = 2000000 };
    CHECK(!timer_settime(timer, 0, &once, NULL));
    const uint64_t start = nanos(CLOCK_THREAD_CPUTIME_ID);
    uint64_t last = start;
    for (unsigned i = 1; i <= moves; i++) {
        *page = value + i;
        const int b = pthread_barrier_wait(&together);
        CHECK(!b || b == PTHREAD_BARRIER_SERIAL_THREAD);
        const unsigned next = (first + i) % cpus;
        errno = 400 + first;
        assign(0, 1UL << next);
        CHECK(errno == 400 + (int)first && cpu() == next);
        CHECK(!sched_yield() && cpu() == next);
        CHECK(cookie == value && fegetround() == mode && syscall(SYS_gettid) == tid);
        CHECK(*page == value + i);
        const uint64_t now = nanos(CLOCK_THREAD_CPUTIME_ID);
        CHECK(now >= last);
        last = now;
    }
    while (nanos(CLOCK_THREAD_CPUTIME_ID) - start < 3000000) CHECK(!sched_yield());
    siginfo_t info;
    const struct timespec timeout = { .tv_sec = 3 };
    CHECK(sigtimedwait(&set, &info, &timeout) == sig);
    CHECK(info.si_code == SI_TIMER && info.si_value.sival_int == tid);
    CHECK(!timer_delete(timer));
    CHECK(!munmap((void *)page, 4096));
    return arg;
}

int test_migrate(void) {
    alarm(15);
    pthread_t threads[cpus];
    CHECK(!pthread_barrier_init(&together, NULL, cpus));
    for (unsigned i = 0; i < cpus; i++)
        CHECK(!pthread_create(&threads[i], NULL, rotate, (void *)(uintptr_t)i));
    for (unsigned i = 0; i < cpus; i++) {
        void *result;
        CHECK(!pthread_join(threads[i], &result) && (uintptr_t)result == i);
    }
    CHECK(!pthread_barrier_destroy(&together));
    CHECK(!cookie && allowed(0) == 15);
    alarm(0);
    puts("musl concurrent CPU migration passed");
    return 0;
}

struct remote {
    atomic_int tid;
    atomic_uint seen;
    atomic_int phase;
    int gate[2];
};

static void *moving_target(void *arg) {
    struct remote *r = arg;
    assign(0, 8);
    atomic_store(&r->tid, syscall(SYS_gettid));
    while (atomic_load(&r->phase) == 0) {
        atomic_store(&r->seen, cpu() + 1);
    }
    atomic_store(&r->phase, 2);
    char c;
    CHECK(read(r->gate[0], &c, 1) == 1 && c == 'g');
    CHECK(cpu() == 1 && allowed(0) == 2);
    const uint64_t before = nanos(CLOCK_MONOTONIC);
    atomic_store(&r->phase, 3);
    CHECK(!poll(NULL, 0, 80));
    CHECK(nanos(CLOCK_MONOTONIC) - before >= 79000000);
    // A heavily loaded host can dispatch the writer after this deadline.
    while (atomic_load(&r->phase) == 3) CHECK(!sched_yield());
    CHECK(cpu() == 3 && allowed(0) == 8);
    return arg;
}

int test_remote_affinity(void) {
    alarm(15);
    assign(0, 1);
    struct remote r = {0};
    CHECK(!pipe(r.gate));
    pthread_t thread;
    CHECK(!pthread_create(&thread, NULL, moving_target, &r));
    while (!atomic_load(&r.tid)) CHECK(!sched_yield());
    const int tid = atomic_load(&r.tid);
    cpu_set_t mask;
    for (unsigned i = 0; i < 18; i++) {
        const unsigned next = i % 3 + 1;
        CPU_ZERO(&mask);
        CPU_SET(next, &mask);
        CHECK(!pthread_setaffinity_np(thread, sizeof mask, &mask));
        memset(&mask, 0xff, sizeof mask);
        CHECK(!pthread_getaffinity_np(thread, sizeof mask, &mask));
        CHECK(CPU_COUNT(&mask) == 1 && CPU_ISSET(next, &mask));
        while (atomic_load(&r.seen) != next + 1) CHECK(!sched_yield());
    }
    atomic_store(&r.phase, 1);
    while (atomic_load(&r.phase) != 2) CHECK(!sched_yield());
    CHECK(!poll(NULL, 0, 10));
    assign(tid, 4);
    assign(tid, 2);
    CHECK(atomic_load(&r.phase) == 2);
    CHECK(write(r.gate[1], "g", 1) == 1);
    while (atomic_load(&r.phase) != 3) CHECK(!sched_yield());
    assign(tid, 8);
    atomic_store(&r.phase, 4);
    void *result;
    CHECK(!pthread_join(thread, &result) && result == &r);
    CHECK(!close(r.gate[0]) && !close(r.gate[1]));
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        CHECK(!raise(SIGSTOP));
        CHECK(cpu() == 2 && allowed(0) == 4);
        _exit(37);
    }
    int status;
    CHECK(waitpid(child, &status, WUNTRACED) == child && WIFSTOPPED(status));
    assign(child, 4);
    CHECK(!waitpid(child, &status, WNOHANG | WCONTINUED));
    CHECK(!kill(child, SIGCONT));
    reaped(child, 37);
    unsigned long word = 1;
    FAILS(syscall(SYS_sched_setaffinity, child, sizeof word, &word), ESRCH);
    CHECK(cpu() == 0 && allowed(0) == 1);
    alarm(0);
    puts("musl remote CPU affinity passed");
    return 0;
}

struct contest {
    atomic_int done;
    pthread_t target;
    pthread_barrier_t start;
    clockid_t cpu_clock;
    int tid;
};

static void rendezvous(pthread_barrier_t *barrier) {
    int result = pthread_barrier_wait(barrier);
    CHECK(!result || result == PTHREAD_BARRIER_SERIAL_THREAD);
}

static void *contested_target(void *arg) {
    struct contest *race = arg;
    race->tid = syscall(SYS_gettid);
    CHECK(!pthread_getcpuclockid(pthread_self(), &race->cpu_clock));
    assign(0, 4);
    rendezvous(&race->start);
    while (!atomic_load(&race->done)) {
        CHECK(cpu() >= 2);
        CHECK(!sched_yield());
    }
    CHECK(cpu() == 3 && allowed(0) == 8);
    return NULL;
}

static void reassign(struct contest *race, unsigned writer) {
    assign(0, 1UL << writer);
    rendezvous(&race->start);
    uint64_t last = nanos(race->cpu_clock);
    for (unsigned i = 0; i < 96; ++i) {
        unsigned long mask = 4UL << ((i + writer) & 1);
        CHECK(!syscall(SYS_sched_setaffinity, race->tid, sizeof mask, &mask));
        unsigned long actual = allowed(race->tid);
        CHECK(actual == 4 || actual == 8);
        uint64_t now = nanos(race->cpu_clock);
        CHECK(now >= last);
        last = now;
        if ((i & 7) == 0) CHECK(!sched_yield());
    }
}

static void *other_writer(void *arg) {
    reassign(arg, 1);
    return NULL;
}

int test_affinity_race(void) {
    alarm(15);
    struct contest race = {0};
    pthread_t other;
    CHECK(!pthread_barrier_init(&race.start, NULL, 3));
    CHECK(!pthread_create(&race.target, NULL, contested_target, &race));
    CHECK(!pthread_create(&other, NULL, other_writer, &race));
    reassign(&race, 0);
    CHECK(!pthread_join(other, NULL));
    assign(race.tid, 8);
    atomic_store(&race.done, 1);
    CHECK(!pthread_join(race.target, NULL));
    CHECK(!pthread_barrier_destroy(&race.start));
    alarm(0);
    puts("musl concurrent affinity updates passed");
    return 0;
}
