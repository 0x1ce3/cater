/* Linux pseudoterminal tests. Disposable pairs and sessions isolate every
 * mode change from the boot console. A child alarm bounds each blocking test. */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <pty.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "pty line %d failed (%s), pid=%d errno=%d\n", \
                __LINE__, #expr, getpid(), errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, error) CHECK((expr) == -1 && errno == (error))

static int query(int fd, int request) {
    int result = -1;
    CHECK(!ioctl(fd, request, &result));
    return result;
}

static short events(int fd, short want) {
    struct pollfd pfd = { .fd = fd, .events = want };
    CHECK(poll(&pfd, 1, 0) >= 0);
    return pfd.revents;
}

static void expect(int fd, const void *expected, size_t len) {
    char bytes[256];
    CHECK(len <= sizeof bytes);
    size_t n = 0;
    while (n < len) {
        ssize_t got = read(fd, bytes + n, len - n);
        CHECK(got > 0);
        n += got;
    }
    CHECK(!memcmp(bytes, expected, len));
}

int test_pty(void) {
    alarm(15);
    int m = posix_openpt(O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC);
    CHECK(m >= 0 && !grantpt(m) && isatty(m));
    int number = query(m, TIOCGPTN);
    char path[64], actual[64];
    snprintf(path, sizeof path, "/dev/pts/%d", number);
    CHECK(ptsname_r(m, actual, 2) == ERANGE);
    CHECK(!ptsname_r(m, actual, sizeof actual) && !strcmp(actual, path));
    CHECK(!ttyname_r(m, actual, sizeof actual) && !strcmp(actual, "/dev/ptmx"));
    char fd_path[48];
    snprintf(fd_path, sizeof fd_path, "/proc/self/fd/%d", m);
    int fresh = open(fd_path, O_RDWR | O_NOCTTY);
    CHECK(fresh >= 0 && query(fresh, TIOCGPTN) != number && query(fresh, TIOCGPTLCK));
    CHECK(!close(fresh));
    CHECK(query(m, TIOCGPTLCK) == 1);
    CHECK(events(m, POLLIN | POLLOUT) == POLLOUT);
    FAILS(read(m, actual, 1), EAGAIN);
    FAILS(ioctl(m, TIOCGPTN, (void *)1), EFAULT);
    FAILS(ioctl(m, TIOCSPTLCK, (void *)1), EFAULT);
    FAILS(open(path, O_RDWR), EIO);
    FAILS(ioctl(m, TIOCGPTPEER, O_RDWR | O_NOCTTY), EIO);
    CHECK(!unlockpt(m) && query(m, TIOCGPTLCK) == 0);
    FAILS(ioctl(m, TIOCGPTPEER, O_CREAT | O_RDWR), EINVAL);
    int s = ioctl(m, TIOCGPTPEER, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC);
    CHECK(s >= 0 && isatty(s) && fcntl(s, F_GETFD) == FD_CLOEXEC);
    CHECK(fcntl(s, F_GETFL) & O_NONBLOCK);
    CHECK(!ttyname_r(s, actual, sizeof actual) && !strcmp(actual, path));
    struct stat fst, named;
    CHECK(!stat(path, &named) && !fstat(s, &fst) && named.st_ino == fst.st_ino && S_ISCHR(fst.st_mode));
    FAILS(ioctl(s, TIOCGPTN, &number), ENOTTY);
    FAILS(ioctl(s, TIOCGPTPEER, O_RDWR), ENOTTY);
    int one = 1;
    CHECK(!ioctl(m, TIOCSPTLCK, &one));
    FAILS(open(path, O_RDWR | O_NOCTTY), EIO);
    snprintf(fd_path, sizeof fd_path, "/proc/self/fd/%d", s);
    FAILS(open(fd_path, O_RDWR | O_NOCTTY), EIO);
    CHECK(write(s, "ok\n", 3) == 3);
    expect(m, "ok\r\n", 4);
    CHECK(!unlockpt(m));
    CHECK(!ioctl(s, TIOCEXCL) && query(s, TIOCGEXCL) == 1);
    FAILS(open(path, O_RDWR | O_NOCTTY), EBUSY);
    FAILS(open(fd_path, O_RDWR | O_NOCTTY), EBUSY);
    CHECK(!ioctl(s, TIOCNXCL) && query(s, TIOCGEXCL) == 0);
    int s2 = open(fd_path, O_RDWR | O_NOCTTY);
    CHECK(s2 >= 0 && !(fcntl(s2, F_GETFL) & O_NONBLOCK));
    CHECK(!close(s2));
    CHECK(write(m, "ab\177c", 4) == 4 && !query(s, FIONREAD));
    FAILS(read(s, actual, 1), EAGAIN);
    CHECK(write(m, "\r", 1) == 1 && query(s, FIONREAD) == 3);
    expect(s, "ac\n", 3);
    expect(m, "ab\b \bc\r\n", 8);
    CHECK(write(m, "\004", 1) == 1 && !query(s, FIONREAD));
    CHECK(events(s, POLLIN) == POLLIN && !read(s, actual, 1));
    CHECK(write(s, "tail", 4) == 4 && !close(s));
    CHECK((events(m, POLLIN) & (POLLHUP | POLLIN)) == (POLLHUP | POLLIN));
    expect(m, "tail", 4);
    FAILS(read(m, actual, 1), EIO);
    s = open(path, O_RDWR | O_NOCTTY);
    CHECK(s >= 0 && !(events(m, POLLIN) & POLLHUP));
    int copy = dup(m);
    CHECK(copy >= 0 && !close(m) && !stat(path, &named));
    CHECK(!close(copy));
    FAILS(stat(path, &named), ENOENT);
    CHECK(events(s, POLLIN) & POLLHUP);
    CHECK(!read(s, actual, 1));
    FAILS(write(s, "z", 1), EIO);
    CHECK(!close(s));
    alarm(0);
    puts("musl pseudoterminal paths and lifetime passed");
    return 0;
}

