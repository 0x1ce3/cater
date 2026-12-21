/* Interval and POSIX timer probes. Block signals before arming so the
 * thread choosing a wait or descriptor also owns its observations. */
#define _GNU_SOURCE
#include <errno.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/signalfd.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "timers line %d failed (%s), pid=%d errno=%d\n", \
                __LINE__, #expr, getpid(), errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, error) CHECK((expr) == -1 && errno == (error))

static sigset_t block(int sig) {
    sigset_t set;
    CHECK(!sigemptyset(&set) && !sigaddset(&set, sig));
    CHECK(!sigprocmask(SIG_BLOCK, &set, NULL));
    return set;
}

static siginfo_t collect(int sig) {
    sigset_t set = block(sig);
    siginfo_t info;
    struct timespec limit = { .tv_sec = 3 };
    CHECK(sigtimedwait(&set, &info, &limit) == sig);
    CHECK(info.si_signo == sig);
    return info;
}

static int pending(int sig) {
    sigset_t set;
    CHECK(!sigpending(&set));
    return sigismember(&set, sig);
}

static long now(void) {
    struct timespec ts;
    CHECK(!clock_gettime(CLOCK_MONOTONIC, &ts));
    return ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}

static void run_until(int sig) {
    const long limit = now() + 5000000;
    volatile unsigned work = 1;
    while (!pending(sig)) {
        for (int i = 0; i < 5000; i++) work = work * 17u + 1;
        CHECK(now() < limit);
    }
}

static volatile sig_atomic_t alarms;

static void on_alarm(int sig) {
    if (sig == SIGALRM) ++alarms;
}

int test_itimer(void) {
    struct itimerval state, spec = {0};
    FAILS(getitimer(3, &state), EINVAL);
    FAILS(syscall(SYS_getitimer, ITIMER_REAL, (void *)1), EFAULT);
    FAILS(syscall(SYS_setitimer, ITIMER_REAL, (void *)1, 0), EFAULT);
    CHECK(alarm(5) == 0 && alarm(0) == 5);
    spec.it_value.tv_usec = 1000000;
    FAILS(setitimer(ITIMER_REAL, &spec, NULL), EINVAL);
    spec.it_value.tv_usec = 0;
    spec.it_interval.tv_sec = -1;
    FAILS(setitimer(ITIMER_PROF, &spec, NULL), EINVAL);

    struct sigaction act = { .sa_handler = on_alarm };
    sigemptyset(&act.sa_mask);
    CHECK(!sigaction(SIGALRM, &act, NULL));
    spec = (struct itimerval){ .it_value.tv_usec = 50000 };
    CHECK(!setitimer(ITIMER_REAL, &spec, &state) && !timerisset(&state.it_value));
    struct timespec request = { .tv_sec = 3 }, left;
    FAILS(nanosleep(&request, &left), EINTR);
    CHECK(alarms == 1 && left.tv_sec >= 1);
    CHECK(!getitimer(ITIMER_REAL, &state) && !timerisset(&state.it_value));

    block(SIGALRM);
    spec = (struct itimerval){ .it_value.tv_usec = 1000, .it_interval.tv_usec = 5000 };
    CHECK(!setitimer(ITIMER_REAL, &spec, NULL));
    CHECK(!usleep(70000));
    CHECK(!syscall(SYS_setitimer, ITIMER_REAL, NULL, &state));
    CHECK(state.it_interval.tv_usec == 5000 && state.it_value.tv_usec <= 5000);
    CHECK(collect(SIGALRM).si_code == SI_KERNEL && !pending(SIGALRM));

    block(SIGVTALRM);
    block(SIGPROF);
    spec = (struct itimerval){ .it_value.tv_usec = 30000 };
    CHECK(!setitimer(ITIMER_VIRTUAL, &spec, NULL));
    CHECK(!setitimer(ITIMER_PROF, &spec, NULL));
    CHECK(!usleep(70000));
    CHECK(!pending(SIGVTALRM) && !pending(SIGPROF));
    run_until(SIGVTALRM);
    run_until(SIGPROF);
    CHECK(collect(SIGVTALRM).si_code == SI_KERNEL);
    CHECK(collect(SIGPROF).si_code == SI_KERNEL);
    for (int i = 0; i <= 2; ++i) CHECK(!getitimer(i, &state) && !timerisset(&state.it_value));
    puts("musl interval timers passed");
    return 0;
}

