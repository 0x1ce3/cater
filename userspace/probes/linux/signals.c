/* Linux userspace integration probes. Use only musl entry points and the
 * Linux ABI. Handlers report results via sig_atomic_t rather than stdio. */
#define _GNU_SOURCE
#include <errno.h>
#include <fenv.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "signals line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        return 1; \
    } \
} while (0)

#if defined(__x86_64__)
_Static_assert(offsetof(ucontext_t, uc_mcontext) == 40, "machine context");
#else
_Static_assert(offsetof(ucontext_t, uc_mcontext) == 176, "machine context");
#endif
_Static_assert(sizeof(siginfo_t) == 128, "siginfo");

#if defined(__x86_64__)
#define SAVED_PC(ctx) ((ctx)->uc_mcontext.gregs[REG_RIP])
#define SAVED_THREAD(ctx) (__builtin_thread_pointer() && (ctx)->uc_mcontext.gregs[REG_RSP])
#define BREAKPOINT "int3"
#elif defined(__aarch64__)
#define SAVED_PC(ctx) ((ctx)->uc_mcontext.pc)
/* AArch64 keeps TLS outside the general register array. */
#define SAVED_THREAD(ctx) (__builtin_thread_pointer() && (ctx)->uc_mcontext.sp)
#define BREAKPOINT "brk #0"
#elif defined(__riscv)
#define SAVED_PC(ctx) ((ctx)->uc_mcontext.__gregs[REG_PC])
#define SAVED_THREAD(ctx) ((ctx)->uc_mcontext.__gregs[REG_TP])
#define BREAKPOINT ".option push\n.option norvc\nebreak\n.option pop"
#endif

static unsigned char alternate[16384] __attribute__((aligned(16)));
static volatile sig_atomic_t hits, failed, nested, sender, child_status;
static _Thread_local volatile sig_atomic_t sentinel = 4242;

static void count(int sig) {
    if (sig != SIGUSR1 && sig != SIGPIPE) failed = 1;
    hits++;
}

static void observe(int sig, siginfo_t *info, void *raw) {
    ucontext_t *ctx = raw;
    sigset_t active;
    stack_t stack;
    int original = errno;
    uintptr_t local = (uintptr_t)&active;
    if (sig != SIGUSR1 || info->si_signo != sig || info->si_pid != getpid() ||
        info->si_uid != 0 || !SAVED_PC(ctx) ||
        !SAVED_THREAD(ctx) || sentinel != 4242 ||
        local < (uintptr_t)alternate || local >= (uintptr_t)(alternate + sizeof alternate) ||
        sigaltstack(NULL, &stack) || stack.ss_flags != SS_ONSTACK ||
        sigprocmask(SIG_SETMASK, NULL, &active) || !sigismember(&active, SIGUSR1) ||
        !sigismember(&active, SIGUSR2) || sigismember(&active, SIGKILL) ||
        sigismember(&ctx->uc_sigmask, SIGUSR2) || fegetround() != FE_DOWNWARD ||
        fesetround(FE_UPWARD))
        failed = 1;
    stack.ss_flags = SS_DISABLE;
    if (sigaltstack(&stack, NULL) != -1 || errno != EPERM) failed = 1;
    hits++;
    errno = original;
}

static void recurse(int sig) {
    hits++;
    if (hits == 1) {
        if (kill(getpid(), sig) != 0 || hits != 2) failed = 1;
    } else if (hits == 2) nested = 1;
}

static void breakpoint(int sig, siginfo_t *info, void *raw) {
    ucontext_t *ctx = raw;
    if (sig != SIGTRAP || info->si_signo != sig ||
        (uintptr_t)info->si_addr != (uintptr_t)SAVED_PC(ctx)) failed = 1;
#if !defined(__x86_64__)
    /* INT3 already saved the address following the breakpoint. */
    SAVED_PC(ctx) += 4;
#endif
    hits++;
}

static void child_info(int sig, siginfo_t *info, void *raw) {
    (void)raw;
    if (sig != SIGCHLD || info->si_code != CLD_EXITED) failed = 1;
    sender = info->si_pid;
    child_status = info->si_status;
}