static void reap(pid_t child, int code) {
    int status;
    CHECK(waitpid(child, &status, 0) == child);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == code);
}

static void wait_signal(int sig) {
    sigset_t set;
    sigemptyset(&set);
    sigaddset(&set, sig);
    CHECK(sigtimedwait(&set, NULL, &(struct timespec){ .tv_sec = 4 }) == sig);
}

int test_pty_session(void) {
    alarm(15);
    int m;
    char path[64];
    struct winsize ws = { .ws_row = 33, .ws_col = 95 };
    pid_t child = forkpty(&m, path, NULL, &ws);
    CHECK(child >= 0);
    if (!child) {
        alarm(12);
        pid_t pid = getpid();
        CHECK(getsid(0) == pid && getpgrp() == pid);
        CHECK(tcgetsid(0) == pid && tcgetpgrp(2) == pid && !tcsetpgrp(1, pid));
        char name[64];
        CHECK(!ttyname_r(0, name, sizeof name) && !strcmp(name, path));
        int alias = open("/dev/tty", O_RDWR | O_NOCTTY);
        CHECK(alias >= 0 && tcgetsid(alias) == pid && tcgetpgrp(alias) == pid);
        CHECK(!ttyname_r(alias, name, sizeof name) && !strcmp(name, "/dev/tty"));
        struct winsize check;
        CHECK(!ioctl(alias, TIOCGWINSZ, &check) && !memcmp(&check, &ws, sizeof ws));
        sigset_t blocked;
        sigemptyset(&blocked);
        sigaddset(&blocked, SIGWINCH);
        sigaddset(&blocked, SIGINT);
        sigaddset(&blocked, SIGQUIT);
        sigaddset(&blocked, SIGHUP);
        sigaddset(&blocked, SIGCONT);
        CHECK(!sigprocmask(SIG_BLOCK, &blocked, NULL));
        CHECK(write(alias, "hello\n", 6) == 6);
        expect(0, "test\n", 5);
        CHECK(write(2, "next\n", 5) == 5);
        wait_signal(SIGWINCH);
        CHECK(!ioctl(0, TIOCGWINSZ, &check) && check.ws_row == 40 && check.ws_col == 100);
        CHECK(write(1, "win\n", 4) == 4);
        wait_signal(SIGINT);
        wait_signal(SIGQUIT);
        CHECK(write(1, "ready\n", 6) == 6);
        wait_signal(SIGHUP);
        wait_signal(SIGCONT);
        FAILS(open("/dev/tty", O_RDWR), ENXIO);
        char ch;
        CHECK(!read(alias, &ch, 1));
        FAILS(write(alias, "x", 1), EIO);
        _exit(49);
    }
    CHECK(getsid(0) != child && tcgetpgrp(m) == child && tcgetsid(m) == child);
    expect(m, "hello\r\n", 7);
    CHECK(write(m, "test\n", 5) == 5);
    expect(m, "test\r\nnext\r\n", 12);
    ws.ws_row = 40;
    ws.ws_col = 100;
    CHECK(!ioctl(m, TIOCSWINSZ, &ws));
    expect(m, "win\r\n", 5);
    CHECK(write(m, "\003", 1) == 1);
    FAILS(ioctl(m, TIOCSIG, SIGKILL), EINVAL);
    CHECK(!ioctl(m, TIOCSIG, SIGQUIT));
    expect(m, "^C\r\nready\r\n", 11);
    CHECK(!close(m));
    reap(child, 49);
    alarm(0);
    puts("musl forkpty sessions and hangup passed");
    return 0;
}

