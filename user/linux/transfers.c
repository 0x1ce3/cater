/* Shared transfer tests for the two musl runtimes. Threads own their
 * buffers. Only the tested open descriptions and barriers are shared. */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/sendfile.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "transfer line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, code) CHECK((expr) == -1 && errno == (code))

static int scratch(void) {
    const char path[] = "/tmp/xfer-scratch";
    int fd = open(path, O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0 && !unlink(path));
    return fd;
}

static void drop(int fd) {
    CHECK(!close(fd));
}

static void drop_pair(const int pair[2]) {
    drop(pair[0]);
    drop(pair[1]);
}

static void payload(int fd, const char *want, size_t len) {
    char block[256];
    while (len) {
        ssize_t n = read(fd, block, len < sizeof block ? len : sizeof block);
        CHECK(n > 0 && !memcmp(block, want, (size_t)n));
        want += n;
        len -= (size_t)n;
    }
}

static int available(int fd) {
    int n = -1;
    CHECK(!ioctl(fd, FIONREAD, &n) && n >= 0);
    return n;
}

static unsigned char *guarded(void) {
    unsigned char *p = mmap(NULL, 8192, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK(p != MAP_FAILED);
    CHECK(!mprotect(p + 4096, 4096, PROT_NONE));
    return p;
}

int test_transfer_files(void) {
    int src = scratch(), dst = scratch();
    char block[4096];
    for (size_t i = 0; i < sizeof block; ++i) block[i] = (char)(i * 37 + 23);
    for (int i = 0; i < 3; ++i) CHECK(write(src, block, sizeof block) == sizeof block);
    CHECK(lseek(src, 0, SEEK_SET) == 0);
    int alias = dup(src);
    CHECK(alias >= 0);
    off_t a = 0, b = 4096;
    FAILS(copy_file_range(src, &a, alias, &b, 4097, 0), EINVAL);
    FAILS(copy_file_range(src, &b, alias, &a, 4097, 0), EINVAL);
    CHECK(a == 0 && b == 4096);
    CHECK(copy_file_range(src, &a, src, &b, 4096, 0) == 4096);
    CHECK(a == 4096 && b == 8192 && lseek(src, 0, SEEK_CUR) == 0);
    FAILS(copy_file_range(src, &a, dst, &b, 1, 1), EINVAL);
    off_t invalid = -1;
    FAILS(copy_file_range(src, &invalid, dst, NULL, 1, 0), EINVAL);
    off_t end = INT64_MAX;
    FAILS(copy_file_range(src, &end, dst, NULL, 1, 0), EOVERFLOW);
    int dir = open("/tmp", O_DIRECTORY | O_RDONLY);
    CHECK(dir >= 0);
    FAILS(copy_file_range(dir, NULL, dst, NULL, 2, 0), EISDIR);
    drop(dir);
    int append = open("/tmp/xfer-append", O_CREAT | O_WRONLY | O_APPEND, 0600);
    CHECK(append >= 0 && !unlink("/tmp/xfer-append"));
    FAILS(copy_file_range(src, NULL, append, NULL, 2, 0), EBADF);
    FAILS(copy_file_range(append, NULL, dst, NULL, 2, 0), EBADF);
    drop(append);

    unsigned char *p = guarded();
    unsigned char *split = p + 4092;
    CHECK(!mprotect(p + 4096, 4096, PROT_READ));
    FAILS(syscall(SYS_copy_file_range, src, &a, dst, split, 10, 0), EFAULT);
    CHECK(a == 4096 && lseek(dst, 0, SEEK_END) == 0);
    CHECK(!mprotect(p + 4096, 4096, PROT_READ | PROT_WRITE));
    CHECK(syscall(SYS_copy_file_range, src, &a, dst, split, 17, 0) == 17);
    memcpy(&b, split, sizeof b);
    CHECK(b == 17 && a == 4113 && lseek(dst, 0, SEEK_CUR) == 0);
    CHECK(!munmap(p, 8192));

    size_t total = 0;
    for (;;) {
        ssize_t n = copy_file_range(alias, NULL, dst, NULL, 128 * 1024, 0);
        CHECK(n >= 0);
        if (!n) break;
        total += (size_t)n;
    }
    CHECK(total == 3 * sizeof block && lseek(src, 0, SEEK_CUR) == (off_t)total);
    CHECK(lseek(dst, 0, SEEK_SET) == 0);
    for (int i = 0; i < 3; ++i) payload(dst, block, sizeof block);
    CHECK(read(dst, block, 1) == 0);
    drop(src);
    drop(alias);
    drop(dst);
    puts("transfer files passed");
    return 0;
}

int test_transfer_vectors(void) {
    int fds[2];
    CHECK(!pipe2(fds, O_NONBLOCK));
    int r = fds[0], w = fds[1];
    int alias = dup(w);
    CHECK(alias >= 0 && fcntl(r, F_GETPIPE_SZ) == PIPE_BUF);
    CHECK(fcntl(alias, F_SETPIPE_SZ, 4097) == 8192 && fcntl(r, F_GETPIPE_SZ) == 8192);
    char fill[4096];
    memset(fill, 0x31, sizeof fill);
    CHECK(write(w, fill, sizeof fill) == sizeof fill);
    CHECK(write(alias, "abcdefgh", 8) == 8);
    FAILS(fcntl(r, F_SETPIPE_SZ, 17), EBUSY);
    CHECK(available(w) == 4104 && available(r) == 4104);
    CHECK(fcntl(r, F_SETPIPE_SZ, 32769) == 65536);
    FAILS(fcntl(alias, F_SETPIPE_SZ, 65537), EPERM);
    FAILS(ioctl(r, FIONREAD, NULL), EFAULT);
    payload(r, fill, sizeof fill);
    CHECK(fcntl(w, F_SETPIPE_SZ, 0) == 4096 && fcntl(alias, F_GETPIPE_SZ) == 4096);
    unsigned char *p = guarded();
    struct iovec broken[] = { { p, 2 }, { p + 4095, 4 } };
    FAILS(vmsplice(r, broken, 2, 0), EFAULT);
    FAILS(read(r, p + 4093, 8), EFAULT);
    FAILS(writev(w, broken, 2), EFAULT);
    FAILS(vmsplice(w, broken, 2, 0), EFAULT);
    CHECK(available(r) == 8 && p[0] == 0);
    struct iovec into[] = { { p, 2 }, { NULL, 0 }, { p + 4, 8 } };
    CHECK(vmsplice(r, into, 3, 0) == 8);
    CHECK(!memcmp(p, "ab", 2) && !memcmp(p + 4, "cdefgh", 6));
    CHECK(vmsplice(w, NULL, 0, 0) == 0);
    FAILS(vmsplice(r, into, 3, SPLICE_F_NONBLOCK), EAGAIN);
    FAILS(vmsplice(w, into, 3, 16), EINVAL);
    FAILS(vmsplice(w, into, 65, 0), EINVAL);
    CHECK(vmsplice(alias, into, 3, SPLICE_F_MOVE | SPLICE_F_MORE) == 10);
    payload(r, "abcdefgh\0\0", 10);
    CHECK(!munmap(p, 8192));
    CHECK(write(w, fill, sizeof fill - 1) == sizeof fill - 1);
    struct iovec two[] = { { "u", 1 }, { "v", 1 } };
    FAILS(writev(w, two, 2), EAGAIN);
    CHECK(available(r) == 4095 && vmsplice(w, two, 2, SPLICE_F_NONBLOCK) == 1);
    payload(r, fill, sizeof fill - 1);
    payload(r, "u", 1);
    int file = scratch();
    FAILS(fcntl(file, F_GETPIPE_SZ), EBADF);
    FAILS(vmsplice(file, two, 2, 0), EBADF);
    drop(file);
    drop(alias);
    drop_pair(fds);
    puts("transfer vectors passed");
    return 0;
}

int test_transfer_streams(void) {
    int a[2], b[2], sockets[2];
    CHECK(!pipe(a) && !pipe(b));
    CHECK(!socketpair(AF_UNIX, SOCK_STREAM, 0, sockets));
    int x = sockets[0], y = sockets[1];
    int src = scratch();
    CHECK(write(src, "0123456789", 10) == 10 && lseek(src, 1, SEEK_SET) == 1);
    off_t pos = 2;
    FAILS(splice(src, NULL, a[1], &pos, 2, 0), ESPIPE);
    FAILS(splice(a[0], &pos, b[1], NULL, 2, 0), ESPIPE);
    FAILS(splice(a[0], NULL, a[1], NULL, 1, 0), EINVAL);
    FAILS(splice(src, NULL, src, NULL, 1, 0), EINVAL);
    FAILS(tee(a[0], a[1], 1, 0), EINVAL);
    FAILS(tee(a[1], b[1], 1, 0), EBADF);
    FAILS(tee(a[0], b[1], 1, 32), EINVAL);
    FAILS(tee(a[0], b[1], 1, SPLICE_F_NONBLOCK), EAGAIN);
    CHECK(splice(src, &pos, a[1], NULL, 8, SPLICE_F_MOVE) == 8 && pos == 10);
    CHECK(lseek(src, 0, SEEK_CUR) == 1 && available(a[0]) == 8);
    CHECK(tee(a[0], b[1], 5, SPLICE_F_NONBLOCK) == 5);
    CHECK(available(a[0]) == 8 && available(b[0]) == 5);
    CHECK(splice(a[0], NULL, x, NULL, 4, SPLICE_F_MORE) == 4);
    payload(y, "2345", 4);
    CHECK(splice(a[0], NULL, b[1], NULL, 19, 0) == 4);
    payload(b[0], "234566789", 9);
    FAILS(splice(x, NULL, a[1], NULL, 10, SPLICE_F_NONBLOCK), EAGAIN);
    CHECK(!(fcntl(x, F_GETFL) & O_NONBLOCK) && !(fcntl(a[0], F_GETFL) & O_NONBLOCK));

    char data[4096];
    memset(data, 27, sizeof data);
    CHECK(write(a[1], data, sizeof data) == sizeof data && write(y, "reply", 5) == 5);
    CHECK(write(b[1], "B", 1) == 1);
    FAILS(splice(x, NULL, a[1], NULL, 5, SPLICE_F_NONBLOCK), EAGAIN);
    FAILS(splice(b[0], NULL, a[1], NULL, 1, SPLICE_F_NONBLOCK), EAGAIN);
    FAILS(tee(b[0], a[1], 1, SPLICE_F_NONBLOCK), EAGAIN);
    CHECK(available(b[0]) == 1);
    payload(a[0], data, 2);
    CHECK(splice(x, NULL, a[1], NULL, 5, SPLICE_F_NONBLOCK) == 2);
    payload(a[0], data + 2, sizeof data - 2);
    payload(a[0], "re", 2);
    payload(x, "ply", 3);
    CHECK(splice(b[0], NULL, a[1], NULL, 1, 0) == 1);
    int dst = scratch();
    pos = 8;
    CHECK(splice(a[0], NULL, dst, &pos, 1, 0) == 1 && pos == 9);
    CHECK(lseek(dst, 0, SEEK_CUR) == 0 && pread(dst, data, 1, 8) == 1 && data[0] == 'B');
    CHECK(!shutdown(y, SHUT_WR));
    CHECK(splice(x, NULL, a[1], NULL, 8, 0) == 0);
    int zero = open("/dev/zero", O_RDONLY), sink = open("/dev/null", O_WRONLY);
    CHECK(zero >= 0 && sink >= 0);
    CHECK(splice(zero, NULL, b[1], NULL, 23, 0) == 23);
    CHECK(splice(b[0], NULL, sink, NULL, 16, 0) == 16);
    payload(b[0], "\0\0\0\0\0\0\0", 7);
    drop(zero);
    drop(sink);
    drop(src);
    drop(dst);
    drop_pair(sockets);
    drop_pair(a);
    drop_pair(b);
    puts("transfer streams passed");
    return 0;
}

enum { writer_count = 4, records = 64, record_size = 113 };

struct writer {
    pthread_barrier_t *start;
    int fd;
    int id;
};

static void *write_records(void *arg) {
    struct writer *writer = arg;
    unsigned char data[record_size];
    struct iovec vec[] = { { data, 3 }, { data + 3, record_size - 3 } };
    pthread_barrier_wait(writer->start);
    for (unsigned i = 0; i < records; ++i) {
        memset(data, writer->id * records + i, sizeof data);
        data[0] = writer->id;
        data[1] = i;
        CHECK(writev(writer->fd, vec, 2) == sizeof data);
    }
    return NULL;
}

/* Two tee processes share stdin and each owns one output pipe and one
 * disk-independent file. Consume complete pages from a prefilled input.
 * The union must contain every page once, in order within each output. */
static void competing_readers(void) {
    const char *paths[] = { "/tmp/tee-left", "/tmp/tee-right" };
    enum { pages = 12 };
    int in[2], out[2][2], gate[2];
    pid_t pids[2];
    CHECK(!pipe2(in, O_CLOEXEC) && !pipe2(gate, O_CLOEXEC));
    CHECK(fcntl(in[1], F_SETPIPE_SZ, 65536) == 65536);
    unsigned char page[4096];
    for (int i = 0; i < pages; ++i) {
        for (size_t j = 0; j < sizeof page; ++j) page[j] = (unsigned char)(i + j * 89);
        CHECK(write(in[1], page, sizeof page) == sizeof page);
    }
    drop(in[1]);
    for (int i = 0; i < 2; ++i) {
        CHECK(!pipe2(out[i], O_CLOEXEC));
        CHECK(fcntl(out[i][1], F_SETPIPE_SZ, 65536) == 65536);
        pids[i] = fork();
        CHECK(pids[i] >= 0);
        if (!pids[i]) {
            drop(gate[1]);
            CHECK(dup2(in[0], 0) == 0 && dup2(out[i][1], 1) == 1);
            CHECK(!read(gate[0], page, 1));
            execl("/bin/tee", "tee", paths[i], (char *)NULL);
            _exit(127);
        }
        drop(out[i][1]);
    }
    drop(in[0]);
    drop_pair(gate);
    unsigned seen = 0;
    for (int i = 0; i < 2; ++i) {
        int status;
        CHECK(waitpid(pids[i], &status, 0) == pids[i] && status == 0);
        int file = open(paths[i], O_RDONLY);
        CHECK(file >= 0 && !unlink(paths[i]));
        int previous = -1;
        for (;;) {
            ssize_t n = read(out[i][0], page, sizeof page);
            if (!n) break;
            CHECK(n == sizeof page && page[0] < pages && page[0] > previous);
            previous = page[0];
            CHECK(!(seen & (1u << previous)));
            seen |= 1u << previous;
            for (size_t j = 0; j < sizeof page; ++j)
                CHECK(page[j] == (unsigned char)(previous + j * 89));
            payload(file, (char *)page, sizeof page);
        }
        CHECK(!read(file, page, 1));
        drop(file);
        drop(out[i][0]);
    }
    CHECK(seen == (1u << pages) - 1);
}

int test_transfer_pressure(void) {
    int fds[2];
    CHECK(!pipe(fds));
    pthread_barrier_t start;
    CHECK(!pthread_barrier_init(&start, NULL, writer_count + 1));
    pthread_t threads[writer_count];
    struct writer writers[writer_count];
    int seen[writer_count] = {0};
    for (int i = 0; i < writer_count; ++i) {
        writers[i] = (struct writer){ &start, fds[1], i };
        CHECK(!pthread_create(&threads[i], NULL, write_records, &writers[i]));
    }
    pthread_barrier_wait(&start);
    for (int i = 0; i < writer_count * records; ++i) {
        unsigned char data[record_size];
        CHECK(read(fds[0], data, sizeof data) == sizeof data);
        CHECK(data[0] < writer_count && data[1] == seen[data[0]]++);
        for (size_t j = 2; j < sizeof data; ++j)
            CHECK(data[j] == data[0] * records + data[1]);
        if (i % 11 == 0) {
            int target = (i & 1) ? 4096 : 8192;
            int actual = fcntl(fds[0], F_SETPIPE_SZ, target);
            CHECK(actual == target || (actual == -1 && errno == EBUSY && target == 4096));
        }
    }
    for (int i = 0; i < writer_count; ++i) {
        CHECK(!pthread_join(threads[i], NULL));
        CHECK(seen[i] == records);
    }
    CHECK(!pthread_barrier_destroy(&start));
    CHECK(available(fds[0]) == 0);
    CHECK(fcntl(fds[0], F_SETPIPE_SZ, 4096) == 4096);
    char page[4096];
    memset(page, 9, sizeof page);
    CHECK(write(fds[1], page, sizeof page) == sizeof page);
    struct pollfd watch = { .fd = fds[1], .events = POLLOUT };
    CHECK(!poll(&watch, 1, 0));
    CHECK(fcntl(fds[1], F_SETPIPE_SZ, 4097) == 8192);
    CHECK(poll(&watch, 1, 0) == 1 && (watch.revents & POLLOUT));
    payload(fds[0], page, sizeof page);
    drop_pair(fds);
    competing_readers();
    puts("transfer pressure passed");
    return 0;
}

static void next_signal(const sigset_t *set, int expected) {
    siginfo_t info;
    int got = sigtimedwait(set, &info, &(struct timespec){0});
    if (expected) CHECK(got == expected && info.si_signo == expected);
    else CHECK(got == -1 && errno == EAGAIN);
}

int test_transfer_limits(void) {
    sigset_t mask, old;
    CHECK(!sigemptyset(&mask) && !sigaddset(&mask, SIGPIPE) && !sigaddset(&mask, SIGXFSZ));
    CHECK(!sigprocmask(SIG_BLOCK, &mask, &old));
    int src = scratch(), dst = scratch(), a[2], b[2];
    CHECK(!pipe(a) && !pipe(b));
    CHECK(write(src, "abcdefgh", 8) == 8 && lseek(src, 0, SEEK_SET) == 0);
    struct rlimit limit;
    CHECK(!getrlimit(RLIMIT_FSIZE, &limit));
    CHECK(!setrlimit(RLIMIT_FSIZE, &(struct rlimit){ 5, limit.rlim_max }));
    off_t in = 1, out = 2;
    CHECK(copy_file_range(src, &in, dst, &out, 7, 0) == 3 && in == 4 && out == 5);
    next_signal(&mask, 0);
    FAILS(copy_file_range(src, &in, dst, &out, 1, 0), EFBIG);
    next_signal(&mask, SIGXFSZ);
    CHECK(in == 4 && out == 5 && lseek(dst, 3, SEEK_SET) == 3);
    CHECK(write(a[1], "0123456", 7) == 7);
    CHECK(splice(a[0], NULL, dst, NULL, 7, 0) == 2 && available(a[0]) == 5);
    next_signal(&mask, 0);
    FAILS(splice(a[0], NULL, dst, NULL, 5, 0), EFBIG);
    next_signal(&mask, SIGXFSZ);
    CHECK(available(a[0]) == 5 && lseek(dst, 0, SEEK_CUR) == 5);
    CHECK(!setrlimit(RLIMIT_FSIZE, &limit));
    CHECK(lseek(dst, 0, SEEK_SET) == 0);
    payload(dst, "\0\0b01", 5);

    drop(b[0]);
    FAILS(tee(a[0], b[1], 3, 0), EPIPE);
    next_signal(&mask, SIGPIPE);
    FAILS(splice(a[0], NULL, b[1], NULL, 3, 0), EPIPE);
    next_signal(&mask, SIGPIPE);
    payload(a[0], "23456", 5);
    FAILS(splice(src, NULL, b[1], NULL, 1, 0), EPIPE);
    next_signal(&mask, SIGPIPE);
    CHECK(lseek(src, 0, SEEK_CUR) == 0);
    struct iovec v = { "x", 1 };
    FAILS(vmsplice(b[1], &v, 1, 0), EPIPE);
    next_signal(&mask, SIGPIPE);
    next_signal(&mask, 0);
    CHECK(!sigprocmask(SIG_SETMASK, &old, NULL));
    drop(b[1]);
    drop_pair(a);
    drop(src);
    drop(dst);
    puts("transfer limits passed");
    return 0;
}

static _Thread_local volatile sig_atomic_t caught;

static void catch_signal(int signo) {
    caught = signo;
}

struct interrupter {
    pthread_t target;
    int fd;
    int restart;
    atomic_int finished;
};

static void *interrupt(void *arg) {
    struct interrupter *state = arg;
    for (int i = 0; i < 50 && !atomic_load(&state->finished); ++i) {
        usleep(5000);
        if (atomic_load(&state->finished)) return NULL;
        CHECK(!pthread_kill(state->target, SIGUSR1));
        if (state->restart) {
            usleep(5000);
            CHECK(write(state->fd, "R", 1) == 1);
            return NULL;
        }
    }
    return NULL;
}

static void interrupted(int src, int dst, int operation, int wake) {
    struct sigaction sa = { .sa_handler = catch_signal, .sa_flags = wake >= 0 ? SA_RESTART : 0 };
    CHECK(!sigemptyset(&sa.sa_mask) && !sigaction(SIGUSR1, &sa, NULL));
    caught = 0;
    struct interrupter state = { .target = pthread_self(), .fd = wake, .restart = wake >= 0 };
    pthread_t thread;
    CHECK(!pthread_create(&thread, NULL, interrupt, &state));
    ssize_t n;
    unsigned char byte = 0;
    struct iovec v = { &byte, 1 };
    if (operation == 0) n = splice(src, NULL, dst, NULL, 1, 0);
    else if (operation == 1) n = tee(src, dst, 1, 0);
    else n = vmsplice(src, &v, 1, 0);
    int saved = errno;
    atomic_store(&state.finished, 1);
    CHECK(!pthread_join(thread, NULL));
    CHECK(caught == SIGUSR1);
    if (wake < 0) CHECK(n == -1 && saved == EINTR);
    else CHECK(n == 1);
}

int test_transfer_interrupt(void) {
    int a[2], b[2];
    CHECK(!pipe(a) && !pipe(b));
    interrupted(a[0], b[1], 0, -1);
    interrupted(a[0], b[1], 1, -1);
    interrupted(a[0], b[1], 2, -1);
    interrupted(a[0], b[1], 0, a[1]);
    payload(b[0], "R", 1);
    char page[4096];
    memset(page, '0', sizeof page);
    CHECK(write(b[1], page, sizeof page) == sizeof page);
    CHECK(write(a[1], "input", 5) == 5);
    interrupted(a[0], b[1], 0, -1);
    interrupted(a[0], b[1], 1, -1);
    CHECK(available(a[0]) == 5 && available(b[1]) == 4096);
    payload(b[0], page, sizeof page);
    CHECK(splice(a[0], NULL, b[1], NULL, 9, 0) == 5);
    payload(b[0], "input", 5);
    drop(a[1]);
    CHECK(tee(a[0], b[1], 1, 0) == 0);
    drop(a[0]);
    drop_pair(b);
    puts("transfer interrupt passed");
    return 0;
}

struct copier {
    pthread_barrier_t *gate;
    int src;
    int dst;
    int positional;
};

static void *copy_records(void *arg) {
    struct copier *job = arg;
    pthread_barrier_wait(job->gate);
    for (int i = 0; i < 32; ++i) {
        off_t from = 0;
        CHECK(copy_file_range(job->src, job->positional ? &from : NULL, job->dst, NULL, 128, 0) == 128);
        if (job->positional) CHECK(from == 128);
    }
    return NULL;
}

static void seed(int fd, int byte) {
    unsigned char data[128];
    for (int i = 0; i < 128; ++i) {
        memset(data, byte ? byte : i, sizeof data);
        CHECK(write(fd, data, sizeof data) == sizeof data);
    }
    CHECK(lseek(fd, 0, SEEK_SET) == 0);
}

int test_transfer_race(void) {
    int a = scratch(), b = scratch();
    seed(a, 0);
    seed(b, 0);
    pthread_barrier_t gate;
    CHECK(!pthread_barrier_init(&gate, NULL, 5));
    pthread_t clients[4];
    struct copier jobs[4];
    for (int i = 0; i < 4; ++i) {
        jobs[i] = (struct copier){ &gate, i & 1 ? a : b, i & 1 ? b : a, 0 };
        CHECK(!pthread_create(&clients[i], NULL, copy_records, &jobs[i]));
    }
    pthread_barrier_wait(&gate);
    for (int i = 0; i < 4; ++i) CHECK(!pthread_join(clients[i], NULL));
    CHECK(lseek(a, 0, SEEK_CUR) == 16384 && lseek(b, 0, SEEK_CUR) == 16384);
    unsigned char chunk[128];
    for (int i = 0; i < 128; ++i) {
        CHECK(pread(a, chunk, sizeof chunk, i * 128) == 128);
        for (int j = 0; j < 128; ++j) CHECK(chunk[j] == i);
        CHECK(pread(b, chunk, sizeof chunk, i * 128) == 128);
        for (int j = 0; j < 128; ++j) CHECK(chunk[j] == i);
    }

    CHECK(lseek(a, 0, SEEK_SET) == 0 && lseek(b, 0, SEEK_SET) == 0);
    seed(a, 'a');
    seed(b, 'b');
    int src = dup(a), dst = scratch();
    CHECK(src >= 0);
    for (int i = 0; i < 4; ++i) {
        jobs[i] = (struct copier){ &gate, src, dst, 1 };
        CHECK(!pthread_create(&clients[i], NULL, copy_records, &jobs[i]));
    }
    pthread_barrier_wait(&gate);
    for (int i = 0; i < 128; ++i) {
        CHECK(dup3(i & 1 ? a : b, src, 0) == src);
        if ((i & 7) == 0) sched_yield();
    }
    for (int i = 0; i < 4; ++i) CHECK(!pthread_join(clients[i], NULL));
    CHECK(!pthread_barrier_destroy(&gate));
    CHECK(lseek(dst, 0, SEEK_CUR) == 16384 && lseek(dst, 0, SEEK_SET) == 0);
    CHECK(lseek(a, 0, SEEK_CUR) == 0 && lseek(b, 0, SEEK_CUR) == 0);
    for (int i = 0; i < 128; ++i) {
        CHECK(read(dst, chunk, sizeof chunk) == 128);
        CHECK(chunk[0] == 'a' || chunk[0] == 'b');
        for (int j = 1; j < 128; ++j) CHECK(chunk[j] == chunk[0]);
    }
    drop(src);
    drop(dst);
    drop(a);
    drop(b);
    puts("transfer race passed");
    return 0;
}

int test_transfer_tcp(void) {
    int listener = socket(AF_INET, SOCK_STREAM, 0), client = socket(AF_INET, SOCK_STREAM, 0);
    CHECK(listener >= 0 && client >= 0);
    struct sockaddr_in addr = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    socklen_t length = sizeof addr;
    CHECK(!bind(listener, (struct sockaddr *)&addr, length) && !listen(listener, 1));
    CHECK(!getsockname(listener, (struct sockaddr *)&addr, &length) && addr.sin_port);
    CHECK(!connect(client, (struct sockaddr *)&addr, length));
    int server = accept(listener, NULL, NULL);
    CHECK(server >= 0);
    drop(listener);
    struct timeval timeout = { .tv_sec = 2 };
    CHECK(!setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout));
    CHECK(!setsockopt(server, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout));
    int fds[2], src = scratch();
    CHECK(!pipe(fds));
    FAILS(splice(server, NULL, fds[1], NULL, 48, SPLICE_F_NONBLOCK), EAGAIN);
    char block[3077];
    for (size_t i = 0; i < sizeof block; ++i) block[i] = (char)(i * 19 + 7);
    CHECK(write(src, block, sizeof block) == sizeof block);
    off_t pos = 0;
    while (pos < (off_t)sizeof block) {
        off_t start = pos;
        ssize_t n = sendfile(client, src, &pos, sizeof block - (size_t)pos);
        CHECK(n > 0 && pos == start + n);
    }
    CHECK(!shutdown(client, SHUT_WR));
    size_t seen = 0;
    while (seen < sizeof block) {
        ssize_t got = splice(server, NULL, fds[1], NULL, 1024, 0);
        CHECK(got > 0 && got <= 1024 && got == available(fds[0]));
        size_t left = (size_t)got;
        while (left) {
            ssize_t n = splice(fds[0], NULL, server, NULL, left, 0);
            CHECK(n > 0 && (size_t)n <= left);
            left -= (size_t)n;
        }
        seen += (size_t)got;
    }
    CHECK(seen == sizeof block && !splice(server, NULL, fds[1], NULL, 1, 0));
    CHECK(!shutdown(server, SHUT_WR));
    payload(client, block, sizeof block);
    CHECK(read(client, block, 1) == 0);
    drop_pair(fds);
    drop(src);
    drop(client);
    drop(server);
    puts("transfer tcp passed");
    return 0;
}