static timer_t create_timer(clockid_t clock, int sig, int value, pid_t tid) {
    struct sigevent ev = { .sigev_signo = sig, .sigev_value.sival_int = value,
        .sigev_notify = tid ? SIGEV_THREAD_ID : SIGEV_SIGNAL };
    if (tid) ev.sigev_notify_thread_id = tid;
    timer_t timer;
    CHECK(!timer_create(clock, &ev, &timer));
    return timer;
}

static void arm(timer_t timer, long ns, long period) {
    struct itimerspec spec = { .it_value.tv_nsec = ns, .it_interval.tv_nsec = period };
    CHECK(!timer_settime(timer, 0, &spec, NULL));
}

static int timer_number(timer_t timer) {
    return (int)(intptr_t)timer;
}

static void verify(int sig, timer_t timer, int value) {
    siginfo_t info = collect(sig);
    CHECK(info.si_code == SI_TIMER && info.si_timerid == timer_number(timer));
    CHECK(info.si_value.sival_int == value && info.si_overrun == timer_getoverrun(timer));
}

static void descriptor_overruns(void) {
    const int sig = SIGRTMIN + 2;
    sigset_t set = block(sig);
    int fd = signalfd(-1, &set, SFD_CLOEXEC | SFD_NONBLOCK);
    CHECK(fd >= 0);
    timer_t timer = create_timer(CLOCK_MONOTONIC, sig, 81, 0);
    arm(timer, 1000000, 3000000);
    CHECK(!usleep(100000));
    struct itimerspec old;
    CHECK(!timer_settime(timer, 0, &(struct itimerspec){0}, &old));
    CHECK(old.it_interval.tv_nsec == 3000000 && old.it_value.tv_nsec <= 3000000);
    struct signalfd_siginfo record;
    FAILS(syscall(SYS_read, fd, (void *)1, sizeof record), EFAULT);
    CHECK(timer_getoverrun(timer) == 0);
    CHECK(read(fd, &record, sizeof record) == sizeof record);
    CHECK(record.ssi_signo == (unsigned)sig && record.ssi_code == SI_TIMER);
    CHECK(record.ssi_tid == (unsigned)timer_number(timer) && !record.ssi_pid && record.ssi_int == 81);
    CHECK(record.ssi_overrun >= 20 && (int)record.ssi_overrun == timer_getoverrun(timer));
    FAILS(read(fd, &record, sizeof record), EAGAIN);

    // Two timers can share a real-time signal without overwriting a
    // queued payload. Deletion removes only its own pending notification.
    timer_t other = create_timer(CLOCK_BOOTTIME, sig, 82, 0);
    struct itimerspec past = { .it_value.tv_nsec = 1 };
    CHECK(!timer_settime(timer, TIMER_ABSTIME, &past, NULL));
    CHECK(!timer_settime(other, TIMER_ABSTIME, &past, NULL));
    CHECK(!timer_delete(timer));
    verify(sig, other, 82);
    CHECK(!pending(sig));
    CHECK(!timer_delete(other) && !close(fd));
}

