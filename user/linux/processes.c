/* Linux process group, session and child wait probes. Handshakes use
 * inherited event counters, so stop and exit races need no fixed sleeps. */
#define _GNU_SOURCE
#include <errno.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "processes line %d failed (%s), pid=%d errno=%d\n", \
                __LINE__, #expr, getpid(), errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, error) CHECK((expr) == -1 && errno == (error))

static int gate(void) {
    int fd = eventfd(0, EFD_SEMAPHORE);
    CHECK(fd >= 0);
    return fd;
}

static void post(int fd) {
    CHECK(eventfd_write(fd, 1) == 0);
}

static void take(int fd) {
    struct pollfd p = { .fd = fd, .events = POLLIN };
    eventfd_t v;
    // SIGSTOP and SIGCONT may interrupt a blocked poll before the gate
    // opens. Keep the child alive to observe the parent's next transition.
    int n;
    do n = poll(&p, 1, 5000); while (n < 0 && errno == EINTR);
    CHECK(n == 1);
    CHECK(eventfd_read(fd, &v) == 0 && v == 1);
}

static void exited(pid_t pid, int code) {
    int status = -1;
    CHECK(waitpid(pid, &status, 0) == pid);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == code);
}

int group_after_exec(const char *ready, const char *release, const char *sid) {
    CHECK(getpgid(0) == getpid() && getsid(0) == atoi(sid));
    post(atoi(ready));
    take(atoi(release));
    return 24;
}

static void assignment(const char *image) {
    pid_t self = getpid(), prior = getsid(0);
    CHECK(getpgid(0) == getpgrp() && getpgid(self) == getpgrp());
    CHECK(prior == getsid(self) && getpgid(getppid()) > 0);
    FAILS(setpgid(getppid(), 0), ESRCH);
    FAILS(getpgid(-1), ESRCH);
    FAILS(getsid(INT_MAX), ESRCH);
    FAILS(setpgid(0, -1), EINVAL);
    FAILS(setpgid(0, INT_MAX), EPERM);
    CHECK(setsid() == self && getsid(0) == self && getpgrp() == self);
    FAILS(setsid(), EPERM);
    FAILS(setpgid(0, 0), EPERM);

    int ready = gate(), release = gate();
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        CHECK(getsid(0) == self && getpgrp() == self);
        FAILS(setpgid(0, prior), EPERM);
        FAILS(execl("/no-such-app", "missing", (char *)NULL), ENOENT);
        post(ready);
        take(release);
        CHECK(getpgrp() == getpid());
        FAILS(setsid(), EPERM);
        char a[16], b[16], c[16];
        snprintf(a, sizeof a, "%d", ready);
        snprintf(b, sizeof b, "%d", release);
        snprintf(c, sizeof c, "%d", self);
        execl(image, image, "--group-exec", a, b, c, (char *)NULL);
        _exit(99);
    }
    take(ready);
    CHECK(!setpgid(child, 0) && getpgid(child) == child);
    CHECK(!setpgid(child, self) && getpgid(child) == self);
    CHECK(!setpgid(child, child));
    post(release);
    take(ready);
    FAILS(setpgid(child, self), EACCES);
    CHECK(getsid(child) == self && getpgid(child) == child);
    post(release);
    exited(child, 24);
    FAILS(getpgid(child), ESRCH);
    FAILS(setpgid(child, 0), ESRCH);
    child = fork();
    CHECK(child >= 0);
    if (!child) {
        CHECK(setsid() == getpid());
        post(ready);
        take(release);
        _exit(0);
    }
    take(ready);
    CHECK(getsid(child) == child && getpgid(child) == child);
    FAILS(setpgid(child, self), EPERM);
    post(release);
    exited(child, 0);
    CHECK(!close(ready) && !close(release));
}

int test_groups(const char *image) {
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        assignment(image);
        _exit(0);
    }
    exited(child, 0);
    puts("musl process groups passed");
    return 0;
}

static void check_event(idtype_t kind, id_t id, int flags, pid_t child, int code, int status) {
    siginfo_t info;
    memset(&info, 0xa5, sizeof info);
    CHECK(!waitid(kind, id, &info, flags));
    CHECK(info.si_signo == SIGCHLD && info.si_pid == child && !info.si_uid);
    CHECK(info.si_code == code && info.si_status == status);
}