static void raw_mode(int fd) {
    struct termios t;
    CHECK(!tcgetattr(fd, &t));
    cfmakeraw(&t);
    CHECK(!tcsetattr(fd, TCSANOW, &t));
}

static void nonblock(int fd, int on) {
    int old = fcntl(fd, F_GETFL);
    CHECK(old >= 0 && !fcntl(fd, F_SETFL, on ? old | O_NONBLOCK : old & ~O_NONBLOCK));
}

static void packet(int m, unsigned flag) {
    unsigned char byte[2] = {0};
    CHECK((events(m, POLLPRI | POLLIN) & (POLLPRI | POLLIN)) == (POLLPRI | POLLIN));
    CHECK(read(m, byte, sizeof byte) == 1 && byte[0] == flag);
    CHECK(!(events(m, POLLPRI) & POLLPRI));
}

int test_pty_packets(void) {
    alarm(15);
    int m, s, one = 1, zero = 0;
    CHECK(!openpty(&m, &s, NULL, NULL, NULL));
    FAILS(ioctl(s, TIOCPKT, &one), ENOTTY);
    FAILS(ioctl(m, TIOCPKT, (void *)1), EFAULT);
    CHECK(!query(m, TIOCGPKT));
    CHECK(!ioctl(m, TIOCPKT, &one) && query(m, TIOCGPKT));
    int ep = epoll_create1(EPOLL_CLOEXEC);
    struct epoll_event ev = { .events = EPOLLPRI | EPOLLET, .data.u64 = 49 };
    CHECK(ep >= 0 && !epoll_ctl(ep, EPOLL_CTL_ADD, m, &ev));
    raw_mode(s);
    CHECK(epoll_wait(ep, &ev, 1, 1000) == 1 && ev.data.u64 == 49 && ev.events == EPOLLPRI);
    packet(m, TIOCPKT_NOSTOP);
    CHECK(write(s, "hi", 2) == 2);
    CHECK(query(m, FIONREAD) == 2 && !query(s, TIOCOUTQ));
    expect(m, "\0hi", 3);
    CHECK(write(m, "drop", 4) == 4 && write(s, "erase", 5) == 5);
    CHECK(!tcflush(s, TCIOFLUSH));
    packet(m, TIOCPKT_FLUSHREAD | TIOCPKT_FLUSHWRITE);
    CHECK(!query(s, FIONREAD) && !query(m, FIONREAD));
    nonblock(s, 1);
    CHECK(!tcflow(s, TCOOFF));
    packet(m, TIOCPKT_STOP);
    CHECK(!(events(s, POLLOUT) & POLLOUT));
    FAILS(write(s, "hold", 4), EAGAIN);
    CHECK(!tcflow(s, TCOON));
    packet(m, TIOCPKT_START);
    CHECK(events(s, POLLOUT) == POLLOUT);
    CHECK(!tcflow(s, TCIOFF) && !tcflow(s, TCION));
    expect(m, "\0\023\021", 3);
    struct termios t;
    CHECK(!tcgetattr(s, &t));
    t.c_iflag |= IXON;
    CHECK(!tcsetattr(s, TCSANOW, &t));
    packet(m, TIOCPKT_DOSTOP);
    // Flow characters take no input slot. Fill the slave input ring to
    // ensure XOFF and XON still reach the driver under backpressure.
    char full[4096] = {0};
    nonblock(m, 1);
    CHECK(write(m, full, sizeof full) == sizeof full);
    FAILS(write(m, "n", 1), EAGAIN);
    CHECK(write(m, "\023", 1) == 1);
    fd_set exceptional;
    FD_ZERO(&exceptional);
    FD_SET(m, &exceptional);
    CHECK(select(m+1, NULL, NULL, &exceptional, &(struct timeval){0}) == 1);
    CHECK(FD_ISSET(m, &exceptional));
    packet(m, TIOCPKT_STOP);
    CHECK(write(m, "\021", 1) == 1);
    packet(m, TIOCPKT_START);
    CHECK(query(s, FIONREAD) == sizeof full);
    CHECK(read(s, full, sizeof full) == sizeof full);
    CHECK(!query(s, FIONREAD));
    t.c_lflag |= ISIG;
    CHECK(!tcsetattr(s, TCSANOW, &t));
    CHECK(write(m, full, sizeof full) == sizeof full);
    CHECK(write(s, full, sizeof full) == sizeof full);
    CHECK(!events(s, POLLOUT) && !events(m, POLLOUT));
    CHECK(write(m, "\003", 1) == 1);
    packet(m, TIOCPKT_FLUSHREAD | TIOCPKT_FLUSHWRITE);
    CHECK(!query(s, FIONREAD) && !query(m, FIONREAD));
    CHECK(write(s, full, sizeof full - 1) == sizeof full - 1);
    CHECK(events(s, POLLOUT) == POLLOUT);
    CHECK(write(s, "y", 1) == 1);
    CHECK(!tcflush(s, TCOFLUSH));
    packet(m, TIOCPKT_FLUSHWRITE);
    CHECK(!ioctl(m, TIOCPKT, &zero) && !query(m, TIOCGPKT));
    CHECK(write(s, "end", 3) == 3);
    expect(m, "end", 3);
    CHECK(!close(s) && !close(m) && !close(ep));
    alarm(0);
    puts("musl terminal packets and flow control passed");
    return 0;
}