static int contexts(void) {
    stack_t stack = { .ss_sp = alternate, .ss_size = sizeof alternate }, old;
    CHECK(sigaltstack(&stack, &old) == 0 && old.ss_flags == SS_DISABLE);
    struct sigaction action = { .sa_sigaction = observe, .sa_flags = SA_SIGINFO | SA_ONSTACK };
    sigaddset(&action.sa_mask, SIGUSR2);
    sigaddset(&action.sa_mask, SIGKILL);
    CHECK(sigaction(SIGUSR1, &action, NULL) == 0);
    struct sigaction actual;
    CHECK(sigaction(SIGUSR1, NULL, &actual) == 0 && actual.sa_sigaction == observe);
    CHECK(sigismember(&actual.sa_mask, SIGUSR2) && !sigismember(&actual.sa_mask, SIGKILL));
    CHECK(fesetround(FE_DOWNWARD) == 0);
    CHECK(raise(SIGUSR1) == 0 && hits == 1 && !failed);
    CHECK(syscall(SYS_tgkill, getpid(), getpid(), SIGUSR1) == 0 && hits == 2 && !failed);
    CHECK(fegetround() == FE_DOWNWARD && sentinel == 4242);
    CHECK(fesetround(FE_TONEAREST) == 0);
    CHECK(sigaltstack(&old, &stack) == 0 && stack.ss_flags == 0);
    CHECK(stack.ss_sp == alternate && stack.ss_size == sizeof alternate);

    hits = 0;
    action = (struct sigaction){ .sa_handler = recurse, .sa_flags = SA_NODEFER };
    CHECK(sigaction(SIGUSR1, &action, NULL) == 0);
    CHECK(kill(getpid(), SIGUSR1) == 0 && nested && hits == 2 && !failed);
    action = (struct sigaction){ .sa_sigaction = breakpoint, .sa_flags = SA_RESETHAND | SA_SIGINFO };
    CHECK(sigaction(SIGTRAP, &action, NULL) == 0);
    __asm__ volatile (BREAKPOINT ::: "memory");
    CHECK(hits == 3 && !failed);
    CHECK(sigaction(SIGTRAP, NULL, &actual) == 0 && actual.sa_handler == SIG_DFL);
    return 0;
}

static int masks(void) {
    struct sigaction action = { .sa_handler = count };
    CHECK(sigaction(SIGUSR1, &action, NULL) == 0);
    sigset_t one, old, pending;
    sigemptyset(&one);
    sigaddset(&one, SIGUSR1);
    CHECK(sigprocmask(SIG_BLOCK, &one, &old) == 0);
    hits = 0;
    CHECK(raise(SIGUSR1) == 0 && raise(SIGUSR1) == 0 && hits == 0);
    CHECK(sigpending(&pending) == 0 && sigismember(&pending, SIGUSR1));
    CHECK(sigsuspend(&old) == -1 && errno == EINTR && hits == 1);
    CHECK(sigpending(&pending) == 0 && !sigismember(&pending, SIGUSR1));
    CHECK(raise(SIGUSR1) == 0 && hits == 1);
    struct timespec second = {1, 0}, zero = {0, 0};
    CHECK(ppoll(NULL, 0, &second, &old) == -1 && errno == EINTR && hits == 2);
    CHECK(ppoll(NULL, 0, &zero, &old) == 0);
    CHECK(sigprocmask(SIG_SETMASK, NULL, &pending) == 0 && sigismember(&pending, SIGUSR1));
    CHECK(sigprocmask(SIG_SETMASK, &old, NULL) == 0);

    sigemptyset(&one);
    sigaddset(&one, SIGRTMAX);
    CHECK(sigprocmask(SIG_BLOCK, &one, &old) == 0);
    for (int n = 0; n < 3; n++)
        CHECK(sigqueue(getpid(), SIGRTMAX, (union sigval){.sival_int = n + 55}) == 0);
    for (int n = 0; n < 3; n++) {
        siginfo_t info;
        CHECK(sigtimedwait(&one, &info, &zero) == SIGRTMAX);
        CHECK(info.si_signo == SIGRTMAX && info.si_code == SI_QUEUE &&
              info.si_pid == getpid() && info.si_value.sival_int == n + 55);
    }
    CHECK(sigtimedwait(&one, NULL, &zero) == -1 && errno == EAGAIN);
    CHECK(sigprocmask(SIG_SETMASK, &old, NULL) == 0);
    return 0;
}

