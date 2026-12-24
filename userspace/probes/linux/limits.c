/* Linux resource limit integration. Each probe runs in a fresh process
 * so a deliberately reduced hard ceiling never escapes the test. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/resource.h>
#include <sys/sendfile.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "limits line %d failed (%s), pid=%d errno=%d\n", \
                __LINE__, #expr, getpid(), errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, code) CHECK((expr) == -1 && errno == (code))

static struct rlimit get(int resource) {
    struct rlimit r;
    CHECK(!getrlimit(resource, &r));
    return r;
}

static void set(int resource, rlim_t soft, rlim_t hard) {
    CHECK(!setrlimit(resource, &(struct rlimit){soft, hard}));
    struct rlimit got = get(resource);
    CHECK(got.rlim_cur == soft && got.rlim_max == hard);
}

static void reaped(pid_t child, int expected) {
    int status = -1;
    CHECK(waitpid(child, &status, 0) == child && status == expected);
}

int limits_exec(void) {
    struct rlimit fds = get(RLIMIT_NOFILE);
    CHECK(fds.rlim_cur == 10 && fds.rlim_max == 12);
    CHECK(get(RLIMIT_FSIZE).rlim_cur == 98765);
    CHECK(get(RLIMIT_CPU).rlim_max == 31);
    CHECK(get(RLIMIT_NPROC).rlim_cur == 44);
    CHECK(get(RLIMIT_SIGPENDING).rlim_cur == 9);
    return 45;
}

static void *query_sibling(void *arg) {
    const struct rlimit value = { 13, 30 };
    CHECK(!prlimit(syscall(SYS_gettid), RLIMIT_NOFILE, &value, arg));
    return NULL;
}

int test_limits(const char *image) {
    struct rlimit before, prev;
    for (int i = 0; i < RLIM_NLIMITS; ++i) {
        struct rlimit r = get(i);
        CHECK(r.rlim_cur <= r.rlim_max);
        CHECK(!syscall(SYS_getrlimit, i, &before));
        CHECK(!memcmp(&r, &before, sizeof r));
        CHECK(!syscall(SYS_setrlimit, i, &r));
    }
    CHECK(get(RLIMIT_STACK).rlim_max <= 1024 * 1024);
    CHECK(get(RLIMIT_CORE).rlim_cur == 0);
    FAILS(setrlimit(RLIMIT_RSS, &(struct rlimit){1, 1}), EOPNOTSUPP);
    FAILS(getrlimit(RLIM_NLIMITS, &before), EINVAL);
    FAILS(syscall(SYS_getrlimit, RLIMIT_CPU, 1), EFAULT);
    FAILS(syscall(SYS_setrlimit, RLIMIT_CPU, 1), EFAULT);
    FAILS(syscall(SYS_prlimit64, 0, RLIMIT_NOFILE, 1, &prev), EFAULT);
    FAILS(prlimit(-1, RLIMIT_NOFILE, NULL, &before), ESRCH);
    CHECK(get(RLIMIT_NOFILE).rlim_cur == 64);
    FAILS(setrlimit(RLIMIT_NOFILE, &(struct rlimit){7, 6}), EINVAL);
    FAILS(setrlimit(RLIMIT_NOFILE, &(struct rlimit){1, 65}), EPERM);
    before = (struct rlimit){17, 40};
    CHECK(!syscall(SYS_prlimit64, getpid(), RLIMIT_NOFILE, &before, &before));
    CHECK(before.rlim_cur == 64 && before.rlim_max == 64);
    pthread_t other;
    CHECK(!pthread_create(&other, NULL, query_sibling, &prev));
    CHECK(!pthread_join(other, NULL));
    CHECK(prev.rlim_cur == 17 && prev.rlim_max == 40);
    CHECK(get(RLIMIT_NOFILE).rlim_cur == 13);
    CHECK(!prlimit(0, RLIMIT_NOFILE, NULL, NULL));
    // A failed copy of the previous limit does not undo the exchange.
    struct rlimit next = {12, 30};
    FAILS(syscall(SYS_prlimit64, 0, RLIMIT_NOFILE, &next, 1), EFAULT);
    CHECK(get(RLIMIT_NOFILE).rlim_cur == 12);

    set(RLIMIT_CPU, 30, 31);
    set(RLIMIT_NPROC, 44, 45);
    set(RLIMIT_SIGPENDING, 9, 10);
    set(RLIMIT_FSIZE, 98765, RLIM_INFINITY);
    int fds[2];
    CHECK(!pipe2(fds, O_CLOEXEC));
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        char c;
        CHECK(!close(fds[1]) && read(fds[0], &c, 1) == 1);
        FAILS(prlimit(getppid(), RLIMIT_NOFILE, &next, NULL), EPERM);
        FAILS(setrlimit(RLIMIT_NOFILE, &next), EPERM);
        FAILS(execl("/absent", "absent", (char *)NULL), ENOENT);
        CHECK(get(RLIMIT_NOFILE).rlim_cur == 10);
        execl(image, image, "--limits-exec", (char *)NULL);
        _exit(98);
    }
    CHECK(!prlimit(child, RLIMIT_NOFILE, &(struct rlimit){10,12}, &prev));
    CHECK(prev.rlim_cur == 12 && prev.rlim_max == 30);
    CHECK(write(fds[1], "r", 1) == 1 && !close(fds[1]) && !close(fds[0]));
    reaped(child, 45 << 8);
    FAILS(prlimit(child, RLIMIT_NOFILE, NULL, &prev), ESRCH);
    CHECK(get(RLIMIT_NOFILE).rlim_cur == 12 && get(RLIMIT_NOFILE).rlim_max == 30);
    puts("musl resource limits passed");
    return 0;
}

struct allocation {
    pthread_barrier_t *barrier;
    int result;
};

static void *allocate_last(void *arg) {
    struct allocation *a = arg;
    pthread_barrier_wait(a->barrier);
    a->result = dup(1);
    if (a->result < 0) CHECK(errno == EMFILE);
    return NULL;
}

int test_fd_limits(void) {
    int high = fcntl(1, F_DUPFD, 43);
    CHECK(high == 43);
    set(RLIMIT_NOFILE, 4, 64);
    CHECK(fcntl(high, F_GETFD) == 0);
    FAILS(dup3(1, 4, 0), EBADF);
    FAILS(dup3(1, high, 0), EBADF);
    FAILS(fcntl(1, F_DUPFD_CLOEXEC, 4), EINVAL);
    int pair[2] = {-1,-1};
    FAILS(pipe(pair), EMFILE);
    FAILS(socketpair(AF_UNIX, SOCK_STREAM, 0, pair), EMFILE);
    CHECK(pair[0] == -1 && pair[1] == -1);
    int fd = dup(high);
    CHECK(fd == 3);
    FAILS(dup(1), EMFILE);
    FAILS(eventfd(0, 0), EMFILE);
    FAILS(open("/tmp/no-slot", O_CREAT | O_WRONLY, 0600), EMFILE);
    FAILS(socket(AF_UNIX, SOCK_DGRAM, 0), EMFILE);
    CHECK(!close(fd));
    FAILS(open("/tmp/no-slot", O_RDONLY), ENOENT);

    struct allocation state[4];
    pthread_t workers[4];
    pthread_barrier_t gate;
    CHECK(!pthread_barrier_init(&gate, NULL, 4));
    for (int i = 0; i < 4; ++i) {
        state[i].barrier = &gate;
        CHECK(!pthread_create(&workers[i], NULL, allocate_last, &state[i]));
    }
    int winners = 0;
    for (int i = 0; i < 4; ++i) {
        CHECK(!pthread_join(workers[i], NULL));
        if (state[i].result == 3) winners++;
        else CHECK(state[i].result == -1);
    }
    CHECK(winners == 1 && !pthread_barrier_destroy(&gate));
    set(RLIMIT_NOFILE, 0, 64);
    FAILS(dup(1), EMFILE);
    CHECK(!close(3));
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        CHECK(!fcntl(high, F_GETFD));
        FAILS(open("/etc/motd", O_RDONLY), EMFILE);
        _exit(0);
    }
    reaped(child, 0);
    CHECK(!close(high));
    set(RLIMIT_NOFILE, 5, 64);
    CHECK(!pipe(pair) && pair[0] == 3 && pair[1] == 4);
    CHECK(!close(pair[0]) && !close(pair[1]));
    puts("musl descriptor limits passed");
    return 0;
}

static sigset_t blocked(int signo) {
    sigset_t mask;
    CHECK(!sigemptyset(&mask) && !sigaddset(&mask, signo));
    CHECK(!sigprocmask(SIG_BLOCK, &mask, NULL));
    return mask;
}

static void file_signal(int expected) {
    const sigset_t set = blocked(SIGXFSZ);
    siginfo_t info;
    const int sig = sigtimedwait(&set, &info, &(struct timespec){0});
    if (expected) CHECK(sig == SIGXFSZ && info.si_code == SI_KERNEL);
    else CHECK(sig == -1 && errno == EAGAIN);
}

static void check_file(char *path, int dynamic) {
    char bytes[4112], back[32];
    memset(bytes, 'a', sizeof bytes);
    set(RLIMIT_FSIZE, 4096, RLIM_INFINITY);
    int fd = mkstemp(path);
    CHECK(fd >= 0);
    CHECK(write(fd, bytes, sizeof bytes) == 4096);
    file_signal(0);
    FAILS(write(fd, "x", 1), EFBIG);
    file_signal(1);
    CHECK(!write(fd, "", 0));
    CHECK(lseek(fd, 0, SEEK_CUR) == 4096);
    set(RLIMIT_FSIZE, 10, RLIM_INFINITY);
    CHECK(!ftruncate(fd, 1024) && !truncate(path, 7));
    FAILS(ftruncate(fd, 11), EFBIG);
    file_signal(1);
    FAILS(truncate(path, 11), EFBIG);
    file_signal(1);
    CHECK(pwrite(fd, "ABCDE", 5, 7) == 3 && lseek(fd, 0, SEEK_CUR) == 4096);
    file_signal(0);
    FAILS(pwrite(fd, "X", 1, 10), EFBIG);
    file_signal(1);
    FAILS(pwrite(fd, "X", 1, -1), EINVAL);
    CHECK(pread(fd, back, sizeof back, 0) == 10 && !memcmp(back, "aaaaaaaABC", 10));
    CHECK(lseek(fd, 7, SEEK_SET) == 7);
    const struct iovec vec[] = { { "123", 3 }, { "456", 3 } };
    CHECK(writev(fd, vec, 2) == 3);
    file_signal(0);
    FAILS(writev(fd, vec, 2), EFBIG);
    file_signal(1);

    int append = open(path, O_WRONLY | O_APPEND);
    CHECK(append >= 0 && !ftruncate(fd, 8));
    CHECK(write(append, "abcd", 4) == 2 && lseek(append, 0, SEEK_CUR) == 10);
    CHECK(!ftruncate(fd, 8) && lseek(append, 3, SEEK_SET) == 3);
    const ssize_t libc_n = pwrite(append, "ABCD", 4, 1);
    // The Alpine libc requests explicit offsets on an append file.
    // The static fixture calls the traditional Linux pwrite64 directly.
    CHECK(libc_n == (dynamic ? 4 : 2) && lseek(append, 0, SEEK_CUR) == 3);
    CHECK(pread(fd, back, sizeof back, 0) == (dynamic ? 8 : 10));
    CHECK(!memcmp(back, dynamic ? "aABCDaa1" : "aaaaaaa1AB", dynamic ? 8 : 10));
    CHECK(ftruncate(fd, 8) == 0 && pwrite(fd, "aaaaaaa1", 8, 0) == 8);
    CHECK(syscall(SYS_pwrite64, append, "ABCD", 4, 1) == 2 && lseek(append, 0, SEEK_CUR) == 3);
    CHECK(pread(fd, back, sizeof back, 0) == 10 && !memcmp(back, "aaaaaaa1AB", 10));
    FAILS(write(append, "x", 1), EFBIG);
    file_signal(1);
    CHECK(!close(append));
    int source = open("/etc/motd", O_RDONLY);
    CHECK(source >= 0 && lseek(fd, 8, SEEK_SET) == 8);
    off_t pos = 0;
    CHECK(sendfile(fd, source, &pos, 10) == 2 && pos == 2);
    FAILS(sendfile(fd, source, &pos, 10), EFBIG);
    CHECK(pos == 2 && lseek(source, 0, SEEK_CUR) == 0);
    file_signal(1);
    CHECK(!close(source) && !close(fd) && !unlink(path));
}

struct writer {
    pthread_barrier_t *start;
    int fd, full, partial;
    char tag;
};

static void *append_records(void *arg) {
    struct writer *w = arg;
    char part[4];
    memset(part, w->tag, sizeof part);
    struct iovec v[2] = {{ part, sizeof part }, { part, sizeof part }};
    pthread_barrier_wait(w->start);
    for (int j = 0; j < 36; ++j) {
        ssize_t n = writev(w->fd, v, 2);
        if (n == 8) ++w->full;
        else if (n == 2) ++w->partial;
        else {
            CHECK(n < 0 && errno == EFBIG);
            file_signal(1);
            return NULL;
        }
    }
    _exit(96);
}

static void concurrent_append(char *path) {
    set(RLIMIT_FSIZE, 258, RLIM_INFINITY);
    int fd = mkstemp(path);
    CHECK(fd >= 0);
    pthread_barrier_t gate;
    struct writer group[4];
    pthread_t ids[4];
    CHECK(!pthread_barrier_init(&gate, NULL, 4));
    for (int i = 0; i < 4; ++i) {
        group[i] = (struct writer){ .fd = open(path, O_WRONLY | O_APPEND), .tag = 'A' + i, .start = &gate };
        CHECK(group[i].fd >= 0);
        CHECK(!pthread_create(&ids[i], NULL, append_records, &group[i]));
    }
    int full = 0, partial = 0;
    for (int i = 0; i < 4; ++i) {
        CHECK(!pthread_join(ids[i], NULL) && !close(group[i].fd));
        full += group[i].full;
        partial += group[i].partial;
    }
    CHECK(full == 32 && partial == 1 && !pthread_barrier_destroy(&gate));
    char data[259];
    CHECK(read(fd, data, sizeof data) == 258);
    for (int i = 0; i < 258; ++i)
        CHECK(data[i] >= 'A' && data[i] <= 'D' && data[i] == data[i & ~7]);
    file_signal(0);
    CHECK(!close(fd) && !unlink(path));
}

int test_file_limits(int dynamic) {
    blocked(SIGXFSZ);
    char memory[] = "/tmp/limits-XXXXXX", disk[] = "/data/limits-XXXXXX";
    check_file(memory, dynamic);
    check_file(disk, dynamic);
    char ram_log[] = "/tmp/append-XXXXXX", fat_log[] = "/data/append-XXXXXX";
    concurrent_append(ram_log);
    concurrent_append(fat_log);
    set(RLIMIT_FSIZE, 0, RLIM_INFINITY);
    int pair[2];
    char byte;
    CHECK(!pipe(pair));
    CHECK(write(pair[1], "p", 1) == 1 && read(pair[0], &byte, 1) == 1 && byte == 'p');
    FAILS(pwrite(pair[1], "x", 1, 0), ESPIPE);
    CHECK(!close(pair[0]) && !close(pair[1]));
    file_signal(0);
    puts("musl file limits passed");
    return 0;
}

static void *return_arg(void *arg) {
    return arg;
}

int test_task_limits(void) {
    pthread_t thread;
    void *result;
    set(RLIMIT_NPROC, 0, RLIM_INFINITY);
    FAILS(fork(), EAGAIN);
    FAILS(vfork(), EAGAIN);
    CHECK(pthread_create(&thread, NULL, return_arg, NULL) == EAGAIN);
    set(RLIMIT_NPROC, RLIM_INFINITY, RLIM_INFINITY);
    CHECK(!pthread_create(&thread, NULL, return_arg, &thread));
    CHECK(!pthread_join(thread, &result) && result == &thread);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) _exit(0);
    reaped(child, 0);

    const int rt = SIGRTMAX;
    sigset_t mask = blocked(rt);
    const union sigval token = { .sival_int = 45 };
    struct sigevent ev = { .sigev_notify = SIGEV_SIGNAL, .sigev_signo = rt,
                           .sigev_value.sival_int = 42 };
    set(RLIMIT_SIGPENDING, 2, RLIM_INFINITY);
    timer_t timer, extra;
    CHECK(!timer_create(CLOCK_MONOTONIC, &ev, &timer));
    CHECK(!sigqueue(getpid(), rt, token));
    FAILS(sigqueue(getpid(), rt, token), EAGAIN);
    FAILS(timer_create(CLOCK_MONOTONIC, &ev, &extra), EAGAIN);
    CHECK(!timer_settime(timer, TIMER_ABSTIME, &(struct itimerspec){ .it_value.tv_nsec = 1 }, NULL));
    siginfo_t info;
    CHECK(sigtimedwait(&mask, &info, &(struct timespec){ .tv_sec = 1 }) == rt);
    CHECK(info.si_code == SI_QUEUE && info.si_value.sival_int == 45);
    // The outstanding timer signal is already covered by its reservation.
    CHECK(!timer_create(CLOCK_MONOTONIC, &ev, &extra));
    CHECK(sigtimedwait(&mask, &info, &(struct timespec){ .tv_sec = 1 }) == rt);
    CHECK(info.si_code == SI_TIMER && info.si_value.sival_int == 42);
    CHECK(!timer_delete(timer) && !timer_delete(extra));
    set(RLIMIT_SIGPENDING, 1, RLIM_INFINITY);
    info = (siginfo_t){ .si_signo = rt, .si_code = SI_QUEUE, .si_value = token };
    CHECK(!syscall(SYS_rt_tgsigqueueinfo, getpid(), syscall(SYS_gettid), rt, &info));
    FAILS(sigqueue(getpid(), rt, token), EAGAIN);
    CHECK(sigtimedwait(&mask, &info, &(struct timespec){ .tv_sec = 1 }) == rt);
    set(RLIMIT_SIGPENDING, 0, RLIM_INFINITY);
    FAILS(sigqueue(getpid(), rt, token), EAGAIN);
    mask = blocked(SIGUSR1);
    CHECK(!kill(getpid(), SIGUSR1));
    CHECK(sigtimedwait(&mask, &info, &(struct timespec){ .tv_sec = 1 }) == SIGUSR1);
    puts("musl task limits passed");
    return 0;
}

static void *consume_cpu(void *arg) {
    (void)arg;
    volatile unsigned x = 1;
    for (;;) x = x * 17u + 5;
    return NULL;
}

int test_cpu_limits(void) {
    int sync[2];
    CHECK(!pipe(sync));
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        CHECK(!close(sync[0]));
        alarm(8);
        sigset_t mask = blocked(SIGXCPU);
        set(RLIMIT_CPU, 1, 2);
        pthread_t workers[3];
        for (int i = 0; i < 3; ++i)
            CHECK(!pthread_create(&workers[i], NULL, consume_cpu, NULL));
        siginfo_t info;
        CHECK(sigtimedwait(&mask, &info, &(struct timespec){ .tv_sec = 6 }) == SIGXCPU);
        CHECK(info.si_code == SI_KERNEL);
        struct timespec process, thread;
        CHECK(!clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &process) && process.tv_sec >= 1);
        CHECK(!clock_gettime(CLOCK_THREAD_CPUTIME_ID, &thread) && !thread.tv_sec);
        CHECK(write(sync[1], "s", 1) == 1);
        for (;;) pause();
    }
    CHECK(!close(sync[1]));
    char token;
    CHECK(read(sync[0], &token, 1) == 1 && token == 's' && !close(sync[0]));
    struct rusage usage;
    int status;
    CHECK(wait4(child, &status, 0, &usage) == child && status == SIGKILL);
    CHECK(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec +
          (usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1000000 >= 2);
    CHECK(get(RLIMIT_CPU).rlim_cur == RLIM_INFINITY);
    child = fork();
    CHECK(child >= 0);
    if (!child) {
        alarm(5);
        CHECK(!setrlimit(RLIMIT_CPU, &(struct rlimit){0, RLIM_INFINITY}));
        consume_cpu(NULL);
        _exit(98);
    }
    reaped(child, SIGXCPU);
    puts("musl CPU limits passed");
    return 0;
}

int test_vector_files(void) {
    const int force = 0x10, positional = 0x20;
    char path[] = "/tmp/vector-XXXXXX";
    int fd = mkstemp(path);
    CHECK(fd >= 0);
    int append = open(path, O_WRONLY | O_APPEND);
    CHECK(append >= 0 && !unlink(path));
    struct iovec v[3] = {{ "ABC", 3 }, {NULL, 0}, { "def", 3 }};
    CHECK(pwritev(fd, v, 3, 0) == 6 && !lseek(fd, 0, SEEK_CUR));
    char bytes[32] = {0};
    struct iovec out[2] = {{ bytes + 3, 3 }, { bytes, 3 }};
    CHECK(preadv(fd, out, 2, 0) == 6 && !memcmp(bytes, "defABC", 6));
    CHECK(!lseek(fd, 0, SEEK_CUR));
    CHECK(syscall(SYS_pwritev2, fd, v, 1, 0, 0, force) == 3);
    CHECK(!lseek(fd, 0, SEEK_CUR));
    CHECK(syscall(SYS_pwritev2, append, &v[2], 1, 0, 0, positional) == 3);
    CHECK(!lseek(append, 0, SEEK_CUR));
    CHECK(pread(fd, bytes, sizeof bytes, 0) == 9 && !memcmp(bytes, "defdefABC", 9));
    CHECK(syscall(SYS_preadv2, fd, out, 2, -1L, -1L, 0) == 6 && !memcmp(bytes, "defdef", 6));
    CHECK(lseek(fd, 0, SEEK_CUR) == 6);
    CHECK(syscall(SYS_pwritev2, fd, v, 3, -1L, -1L, force) == 6);
    CHECK(lseek(fd, 0, SEEK_CUR) == 15);
    CHECK(pread(fd, bytes, sizeof bytes, 0) == 15 && !memcmp(bytes, "defdefABCABCdef", 15));
    CHECK(!(fcntl(fd, F_GETFL) & O_APPEND) && (fcntl(append, F_GETFL) & O_APPEND));
    FAILS(syscall(SYS_pwritev2, fd, v, 3, 0, 0, force | positional), EINVAL);
    FAILS(syscall(SYS_pwritev2, fd, v, 3, 0, 0, 0x4000), EOPNOTSUPP);
    FAILS(syscall(SYS_preadv2, fd, out, 2, 0, 0, force), EOPNOTSUPP);
    FAILS(syscall(SYS_preadv, fd, out, 2, -1L, -1L), EINVAL);
    FAILS(syscall(SYS_pwritev, fd, v, 65, 0, 0), EINVAL);
    FAILS(syscall(SYS_pwritev, fd, 1, 1, 0, 0), EFAULT);
    struct iovec bad[2] = {{ "OK", 2 }, { (void *)1, 2 }};
    CHECK(syscall(SYS_pwritev, fd, bad, 2, 1, 0) == 2);
    CHECK(lseek(fd, 0, SEEK_CUR) == 15);
    CHECK(pread(fd, bytes, 3, 0) == 3 && !memcmp(bytes, "dOK", 3));
    CHECK(!close(append) && !close(fd));
    puts("musl vector files passed");
    return 0;
}