enum { ring = 4096 };

static void fill(int writer, int reader) {
    unsigned char data[ring], bytes[ring];
    for (size_t i = 0; i < sizeof data; ++i) data[i] = (i * 37u + 131u) & 255;
    nonblock(writer, 1);
    CHECK(write(writer, data, 1000) == 1000);
    CHECK(write(writer, data + 1000, sizeof data - 1000) == ring - 1000);
    CHECK(query(reader, FIONREAD) == ring);
    CHECK(!(events(writer, POLLOUT) & POLLOUT));
    FAILS(write(writer, "x", 1), EAGAIN);
    int ep = epoll_create1(0);
    struct epoll_event ev = { .events = EPOLLOUT | EPOLLONESHOT, .data.fd = writer };
    CHECK(ep >= 0 && !epoll_ctl(ep, EPOLL_CTL_ADD, writer, &ev));
    CHECK(epoll_wait(ep, &ev, 1, 0) == 0);
    CHECK(read(reader, bytes, 333) == 333 && !memcmp(bytes, data, 333));
    CHECK(epoll_wait(ep, &ev, 1, 1000) == 1 && ev.data.fd == writer && ev.events == EPOLLOUT);
    CHECK(!close(ep));
    CHECK(write(writer, data, sizeof data) == 333);
    CHECK(read(reader, bytes, sizeof bytes) == ring);
    CHECK(!memcmp(bytes, data + 333, ring - 333));
    CHECK(!memcmp(bytes + ring - 333, data, 333));
    CHECK(!query(reader, FIONREAD));
    nonblock(writer, 0);
}

struct transfer {
    int writer;
    unsigned seed;
};

static unsigned char item(unsigned seed, size_t pos) {
    return (unsigned char)(pos * 179 + (pos >> 8) + seed);
}

static void *send_blocks(void *arg) {
    struct transfer *x = arg;
    unsigned char data[2500];
    for (unsigned i = 0; i < 40; ++i) {
        for (size_t j = 0; j < sizeof data; ++j)
            data[j] = item(x->seed, i * sizeof data + j);
        size_t done = 0;
        while (done < sizeof data) {
            ssize_t n = write(x->writer, data + done, sizeof data - done);
            CHECK(n > 0);
            done += n;
        }
    }
    return NULL;
}

