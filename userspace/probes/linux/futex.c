/* Linux futex ABI tests. Deadline bounds make lost wakes visible at the caller. */
#define _GNU_SOURCE
#include <errno.h>
#include <limits.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "futex line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        _exit(1); \
    } \
} while (0)

enum {
    WAIT = 0, WAKE = 1, REQUEUE = 3, CMP_REQUEUE = 4, WAKE_OP = 5,
    WAIT_BITSET = 9, WAKE_BITSET = 10, PRIVATE = 128, REALTIME = 256
};

#define FUTEX(p, op, val, arg, dst, bits) syscall(SYS_futex, (p), (op), (val), (arg), (dst), (bits))

static struct timespec deadline(void) {
    struct timespec ts;
    CHECK(!clock_gettime(CLOCK_MONOTONIC, &ts));
    ts.tv_sec += 3;
    return ts;
}

static void pause_until(struct timespec end) {
    struct timespec now;
    CHECK(!sched_yield() && !clock_gettime(CLOCK_MONOTONIC, &now));
    CHECK(now.tv_sec < end.tv_sec || (now.tv_sec == end.tv_sec && now.tv_nsec < end.tv_nsec));
}

static void errors(void) {
    int word = 1;
    struct timespec zero = {0}, invalid = {0, 1000000000}, short_wait = {0, 2000000};
    CHECK(FUTEX(&word, WAIT, 0, 0, 0, 0) == -1 && errno == EAGAIN);
    CHECK(FUTEX(NULL, WAIT, 0, 0, 0, 0) == -1 && errno == EFAULT);
    CHECK(FUTEX((char *)&word + 1, WAIT, 1, 0, 0, 0) == -1 && errno == EINVAL);
    CHECK(FUTEX(&word, WAIT, 1, 1, 0, 0) == -1 && errno == EFAULT);
    CHECK(FUTEX(&word, WAIT, 1, &invalid, 0, 0) == -1 && errno == EINVAL);
    CHECK(FUTEX(&word, WAIT, 1, &zero, 0, 0) == -1 && errno == ETIMEDOUT);
    CHECK(FUTEX(&word, WAIT | PRIVATE, 1, &short_wait, 0, 0) == -1 && errno == ETIMEDOUT);
    CHECK(FUTEX(&word, WAIT_BITSET | REALTIME, 1, &zero, 0, 1) == -1 && errno == ETIMEDOUT);
    CHECK(FUTEX(&word, WAIT_BITSET, 1, &zero, 0, 0) == -1 && errno == EINVAL);
    CHECK(FUTEX(&word, WAKE_BITSET, 1, 0, 0, 0) == -1 && errno == EINVAL);
    CHECK(FUTEX(&word, 31, 0, 0, 0, 0) == -1 && errno == ENOSYS);
    CHECK(FUTEX(&word, WAKE, 8, 0, 0, 0) == 0);
    CHECK(syscall(SYS_set_robust_list, 0, 1) == -1 && errno == EINVAL);
    CHECK(syscall(SYS_sched_getaffinity, 0, 1, &word) == -1 && errno == EINVAL);
    CHECK(syscall(SYS_getcpu, 1, 0, 0) == -1 && errno == EFAULT);
}

static int from = 42, to;
static atomic_uint completed;

static void *wait_for_bit(void *value) {
    const unsigned bit = (uintptr_t)value;
    struct timespec end = deadline();
    CHECK(FUTEX(&from, WAIT_BITSET | PRIVATE, 42, &end, 0, bit) == 0);
    atomic_fetch_or(&completed, bit);
    return value;
}

static void requeue(void) {
    pthread_t threads[3];
    for (unsigned i = 0; i < 3; i++)
        CHECK(!pthread_create(&threads[i], NULL, wait_for_bit, (void *)(uintptr_t)(1U << i)));
    CHECK(FUTEX(&from, CMP_REQUEUE | PRIVATE, 0, 3, &to, 99) == -1 && errno == EAGAIN);
    int moved = 0;
    struct timespec end = deadline();
    while (moved < 3) {
        long n = FUTEX(&from, CMP_REQUEUE | PRIVATE, 0, 3, &to, 42);
        CHECK(n >= 0 && n <= 3 - moved);
        moved += n;
        pause_until(end);
    }
    CHECK(FUTEX(&from, WAKE | PRIVATE, 3, 0, 0, 0) == 0);
    CHECK(FUTEX(&to, WAKE_BITSET | PRIVATE, 3, 0, 0, 8) == 0);
    CHECK(FUTEX(&to, WAKE_BITSET | PRIVATE, 2, 0, 0, 2) == 1);
    while (atomic_load(&completed) != 2) pause_until(end);
    CHECK(FUTEX(&to, WAKE | PRIVATE, 1, 0, 0, 0) == 1);
    CHECK(FUTEX(&to, WAKE | PRIVATE, INT_MAX, 0, 0, 0) == 1);
    for (unsigned i = 0; i < 3; i++) CHECK(!pthread_join(threads[i], NULL));
    CHECK(atomic_load(&completed) == 7);
}

