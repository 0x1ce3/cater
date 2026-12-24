/* Linux ABI checks for the GNU loader, NPTL and process startup.
 * Workers share a single test state until every join has completed. */
#define _GNU_SOURCE
#include <errno.h>
#include <gnu/libc-version.h>
#include <linux/sched.h>
#include <pthread.h>
#include <stdint.h>
#include <sched.h>
#include <semaphore.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/auxv.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "glibc line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        _exit(1); \
    } \
} while (0)

enum { workers = 4, iterations = 128 };
static _Thread_local int local = 23;

struct group {
    pthread_mutex_t lock;
    pthread_cond_t ready, release;
    pthread_barrier_t barrier;
    unsigned waiting, count;
    int go;
};

static void *worker(void *data) {
    struct group *g = data;
    CHECK(local == 23 && getpid() != gettid());
    local = gettid();
    CHECK(!pthread_mutex_lock(&g->lock));
    g->waiting++;
    CHECK(!pthread_cond_signal(&g->ready));
    while (!g->go) CHECK(!pthread_cond_wait(&g->release, &g->lock));
    CHECK(!pthread_mutex_unlock(&g->lock));
    int rc = pthread_barrier_wait(&g->barrier);
    CHECK(!rc || rc == PTHREAD_BARRIER_SERIAL_THREAD);
    for (int i = 0; i < iterations; i++) {
        CHECK(!pthread_mutex_lock(&g->lock));
        g->count++;
        CHECK(!pthread_mutex_unlock(&g->lock));
    }
    CHECK(local == gettid());
    return data;
}

static void *abandon(void *mutex) {
    CHECK(!pthread_mutex_lock(mutex));
    return NULL;
}

struct rendezvous {
    pthread_rwlock_t lock;
    sem_t started;
    unsigned value;
};

static void *reader(void *arg) {
    struct rendezvous *r = arg;
    CHECK(pthread_rwlock_tryrdlock(&r->lock) == EBUSY);
    CHECK(!sem_post(&r->started));
    CHECK(!pthread_rwlock_rdlock(&r->lock));
    CHECK(r->value == 39);
    CHECK(!pthread_rwlock_unlock(&r->lock));
    return NULL;
}

static void rendezvous(void) {
    struct rendezvous r = { .lock = PTHREAD_RWLOCK_INITIALIZER };
    struct timespec now;
    pthread_t thread;
    CHECK(!sem_init(&r.started, 0, 0));
    CHECK(!clock_gettime(CLOCK_REALTIME, &now));
    CHECK(sem_timedwait(&r.started, &now) == -1 && errno == ETIMEDOUT);
    CHECK(!pthread_rwlock_wrlock(&r.lock));
    CHECK(!pthread_create(&thread, NULL, reader, &r));
    CHECK(!sem_wait(&r.started));
    r.value = 39;
    CHECK(!pthread_rwlock_unlock(&r.lock));
    CHECK(!pthread_join(thread, NULL));
    CHECK(!sem_destroy(&r.started));
    CHECK(!pthread_rwlock_destroy(&r.lock));
}

static void threads(void) {
    struct group g = {
        .lock = PTHREAD_MUTEX_INITIALIZER,
        .ready = PTHREAD_COND_INITIALIZER,
        .release = PTHREAD_COND_INITIALIZER,
    };
    pthread_t group[workers];
    CHECK(!pthread_barrier_init(&g.barrier, NULL, workers));
    for (int i = 0; i < workers; i++) {
        int rc = pthread_create(&group[i], NULL, worker, &g);
        if (rc) fprintf(stderr, "pthread_create returned %d\n", rc);
        CHECK(!rc);
    }
    CHECK(!pthread_mutex_lock(&g.lock));
    while (g.waiting != workers) CHECK(!pthread_cond_wait(&g.ready, &g.lock));
    g.go = 1;
    CHECK(!pthread_cond_broadcast(&g.release));
    CHECK(!pthread_mutex_unlock(&g.lock));
    for (int i = 0; i < workers; i++) {
        void *result = NULL;
        CHECK(!pthread_join(group[i], &result) && result == &g);
    }
    CHECK(local == 23 && g.count == workers * iterations);
    CHECK(!pthread_barrier_destroy(&g.barrier));
    CHECK(!pthread_mutex_destroy(&g.lock));
    CHECK(!pthread_cond_destroy(&g.ready) && !pthread_cond_destroy(&g.release));

    pthread_mutexattr_t attr;
    pthread_mutex_t mutex;
    CHECK(!pthread_mutexattr_init(&attr));
    CHECK(!pthread_mutexattr_setrobust(&attr, PTHREAD_MUTEX_ROBUST));
    CHECK(!pthread_mutex_init(&mutex, &attr));
    CHECK(!pthread_mutexattr_destroy(&attr));
    CHECK(!pthread_create(&group[0], NULL, abandon, &mutex));
    CHECK(!pthread_join(group[0], NULL));
    CHECK(pthread_mutex_lock(&mutex) == EOWNERDEAD);
    CHECK(!pthread_mutex_consistent(&mutex));
    CHECK(!pthread_mutex_unlock(&mutex));
    CHECK(!pthread_mutex_destroy(&mutex));
    rendezvous();
    puts("glibc threads passed");
}

void test_futex_vector(void);

/* The child has a new TLS base. Do not run libc cleanup with this test
 * record in place of NPTL's descriptor. FS:0 also points at the record. */
__attribute__((noinline, noreturn)) static void check_tls(void *expected) {
    syscall(SYS_exit_group, __builtin_thread_pointer() == expected ? 33 : 34);
    __builtin_unreachable();
}

static void clone_tls(void) {
    void *record __attribute__((aligned(16))) = &record;
    struct clone_args args = {
        .flags = CLONE_SETTLS,
        .exit_signal = SIGCHLD,
        .tls = (uintptr_t)&record,
    };
    long pid = syscall(SYS_clone3, &args, sizeof args);
    if (!pid) check_tls(&record);
    CHECK(pid > 0);
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 33);
    CHECK(local == 23);
}

static void processes(void) {
    clone_tls();
    int status;
    local = 77;
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        CHECK(local == 77 && getpid() == gettid());
        local = 2;
        _exit(19);
    }
    CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 19);
    CHECK(local == 77);
    char *const args[] = {"busybox", "true", NULL};
    CHECK(!posix_spawn(&pid, "/usr/gnu/busybox", NULL, NULL, args, environ));
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(posix_spawn(&pid, "/no-such-program", NULL, NULL, args, environ) == ENOENT);
    puts("glibc processes passed");
}

int main(int argc, char **argv) {
    CHECK(!strcmp(gnu_get_libc_version(), "2.41"));
    CHECK(getauxval(AT_BASE) && getauxval(AT_ENTRY) && getauxval(AT_PAGESZ) == 4096);
    CHECK(getpid() == gettid() && local == 23);
    if (argc == 1) {
        volatile char *bytes = calloc(129, 4096);
        CHECK(bytes && !bytes[128 * 4096]);
        bytes[0] = 1;
        free((void *)bytes);
        puts("glibc 2.41 startup passed");
    } else if (argc == 2 && !strcmp(argv[1], "--threads")) {
        threads();
    } else if (argc == 2 && !strcmp(argv[1], "--processes")) {
        processes();
    } else if (argc == 2 && !strcmp(argv[1], "--waitv")) {
        test_futex_vector();
        puts("glibc vector waits passed");
    } else return 2;
    return 0;
}