int test_pty_pressure(void) {
    alarm(20);
    int m, s;
    CHECK(!openpty(&m, &s, NULL, NULL, NULL));
    raw_mode(s);
    fill(m, s);
    fill(s, m);
    struct transfer x[] = { {m, 83}, {s, 191} };
    pthread_t threads[2];
    for (int i = 0; i < 2; ++i) CHECK(!pthread_create(&threads[i], NULL, send_blocks, &x[i]));
    struct pollfd fds[] = { { .fd = s }, { .fd = m } };
    size_t totals[] = {0, 0};
    while (totals[0] != 100000 || totals[1] != 100000) {
        for (int i = 0; i < 2; ++i) fds[i].events = totals[i] < 100000 ? POLLIN : 0;
        CHECK(poll(fds, 2, 3000) > 0);
        for (int i = 0; i < 2; ++i) {
            if (!fds[i].revents) continue;
            CHECK(fds[i].revents == POLLIN);
            unsigned char data[913];
            ssize_t n = read(fds[i].fd, data, sizeof data);
            CHECK(n > 0);
            for (ssize_t j = 0; j < n; ++j)
                CHECK(data[j] == item(x[i].seed, totals[i]++));
            CHECK(totals[i] <= 100000);
        }
    }
    for (int i = 0; i < 2; ++i) CHECK(!pthread_join(threads[i], NULL));
    CHECK(!query(m, FIONREAD) && !query(s, FIONREAD));
    CHECK(!close(s) && !close(m));
    alarm(0);
    puts("musl full duplex terminal pressure passed");
    return 0;
}

enum { pairs = 16, clients = 6 };

static int listed(void) {
    DIR *dir = opendir("/dev/pts");
    CHECK(dir);
    int seen = 0, count = 0;
    struct dirent *entry;
    while ((entry = readdir(dir))) {
        if (entry->d_name[0] == '.') continue;
        int index = atoi(entry->d_name);
        CHECK(index >= 0 && index < pairs && !(seen & (1 << index)));
        CHECK(entry->d_type == DT_CHR);
        struct stat st;
        CHECK(!fstatat(dirfd(dir), entry->d_name, &st, 0) && S_ISCHR(st.st_mode));
        CHECK(st.st_ino == entry->d_ino);
        seen |= 1 << index;
        ++count;
    }
    CHECK(!closedir(dir));
    return count;
}

static pthread_barrier_t race;
static atomic_int occupied;

static void *cycle(void *arg) {
    unsigned id = (uintptr_t)arg;
    for (int n = 0; n < 24; ++n) {
        int m, s;
        CHECK(!openpty(&m, &s, NULL, NULL, NULL));
        int index = query(m, TIOCGPTN);
        CHECK(index >= 0 && index < pairs);
        int bit = 1 << index;
        CHECK(!(atomic_fetch_or(&occupied, bit) & bit));
        raw_mode(s);
        unsigned char bytes[3] = {id, n, 0};
        CHECK(write(m, bytes, 3) == 3 && write(s, bytes, 3) == 3);
        pthread_barrier_wait(&race);
        expect(s, bytes, sizeof bytes);
        expect(m, bytes, sizeof bytes);
        CHECK(!close(m));
        CHECK(atomic_fetch_and(&occupied, ~bit) & bit);
        CHECK(!close(s));
    }
    return NULL;
}