static void timer_errors(void) {
    const int sig = SIGRTMIN + 3;
    block(sig);
    timer_t timer;
    struct sigevent ev = { .sigev_notify = SIGEV_SIGNAL, .sigev_signo = 65 };
    FAILS(timer_create(CLOCK_MONOTONIC, &ev, &timer), EINVAL);
    ev.sigev_signo = sig;
    ev.sigev_notify = SIGEV_THREAD_ID;
    ev.sigev_notify_thread_id = 999999;
    FAILS(timer_create(CLOCK_MONOTONIC, &ev, &timer), EINVAL);
    FAILS(timer_create(123, NULL, &timer), EINVAL);
    FAILS(syscall(SYS_timer_create, CLOCK_MONOTONIC, (void *)1, &timer), EFAULT);
    for (int i = 0; i < 20; i++)
        FAILS(syscall(SYS_timer_create, CLOCK_MONOTONIC, NULL, (void *)1), EFAULT);

    timer_t pool[16];
    for (unsigned i = 0; i < 16; i++) pool[i] = create_timer(CLOCK_MONOTONIC, sig, (int)i, 0);
    FAILS(timer_create(CLOCK_MONOTONIC, NULL, &timer), EAGAIN);
    timer = pool[0];
    struct itimerspec spec = { .it_value.tv_sec = 4 };
    CHECK(!timer_settime(timer, 0, &spec, NULL));
    FAILS(timer_settime(timer, 2, &spec, NULL), EINVAL);
    spec.it_interval.tv_nsec = 1000000000;
    FAILS(timer_settime(timer, 0, &spec, NULL), EINVAL);
    FAILS(syscall(SYS_timer_settime, timer, 0, (void *)1, NULL), EFAULT);
    FAILS(syscall(SYS_timer_gettime, timer, (void *)1), EFAULT);
    CHECK(!timer_gettime(timer, &spec) && spec.it_value.tv_sec >= 2);
    for (unsigned i = 0; i < 16; i++) CHECK(!timer_delete(pool[i]));
    CHECK(!timer_create(CLOCK_REALTIME, NULL, &timer) && timer != pool[0]);
    FAILS(timer_gettime(pool[0], &spec), EINVAL);
    FAILS(timer_getoverrun(pool[0]), EINVAL);
    // musl timer_delete can return the raw negative syscall result.
    FAILS(syscall(SYS_timer_delete, timer_number(pool[0])), EINVAL);
    CHECK(!timer_delete(timer));
}

int test_timers(void) {
    timer_errors();
    descriptor_overruns();
    timer_t timer;
    block(SIGALRM);
    CHECK(!timer_create(CLOCK_REALTIME, NULL, &timer));
    arm(timer, 10000000, 0);
    verify(SIGALRM, timer, timer_number(timer));
    CHECK(!timer_delete(timer));
    struct sigevent none = { .sigev_notify = SIGEV_NONE };
    CHECK(!timer_create(CLOCK_MONOTONIC, &none, &timer));
    arm(timer, 1000000, 20000000);
    CHECK(!usleep(30000));
    struct itimerspec spec;
    CHECK(!timer_gettime(timer, &spec));
    CHECK(!spec.it_value.tv_sec && spec.it_value.tv_nsec > 0 && spec.it_value.tv_nsec <= 20000000);
    CHECK(!pending(SIGALRM) && timer_getoverrun(timer) == 0);
    CHECK(!timer_delete(timer));
    puts("musl POSIX timers passed");
    return 0;
}

struct targets {
    pthread_barrier_t barrier;
    timer_t timer;
    pid_t tid;
    int sig;
};

static void *busy_worker(void *data) {
    struct targets *t = data;
    t->tid = syscall(SYS_gettid);
    pthread_barrier_wait(&t->barrier);
    pthread_barrier_wait(&t->barrier);
    run_until(t->sig);
    pthread_barrier_wait(&t->barrier);
    pthread_barrier_wait(&t->barrier);
    verify(t->sig, t->timer, 35);
    return NULL;
}

static void on_timer(union sigval value) {
    eventfd_write(value.sival_int, 1);
}

static void callback(void) {
    int ready = eventfd(0, EFD_CLOEXEC);
    CHECK(ready >= 0);
    struct sigevent ev = { .sigev_notify = SIGEV_THREAD, .sigev_notify_function = on_timer,
                           .sigev_value.sival_int = ready };
    timer_t timer;
    CHECK(!timer_create(CLOCK_MONOTONIC, &ev, &timer));
    arm(timer, 10000000, 0);
    struct pollfd wait = { .fd = ready, .events = POLLIN };
    eventfd_t count;
    CHECK(poll(&wait, 1, 3000) == 1);
    CHECK(!eventfd_read(ready, &count) && count == 1);
    CHECK(!timer_delete(timer) && !close(ready));
}

