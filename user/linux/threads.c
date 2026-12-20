/* Linux pthread probes shared by the static and dynamic musl images. */
#define _GNU_SOURCE
#include <errno.h>
#include <fenv.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "threads line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        _exit(1); \
    } \
} while (0)

enum { workers = 6, rounds = 96 };
static pthread_once_t once = PTHREAD_ONCE_INIT;
static pthread_key_t key;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t arrived = PTHREAD_COND_INITIALIZER;
static pthread_cond_t start = PTHREAD_COND_INITIALIZER;
static pthread_barrier_t barrier;
static unsigned ready, running, total, initialized;
static atomic_uint destructors;
static _Thread_local volatile int local = 17;
static _Thread_local volatile int empty;

struct worker {
    unsigned index;
    pid_t pid, tid;
    unsigned cpu;
    int (*dso_add)(int);
};

static void setup(void) { initialized++; }

static void finish(void *data) {
    struct worker *w = data;
    CHECK(local == (int)w->index && empty == local + 1);
    CHECK(syscall(SYS_gettid) == w->tid);
    atomic_fetch_add(&destructors, 1);
}

static void *run(void *arg) {
    struct worker *w = arg;
    w->tid = syscall(SYS_gettid);
    CHECK(getpid() == w->pid && w->tid > 0 && w->tid != w->pid);
    unsigned node = 99;
    unsigned long mask = 0;
    CHECK(syscall(SYS_getcpu, &w->cpu, &node, 0) == 0 && node == 0 && w->cpu < 64);
    CHECK(syscall(SYS_sched_getaffinity, 0, sizeof mask, &mask) == (long)sizeof mask);
    CHECK(mask == (1UL << w->cpu));
    CHECK(local == 17 && empty == 0);
    local = (int)w->index;
    empty = local + 1;
    if (w->dso_add) CHECK(w->dso_add(local) == 10 + local);
    CHECK(!pthread_setspecific(key, w));
    CHECK(!pthread_once(&once, setup));
    sigset_t mask_now;
    CHECK(!pthread_sigmask(SIG_SETMASK, NULL, &mask_now) && sigismember(&mask_now, SIGUSR2));
    CHECK(!pthread_sigmask(SIG_UNBLOCK, &mask_now, NULL));
    const int mode = w->index % 2 ? FE_DOWNWARD : FE_UPWARD;
    CHECK(!fesetround(mode));
    CHECK(!pthread_mutex_lock(&lock));
    ready++;
    CHECK(!pthread_cond_signal(&arrived));
    while (!running) CHECK(!pthread_cond_wait(&start, &lock));
    CHECK(!pthread_mutex_unlock(&lock));
    const int b = pthread_barrier_wait(&barrier);
    CHECK(!b || b == PTHREAD_BARRIER_SERIAL_THREAD);
    for (unsigned i = 0; i < rounds; i++) {
        CHECK(!pthread_mutex_lock(&lock));
        total++;
        CHECK(!pthread_mutex_unlock(&lock));
        if ((i & 15) == 0) {
            errno = 1000 + local;
            CHECK(!sched_yield() && errno == 1000 + local);
            CHECK(pthread_getspecific(key) == w && fegetround() == mode);
        }
    }
    if (w->dso_add) CHECK(w->dso_add(0) == 10 + local);
    return w;
}

static void *leave_locked(void *arg) {
    CHECK(!pthread_mutex_lock(arg));
    return NULL;
}

static void owner_death(void) {
    pthread_mutexattr_t attr;
    pthread_mutex_t mutex;
    pthread_t thread;
    CHECK(!pthread_mutexattr_init(&attr));
    CHECK(!pthread_mutexattr_setrobust(&attr, PTHREAD_MUTEX_ROBUST));
    CHECK(!pthread_mutex_init(&mutex, &attr));
    CHECK(!pthread_mutexattr_destroy(&attr));
    CHECK(!pthread_create(&thread, NULL, leave_locked, &mutex));
    CHECK(!pthread_join(thread, NULL));
    CHECK(pthread_mutex_lock(&mutex) == EOWNERDEAD);
    CHECK(!pthread_mutex_consistent(&mutex));
    CHECK(!pthread_mutex_unlock(&mutex) && !pthread_mutex_destroy(&mutex));
}

static atomic_int entered;
static atomic_int cleaned;

static void cleanup(void *unused) {
    (void)unused;
    atomic_store(&cleaned, 1);
}

static void *cancellable(void *arg) {
    char c;
    pthread_cleanup_push(cleanup, NULL);
    atomic_store(&entered, 1);
    read(*(int *)arg, &c, 1);
    pthread_cleanup_pop(0);
    return NULL;
}

static void cancellation(void) {
    int fds[2];
    CHECK(!pipe(fds));
    pthread_t thread;
    CHECK(!pthread_create(&thread, NULL, cancellable, &fds[0]));
    while (!atomic_load(&entered)) CHECK(!sched_yield());
    CHECK(!pthread_cancel(thread));
    void *result;
    CHECK(!pthread_join(thread, &result) && result == PTHREAD_CANCELED);
    CHECK(atomic_load(&cleaned));
    CHECK(!close(fds[0]) && !close(fds[1]));
}

int test_threads(int (*dso_add)(int)) {
    pthread_t threads[workers];
    struct worker args[workers];
    sigset_t set, old;
    sigemptyset(&set);
    sigaddset(&set, SIGUSR2);
    CHECK(!pthread_sigmask(SIG_BLOCK, &set, &old));
    CHECK(!pthread_key_create(&key, finish));
    CHECK(!pthread_barrier_init(&barrier, NULL, workers));
    const pid_t pid = getpid();
    for (unsigned i = 0; i < workers; i++) {
        args[i] = (struct worker){ .index = i + 1, .pid = pid, .dso_add = dso_add };
        CHECK(!pthread_create(&threads[i], NULL, run, &args[i]));
    }
    CHECK(!pthread_mutex_lock(&lock));
    while (ready < workers) CHECK(!pthread_cond_wait(&arrived, &lock));
    unsigned long cpus = 0;
    for (unsigned i = 0; i < workers; i++) {
        CHECK(!pthread_kill(threads[i], 0));
        cpus |= 1UL << args[i].cpu;
        for (unsigned j = 0; j < i; j++) CHECK(args[j].tid != args[i].tid);
    }
    CHECK(!pthread_sigmask(SIG_SETMASK, NULL, &set) && sigismember(&set, SIGUSR2));
    CHECK(!pthread_sigmask(SIG_SETMASK, &old, NULL));
    running = 1;
    CHECK(!pthread_cond_broadcast(&start));
    CHECK(!pthread_mutex_unlock(&lock));
    for (unsigned i = 0; i < workers; i++) {
        void *result;
        CHECK(!pthread_join(threads[i], &result) && result == &args[i]);
    }
    CHECK(!pthread_key_delete(key) && !pthread_barrier_destroy(&barrier));
    CHECK(total == rounds * workers && initialized == 1 && atomic_load(&destructors) == workers);
    CHECK(local == 17 && empty == 0 && fegetround() == FE_TONEAREST);
    if (dso_add) CHECK(dso_add(0) == 10);
    owner_death();
    cancellation();
    printf("musl pthreads passed threads=%u cpus=%d increments=%u\n", workers, __builtin_popcountl(cpus), total);
    return 0;
}