static void selected_waits(void) {
    int ready = gate(), finish = gate(), status;
    pid_t leader = fork();
    CHECK(leader >= 0);
    if (!leader) {
        CHECK(!setpgid(0, 0));
        post(ready);
        take(finish);
        _exit(52);
    }
    take(ready);
    siginfo_t info;
    memset(&info, 0xa5, sizeof info);
    CHECK(!waitid(P_PGID, leader, &info, WNOHANG | WEXITED));
    CHECK(!info.si_signo && !info.si_pid && !info.si_status && !info.si_code);
    FAILS(waitid(P_PID, 0, &info, WEXITED), EINVAL);
    FAILS(waitid(P_ALL, 0, &info, WNOWAIT), EINVAL);
    FAILS(waitid(P_PGID, 0, &info, WEXITED | WNOHANG), ECHILD);
    FAILS(waitpid(0, NULL, WNOHANG), ECHILD);
    FAILS(waitpid(INT_MIN, NULL, WNOHANG), ESRCH);
    FAILS(waitpid(-1, NULL, WNOWAIT), EINVAL);
    CHECK(waitpid(-leader, NULL, WNOHANG) == 0);
    pid_t other = fork();
    CHECK(other >= 0);
    if (!other) _exit(71);
    check_event(P_PGID, 0, WEXITED | WNOWAIT, other, CLD_EXITED, 71);
    CHECK(waitpid(-leader, NULL, WNOHANG) == 0);
    CHECK(waitpid(0, &status, 0) == other && WIFEXITED(status) && WEXITSTATUS(status) == 71);

    CHECK(!kill(-leader, SIGSTOP));
    check_event(P_PGID, leader, WSTOPPED | WNOWAIT, leader, CLD_STOPPED, SIGSTOP);
    CHECK(waitpid(-leader, &status, WUNTRACED) == leader);
    CHECK(WIFSTOPPED(status) && WSTOPSIG(status) == SIGSTOP);
    CHECK(waitpid(-leader, NULL, WUNTRACED | WNOHANG) == 0);
    CHECK(!kill(-leader, SIGCONT));
    check_event(P_PID, leader, WCONTINUED, leader, CLD_CONTINUED, SIGCONT);
    CHECK(waitpid(leader, NULL, WCONTINUED | WNOHANG) == 0);
    post(finish);
    check_event(P_ALL, 0, WEXITED | WNOWAIT, leader, CLD_EXITED, 52);
    check_event(P_PID, leader, WEXITED | WNOWAIT, leader, CLD_EXITED, 52);
    FAILS(waitid(P_PID, leader, (siginfo_t *)1, WEXITED | WNOWAIT), EFAULT);
    FAILS(syscall(SYS_waitid, P_PID, leader, &info, WEXITED | WNOWAIT, (void *)1), EFAULT);
    check_event(P_PGID, leader, WEXITED, leader, CLD_EXITED, 52);
    FAILS(waitpid(leader, NULL, WNOHANG), ECHILD);
    FAILS(kill(-leader, 0), ESRCH);
    CHECK(!close(ready) && !close(finish));
}

struct wait_state {
    pthread_barrier_t *start;
    pid_t child;
    int result;
    struct rusage usage;
};

static void *compete(void *arg) {
    struct wait_state *state = arg;
    CHECK(getpgid(syscall(SYS_gettid)) == getpgid(0));
    CHECK(getsid(syscall(SYS_gettid)) == getsid(0));
    pthread_barrier_wait(state->start);
    int status;
    pid_t n = wait4(-state->child, &status, 0, &state->usage);
    if (n == state->child) {
        CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 33);
        state->result = 1;
    } else CHECK(n == -1 && errno == ECHILD);
    return NULL;
}

static void concurrent_waits(void) {
    struct rusage before, after;
    CHECK(!getrusage(RUSAGE_CHILDREN, &before));
    int release = gate();
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        take(release);
        _exit(33);
    }
    CHECK(!setpgid(pid, 0));
    pthread_t thread[4];
    struct wait_state state[4];
    pthread_barrier_t start;
    CHECK(!pthread_barrier_init(&start, NULL, 5));
    for (int i = 0; i < 4; ++i) {
        state[i] = (struct wait_state){ .start = &start, .child = pid };
        CHECK(!pthread_create(&thread[i], NULL, compete, state + i));
    }
    pthread_barrier_wait(&start);
    post(release);
    int total = 0;
    for (int i = 0; i < 4; ++i) {
        CHECK(!pthread_join(thread[i], NULL));
        total += state[i].result;
    }
    CHECK(total == 1);
    CHECK(!getrusage(RUSAGE_CHILDREN, &after));
    for (int i = 0; i < 4; ++i) if (state[i].result) {
        const struct rusage *r = &state[i].usage;
        CHECK(r->ru_maxrss > 0 && r->ru_minflt > 0);
        CHECK(after.ru_minflt == before.ru_minflt + r->ru_minflt);
        CHECK(after.ru_nvcsw == before.ru_nvcsw + r->ru_nvcsw);
    }
    CHECK(!pthread_barrier_destroy(&start) && !close(release));
}