int test_pty_pool(void) {
    alarm(20);
    int fd[pairs], s;
    char path[64];
    CHECK(!listed());
    FAILS(open("/dev/pts/00", O_RDONLY), ENOENT);
    FAILS(open("/dev/pts/+1", O_RDONLY), ENOENT);
    FAILS(open("/dev/pts/18446744073709551616", O_RDONLY), ENOENT);
    CHECK(!openpty(&fd[0], &s, path, NULL, NULL));
    struct stat before;
    CHECK(!fstat(s, &before));
    for (int i = 1; i < pairs; ++i) {
        fd[i] = posix_openpt(O_RDWR | O_NOCTTY);
        CHECK(fd[i] >= 0);
    }
    CHECK(listed() == pairs);
    FAILS(posix_openpt(O_RDWR | O_NOCTTY), EAGAIN);
    FAILS(open("/dev/ptmx", O_RDWR), ENOSPC);
    CHECK(!close(fd[0]) && listed() == pairs - 1);
    FAILS(open("/dev/ptmx", O_RDWR), ENOSPC);
    CHECK(!close(s));
    CHECK(!openpty(&fd[0], &s, NULL, NULL, NULL));
    struct stat after;
    CHECK(!stat(path, &after) && before.st_ino != after.st_ino);
    CHECK(!close(s));
    for (int i = 0; i < pairs; ++i) CHECK(!close(fd[i]));
    CHECK(!listed());
    struct rlimit limit;
    CHECK(!getrlimit(RLIMIT_NOFILE, &limit));
    int m = posix_openpt(O_RDWR | O_NOCTTY);
    CHECK(m >= 0 && !unlockpt(m));
    CHECK(!setrlimit(RLIMIT_NOFILE, &(struct rlimit){ m + 1, limit.rlim_max }));
    for (int i = 0; i < 80; ++i) FAILS(ioctl(m, TIOCGPTPEER, O_RDWR | O_NOCTTY), EMFILE);
    FAILS(open("/dev/ptmx", O_RDWR), EMFILE);
    CHECK(!setrlimit(RLIMIT_NOFILE, &limit));
    s = ioctl(m, TIOCGPTPEER, O_RDWR | O_NOCTTY);
    CHECK(s >= 0 && !close(s) && !close(m));
    pthread_t threads[clients];
    CHECK(!pthread_barrier_init(&race, NULL, clients));
    for (int i = 0; i < clients; ++i)
        CHECK(!pthread_create(&threads[i], NULL, cycle, (void *)(uintptr_t)i));
    for (int i = 0; i < clients; ++i) CHECK(!pthread_join(threads[i], NULL));
    CHECK(!pthread_barrier_destroy(&race) && !atomic_load(&occupied) && !listed());
    alarm(0);
    puts("musl terminal allocation and reuse passed");
    return 0;
}

static void stopped(pid_t target, int sig) {
    int status;
    CHECK(waitpid(target, &status, WUNTRACED) == target);
    CHECK(WIFSTOPPED(status) && WSTOPSIG(status) == sig);
}

static void job_leader(void) {
    alarm(12);
    struct termios t;
    CHECK(!tcgetattr(0, &t));
    t.c_lflag |= TOSTOP;
    t.c_lflag &= ~ECHO;
    CHECK(!tcsetattr(0, TCSANOW, &t));
    pid_t worker = fork();
    CHECK(worker >= 0);
    if (!worker) {
        CHECK(!setpgid(0, 0));
        expect(0, "go\n", 3);
        CHECK(tcgetpgrp(0) == getpid());
        CHECK(!tcsetpgrp(0, getsid(0)));
        CHECK(write(1, "fg\n", 3) == 3);
        CHECK(tcgetpgrp(0) == getpid());
        for (;;) pause();
    }
    stopped(worker, SIGTTIN);
    CHECK(write(1, "input\n", 6) == 6);
    CHECK(!tcsetpgrp(0, worker));
    CHECK(!kill(worker, SIGCONT));
    stopped(worker, SIGTTOU);
    CHECK(!tcsetpgrp(0, worker));
    CHECK(!kill(worker, SIGCONT));
    int status;
    CHECK(waitpid(worker, &status, 0) == worker);
    CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGINT);
    CHECK(signal(SIGTTOU, SIG_IGN) != SIG_ERR);
    CHECK(!tcsetpgrp(0, getpgrp()));
    CHECK(write(1, "back\n", 5) == 5);
    _exit(0);
}

int test_pty_jobs(void) {
    alarm(15);
    int m;
    pid_t child = forkpty(&m, NULL, NULL, NULL);
    CHECK(child >= 0);
    if (!child) job_leader();
    expect(m, "input\r\n", 7);
    CHECK(write(m, "go\n", 3) == 3);
    expect(m, "fg\r\n", 4);
    CHECK(tcgetsid(m) == child && tcgetpgrp(m) > 0 && tcgetpgrp(m) != child);
    CHECK(write(m, "\003", 1) == 1);
    expect(m, "back\r\n", 6);
    reap(child, 0);
    CHECK(!close(m));
    alarm(0);
    puts("musl pseudoterminal job control passed");
    return 0;
}