int test_cpu_timers(void) {
    const int group = SIGRTMIN, member = SIGRTMIN + 1;
    block(group);
    block(member);
    block(SIGUSR1);
    struct targets t = { .sig = member };
    pthread_t thread;
    CHECK(!pthread_barrier_init(&t.barrier, NULL, 2));
    CHECK(!pthread_create(&thread, NULL, busy_worker, &t));
    pthread_barrier_wait(&t.barrier);
    clockid_t other;
    CHECK(!pthread_getcpuclockid(thread, &other));
    t.timer = create_timer(other, member, 35, t.tid);
    timer_t targeted = create_timer(CLOCK_MONOTONIC, member, 7, t.tid);
    const struct itimerspec later = { .it_value.tv_sec = 30 };
    CHECK(!timer_settime(targeted, 0, &later, NULL));
    timer_t process = create_timer(CLOCK_PROCESS_CPUTIME_ID, group, 91, 0);
    timer_t self = create_timer(CLOCK_THREAD_CPUTIME_ID, SIGUSR1, 19, syscall(SYS_gettid));
    arm(t.timer, 40000000, 0);
    arm(process, 20000000, 0);
    arm(self, 60000000, 0);
    pthread_barrier_wait(&t.barrier);
    verify(group, process, 91);
    pthread_barrier_wait(&t.barrier);
    // The worker has a private pending event. The process clock advanced
    // while the main thread slept, but this thread's timer is still armed.
    CHECK(!pending(member) && !pending(SIGUSR1));
    pthread_barrier_wait(&t.barrier);
    CHECK(!pthread_join(thread, NULL) && !pthread_barrier_destroy(&t.barrier));
    struct itimerspec state;
    CHECK(!timer_gettime(targeted, &state) && !state.it_value.tv_sec && !state.it_value.tv_nsec);
    FAILS(timer_settime(targeted, 0, &later, NULL), EINVAL);
    FAILS(timer_settime(t.timer, 0, &later, NULL), EINVAL);
    CHECK(!timer_delete(targeted));
    run_until(SIGUSR1);
    verify(SIGUSR1, self, 19);
    CHECK(!timer_delete(t.timer) && !timer_delete(self) && !timer_delete(process));
    callback();
    puts("musl CPU timers passed");
    return 0;
}

static void full_queue(void) {
    const int sig = SIGRTMIN + 4;
    block(sig);
    for (int i = 0; i < 32; i++) {
        const union sigval v = { .sival_int = i };
        CHECK(!sigqueue(getpid(), sig, v));
    }
    timer_t timer = create_timer(CLOCK_MONOTONIC, sig, 77, 0);
    CHECK(!timer_settime(timer, TIMER_ABSTIME, &(struct itimerspec){ .it_value.tv_nsec = 1 }, NULL));
    for (int i = 0; i < 32; i++) {
        siginfo_t info = collect(sig);
        CHECK(info.si_code == SI_QUEUE && info.si_value.sival_int == i);
    }
    verify(sig, timer, 77);
    CHECK(!timer_delete(timer) && !pending(sig));
}

static volatile sig_atomic_t delivered;
static volatile sig_atomic_t last_id;
static volatile sig_atomic_t last_value;
static volatile sig_atomic_t last_overrun;

static void on_event(int sig, siginfo_t *info, void *context) {
    (void)context;
    if (sig != SIGUSR2 || info->si_code != SI_TIMER) _exit(98);
    last_id = info->si_timerid;
    last_value = info->si_value.sival_int;
    last_overrun = info->si_overrun;
    delivered = 1;
}