static int children(void) {
    int status;
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        /* A CPU-bound process still has to notice signals on interrupt return. */
        for (;;) __asm__ volatile ("" ::: "memory");
    }
    CHECK(kill(pid, 0) == 0);
    CHECK(kill(pid, SIGSTOP) == 0);
    CHECK(waitpid(pid, &status, WUNTRACED) == pid && WIFSTOPPED(status) && WSTOPSIG(status) == SIGSTOP);
    CHECK(kill(pid, SIGCONT) == 0);
    CHECK(waitpid(pid, &status, WCONTINUED) == pid && WIFCONTINUED(status));
    CHECK(kill(pid, SIGKILL) == 0);
    CHECK(waitpid(pid, &status, 0) == pid && WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL);
    CHECK(kill(pid, 0) == -1 && errno == ESRCH);

    struct sigaction action = { .sa_sigaction = child_info, .sa_flags = SA_SIGINFO };
    sigset_t set, old;
    sigemptyset(&set);
    sigaddset(&set, SIGCHLD);
    CHECK(sigaction(SIGCHLD, &action, NULL) == 0);
    CHECK(sigprocmask(SIG_BLOCK, &set, &old) == 0);
    pid = fork();
    CHECK(pid >= 0);
    if (!pid) _exit(37);
    CHECK(sigsuspend(&old) == -1 && errno == EINTR);
    CHECK(sender == pid && child_status == 37 && !failed);
    CHECK(waitpid(pid, &status, 0) == pid && WEXITSTATUS(status) == 37);
    CHECK(sigprocmask(SIG_SETMASK, &old, NULL) == 0);

    action = (struct sigaction){ .sa_handler = SIG_IGN };
    CHECK(sigaction(SIGCHLD, &action, NULL) == 0);
    for (int i = 0; i < 4; i++) {
        pid = fork();
        CHECK(pid >= 0);
        if (!pid) _exit(0);
        CHECK(waitpid(pid, &status, 0) == -1 && errno == ECHILD);
    }
    action.sa_handler = SIG_DFL;
    CHECK(sigaction(SIGCHLD, &action, NULL) == 0);
    return 0;
}

enum wait_kind { PIPE_READ, PIPE_WRITE, SLEEP, CHILD, DATAGRAM, RESTART };

static int interruption(enum wait_kind which) {
    int control[2], data[2], status, fd = -1;
    CHECK(pipe(control) == 0 && pipe(data) == 0);
    struct sigaction action = { .sa_handler = count, .sa_flags = which == RESTART ? SA_RESTART : 0 };
    CHECK(sigaction(SIGUSR1, &action, NULL) == 0);
    if (which == DATAGRAM) {
        fd = socket(AF_INET, SOCK_DGRAM, 0);
        struct sockaddr_in addr = { .sin_family = AF_INET };
        CHECK(fd >= 0 && bind(fd, (struct sockaddr *)&addr, sizeof addr) == 0);
    }
    hits = 0;
    const pid_t parent = getpid();
    const pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        close(control[1]);
        struct pollfd done = { .fd = control[0], .events = POLLIN };
        /* Repeat until the parent confirms the interrupted operation. A
         * signal delivered before syscall entry cannot hang the test. */
        for (int i = 0; i < 100; i++) {
            int ready = poll(&done, 1, 20);
            if (ready == 1) _exit(0);
            if (ready < 0 || kill(parent, SIGUSR1)) _exit(90);
            if (which == RESTART) {
                usleep(20000);
                _exit(write(data[1], "R", 1) == 1 ? 0 : 91);
            }
        }
        _exit(92);
    }
    close(control[0]);
    if (which != PIPE_WRITE) close(data[1]);
    static char buffer[8192];
    struct timespec req = { 3, 0 }, left = { 0, 0 };
    int rc;
    switch (which) {
        case PIPE_READ: case RESTART: rc = read(data[0], buffer, 1); break;
        case PIPE_WRITE: rc = write(data[1], buffer, sizeof buffer); break;
        case SLEEP: rc = nanosleep(&req, &left); break;
        case CHILD: rc = waitpid(pid, &status, 0); break;
        case DATAGRAM: rc = recv(fd, buffer, 1, 0); break;
    }
    const int err = errno;
    close(control[1]);
    if (which == RESTART) {
        CHECK(rc == 1 && buffer[0] == 'R');
    } else if (which == PIPE_WRITE) {
        CHECK(rc == 4096 && read(data[0], buffer, sizeof buffer) == rc);
        close(data[1]);
    } else {
        CHECK(rc == -1 && err == EINTR);
        if (which == SLEEP) CHECK(left.tv_sec >= 0 && left.tv_sec < 3 && (left.tv_sec || left.tv_nsec));
    }
    CHECK(hits > 0 && !failed);
    while (waitpid(pid, &status, 0) == -1) CHECK(errno == EINTR);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    close(data[0]);
    if (fd >= 0) close(fd);
    return 0;
}

