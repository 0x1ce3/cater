/* Userspace terminal probes for both musl builds. Child transitions form
 * barriers so the foreground group and terminal settings are deterministic. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "terminal line %d failed (%s), pid=%d errno=%d\n", \
                __LINE__, #expr, getpid(), errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, error) CHECK((expr) == -1 && errno == (error))

static int open_tty(void) {
    int fd = open("/dev/tty", O_RDWR | O_NOCTTY | O_CLOEXEC);
    CHECK(fd >= 0 && isatty(fd));
    CHECK(tcgetpgrp(fd) == getpgrp() && tcgetsid(fd) == getsid(0));
    return fd;
}

static void names(int fd) {
    char link[64], name[64];
    CHECK(ttyname_r(fd, name, sizeof name) == 0 && !strcmp(name, "/dev/tty"));
    CHECK(ttyname_r(fd, name, 3) == ERANGE);
    snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
    memset(name, '!', sizeof name);
    CHECK(readlink(link, name, 4) == 4 && !memcmp(name, "/dev!", 5));
    FAILS(syscall(SYS_readlinkat, AT_FDCWD, link, name, 0), EINVAL);
    FAILS(readlink("/proc/self/fd/-1", name, sizeof name), ENOENT);
    FAILS(readlink("/proc/self/fd/00", name, sizeof name), ENOENT);
    FAILS(readlink("/proc/self/fd/4294967296", name, sizeof name), ENOENT);
    FAILS(readlink("/dev/tty", name, sizeof name), EINVAL);
    CHECK(readlink("/proc/self/cwd", name, sizeof name) > 0 && name[0] == '/');
    int copy = dup(fd);
    CHECK(copy >= 0 && ttyname_r(copy, name, sizeof name) == 0);
    snprintf(link, sizeof link, "/proc/self/fd/%d", copy);
    CHECK(close(copy) == 0);
    FAILS(readlink(link, name, sizeof name), ENOENT);
    int other = open("/dev/null", O_RDWR);
    CHECK(other >= 0 && !isatty(other));
    FAILS(tcgetpgrp(other), ENOTTY);
    CHECK(close(other) == 0);
}

static void resize(int fd) {
    sigset_t mask, saved;
    sigemptyset(&mask);
    sigaddset(&mask, SIGWINCH);
    CHECK(sigprocmask(SIG_BLOCK, &mask, &saved) == 0);
    struct winsize original, change, observed;
    CHECK(ioctl(fd, TIOCGWINSZ, &original) == 0);
    change = original;
    change.ws_row ^= 1;
    change.ws_col ^= 1;
    CHECK(ioctl(fd, TIOCSWINSZ, &change) == 0);
    CHECK(ioctl(fd, TIOCGWINSZ, &observed) == 0);
    CHECK(!memcmp(&observed, &change, sizeof change));
    struct timespec now = {0};
    CHECK(sigtimedwait(&mask, NULL, &now) == SIGWINCH);
    CHECK(ioctl(fd, TIOCSWINSZ, &change) == 0);
    FAILS(sigtimedwait(&mask, NULL, &now), EAGAIN);
    CHECK(ioctl(fd, TIOCSWINSZ, &original) == 0);
    CHECK(sigtimedwait(&mask, NULL, &now) == SIGWINCH);
    CHECK(sigprocmask(SIG_SETMASK, &saved, NULL) == 0);
}

int test_terminal(void) {
    int fd = open_tty();
    names(fd);
    resize(fd);
    struct termios original, raw, observed;
    CHECK(tcgetattr(fd, &original) == 0 && (original.c_lflag & ICANON));
    FAILS(syscall(SYS_ioctl, fd, TCGETS, 0), EFAULT);
    FAILS(syscall(SYS_ioctl, fd, TCSETS, 0), EFAULT);
    FAILS(syscall(SYS_ioctl, fd, TIOCSPGRP, 0), EFAULT);
    FAILS(ioctl(fd, 0x54ff, 0), ENOTTY);
    FAILS(tcflush(fd, 3), EINVAL);
    CHECK(tcflush(fd, TCIOFLUSH) == 0 && tcdrain(fd) == 0);
    int available = -1;
    CHECK(ioctl(fd, FIONREAD, &available) == 0 && available == 0);
    char c;
    raw = original;
    cfmakeraw(&raw);
    raw.c_cc[VMIN] = raw.c_cc[VTIME] = 0;
    CHECK(tcsetattr(fd, TCSADRAIN, &raw) == 0);
    CHECK(tcgetattr(fd, &observed) == 0 && observed.c_lflag == raw.c_lflag);
    CHECK(observed.c_iflag == raw.c_iflag && observed.c_oflag == raw.c_oflag);
    CHECK(read(fd, &c, 1) == 0);
    struct pollfd p = { .fd = fd, .events = POLLIN };
    CHECK(poll(&p, 1, 0) == 0);
    raw.c_cc[VTIME] = 1;
    CHECK(tcsetattr(fd, TCSANOW, &raw) == 0);
    struct timespec start, end;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &start) == 0);
    CHECK(read(fd, &c, 1) == 0);
    CHECK(clock_gettime(CLOCK_MONOTONIC, &end) == 0);
    CHECK((end.tv_sec - start.tv_sec) * 1000000000L + end.tv_nsec - start.tv_nsec >= 99000000L);
    CHECK(tcsetattr(fd, TCSAFLUSH, &original) == 0);
    CHECK(fcntl(fd, F_SETFL, O_NONBLOCK) == 0);
    FAILS(read(fd, &c, 1), EAGAIN);
    CHECK(close(fd) == 0);
    puts("musl terminal passed");
    return 0;
}

static void stopped(pid_t child, int sig) {
    siginfo_t event;
    CHECK(waitid(P_PID, child, &event, WSTOPPED | WNOWAIT | WEXITED) == 0);
    CHECK(event.si_pid == child && event.si_code == CLD_STOPPED && event.si_status == sig);
    int status;
    CHECK(waitpid(child, &status, WUNTRACED) == child);
    CHECK(WIFSTOPPED(status) && WSTOPSIG(status) == sig);
}

static void exited(pid_t child) {
    int status;
    CHECK(waitpid(child, &status, WUNTRACED) == child);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);
}

static void detached(int fd, int new_session) {
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        if (new_session) {
            CHECK(setsid() == getpid());
        } else {
            CHECK(ioctl(fd, TIOCNOTTY, 0) == 0);
        }
        FAILS(tcgetsid(fd), ENOTTY);
        FAILS(tcgetpgrp(fd), ENOTTY);
        FAILS(ioctl(fd, TIOCNOTTY, 0), ENOTTY);
        for (int i = 0; i < 70; ++i) {
            FAILS(open("/dev/tty", O_RDWR), ENXIO);
        }
        int console = open("/dev/console", O_RDWR | O_NOCTTY);
        CHECK(console >= 0 && isatty(console));
        FAILS(ioctl(console, TIOCSCTTY, 0), EPERM);
        CHECK(raise(SIGSTOP) == 0);
        _exit(0);
    }
    stopped(child, SIGSTOP);
    if (new_session) {
        FAILS(tcsetpgrp(fd, child), EPERM);
    }
    CHECK(tcgetpgrp(fd) == getpgrp() && kill(child, SIGCONT) == 0);
    exited(child);
}

static void background(int fd, pid_t owner, const struct termios *modes) {
    CHECK(setpgid(0, 0) == 0 && tcgetpgrp(fd) == owner);
    sigset_t blocked;
    sigemptyset(&blocked);
    sigaddset(&blocked, SIGTTIN);
    CHECK(sigprocmask(SIG_BLOCK, &blocked, NULL) == 0);
    char c;
    FAILS(read(fd, &c, 1), EIO);
    CHECK(sigprocmask(SIG_UNBLOCK, &blocked, NULL) == 0);
    CHECK(signal(SIGTTIN, SIG_IGN) != SIG_ERR);
    FAILS(read(fd, &c, 1), EIO);
    CHECK(signal(SIGTTIN, SIG_DFL) != SIG_ERR);

    // The parent promotes each stopped operation before sending SIGCONT.
    FAILS(read(fd, &c, 1), EAGAIN);
    CHECK(tcgetpgrp(fd) == getpid() && tcsetpgrp(fd, owner) == 0);
    CHECK(tcsetattr(fd, TCSANOW, modes) == 0);
    CHECK(tcgetpgrp(fd) == getpid() && tcsetpgrp(fd, owner) == 0);
    CHECK(write(fd, "\n", 1) == 1);
    CHECK(tcgetpgrp(fd) == getpid() && tcsetpgrp(fd, owner) == 0);
    CHECK(signal(SIGTTOU, SIG_IGN) != SIG_ERR);
    CHECK(tcsetattr(fd, TCSANOW, modes) == 0);
    _exit(0);
}

int test_terminal_jobs(void) {
    int fd = open_tty();
    FAILS(tcsetpgrp(fd, -1), EINVAL);
    FAILS(tcsetpgrp(fd, INT_MAX), ESRCH);
    detached(fd, 0);
    detached(fd, 1);
    struct termios original, modes;
    CHECK(tcgetattr(fd, &original) == 0);
    modes = original;
    modes.c_lflag |= TOSTOP;
    CHECK(tcsetattr(fd, TCSANOW, &modes) == 0);
    CHECK(fcntl(fd, F_SETFL, O_NONBLOCK) == 0);
    pid_t owner = getpgrp(), child = fork();
    CHECK(child >= 0);
    if (!child) background(fd, owner, &modes);
    int signals[] = { SIGTTIN, SIGTTOU, SIGTTOU };
    for (size_t i = 0; i < sizeof signals / sizeof signals[0]; ++i) {
        stopped(child, signals[i]);
        CHECK(tcgetpgrp(fd) == owner && tcsetpgrp(fd, child) == 0);
        CHECK(kill(-child, SIGCONT) == 0);
    }
    exited(child);
    CHECK(tcgetpgrp(fd) == owner);
    CHECK(tcsetattr(fd, TCSANOW, &original) == 0);
    CHECK(close(fd) == 0);
    puts("musl terminal jobs passed");
    return 0;
}
