/* Linux futex_waitv checks shared by glibc and musl. Requeue the final
 * address to observe registration without guessing a scheduling delay. */
#define _GNU_SOURCE
#include <errno.h>
#include <linux/futex.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "waitv line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        _exit(1); \
    } \
} while (0)

static struct timespec deadline(void) {
    struct timespec end;
    CHECK(!clock_gettime(CLOCK_MONOTONIC, &end));
    end.tv_sec += 4;
    return end;
}

static long wait_for_pair(unsigned *words, unsigned flags) {
    struct futex_waitv list[] = {
        { .uaddr = (uintptr_t)&words[0], .flags = FUTEX_32 | FUTEX_PRIVATE_FLAG },
        { .uaddr = (uintptr_t)&words[1], .flags = FUTEX_32 | flags },
    };
    struct timespec end = deadline();
    return syscall(SYS_futex_waitv, list, 2, 0, &end, CLOCK_MONOTONIC);
}

static void move_last(unsigned *words, unsigned flags) {
    struct timespec end = deadline(), now;
    for (;;) {
        long n = syscall(SYS_futex, &words[1], FUTEX_CMP_REQUEUE | flags, 0, 1, &words[2], 0);
        if (n == 1) return;
        CHECK(n == 0 && !sched_yield() && !clock_gettime(CLOCK_MONOTONIC, &now));
        CHECK(now.tv_sec < end.tv_sec || (now.tv_sec == end.tv_sec && now.tv_nsec < end.tv_nsec));
    }
}

static void *waiter(void *arg) {
    long result = wait_for_pair(arg, FUTEX_PRIVATE_FLAG);
    if (result == -1 && errno == EINTR) return NULL;
    CHECK(result == 1);
    return arg;
}

static volatile sig_atomic_t handled;

static void interrupt(int sig) {
    handled = sig == SIGUSR1;
}

static void private_pair(void) {
    unsigned words[3] = {0};
    struct sigaction action = {.sa_handler = interrupt}, previous;
    CHECK(!sigemptyset(&action.sa_mask));
    CHECK(!sigaction(SIGUSR1, &action, &previous));
    for (int signal_waiter = 0; signal_waiter <= 1; ++signal_waiter) {
        pthread_t thread;
        CHECK(!pthread_create(&thread, NULL, waiter, words));
        move_last(words, FUTEX_PRIVATE_FLAG);
        if (signal_waiter) {
            CHECK(!pthread_kill(thread, SIGUSR1));
        } else {
            /* Both wake keys belong to the same sleeping thread. */
            int op = FUTEX_OP(FUTEX_OP_SET, 0, FUTEX_OP_CMP_EQ, 0);
            CHECK(syscall(SYS_futex, &words[2], FUTEX_WAKE_OP_PRIVATE, 1, 1, &words[0], op) == 1);
        }
        void *result;
        CHECK(!pthread_join(thread, &result));
        CHECK(handled == signal_waiter && result == (signal_waiter ? NULL : words));
        for (int i = 0; i < 3; ++i)
            CHECK(!syscall(SYS_futex, &words[i], FUTEX_WAKE_PRIVATE, 1, 0, 0, 0));
    }
    CHECK(!sigaction(SIGUSR1, &previous, NULL));
}

static void shared_pair(void) {
    unsigned *words = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    CHECK(words != MAP_FAILED);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) _exit(wait_for_pair(words, 0) == 1 ? 0 : 1);
    move_last(words, 0);
    CHECK(!syscall(SYS_futex, &words[0], FUTEX_WAKE_PRIVATE, 1, 0, 0, 0));
    CHECK(!syscall(SYS_futex, &words[2], FUTEX_WAKE_PRIVATE, 1, 0, 0, 0));
    CHECK(syscall(SYS_futex, &words[2], FUTEX_WAKE, 1, 0, 0, 0) == 1);
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(!munmap(words, 4096));
}

void test_futex_vector(void) {
    private_pair();
    shared_pair();
}