static int broken_pipe(void) {
    int data[2], status;
    CHECK(pipe(data) == 0 && close(data[0]) == 0);
    struct sigaction action = { .sa_handler = SIG_DFL };
    CHECK(sigaction(SIGPIPE, &action, NULL) == 0);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        write(data[1], "X", 1);
        _exit(1);
    }
    CHECK(waitpid(pid, &status, 0) == pid && WIFSIGNALED(status) && WTERMSIG(status) == SIGPIPE);
    action.sa_handler = count;
    hits = 0;
    CHECK(sigaction(SIGPIPE, &action, NULL) == 0);
    CHECK(write(data[1], "X", 1) == -1 && errno == EPIPE && hits == 1);
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    CHECK(fd >= 0 && send(fd, "X", 1, MSG_NOSIGNAL) == -1 && errno == EPIPE && hits == 1);
    CHECK(close(fd) == 0 && close(data[1]) == 0);
    return 0;
}

int after_signal_exec(void) {
    struct sigaction action;
    sigset_t set;
    stack_t stack;
    CHECK(sigaction(SIGUSR1, NULL, &action) == 0 && action.sa_handler == SIG_DFL);
    CHECK(sigaction(SIGUSR2, NULL, &action) == 0 && action.sa_handler == SIG_IGN);
    CHECK(sigaltstack(NULL, &stack) == 0 && stack.ss_flags == SS_DISABLE);
    CHECK(sigprocmask(SIG_SETMASK, NULL, &set) == 0 && sigismember(&set, SIGUSR1));
    CHECK(sigpending(&set) == 0 && sigismember(&set, SIGUSR1));
    CHECK(sigtimedwait(&set, NULL, &(struct timespec){0}) == SIGUSR1);
    return 0;
}

static int inheritance(void) {
    stack_t stack = { .ss_sp = alternate, .ss_size = sizeof alternate }, old;
    struct sigaction action = { .sa_handler = SIG_IGN };
    sigset_t set, previous;
    sigemptyset(&set);
    sigaddset(&set, SIGUSR1);
    CHECK(sigaltstack(&stack, &old) == 0);
    CHECK(sigaction(SIGUSR2, &action, NULL) == 0);
    action.sa_handler = count;
    CHECK(sigaction(SIGUSR1, &action, NULL) == 0);
    CHECK(sigprocmask(SIG_BLOCK, &set, &previous) == 0);
    CHECK(raise(SIGUSR1) == 0);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        CHECK(sigpending(&set) == 0 && !sigismember(&set, SIGUSR1));
        CHECK(sigaction(SIGUSR1, NULL, &action) == 0 && action.sa_handler == count);
        CHECK(sigaltstack(NULL, &stack) == 0 && stack.ss_sp == alternate && stack.ss_flags == 0);
        CHECK(raise(SIGUSR1) == 0);
        char *argv[] = { "musl-test", "--signal-exec", NULL };
        execve("/bin/musl-test", argv, argv + 2);
        _exit(93);
    }
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    CHECK(sigaltstack(&old, NULL) == 0);
    CHECK(sigprocmask(SIG_SETMASK, &previous, NULL) == 0);
    return 0;
}

int test_signals(void) {
    CHECK(contexts() == 0);
    CHECK(masks() == 0);
    CHECK(children() == 0);
    for (int i = PIPE_READ; i <= RESTART; i++) CHECK(interruption(i) == 0);
    CHECK(broken_pipe() == 0);
    CHECK(inheritance() == 0);
    puts("musl signals passed");
    return 0;
}