/* Move the waiters first so neither wake depends on scheduling order. */
static void wake_op(void) {
    int other = 13;
    atomic_store(&completed, 0);
    pthread_t threads[3];
    for (unsigned i = 0; i < 3; i++)
        CHECK(!pthread_create(&threads[i], NULL, wait_for_bit, (void *)(uintptr_t)(1U << i)));
    struct timespec end = deadline();
    for (int i = 0; i < 3; i++) {
        long n;
        int *dst = i ? &other : &to;
        while (!(n = FUTEX(&from, REQUEUE | PRIVATE, 0, 1, dst, 0))) pause_until(end);
        CHECK(n == 1);
    }
    /* Add -1, compare the previous value with 12. Only the first queue wakes. */
    CHECK(FUTEX(&to, WAKE_OP | PRIVATE, 1, 1, &other, 0x10fff00c) == 1 && other == 12);
    CHECK(FUTEX(&other, REQUEUE | PRIVATE, 0, 1, &to, 0) == 1);
    /* Set bit 5. Both queues wake because the previous value was 12. */
    CHECK(FUTEX(&to, WAKE_OP | PRIVATE, 1, 1, &other, 0xa000500c) == 2 && other == 44);
    for (unsigned i = 0; i < 3; i++) CHECK(!pthread_join(threads[i], NULL));
    CHECK(atomic_load(&completed) == 7);
    CHECK(FUTEX(&from, WAKE_OP | PRIVATE, 1, 1, NULL, 0) == -1 && errno == EFAULT);
    CHECK(FUTEX(&from, WAKE_OP | PRIVATE, 1, 1, (char *)&other + 1, 0) == -1 && errno == EINVAL);
}

struct robust_head {
    uintptr_t next;
    long offset;
    uintptr_t pending;
};

struct lock_node {
    uintptr_t next;
    unsigned owner;
};

struct shared_data {
    int gate, next;
    struct lock_node held, pending, foreign;
};

/* Verify a process-shared key survives fork, a private key cannot reach it,
 * and an exiting owner's registered list cannot clear another TID. */
static void shared(void) {
    struct shared_data *data = mmap(NULL, 4096, PROT_READ | PROT_WRITE,
                                    MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    CHECK(data != MAP_FAILED);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        struct robust_head head = { (uintptr_t)&data->held, offsetof(struct lock_node, owner),
                                    (uintptr_t)&data->pending };
        data->held = (struct lock_node){ (uintptr_t)&data->foreign, getpid() | 0x80000000U };
        data->foreign = (struct lock_node){ (uintptr_t)&head, getppid() };
        data->pending.owner = getpid();
        CHECK(!syscall(SYS_set_robust_list, &head, sizeof head));
        struct robust_head *result = NULL;
        size_t length = 0;
        CHECK(!syscall(SYS_get_robust_list, 0, &result, &length));
        CHECK(result == &head && length == sizeof head);
        struct timespec timeout = {3, 0};
        CHECK(!FUTEX(&data->gate, WAIT, 0, &timeout, 0, 0));
        syscall(SYS_exit, 23);
        _exit(99);
    }
    struct timespec end = deadline();
    while (1) {
        long n = FUTEX(&data->gate, REQUEUE, 0, 1, &data->next, 0);
        CHECK(n == 0 || n == 1);
        if (n == 1) break;
        pause_until(end);
    }
    CHECK(FUTEX(&data->next, WAKE | PRIVATE, 1, 0, 0, 0) == 0);
    CHECK(FUTEX(&data->next, WAKE, 1, 0, 0, 0) == 1);
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 23);
    CHECK(data->held.owner == 0xc0000000U && data->pending.owner == 0x40000000U);
    CHECK(data->foreign.owner == (unsigned)getpid());
    CHECK(!munmap(data, 4096));
}

