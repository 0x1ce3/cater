/* System log tests shared by the static and dynamic musl clients.
 * Each case takes a fresh cursor. Snapshot and classic reads deliberately
 * exercise different positions on the same history. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/klog.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <syslog.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "logs line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, code) CHECK((expr) == -1 && errno == (code))
#include "pass_fd.h"

enum { READ = 2, READ_ALL, READ_CLEAR, CLEAR, CONSOLE_OFF, CONSOLE_ON,
       CONSOLE_LEVEL, SIZE_UNREAD, SIZE_BUFFER };
enum { SLOT = 1024, RECORDS = 256 };

static int device(int flags) {
    int fd = open("/dev/kmsg", flags | O_CLOEXEC);
    CHECK(fd >= 0);
    return fd;
}

static int cursor(void) {
    int fd = device(O_RDONLY | O_NONBLOCK);
    CHECK(!lseek(fd, 0, SEEK_END));
    return fd;
}

static void send_line(int fd, const char *line) {
    CHECK(write(fd, line, strlen(line)) == (ssize_t)strlen(line));
}

static void drop(int fd) {
    CHECK(close(fd) == 0);
}

static void empty(int fd) {
    char buf[SLOT];
    FAILS(read(fd, buf, sizeof buf), EAGAIN);
}

struct record {
    unsigned pri;
    unsigned long long sequence, us;
    char data[SLOT + 1];
};

static void decode(struct record *r, int n) {
    CHECK(n > 0 && n <= SLOT && r->data[n - 1] == '\n');
    r->data[n] = 0;
    int start = 0;
    CHECK(sscanf(r->data, "%u,%llu,%llu,-;%n", &r->pri, &r->sequence, &r->us, &start) == 3);
    CHECK(start > 0 && start < n && strchr(r->data, '\n') == r->data + n - 1);
    memmove(r->data, r->data + start, n - start);
    r->data[n - 1 - start] = 0;
}

static unsigned long long expect(int fd, unsigned pri, const char *text) {
    struct record r;
    decode(&r, read(fd, r.data, SLOT));
    CHECK(r.pri == pri && !strcmp(r.data, text));
    return r.sequence;
}

int test_log_api(void) {
    struct stat st;
    CHECK(!stat("/dev/kmsg", &st) && S_ISCHR(st.st_mode));
    CHECK(!stat("/proc/kmsg", &st) && S_ISREG(st.st_mode));
    FAILS(open("/proc/kmsg", O_WRONLY), EROFS);
    CHECK(!klogctl(1, NULL, 0) && !klogctl(0, NULL, 0));
    CHECK(klogctl(SIZE_BUFFER, NULL, 0) == RECORDS * SLOT);
    FAILS(klogctl(11, NULL, 0), EINVAL);
    FAILS(klogctl(-1, NULL, 0), EINVAL);
    FAILS(klogctl(READ_ALL, NULL, 1), EINVAL);
    char buf[32];
    FAILS(klogctl(READ, buf, -1), EINVAL);
    CHECK(!klogctl(READ, buf, 0));
    FAILS(klogctl(CONSOLE_LEVEL, NULL, 0), EINVAL);
    FAILS(klogctl(CONSOLE_LEVEL, NULL, 9), EINVAL);
    CHECK(!klogctl(CONSOLE_OFF, NULL, 0) && !klogctl(CONSOLE_OFF, NULL, 0));
    CHECK(!klogctl(CONSOLE_ON, NULL, 0) && !klogctl(CONSOLE_LEVEL, NULL, 8));
    int wr = device(O_WRONLY), rd = cursor();
    CHECK(fcntl(rd, F_GETFD) == FD_CLOEXEC);
    FAILS(read(wr, buf, sizeof buf), EBADF);
    FAILS(write(rd, "x", 1), EBADF);
    FAILS(lseek(wr, 0, SEEK_SET), ESPIPE);
    FAILS(lseek(rd, 1, SEEK_SET), ESPIPE);
    FAILS(lseek(rd, 0, SEEK_CUR), ENXIO);
    FAILS(lseek(rd, 0, SEEK_HOLE), ENXIO);
    CHECK(write(wr, "", 0) == 0 && read(rd, buf, 0) == 0);
    empty(rd);
    send_line(wr, "<3>application\n");
    expect(rd, 11, "application");
    send_line(wr, "<2047>a;b\\c\r\n");
    expect(rd, 2047, "a;b\\x5cc\\x0d");
    send_line(wr, "<x>fallback");
    expect(rd, 12, "<x>fallback");
    drop(rd);
    drop(wr);
    puts("log api passed");
    return 0;
}

int test_log_cursors(void) {
    int a = cursor(), b = cursor(), copy = dup(a), wr = device(O_WRONLY);
    CHECK(copy >= 0);
    int pair[2];
    CHECK(!socketpair(AF_UNIX, SOCK_DGRAM, 0, pair));
    pass_fd(pair[0], a);
    drop(a);
    int received = get_fd(pair[1]);
    drop(pair[0]);
    drop(pair[1]);
    CHECK(!klogctl(CLEAR, NULL, 0));
    send_line(wr, "first");
    send_line(wr, "second");
    unsigned long long seq = expect(copy, 12, "first");
    CHECK(expect(received, 12, "second") == seq + 1);
    empty(copy);
    CHECK(expect(b, 12, "first") == seq);
    char path[64];
    snprintf(path, sizeof path, "/proc/self/fd/%d", copy);
    int reopened = open(path, O_RDONLY | O_NONBLOCK);
    CHECK(reopened >= 0 && !lseek(reopened, 0, SEEK_DATA));
    CHECK(expect(reopened, 12, "first") == seq);
    CHECK(!klogctl(CLEAR, NULL, 0));
    CHECK(!lseek(received, 0, SEEK_DATA));
    empty(copy);
    CHECK(expect(b, 12, "second") == seq + 1);
    CHECK(expect(reopened, 12, "second") == seq + 1);
    CHECK(!lseek(b, 0, SEEK_SET));
    struct record r;
    decode(&r, read(b, r.data, SLOT));
    CHECK(r.sequence <= seq);
    send_line(wr, "forked");
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        expect(received, 12, "forked");
        _exit(0);
    }
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    empty(copy);
    drop(reopened);
    drop(b);
    drop(copy);
    drop(received);
    drop(wr);
    puts("log cursors passed");
    return 0;
}

static void drain(int fd) {
    char bytes[8192];
    while (read(fd, bytes, sizeof bytes) > 0) {}
    CHECK(errno == EAGAIN && klogctl(SIZE_UNREAD, NULL, 0) == 0);
}

int test_log_shared(void) {
    int fd = open("/proc/kmsg", O_NONBLOCK | O_RDONLY);
    int other = open("/proc/kmsg", O_NONBLOCK | O_RDONLY);
    CHECK(fd >= 0 && other >= 0);
    FAILS(lseek(fd, 0, SEEK_SET), ESPIPE);
    drain(fd);
    empty(other);
    struct pollfd poller = { .fd = fd, .events = POLLIN };
    CHECK(!poll(&poller, 1, 0));
    int wr = device(O_WRONLY);
    send_line(wr, "<29>cross-reader");
    CHECK(poll(&poller, 1, 100) == 1 && poller.revents == POLLIN);
    char unusable[64];
    struct iovec pos = { .iov_base = unusable, .iov_len = sizeof unusable };
    FAILS(pread(fd, unusable, sizeof unusable, 0), ESPIPE);
    FAILS(preadv(fd, &pos, 1, 0), ESPIPE);
    CHECK(mmap(NULL, 4096, PROT_READ, MAP_PRIVATE, fd, 0) == MAP_FAILED && errno == ENODEV);
    int pipes[2];
    CHECK(!pipe(pipes));
    FAILS(splice(fd, NULL, pipes[1], NULL, 1, SPLICE_F_NONBLOCK), EINVAL);
    drop(pipes[0]);
    drop(pipes[1]);
    int available = klogctl(SIZE_UNREAD, NULL, 0);
    char line[SLOT + 1] = {0};
    CHECK(available > 20 && available < SLOT);
    CHECK(read(other, line, 2) == 2);
    CHECK(klogctl(READ, line + 2, 3) == 3);
    CHECK(klogctl(SIZE_UNREAD, NULL, 0) == available - 5);
    CHECK(!klogctl(CLEAR, NULL, 0));
    CHECK(read(fd, line + 5, SLOT - 5) == available - 5);
    CHECK(!strncmp(line, "<29>[", 5) && strstr(line, "] cross-reader\n"));
    CHECK(!poll(&poller, 1, 0));
    empty(other);
    send_line(wr, "kept");
    int n = klogctl(READ_ALL, line, SLOT);
    CHECK(n > 0 && klogctl(SIZE_UNREAD, NULL, 0) == n);
    CHECK(klogctl(READ, line, SLOT) == n);
    empty(fd);
    drop(wr);
    drop(other);
    drop(fd);
    puts("log shared passed");
    return 0;
}

int test_log_snapshot(void) {
    int fd = cursor(), wr = device(O_WRONLY);
    char buf[2 * SLOT + 1] = {0};
    CHECK(!klogctl(CLEAR, NULL, 0));
    send_line(wr, "<18>alpha");
    int first = klogctl(READ_ALL, buf, sizeof buf - 1);
    CHECK(first > 0 && strstr(buf, "<18>[") && strstr(buf, "] alpha\n"));
    send_line(wr, "<19>bravo");
    int total = klogctl(READ_ALL, buf, sizeof buf - 1);
    CHECK(total == 2 * first && strstr(buf, "] bravo\n"));
    char short_buf[SLOT] = {0};
    CHECK(klogctl(READ_ALL, short_buf, first - 1) == 0);
    CHECK(klogctl(READ_ALL, short_buf, total - 1) == first);
    CHECK(!memcmp(short_buf, buf + first, first));
    CHECK(klogctl(READ_CLEAR, short_buf, first) == first);
    CHECK(!klogctl(READ_ALL, buf, sizeof buf));
    expect(fd, 18, "alpha");
    expect(fd, 19, "bravo");
    CHECK(!lseek(fd, 0, SEEK_DATA));
    empty(fd);
    send_line(wr, "after");
    CHECK(klogctl(READ_ALL, buf, SLOT) > 0);
    expect(fd, 12, "after");
    drop(fd);
    drop(wr);
    puts("log snapshot passed");
    return 0;
}

int test_log_faults(void) {
    int wr = device(O_WRONLY), rd = cursor();
    char *bad = mmap(NULL, 4096, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK(bad != MAP_FAILED);
    int shared = open("/proc/kmsg", O_NONBLOCK | O_RDONLY);
    CHECK(shared >= 0);
    drain(shared);
    CHECK(!klogctl(CLEAR, NULL, 0));
    struct iovec vec[] = {{.iov_base = "<28>part", .iov_len = 8}, {.iov_base = bad, .iov_len = 4}};
    FAILS(writev(wr, vec, 2), EFAULT);
    char long_line[SLOT];
    memset(long_line, 'z', sizeof long_line);
    FAILS(write(wr, long_line, 961), EINVAL);
    memset(long_line, '\n', sizeof long_line);
    FAILS(write(wr, long_line, 300), EINVAL);
    empty(rd);
    empty(shared);
    vec[1].iov_base = "-two";
    CHECK(writev(wr, vec, 2) == 12);
    struct record r;
    FAILS(read(rd, r.data, 4), EINVAL);
    FAILS(read(rd, bad, SLOT), EFAULT);
    vec[0].iov_base = r.data;
    vec[1].iov_base = bad;
    vec[1].iov_len = SLOT - 8;
    FAILS(readv(rd, vec, 2), EFAULT);
    vec[1].iov_base = r.data + 8;
    decode(&r, readv(rd, vec, 2));
    CHECK(r.pri == 28 && !strcmp(r.data, "part-two"));
    empty(rd);
    FAILS(klogctl(READ_CLEAR, bad, SLOT), EFAULT);
    int n = klogctl(READ_ALL, r.data, SLOT);
    CHECK(n > 0);
    FAILS(klogctl(READ, bad, SLOT), EFAULT);
    FAILS(read(shared, bad, SLOT), EFAULT);
    CHECK(klogctl(SIZE_UNREAD, NULL, 0) == n);
    CHECK(read(shared, r.data, SLOT) == n);
    empty(shared);
    memset(long_line, 'z', sizeof long_line);
    CHECK(write(wr, long_line, 960) == 960);
    decode(&r, read(rd, r.data, SLOT));
    CHECK(strlen(r.data) == 960 && !memcmp(r.data, long_line, 960));
    CHECK(!munmap(bad, 4096));
    drop(rd);
    drop(wr);
    drop(shared);
    puts("log faults passed");
    return 0;
}

int test_log_overrun(void) {
    int wr = device(O_WRONLY), stale = cursor(), mirror = cursor();
    int shared = open("/proc/kmsg", O_NONBLOCK | O_RDONLY);
    CHECK(shared >= 0);
    drain(shared);
    CHECK(!klogctl(CLEAR, NULL, 0));
    send_line(wr, "evict");
    char tmp[48];
    CHECK(read(shared, tmp, 4) == 4);
    unsigned long long seq = expect(mirror, 12, "evict");
    for (int i = 0; i < RECORDS + 3; ++i) {
        snprintf(tmp, sizeof tmp, "<185>seq%d", i);
        send_line(wr, tmp);
    }
    struct pollfd f = { .fd = stale, .events = POLLIN | POLLPRI };
    CHECK(poll(&f, 1, 0) == 1 && f.revents == (POLLIN | POLLPRI | POLLERR));
    FAILS(read(stale, tmp, sizeof tmp), EPIPE);
    CHECK(poll(&f, 1, 0) == 1 && f.revents == POLLIN);
    CHECK(!lseek(mirror, 0, SEEK_DATA));
    CHECK(expect(mirror, 185, "seq3") == seq + 4);
    for (int i = 3; i < RECORDS + 3; ++i) {
        snprintf(tmp, sizeof tmp, "seq%d", i);
        CHECK(expect(stale, 185, tmp) == seq + i + 1);
    }
    empty(stale);
    CHECK(!poll(&f, 1, 0));
    size_t available = klogctl(SIZE_UNREAD, NULL, 0);
    CHECK(available > 0 && available <= SLOT * RECORDS);
    char *block = malloc(available + 1);
    CHECK(block && klogctl(READ_ALL, block, available) == (int)available);
    block[available] = 0;
    CHECK(!strstr(block, "evict") && strstr(block, "] seq3\n") && strstr(block, "] seq258\n"));
    CHECK(read(shared, block, available) == (ssize_t)available);
    empty(shared);
    free(block);
    drop(wr);
    drop(stale);
    drop(mirror);
    drop(shared);
    puts("log overrun passed");
    return 0;
}

static _Atomic int handled;
struct interrupt {
    pthread_t reader;
    int wr;
    int restart;
    _Atomic int done;
};

static void handler(int sig) {
    if (sig == SIGUSR1) atomic_store(&handled, 1);
}

static void *wake_reader(void *arg) {
    struct interrupt *test = arg;
    for (int i = 0; i < 200; ++i) {
        usleep(2000);
        if (atomic_load(&test->done)) return NULL;
        CHECK(!pthread_kill(test->reader, SIGUSR1));
        if (test->restart) {
            for (int j = 0; j < 3000 && !atomic_load(&handled); ++j) usleep(1000);
            CHECK(atomic_load(&handled));
            send_line(test->wr, "resume");
            return NULL;
        }
    }
    CHECK(atomic_load(&test->done));
    return NULL;
}

int test_log_wait(void) {
    int fd = cursor(), wr = device(O_WRONLY);
    int ep = epoll_create1(EPOLL_CLOEXEC);
    CHECK(ep >= 0);
    struct epoll_event ev = { .events = EPOLLIN | EPOLLONESHOT, .data.u64 = 0x12349876 };
    CHECK(!epoll_ctl(ep, EPOLL_CTL_ADD, fd, &ev));
    struct epoll_event got;
    CHECK(!epoll_wait(ep, &got, 1, 1));
    send_line(wr, "wake");
    CHECK(epoll_wait(ep, &got, 1, 500) == 1 && got.data.u64 == ev.data.u64 && got.events == EPOLLIN);
    CHECK(!epoll_wait(ep, &got, 1, 0));
    CHECK(!epoll_ctl(ep, EPOLL_CTL_MOD, fd, &ev));
    CHECK(epoll_wait(ep, &got, 1, 0) == 1);
    expect(fd, 12, "wake");
    drop(ep);
    int shared = open("/proc/kmsg", O_NONBLOCK | O_RDONLY);
    CHECK(shared >= 0);
    drain(shared);
    CHECK(!fcntl(fd, F_SETFL, 0) && !fcntl(shared, F_SETFL, 0));
    for (int which = 0; which < 3; ++which) {
        for (int restart = 0; restart < 2; ++restart) {
            struct sigaction sa = {.sa_handler = handler, .sa_flags = restart ? SA_RESTART : 0};
            CHECK(!sigemptyset(&sa.sa_mask) && !sigaction(SIGUSR1, &sa, NULL));
            struct interrupt test = {.reader = pthread_self(), .wr = wr, .restart = restart};
            atomic_store(&handled, 0);
            pthread_t thread;
            CHECK(!pthread_create(&thread, NULL, wake_reader, &test));
            char buf[SLOT + 1] = {0};
            int n = which == 0 ? read(fd, buf, SLOT) :
                    which == 1 ? read(shared, buf, SLOT) : klogctl(READ, buf, SLOT);
            int err = errno;
            atomic_store(&test.done, 1);
            CHECK(!pthread_join(thread, NULL) && atomic_load(&handled));
            if (restart) CHECK(n > 0 && strstr(buf, "resume\n"));
            else CHECK(n == -1 && err == EINTR);
            if (!which && restart) CHECK(klogctl(READ, buf, SLOT) > 0);
        }
    }
    drop(shared);
    drop(wr);
    drop(fd);
    puts("log wait passed");
    return 0;
}

enum { WRITERS = 4, PER_WRITER = 40, READERS = 3, TOTAL = WRITERS * PER_WRITER };
struct shared_log {
    int rd, wr;
    _Atomic int finished;
    _Atomic unsigned seen[TOTAL];
};

struct writer {
    struct shared_log *log;
    int id;
};

static void *produce(void *arg) {
    struct writer *task = arg;
    for (int i = 0; i < PER_WRITER; ++i) {
        char num[24];
        int n = snprintf(num, sizeof num, "%d.%d", task->id, i);
        struct iovec vec[] = {{.iov_base = "<141>item:", .iov_len = 10},
                              {.iov_base = num, .iov_len = n}};
        CHECK(writev(task->log->wr, vec, 2) == 10 + n);
    }
    atomic_fetch_add(&task->log->finished, 1);
    return NULL;
}

static void *consume(void *arg) {
    struct shared_log *test = arg;
    struct record r;
    for (;;) {
        int done = atomic_load(&test->finished) == WRITERS;
        int n = read(test->rd, r.data, SLOT);
        if (n < 0) {
            CHECK(errno == EAGAIN);
            if (done) return NULL;
            struct pollfd f = { .fd = test->rd, .events = POLLIN };
            CHECK(poll(&f, 1, 5) >= 0);
            continue;
        }
        decode(&r, n);
        int id = -1, index = -1;
        char extra;
        CHECK(r.pri == 141 && sscanf(r.data, "item:%d.%d%c", &id, &index, &extra) == 2);
        CHECK(id >= 0 && id < WRITERS && index >= 0 && index < PER_WRITER);
        CHECK(atomic_fetch_add(&test->seen[id * PER_WRITER + index], 1) == 0);
    }
}

int test_log_race(void) {
    struct shared_log test = { .rd = cursor(), .wr = device(O_WRONLY) };
    int audit = cursor();
    pthread_t readers[READERS], writers[WRITERS];
    struct writer tasks[WRITERS];
    for (int i = 0; i < READERS; ++i) CHECK(!pthread_create(&readers[i], NULL, consume, &test));
    for (int i = 0; i < WRITERS; ++i) {
        tasks[i] = (struct writer){&test, i};
        CHECK(!pthread_create(&writers[i], NULL, produce, &tasks[i]));
    }
    for (int i = 0; i < WRITERS; ++i) CHECK(!pthread_join(writers[i], NULL));
    for (int i = 0; i < READERS; ++i) CHECK(!pthread_join(readers[i], NULL));
    unsigned long long last = 0, stamp = 0;
    int next[WRITERS] = {0};
    for (int i = 0; i < TOTAL; ++i) {
        CHECK(atomic_load(&test.seen[i]) == 1);
        struct record r;
        decode(&r, read(audit, r.data, SLOT));
        CHECK((i == 0 || last + 1 == r.sequence) && stamp <= r.us);
        last = r.sequence;
        stamp = r.us;
        int id, index;
        CHECK(sscanf(r.data, "item:%d.%d", &id, &index) == 2 && id >= 0 && id < WRITERS);
        CHECK(index == next[id]++);
    }
    empty(audit);
    empty(test.rd);
    drop(audit);
    drop(test.rd);
    drop(test.wr);
    puts("log race passed");
    return 0;
}

static const struct sockaddr_un address = { .sun_family = AF_UNIX, .sun_path = "/dev/log" };

static int bind_log(void) {
    int fd = socket(AF_UNIX, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    CHECK(fd >= 0 && !bind(fd, (const struct sockaddr *)&address, sizeof address));
    return fd;
}

int test_log_local(void) {
    const char *path = address.sun_path;
    struct stat st;
    FAILS(stat(path, &st), ENOENT);
    int one = bind_log();
    CHECK(!stat(path, &st) && S_ISSOCK(st.st_mode));
    ino_t first = st.st_ino;
    int client = socket(AF_UNIX, SOCK_DGRAM, 0);
    CHECK(client >= 0);
    FAILS(bind(client, (const struct sockaddr *)&address, sizeof address), EADDRINUSE);
    CHECK(!connect(client, (const struct sockaddr *)&address, sizeof address));
    CHECK(!unlink(path));
    FAILS(stat(path, &st), ENOENT);
    int two = bind_log();
    CHECK(!stat(path, &st) && st.st_ino != first);
    CHECK(send(client, "old", 3, 0) == 3);
    int direct = socket(AF_UNIX, SOCK_DGRAM, 0);
    CHECK(direct >= 0 && sendto(direct, "new", 3, 0, (const struct sockaddr *)&address, sizeof address) == 3);
    char buf[8];
    CHECK(read(one, buf, sizeof buf) == 3 && !memcmp(buf, "old", 3));
    CHECK(read(two, buf, sizeof buf) == 3 && !memcmp(buf, "new", 3));
    drop(client);
    drop(one);
    drop(two);
    CHECK(!stat(path, &st) && S_ISSOCK(st.st_mode));
    FAILS(connect(direct, (const struct sockaddr *)&address, sizeof address), ECONNREFUSED);
    CHECK(!unlink(path));
    FAILS(unlink("/dev/kmsg"), EROFS);
    FAILS(open(path, O_RDWR | O_CREAT, 0600), EROFS);
    drop(direct);
    puts("log local passed");
    return 0;
}

int test_log_libc(void) {
    int fd = bind_log();
    int old = setlogmask(LOG_UPTO(LOG_NOTICE));
    openlog("client", LOG_PID | LOG_NDELAY, LOG_LOCAL2);
    syslog(LOG_INFO, "filtered");
    syslog(LOG_NOTICE, "message %d", 42);
    syslog(LOG_AUTH | LOG_ERR, "changed");
    char line[512], tag[80];
    int n = recv(fd, line, sizeof line - 1, 0);
    CHECK(n > 0);
    line[n] = 0;
    snprintf(tag, sizeof tag, "client[%d]: message 42", (int)getpid());
    CHECK(!strncmp(line, "<149>", 5) && strstr(line, tag));
    n = recv(fd, line, sizeof line - 1, 0);
    CHECK(n > 0);
    line[n] = 0;
    CHECK(!strncmp(line, "<35>", 4) && strstr(line, "changed"));
    empty(fd);
    closelog();
    setlogmask(old);
    drop(fd);
    CHECK(!unlink(address.sun_path));
    puts("log libc passed");
    return 0;
}