static void caught_timer(void) {
    sigset_t mask = block(SIGUSR2);
    struct sigaction act = { .sa_sigaction = on_event, .sa_flags = SA_SIGINFO };
    sigemptyset(&act.sa_mask);
    CHECK(!sigaction(SIGUSR2, &act, NULL));
    timer_t timer = create_timer(CLOCK_MONOTONIC, SIGUSR2, 99, 0);
    arm(timer, 1000000, 1000000);
    CHECK(!usleep(50000) && pending(SIGUSR2));
    arm(timer, 0, 0);
    CHECK(!sigprocmask(SIG_UNBLOCK, &mask, NULL));
    CHECK(delivered && last_value == 99 && last_id == timer_number(timer));
    CHECK(last_overrun >= 15 && last_overrun == timer_getoverrun(timer));
    CHECK(!timer_delete(timer));
}

int timer_after_exec(const char *number) {
    timer_t timer = (void *)(intptr_t)atoi(number);
    struct itimerspec spec;
    FAILS(timer_gettime(timer, &spec), EINVAL);
    CHECK(!pending(SIGUSR1));
    for (int i = 0; i <= 2; ++i) {
        struct itimerval before;
        CHECK(!setitimer(i, &(struct itimerval){0}, &before));
        CHECK(before.it_value.tv_sec > 0 && before.it_interval.tv_sec == 1);
    }
    return 57;
}

static void timer_inheritance(const char *image) {
    block(SIGUSR1);
    timer_t timer = create_timer(CLOCK_MONOTONIC, SIGUSR1, 55, 0);
    CHECK(!timer_settime(timer, TIMER_ABSTIME, &(struct itimerspec){ .it_value.tv_nsec = 1 }, NULL));
    CHECK(pending(SIGUSR1));
    const struct itimerval spec = { .it_value.tv_sec = 15, .it_interval.tv_sec = 1 };
    for (int i = 0; i <= 2; ++i) CHECK(!setitimer(i, &spec, NULL));
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        for (int i = 0; i <= 2; ++i) {
            struct itimerval state;
            CHECK(!getitimer(i, &state) && !timerisset(&state.it_value));
        }
        struct itimerspec state;
        FAILS(timer_gettime(timer, &state), EINVAL);
        CHECK(!pending(SIGUSR1));
        _exit(0);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    FAILS(execl("/absent", "absent", (char *)NULL), ENOENT);
    struct itimerspec remaining;
    CHECK(!timer_gettime(timer, &remaining) && pending(SIGUSR1));
    char id[20];
    snprintf(id, sizeof id, "%d", timer_number(timer));
    execl(image, image, "--timers-exec", id, (char *)NULL);
    _exit(99);
}

// Each thread holds four slots until all four have observed exhaustion.
// The same realtime signal must remain private to each target TID.
static void *timer_worker(void *arg) {
    pthread_barrier_t *barrier = arg;
    const int sig = SIGRTMIN + 3;
    const int tid = syscall(SYS_gettid);
    const struct itimerspec past = { .it_value.tv_nsec = 1 };
    for (int round = 0; round < 6; ++round) {
        timer_t group[4], spare;
        for (int i = 0; i < 4; ++i) {
            group[i] = create_timer(CLOCK_MONOTONIC, sig, tid + i, tid);
            CHECK(!timer_settime(group[i], TIMER_ABSTIME, &past, NULL));
        }
        pthread_barrier_wait(barrier);
        FAILS(timer_create(CLOCK_MONOTONIC, NULL, &spare), EAGAIN);
        pthread_barrier_wait(barrier);
        CHECK(!timer_delete(group[1]));
        for (int i = 0; i < 4; ++i) {
            if (i == 1) continue;
            verify(sig, group[i], tid + i);
            CHECK(!timer_delete(group[i]));
        }
        CHECK(!pending(sig));
        pthread_barrier_wait(barrier);
    }
    return NULL;
}