static atomic_int target;
static _Thread_local volatile sig_atomic_t received;
static _Thread_local char alternate[16384];

static void handler(int sig) {
    char here;
    const uintptr_t location = (uintptr_t)&here;
    received = sig == SIGUSR1 && location >= (uintptr_t)alternate &&
               location < (uintptr_t)alternate + sizeof alternate ? 1 : -1;
}

static void *interrupted(void *unused) {
    stack_t stack = { .ss_sp = alternate, .ss_size = sizeof alternate };
    CHECK(!sigaltstack(&stack, NULL));
    atomic_store(&target, syscall(SYS_gettid));
    struct timespec timeout = {3, 0};
    CHECK(FUTEX(&from, WAIT | PRIVATE, 42, &timeout, 0, 0) == -1 && errno == EINTR);
    CHECK(received == 1);
    return unused;
}

static void interrupt_wait(void) {
    struct sigaction sa = { .sa_handler = handler, .sa_flags = SA_ONSTACK };
    CHECK(!sigaction(SIGUSR1, &sa, NULL));
    pthread_t thread;
    CHECK(!pthread_create(&thread, NULL, interrupted, NULL));
    struct timespec end = deadline();
    while (!atomic_load(&target)) pause_until(end);
    while (FUTEX(&from, REQUEUE | PRIVATE, 0, 1, &to, 0) == 0) pause_until(end);
    int tid = atomic_load(&target);
    CHECK(syscall(SYS_tgkill, getpid() + 1, tid, 0) == -1 && errno == ESRCH);
    CHECK(!syscall(SYS_tgkill, getpid(), tid, SIGUSR1));
    CHECK(!pthread_join(thread, NULL) && !received);
    CHECK(syscall(SYS_tkill, tid, 0) == -1 && errno == ESRCH);
    CHECK(!FUTEX(&to, WAKE | PRIVATE, 1, 0, 0, 0));
    stack_t current;
    CHECK(!sigaltstack(NULL, &current) && (current.ss_flags & SS_DISABLE));
}

static atomic_int restarting;
static atomic_int handled;

static void restart_handler(int sig) {
    if (sig == SIGUSR2) atomic_fetch_add(&handled, 1);
}

static void *restart_wait(void *unused) {
    sigset_t set;
    sigemptyset(&set);
    sigaddset(&set, SIGUSR2);
    CHECK(!pthread_sigmask(SIG_UNBLOCK, &set, NULL));
    atomic_store(&restarting, 1);
    CHECK(!FUTEX(&from, WAIT | PRIVATE, 42, 0, 0, 0));
    CHECK(atomic_load(&handled) == 1);
    return unused;
}

/* A process-directed signal must choose the unmasked worker. Move the
 * original waiter away first so a wake on "from" proves syscall restart. */
static void process_signal(void) {
    sigset_t set, saved;
    sigemptyset(&set);
    sigaddset(&set, SIGUSR2);
    CHECK(!pthread_sigmask(SIG_BLOCK, &set, &saved));
    struct sigaction sa = { .sa_handler = restart_handler, .sa_flags = SA_RESTART };
    CHECK(!sigaction(SIGUSR2, &sa, NULL));
    pthread_t thread;
    CHECK(!pthread_create(&thread, NULL, restart_wait, NULL));
    struct timespec end = deadline();
    while (!atomic_load(&restarting)) pause_until(end);
    while (FUTEX(&from, REQUEUE | PRIVATE, 0, 1, &to, 0) == 0) pause_until(end);
    CHECK(!kill(getpid(), SIGUSR2));
    while (!atomic_load(&handled)) pause_until(end);
    while (FUTEX(&from, WAKE | PRIVATE, 1, 0, 0, 0) == 0) pause_until(end);
    CHECK(!pthread_join(thread, NULL));
    CHECK(!FUTEX(&to, WAKE | PRIVATE, 1, 0, 0, 0));
    CHECK(!pthread_sigmask(SIG_SETMASK, &saved, NULL));
}

void test_futex_vector(void);

int test_futex(void) {
    errors();
    test_futex_vector();
    requeue();
    wake_op();
    shared();
    interrupt_wait();
    process_signal();
    puts("musl futex passed");
    return 0;
}