struct moved_job {
    int ready;
    pid_t child;
};

static void *wait_moved(void *opaque) {
    struct moved_job *job = opaque;
    post(job->ready);
    FAILS(waitpid(-job->child, NULL, 0), ECHILD);
    return NULL;
}

static void group_change(void) {
    int ready = gate(), release = gate();
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        take(release);
        _exit(87);
    }
    CHECK(!setpgid(child, 0));
    struct moved_job job = { ready, child };
    pthread_t worker;
    CHECK(!pthread_create(&worker, NULL, wait_moved, &job));
    take(ready);
    CHECK(!setpgid(child, getpgrp()));
    CHECK(!pthread_join(worker, NULL));
    post(release);
    exited(child, 87);
    CHECK(!close(ready) && !close(release));
}

int test_waitid(void) {
    selected_waits();
    concurrent_waits();
    group_change();
    puts("musl child waits passed");
    return 0;
}

static void wait_signal(const sigset_t *mask, int sig, pid_t sender) {
    struct timespec bound = { 4, 0 };
    siginfo_t info;
    CHECK(sigtimedwait(mask, &info, &bound) == sig);
    CHECK(info.si_signo == sig && info.si_pid == sender);
}

static void group_signals(void) {
    int ready = gate(), release = gate();
    sigset_t mask, old, pending;
    CHECK(!sigemptyset(&mask) && !sigaddset(&mask, SIGUSR1));
    CHECK(!sigprocmask(SIG_BLOCK, &mask, &old));
    int last = gate();
    pid_t self = getpid(), leader = 0, members[3] = { 0 };
    for (int i = 0; i < 3; ++i) {
        pid_t pid = fork();
        CHECK(pid >= 0);
        if (!pid) {
            CHECK(!setpgid(0, leader));
            post(ready);
            wait_signal(&mask, SIGUSR1, self);
            if (i == 0) _exit(19);
            post(ready);
            take(release);
            if (i == 1) CHECK(!kill(0, SIGUSR1));
            wait_signal(&mask, SIGUSR1, i == 1 ? getpid() : members[1]);
            post(ready);
            take(last);
            _exit(99);
        }
        members[i] = pid;
        take(ready);
        if (!i) leader = pid;
        CHECK(getpgid(pid) == leader);
    }
    CHECK(!kill(-1, 0));
    CHECK(!kill(-leader, 0) && !kill(-leader, SIGUSR1));
    exited(leader, 19);
    take(ready);
    take(ready);
    FAILS(getpgid(leader), ESRCH);
    CHECK(!kill(-leader, 0) && getpgid(members[1]) == leader);
    post(release);
    post(release);
    take(ready);
    take(ready);
    CHECK(!sigpending(&pending) && !sigismember(&pending, SIGUSR1));
    CHECK(!kill(-leader, SIGKILL));
    for (int i = 1; i < 3; ++i)
        check_event(P_PID, members[i], WEXITED, members[i], CLD_KILLED, SIGKILL);
    FAILS(kill(-leader, 0), ESRCH);
    FAILS(kill(INT_MIN, 0), ESRCH);
    CHECK(!sigprocmask(SIG_SETMASK, &old, NULL) && !close(last));
    CHECK(!close(ready) && !close(release));
}

static void orphaned_stop(void) {
    int ready = gate(), release = gate();
    pid_t job = fork();
    CHECK(job >= 0);
    if (!job) {
        sigset_t mask;
        CHECK(!sigemptyset(&mask) && !sigaddset(&mask, SIGHUP) && !sigaddset(&mask, SIGCONT));
        CHECK(!sigprocmask(SIG_BLOCK, &mask, NULL));
        CHECK(!setpgid(0, 0));
        CHECK(!kill(getpid(), SIGTSTP));
        wait_signal(&mask, SIGHUP, 0);
        wait_signal(&mask, SIGCONT, 0);
        // The same terminal stop signal must be ignored once orphaned.
        CHECK(!kill(getpid(), SIGTSTP));
        post(ready);
        take(release);
        _exit(41);
    }
    check_event(P_PID, job, WSTOPPED, job, CLD_STOPPED, SIGTSTP);
    CHECK(setsid() == getpid());
    take(ready);
    check_event(P_PID, job, WCONTINUED, job, CLD_CONTINUED, SIGCONT);
    post(release);
    exited(job, 41);
    CHECK(!close(ready) && !close(release));
}

int test_job_signals(void) {
    group_signals();
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        orphaned_stop();
        _exit(0);
    }
    exited(pid, 0);
    puts("musl group signals passed");
    return 0;
}
