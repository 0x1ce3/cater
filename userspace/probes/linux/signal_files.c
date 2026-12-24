/* Linux signal descriptor probes. Each test blocks its own signals before
 * creating workers and restores the original mask after draining records. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "signalfd line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        _exit(1); \
    } \
} while (0)

typedef struct signalfd_siginfo record;
_Static_assert(sizeof(record) == 128, "signalfd record size");

static sigset_t signals(int first, int second) {
    sigset_t mask;
    CHECK(!sigemptyset(&mask) && !sigaddset(&mask, first));
    if (second) CHECK(!sigaddset(&mask, second));
    return mask;
}

static void expect_readable(int fd, int ready) {
    struct pollfd p = { .fd = fd, .events = POLLIN | POLLOUT };
    CHECK(poll(&p, 1, ready ? 2000 : 0) == ready);
    CHECK(p.revents == (ready ? POLLIN : 0));
}

static record receive(int fd) {
    record r;
    expect_readable(fd, 1);
    CHECK(read(fd, &r, sizeof r) == sizeof r);
    return r;
}

static void expect_empty(int fd) {
    record r;
    expect_readable(fd, 0);
    CHECK(read(fd, &r, sizeof r) == -1 && errno == EAGAIN);
}

static void post(int sig, int value) {
    CHECK(!sigqueue(getpid(), sig, (union sigval){ .sival_int = value }));
}

static void signal_errors(void) {
    sigset_t mask = signals(SIGUSR1, 0);
    CHECK(signalfd(-2, &mask, 0) < 0 && errno == EBADF);
    CHECK(signalfd(-1, &mask, O_APPEND) < 0 && errno == EINVAL);
    CHECK(syscall(SYS_signalfd4, -1, &mask, 4, 0) < 0 && errno == EINVAL);
    CHECK(syscall(SYS_signalfd4, -1, 1, 8, 0) < 0 && errno == EFAULT);
    int other = eventfd(1, 0);
    CHECK(other >= 0 && signalfd(other, &mask, 0) < 0 && errno == EINVAL);
    CHECK(!close(other));
    int fd = signalfd(-1, &mask, SFD_NONBLOCK | SFD_CLOEXEC);
    CHECK(fd >= 0 && fcntl(fd, F_GETFD) == FD_CLOEXEC);
    CHECK((fcntl(fd, F_GETFL) & (O_NONBLOCK | O_ACCMODE)) == (O_NONBLOCK | O_RDONLY));
    record r = {0};
    CHECK(read(fd, &r, 127) < 0 && errno == EINVAL);
    CHECK(write(fd, &r, sizeof r) < 0 && errno == EBADF);
    CHECK(lseek(fd, 0, SEEK_SET) < 0 && errno == ESPIPE);
    expect_empty(fd);
    mask = signals(SIGKILL, SIGSTOP);
    CHECK(signalfd(fd, &mask, 0) == fd);
    expect_empty(fd);
    CHECK(!close(fd));
}

static void signal_filter(void) {
    sigset_t both = signals(SIGUSR1, SIGUSR2), old, pending;
    CHECK(!sigprocmask(SIG_BLOCK, &both, &old));
    sigset_t mask = signals(SIGUSR1, 0);
    int fd = signalfd(-1, &mask, SFD_NONBLOCK | SFD_CLOEXEC), alias = dup(fd);
    CHECK(fd >= 0 && alias >= 0 && !fcntl(alias, F_GETFD));
    CHECK(!kill(getpid(), SIGUSR2) && !kill(getpid(), SIGUSR2));
    expect_empty(alias);
    CHECK(!sigpending(&pending) && sigismember(&pending, SIGUSR2));
    mask = signals(SIGUSR2, 0);
    CHECK(signalfd(alias, &mask, SFD_CLOEXEC) == alias);
    CHECK(!fcntl(alias, F_GETFD) && (fcntl(fd, F_GETFL) & O_NONBLOCK));
    CHECK(!close(alias));
    expect_readable(fd, 1);
    CHECK(syscall(SYS_read, fd, 1, sizeof(record)) < 0 && errno == EFAULT);
    record r = receive(fd);
    CHECK(r.ssi_signo == SIGUSR2 && r.ssi_pid == (uint32_t)getpid() && r.ssi_uid == 0);
    CHECK(r.ssi_code == SI_USER && !r.ssi_errno && !r.ssi_status && !r.ssi_ptr);
    CHECK(!sigpending(&pending) && !sigismember(&pending, SIGUSR2));
    expect_empty(fd);
    CHECK(!close(fd) && !sigprocmask(SIG_SETMASK, &old, NULL));
}

static void signal_records(void) {
    const int rt = SIGRTMAX;
    sigset_t mask = signals(rt, rt - 1), old;
    CHECK(!sigprocmask(SIG_BLOCK, &mask, &old));
    int fd = signalfd(-1, &mask, SFD_NONBLOCK);
    CHECK(fd >= 0);
    post(rt, 11);
    post(rt, 12);
    post(rt - 1, -33);
    record r[3];
    CHECK(read(fd, r, sizeof r - 1) == 2 * sizeof(record));
    CHECK(r[0].ssi_signo == (uint32_t)rt - 1 && r[0].ssi_int == -33);
    CHECK(r[1].ssi_signo == (uint32_t)rt && r[1].ssi_int == 11 && r[1].ssi_code == SI_QUEUE);
    CHECK(r[1].ssi_pid == (uint32_t)getpid() && !r[1].ssi_status && !r[1].ssi_addr);
    const uintptr_t token = 0x11223344ffff8888ULL;
    CHECK(!sigqueue(getpid(), rt, (union sigval){ .sival_ptr = (void *)token }));
    struct iovec v[] = {{r, 3}, {NULL, 0}, {(char *)r + 3, 170}, {(void *)1, 83}};
    CHECK(readv(fd, v, 4) == sizeof(record) && r[0].ssi_int == 12);
    CHECK(syscall(SYS_readv, fd, v + 3, 1) < 0 && errno == EINVAL);
    v[2].iov_base = (void *)1;
    CHECK(readv(fd, v, 3) < 0 && errno == EFAULT);
    v[2].iov_base = (char *)r + 3;
    CHECK(readv(fd, v, 3) == sizeof(record) && r[0].ssi_ptr == token);
    expect_empty(fd);
    for (int i = 0; i < 32; ++i) post(rt, i);
    CHECK(sigqueue(getpid(), rt, (union sigval){ .sival_int = 42 }) < 0 && errno == EAGAIN);
    struct timespec zero = {0};
    siginfo_t info;
    CHECK(sigtimedwait(&mask, &info, &zero) == rt && info.si_value.sival_int == 0);
    for (int i = 1; i < 32;) {
        ssize_t n = read(fd, r, sizeof r);
        CHECK(n == (i + 3 <= 32 ? 3 : 32 - i) * (ssize_t)sizeof(record));
        for (ssize_t k = 0; k < n / (ssize_t)sizeof(record); ++k) {
            CHECK(r[k].ssi_int == i && r[k].ssi_signo == (uint32_t)rt);
            ++i;
        }
    }
    expect_empty(fd);
    CHECK(!close(fd) && !sigprocmask(SIG_SETMASK, &old, NULL));
}

int test_signalfd(void) {
    signal_errors();
    signal_filter();
    signal_records();
    puts("musl signalfd passed");
    return 0;
}

static void pause_worker(void) {
    const struct timespec t = { .tv_nsec = 18000000 };
    CHECK(!nanosleep(&t, NULL));
}

static void child_ok(pid_t child) {
    int status = -1;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
}

static int epoll_for(int fd) {
    int set = epoll_create1(EPOLL_CLOEXEC);
    const uint64_t key = 0xdeadb00176543210ULL;
    struct epoll_event e = { .events = EPOLLIN | EPOLLET, .data.u64 = key };
    CHECK(set >= 0 && !epoll_ctl(set, EPOLL_CTL_ADD, fd, &e));
    return set;
}

static void check_edge(int set, int expected) {
    struct epoll_event e;
    CHECK(epoll_wait(set, &e, 1, expected ? 2000 : 0) == expected);
    if (expected) CHECK(e.events == EPOLLIN && e.data.u64 == 0xdeadb00176543210ULL);
}

static void signal_fork(void) {
    sigset_t mask = signals(SIGUSR1, SIGCHLD), old;
    CHECK(!sigprocmask(SIG_BLOCK, &mask, &old));
    int fd = signalfd(-1, &mask, SFD_NONBLOCK);
    CHECK(fd >= 0);
    int set = epoll_for(fd);
    check_edge(set, 0);
    int gate = eventfd(0, EFD_CLOEXEC);
    CHECK(gate >= 0);
    post(SIGUSR1, 99);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        expect_empty(fd);
        post(SIGUSR1, 71);
        expect_readable(fd, 1);
        check_edge(set, 0);
        int own = epoll_for(fd);
        check_edge(own, 1);
        record r = receive(fd);
        CHECK(r.ssi_pid == (uint32_t)getpid() && r.ssi_int == 71);
        check_edge(own, 0);
        eventfd_t n;
        CHECK(!eventfd_read(gate, &n) && n == 1);
        _exit(23);
    }
    check_edge(set, 1);
    record r = receive(fd);
    CHECK(r.ssi_pid == (uint32_t)getpid() && r.ssi_int == 99);
    check_edge(set, 0);
    CHECK(!eventfd_write(gate, 1) && !close(gate));
    check_edge(set, 1);
    r = receive(fd);
    CHECK(r.ssi_signo == SIGCHLD && r.ssi_code == CLD_EXITED);
    CHECK(r.ssi_status == 23 && r.ssi_pid == (uint32_t)child);
    int status;
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 23);
    CHECK(!close(set) && !close(fd) && !sigprocmask(SIG_SETMASK, &old, NULL));
}

int signal_after_exec(const char *keep, const char *drop) {
    int fd = atoi(keep);
    CHECK(fcntl(atoi(drop), F_GETFD) == -1 && errno == EBADF);
    record r = receive(fd);
    CHECK(r.ssi_signo == SIGUSR2 && r.ssi_int == 345 && r.ssi_pid == (uint32_t)getpid());
    return 0;
}

static void signal_exec(const char *image) {
    sigset_t mask = signals(SIGUSR2, 0), old;
    CHECK(!sigprocmask(SIG_BLOCK, &mask, &old));
    int keep = signalfd(-1, &mask, SFD_NONBLOCK);
    int drop = signalfd(-1, &mask, SFD_CLOEXEC);
    CHECK(keep >= 0 && drop >= 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        char a[16], b[16];
        snprintf(a, sizeof a, "%d", keep);
        snprintf(b, sizeof b, "%d", drop);
        post(SIGUSR2, 345);
        execl(image, image, "--signal-fd-exec", a, b, (char *)NULL);
        _exit(2);
    }
    child_ok(child);
    expect_empty(keep);
    CHECK(!close(keep) && !close(drop) && !sigprocmask(SIG_SETMASK, &old, NULL));
}

static void change_filter(void) {
    sigset_t mask = signals(SIGUSR1, SIGUSR2), old;
    CHECK(!sigprocmask(SIG_BLOCK, &mask, &old));
    mask = signals(SIGUSR1, 0);
    int fd = signalfd(-1, &mask, 0);
    CHECK(fd >= 0);
    post(SIGUSR2, 12);
    expect_readable(fd, 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        pause_worker();
        sigset_t next = signals(SIGUSR2, 0);
        CHECK(signalfd(fd, &next, SFD_NONBLOCK) == fd);
        _exit(0);
    }
    record r[2];
    CHECK(read(fd, r, sizeof r) == sizeof(record));
    CHECK(r[0].ssi_signo == SIGUSR2 && r[0].ssi_int == 12);
    child_ok(child);
    CHECK(!(fcntl(fd, F_GETFL) & O_NONBLOCK));
    CHECK(!close(fd) && !sigprocmask(SIG_SETMASK, &old, NULL));
}

int test_signal_life(const char *image) {
    signal_fork();
    signal_exec(image);
    change_filter();
    puts("musl signal lifetime passed");
    return 0;
}

struct targeted {
    int fd;
    int gate;
    int set;
    pid_t tid;
    pthread_barrier_t group;
};

static void *target_thread(void *opaque) {
    struct targeted *state = opaque;
    state->tid = syscall(SYS_gettid);
    pthread_barrier_wait(&state->group);
    eventfd_t value;
    CHECK(!eventfd_read(state->gate, &value));
    check_edge(state->set, 1);
    record r = receive(state->fd);
    CHECK(r.ssi_signo == (uint32_t)SIGRTMAX && r.ssi_pid == (uint32_t)getpid());
    CHECK(r.ssi_int == 0x34567 && r.ssi_code == SI_QUEUE);
    expect_empty(state->fd);
    return NULL;
}

static void signal_target(void) {
    sigset_t mask = signals(SIGRTMAX, 0), old;
    CHECK(!pthread_sigmask(SIG_BLOCK, &mask, &old));
    struct targeted state = { .fd = signalfd(-1, &mask, SFD_NONBLOCK), .gate = eventfd(0, 0) };
    CHECK(state.fd >= 0 && state.gate >= 0);
    state.set = epoll_for(state.fd);
    CHECK(!pthread_barrier_init(&state.group, NULL, 2));
    pthread_t worker;
    CHECK(!pthread_create(&worker, NULL, target_thread, &state));
    pthread_barrier_wait(&state.group);
    siginfo_t info = {0};
    info.si_signo = SIGRTMAX;
    info.si_code = SI_QUEUE;
    info.si_value.sival_int = 0x34567;
    info.si_pid = 123456;
    CHECK(syscall(SYS_rt_tgsigqueueinfo, getpid() + 1, state.tid, SIGRTMAX, &info) < 0 && errno == ESRCH);
    CHECK(syscall(SYS_rt_tgsigqueueinfo, getpid(), state.tid, SIGRTMAX, 1) < 0 && errno == EFAULT);
    info.si_code = SI_USER;
    CHECK(syscall(SYS_rt_tgsigqueueinfo, getpid(), state.tid, SIGRTMAX, &info) < 0 && errno == EPERM);
    info.si_code = SI_QUEUE;
    CHECK(!syscall(SYS_rt_tgsigqueueinfo, getpid(), state.tid, SIGRTMAX, &info));
    expect_empty(state.fd);
    check_edge(state.set, 0);
    CHECK(!eventfd_write(state.gate, 1));
    CHECK(!pthread_join(worker, NULL));
    CHECK(!pthread_barrier_destroy(&state.group));
    CHECK(!close(state.gate) && !close(state.fd) && !close(state.set));
    CHECK(!pthread_sigmask(SIG_SETMASK, &old, NULL));
}

struct reader {
    int fd;
    int data;
    pthread_barrier_t *group;
};

static void *read_thread(void *opaque) {
    struct reader *reader = opaque;
    pthread_barrier_wait(reader->group);
    record r;
    CHECK(read(reader->fd, &r, sizeof r) == sizeof r);
    CHECK(r.ssi_signo == (uint32_t)SIGRTMAX && r.ssi_code == SI_QUEUE);
    reader->data = r.ssi_int;
    return NULL;
}

static void competing_reads(void) {
    enum { count = 4 };
    sigset_t mask = signals(SIGRTMAX, 0), old;
    CHECK(!pthread_sigmask(SIG_BLOCK, &mask, &old));
    int fd = signalfd(-1, &mask, 0);
    CHECK(fd >= 0);
    pthread_barrier_t group;
    pthread_t workers[count];
    struct reader reader[count];
    CHECK(!pthread_barrier_init(&group, NULL, count + 1));
    for (int i = 0; i < count; ++i) {
        reader[i] = (struct reader){ .fd = fd, .group = &group };
        CHECK(!pthread_create(&workers[i], NULL, read_thread, &reader[i]));
    }
    pthread_barrier_wait(&group);
    pause_worker();
    for (int i = 0; i < count; ++i) post(SIGRTMAX, i);
    int seen = 0;
    for (int i = 0; i < count; ++i) {
        CHECK(!pthread_join(workers[i], NULL));
        CHECK(reader[i].data >= 0 && reader[i].data < count);
        seen |= 1 << reader[i].data;
    }
    CHECK(seen == (1 << count) - 1);
    expect_readable(fd, 0);
    CHECK(!pthread_barrier_destroy(&group) && !close(fd));
    CHECK(!pthread_sigmask(SIG_SETMASK, &old, NULL));
}

int test_signal_threads(void) {
    signal_target();
    competing_reads();
    puts("musl signal threads passed");
    return 0;
}

static const int forwarded[] = { SIGHUP, SIGINT, SIGTERM };

int timeout_receiver(const char *ready_fd) {
    int ready = atoi(ready_fd);
    sigset_t mask = signals(SIGHUP, SIGINT), old;
    CHECK(!sigaddset(&mask, SIGTERM));
    CHECK(!sigprocmask(SIG_BLOCK, &mask, &old));
    CHECK(sigismember(&old, SIGUSR1) == 1 && !sigismember(&old, SIGCHLD) && !sigismember(&old, SIGRTMAX));
    struct sigaction act;
    CHECK(!sigaction(SIGCHLD, NULL, &act) && act.sa_handler == SIG_IGN);
    int fd = signalfd(-1, &mask, SFD_NONBLOCK);
    CHECK(fd >= 0);
    for (size_t i = 0; i < sizeof forwarded / sizeof *forwarded; ++i) {
        CHECK(!sigismember(&old, forwarded[i]));
        CHECK(write(ready, "r", 1) == 1);
        record r = receive(fd);
        CHECK(r.ssi_signo == (uint32_t)forwarded[i] && r.ssi_pid == (uint32_t)getppid());
    }
    CHECK(!close(ready) && !close(fd));
    return 23;
}

static void forwarding(const char *image, int cpu) {
    int fds[2];
    CHECK(!pipe(fds));
    pid_t monitor = fork();
    CHECK(monitor >= 0);
    if (!monitor) {
        CHECK(!close(fds[0]));
        // The monitor needs SIGCHLD for reaping, while the command
        // must receive its caller's mask and ignored dispositions.
        sigset_t mask = signals(SIGUSR1, 0);
        CHECK(!sigprocmask(SIG_SETMASK, &mask, NULL));
        CHECK(signal(SIGCHLD, SIG_IGN) != SIG_ERR);
        char ready[16];
        snprintf(ready, sizeof ready, "%d", fds[1]);
        if (cpu) execl("/bin/timeout", "timeout", "--cpu", "5s", image, "--timeout-receiver", ready, (char *)NULL);
        else execl("/bin/timeout", "timeout", "5s", image, "--timeout-receiver", ready, (char *)NULL);
        _exit(123);
    }
    CHECK(!close(fds[1]));
    for (size_t i = 0; i < sizeof forwarded / sizeof *forwarded; ++i) {
        struct pollfd p = { .fd = fds[0], .events = POLLIN };
        char ready;
        CHECK(poll(&p, 1, 3000) == 1 && read(fds[0], &ready, 1) == 1 && ready == 'r');
        CHECK(!kill(monitor, forwarded[i]));
    }
    int status;
    CHECK(waitpid(monitor, &status, 0) == monitor && WIFEXITED(status) && WEXITSTATUS(status) == 23);
    CHECK(!close(fds[0]));
}

int test_timeout(const char *image) {
    forwarding(image, 0);
    forwarding(image, 1);
    puts("musl timeout passed");
    return 0;
}