static void concurrent_timers(void) {
    pthread_barrier_t barrier;
    pthread_t threads[4];
    block(SIGRTMIN + 3);
    CHECK(!pthread_barrier_init(&barrier, NULL, 4));
    for (int i = 0; i < 4; ++i) CHECK(!pthread_create(&threads[i], NULL, timer_worker, &barrier));
    for (int i = 0; i < 4; ++i) CHECK(!pthread_join(threads[i], NULL));
    CHECK(!pthread_barrier_destroy(&barrier));
}

int test_timer_life(const char *image) {
    concurrent_timers();
    full_queue();
    caught_timer();
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        timer_inheritance(image);
        _exit(97);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == (57 << 8));
    for (int i = 0; i < 6; ++i) {
        child = fork();
        CHECK(child >= 0);
        if (!child) {
            block(SIGALRM);
            timer_t tick = create_timer(CLOCK_MONOTONIC, SIGALRM, 1, 0);
            arm(tick, 1, 1);
            _exit(0);
        }
        CHECK(waitpid(child, &status, 0) == child && !status);
    }
    puts("musl timer lifetime passed");
    return 0;
}

static long cpu_ns(clockid_t clock) {
    struct timespec ts;
    CHECK(!clock_gettime(clock, &ts));
    return ts.tv_sec * 1000000000L + ts.tv_nsec;
}

static void *running(void *arg) {
    atomic_int *done = arg;
    long limit = now() + 5000000;
    volatile unsigned n = 0;
    while (!atomic_load(done)) {
        for (int i = 0; i < 10000; ++i) ++n;
        CHECK(now() < limit);
    }
    return NULL;
}

int test_cpu_sleep(void) {
    clockid_t self;
    CHECK(!pthread_getcpuclockid(pthread_self(), &self));
    struct timespec req = { .tv_sec = 3 }, remaining = {0};
    CHECK(clock_nanosleep(self, 0, &req, NULL) == EINVAL);
    FAILS(syscall(SYS_clock_nanosleep, CLOCK_THREAD_CPUTIME_ID, 0, &req, NULL), EINVAL);
    CHECK(clock_nanosleep(CLOCK_PROCESS_CPUTIME_ID, TIMER_ABSTIME, &(struct timespec){0}, NULL) == 0);

    struct sigaction act = { .sa_handler = on_alarm };
    sigemptyset(&act.sa_mask);
    CHECK(!sigaction(SIGALRM, &act, NULL));
    const struct itimerval alarm_spec = { .it_value.tv_usec = 50000 };
    CHECK(!setitimer(ITIMER_REAL, &alarm_spec, NULL));
    CHECK(clock_nanosleep(CLOCK_PROCESS_CPUTIME_ID, 0, &req, &remaining) == EINTR);
    CHECK(alarms == 1 && remaining.tv_sec >= 2 && remaining.tv_sec <= 3);

    pthread_t worker;
    atomic_int done = 0;
    CHECK(!pthread_create(&worker, NULL, running, &done));
    clockid_t other;
    CHECK(!pthread_getcpuclockid(worker, &other));
    const long start = cpu_ns(CLOCK_PROCESS_CPUTIME_ID);
    req = (struct timespec){ .tv_nsec = 30000000 };
    CHECK(!clock_nanosleep(CLOCK_PROCESS_CPUTIME_ID, 0, &req, NULL));
    CHECK(cpu_ns(CLOCK_PROCESS_CPUTIME_ID) - start >= req.tv_nsec);
    const long deadline = cpu_ns(other) + 30000000;
    req = (struct timespec){ .tv_sec = deadline / 1000000000, .tv_nsec = deadline % 1000000000 };
    CHECK(!clock_nanosleep(other, TIMER_ABSTIME, &req, NULL));
    CHECK(cpu_ns(other) >= deadline);
    atomic_store(&done, 1);
    CHECK(!pthread_join(worker, NULL));
    CHECK(clock_nanosleep(other, 0, &(struct timespec){ .tv_sec = 3 }, NULL) == EINVAL);
    puts("musl CPU sleeps passed");
    return 0;
}