int test_pty_control(void) {
    alarm(15);
    int m[2], s[2];
    char path[2][64];
    for (int i = 0; i < 2; ++i) {
        CHECK(!openpty(&m[i], &s[i], path[i], NULL, NULL));
        raw_mode(s[i]);
    }
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        CHECK(setsid() == getpid());
        CHECK(signal(SIGHUP, SIG_IGN) != SIG_ERR);
        int skip = open(path[0], O_RDWR | O_NOCTTY);
        CHECK(skip >= 0);
        FAILS(open("/dev/tty", O_RDWR), ENXIO);
        FAILS(tcgetsid(skip), ENOTTY);
        int own = open(path[0], O_RDWR);
        CHECK(own >= 0 && tcgetsid(skip) == getpid());
        int old = open("/dev/tty", O_RDWR | O_NOCTTY);
        CHECK(old >= 0 && !ioctl(old, TIOCSCTTY, 0));
        FAILS(ioctl(s[1], TIOCSCTTY, 0), EPERM);
        CHECK(!ioctl(own, TIOCNOTTY, 0));
        FAILS(open("/dev/tty", O_RDWR), ENXIO);
        CHECK(!ioctl(s[1], TIOCSCTTY, 0));
        int now = open("/dev/tty", O_RDWR | O_NOCTTY);
        CHECK(now >= 0 && tcgetsid(now) == getpid());
        FAILS(tcgetsid(old), ENOTTY);
        CHECK(write(old, "old", 3) == 3 && write(now, "new", 3) == 3);
        _exit(49);
    }
    expect(m[0], "old", 3);
    expect(m[1], "new", 3);
    reap(child, 49);
    for (int i = 0; i < 2; ++i) {
        FAILS(tcgetsid(m[i]), ENOTTY);
        CHECK(!close(m[i]) && !close(s[i]));
    }
    alarm(0);
    puts("musl controlling terminal isolation passed");
    return 0;
}

struct parked {
    int fd;
    int kind;
    atomic_int stage;
};

static void interrupt_read(int signo) {
    (void)signo;
}

static void *park(void *opaque) {
    struct parked *task = opaque;
    char c;
    atomic_store_explicit(&task->stage, 1, memory_order_release);
    switch (task->kind) {
    case 0: FAILS(read(task->fd, &c, 1), EIO); break;
    case 1: CHECK(!read(task->fd, &c, 1)); break;
    case 2: FAILS(write(task->fd, "w", 1), EIO); break;
    case 3: FAILS(read(task->fd, &c, 1), EINTR); break;
    case 4: FAILS(write(task->fd, "w", 1), EINTR); break;
    }
    atomic_store_explicit(&task->stage, 2, memory_order_release);
    return NULL;
}

int test_pty_wait(void) {
    alarm(15);
    CHECK(!sigaction(SIGUSR1, &(struct sigaction){.sa_handler = interrupt_read}, NULL));
    for (int kind = 0; kind <= 4; ++kind) {
        int m, s;
        CHECK(!openpty(&m, &s, NULL, NULL, NULL));
        raw_mode(s);
        struct parked task = { .fd = (kind == 0 || kind == 4) ? m : s, .kind = kind };
        if (kind == 2 || kind == 4) {
            char buf[ring] = {0};
            CHECK(write(task.fd, buf, sizeof buf) == ring && !(events(task.fd, POLLOUT) & POLLOUT));
        }
        pthread_t worker;
        CHECK(!pthread_create(&worker, NULL, park, &task));
        while (!atomic_load_explicit(&task.stage, memory_order_acquire)) sched_yield();
        CHECK(!usleep(20000) && atomic_load(&task.stage) == 1);
        if (kind >= 3) {
            // If the first signal arrived before the blocking syscall,
            // repeat while the worker is live. No descriptor is reused.
            while (atomic_load_explicit(&task.stage, memory_order_acquire) == 1) {
                int rc = pthread_kill(worker, SIGUSR1);
                CHECK(!rc || rc == ESRCH);
                CHECK(!usleep(10000));
            }
        } else if (kind == 0) {
            CHECK(!close(s));
            s = -1;
        } else {
            CHECK(!close(m));
            m = -1;
        }
        CHECK(!pthread_join(worker, NULL) && atomic_load(&task.stage) == 2);
        if (m >= 0) CHECK(!close(m));
        if (s >= 0) CHECK(!close(s));
    }
    alarm(0);
    puts("musl terminal interruption and blocked hangup passed");
    return 0;
}
