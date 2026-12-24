/* Linux procfs integration. Each probe owns its processes and descriptors.
 * All waits are bounded. Both musl builds exercise the same syscall paths. */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/auxv.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <sys/resource.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/sysinfo.h>
#include <sys/timerfd.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "procfs line %d failed (%s), pid=%d errno=%d\n", \
                __LINE__, #expr, getpid(), errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, why) CHECK((expr) == -1 && errno == (why))

static int directory(const char *path) {
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    CHECK(fd >= 0);
    return fd;
}

static size_t contents(int fd, char *buf, size_t size) {
    size_t pos = 0;
    for (;;) {
        CHECK(pos < size - 1);
        ssize_t n = read(fd, buf + pos, size - pos - 1);
        if (n == -1 && errno == EINTR) continue;
        CHECK(n >= 0);
        if (!n) break;
        pos += n;
    }
    buf[pos] = 0;
    return pos;
}

static size_t load(int dir, const char *name, char *buf, size_t size) {
    int fd = openat(dir, name, O_RDONLY | O_CLOEXEC);
    CHECK(fd >= 0);
    size_t n = contents(fd, buf, size);
    CHECK(!close(fd));
    return n;
}

static void link_is(int dir, const char *name, const char *expected) {
    char buf[256];
    memset(buf, '!', sizeof buf);
    ssize_t n = readlinkat(dir, name, buf, sizeof buf);
    CHECK(n > 0 && (size_t)n == strlen(expected));
    CHECK(!memcmp(buf, expected, n) && buf[n] == '!');
}

static int has_entry(const char *path, const char *name, unsigned type) {
    DIR *dir = opendir(path);
    CHECK(dir);
    unsigned count = 0;
    struct dirent *de;
    errno = 0;
    while ((de = readdir(dir))) {
        if (strcmp(de->d_name, name)) continue;
        struct stat attr;
        CHECK(de->d_type == type && de->d_ino);
        CHECK(!fstatat(dirfd(dir), name, &attr, AT_SYMLINK_NOFOLLOW) && attr.st_ino == de->d_ino);
        ++count;
    }
    CHECK(errno == 0 && count <= 1);
    CHECK(!closedir(dir));
    return count;
}

static void check_field(const char *buf, const char *key, long val) {
    char expected[80];
    snprintf(expected, sizeof expected, "\n%s:\t%ld\n", key, val);
    CHECK(strstr(buf, expected));
}

int test_procfs(const char *image) {
    alarm(15);
    char pid[32], thread[64], dir[96], buf[4096], tmp[4096];
    snprintf(pid, sizeof pid, "%d", getpid());
    snprintf(thread, sizeof thread, "%s/task/%s", pid, pid);
    snprintf(dir, sizeof dir, "/proc/%s", pid);
    CHECK(has_entry("/", "proc", DT_DIR));
    CHECK(has_entry("/proc", "self", DT_LNK));
    CHECK(has_entry("/proc", "thread-self", DT_LNK));
    CHECK(has_entry("/proc", pid, DT_DIR));
    CHECK(has_entry(dir, "status", DT_REG));
    CHECK(has_entry(dir, "cwd", DT_LNK));
    CHECK(has_entry("/proc/self/task", pid, DT_DIR));

    struct sysinfo info;
    memset(&info, 0xa5, sizeof info);
    struct timespec before, after;
    CHECK(!clock_gettime(CLOCK_MONOTONIC, &before));
    CHECK(!sysinfo(&info));
    CHECK(!clock_gettime(CLOCK_MONOTONIC, &after));
    CHECK(info.uptime >= (unsigned long)before.tv_sec && info.uptime <= (unsigned long)after.tv_sec + 1);
    CHECK(info.mem_unit == 1 && info.totalram >= info.freeram && info.freeram > 0 && info.procs > 0);
    CHECK(!info.totalswap && !info.freeswap);
    CHECK(((unsigned char *)&info)[112] == 0xa5);
    FAILS(syscall(SYS_sysinfo, (void *)1), EFAULT);
    const int root = directory("/proc");
    link_is(root, "self", pid);
    link_is(root, "thread-self", thread);
    link_is(root, "self/exe", image);
    const int self = directory("/proc/self");
    struct stat link, target, orig;
    CHECK(!fstatat(root, "self", &link, AT_SYMLINK_NOFOLLOW) && S_ISLNK(link.st_mode));
    CHECK(!fstatat(root, "self", &target, 0) && S_ISDIR(target.st_mode));
    CHECK(!fstat(self, &orig) && orig.st_ino == target.st_ino && link.st_ino != target.st_ino);
    CHECK(!stat(image, &orig) && !fstatat(self, "exe", &target, 0) && orig.st_ino == target.st_ino);
    CHECK(readlinkat(self, "exe", buf, 2) == 2 && !memcmp(buf, image, 2));
    FAILS(openat(root, "self", O_RDONLY | O_NOFOLLOW), ELOOP);
    FAILS(openat(self, "exe", O_RDONLY | O_NOFOLLOW), ELOOP);
    FAILS(readlinkat(self, "stat", buf, sizeof buf), EINVAL);
    FAILS(readlinkat(self, "exe/", buf, sizeof buf), ENOTDIR);
    FAILS(openat(self, "status", O_WRONLY), EROFS);
    FAILS(openat(self, "status", O_TRUNC | O_RDONLY), EROFS);
    FAILS(openat(root, "new", O_CREAT | O_EXCL | O_WRONLY, 0600), EROFS);
    FAILS(unlinkat(self, "cmdline", 0), EROFS);
    FAILS(mkdirat(self, "unknown", 0755), EROFS);
    FAILS(openat(root, "01/stat", O_RDONLY), ENOENT);
    FAILS(openat(root, "4294967296/stat", O_RDONLY), ENOENT);
    FAILS(openat(root, "0", O_RDONLY), ENOENT);
    FAILS(openat(self, "stat/x", O_RDONLY), ENOTDIR);

    const int here = directory(".");
    CHECK(!fchdir(self) && getcwd(buf, sizeof buf) && !strcmp(buf, dir));
    link_is(self, "cwd", dir);
    CHECK(!chdir("..") && getcwd(buf, sizeof buf) && !strcmp(buf, "/proc"));
    CHECK(!chdir("..") && getcwd(buf, sizeof buf) && !strcmp(buf, "/"));
    CHECK(!fchdir(here));
    close(here);
    CHECK(load(self, "comm", buf, sizeof buf) > 1);
    const char *leaf = strrchr(image, '/') + 1;
    CHECK(!strncmp(buf, leaf, strlen(leaf)) && buf[strlen(leaf)] == '\n');
    size_t n = load(self, "cmdline", buf, sizeof buf);
    CHECK(n > 1 && buf[n - 1] == 0 && !strcmp(buf + strlen(buf) + 1, "--procfs"));
    int fd = openat(self, "status", O_RDONLY);
    CHECK(fd >= 0);
    n = contents(fd, buf, sizeof buf);
    CHECK(n > 100 && !strncmp(buf, "Name:\t", 6));
    check_field(buf, "Tgid", getpid());
    check_field(buf, "Pid", getpid());
    check_field(buf, "PPid", getppid());
    check_field(buf, "NSpgid", getpgrp());
    check_field(buf, "NSsid", getsid(0));
    check_field(buf, "Threads", 1);
    CHECK(strstr(buf, "VmRSS:") && strstr(buf, "VmStk:") && strstr(buf, "Cpus_allowed_list:"));
    CHECK(!fstat(fd, &orig) && S_ISREG(orig.st_mode) && orig.st_size == (off_t)n);
    CHECK(lseek(fd, 0, SEEK_SET) == 0 && read(fd, tmp, 7) == 7);
    CHECK(pread(fd, tmp + 7, n - 7, 7) == (ssize_t)n - 7 && !memcmp(buf, tmp, n));
    CHECK(lseek(fd, 0, SEEK_CUR) == 7 && lseek(fd, -1, SEEK_END) == (off_t)n - 1);
    CHECK(read(fd, tmp, 3) == 1 && *tmp == '\n');
    close(fd);
    CHECK(load(self, "stat", buf, sizeof buf) > 80);
    CHECK(atoi(buf) == getpid() && strstr(buf, leaf));
    const char *end = strrchr(buf, ')');
    CHECK(end && !strncmp(end, ") R ", 4) && atoi(end + 4) == getppid());
    unsigned fields = 0;
    while (*++end) fields += *end == ' ';
    CHECK(fields == 50);
    CHECK(load(self, "statm", buf, sizeof buf) && atol(buf) > 0);
    CHECK(load(self, "limits", buf, sizeof buf) && strstr(buf, "Max stack size") && strstr(buf, "Max open files"));
    close(self);
    close(root);
    alarm(0);
    puts("musl procfs directories, records and links passed");
    return 0;
}

static void file_link(int folder, int fd, const char *name) {
    char label[24];
    snprintf(label, sizeof label, "%d", fd);
    link_is(folder, label, name);
}

static void inode_link(int folder, int fd, const char *kind) {
    struct stat st;
    CHECK(!fstat(fd, &st));
    char value[96];
    snprintf(value, sizeof value, "%s:[%llu]", kind, (unsigned long long)st.st_ino);
    file_link(folder, fd, value);
}

static void check_info(const char *buf, unsigned long pos, unsigned flags, unsigned long long ino) {
    char expected[160];
    snprintf(expected, sizeof expected, "pos:\t%lu\nflags:\t0%07o\nino:\t%llu\n", pos, flags, ino);
    CHECK(!strcmp(buf, expected));
}

int test_proc_fds(void) {
    alarm(15);
    int dir = directory("/proc/self/fd");
    int info = directory("/proc/self/fdinfo");
    char name[24], buf[512];
    const char *src = "/tmp/proc-source";
    const char *dst = "/tmp/proc-moved";
    int fd = open(src, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0600);
    CHECK(fd >= 0 && write(fd, "first", 5) == 5);
    snprintf(name, sizeof name, "%d", fd);
    CHECK(has_entry("/proc/self/fd", name, DT_LNK));
    CHECK(has_entry("/proc/self/fdinfo", name, DT_REG));
    struct stat st, observed;
    CHECK(!fstat(fd, &st));
    CHECK(!fstatat(dir, name, &observed, 0) && st.st_ino == observed.st_ino);
    int snapshot = openat(info, name, O_RDONLY);
    CHECK(snapshot >= 0 && lseek(fd, 2, SEEK_SET) == 2);
    CHECK(load(info, name, buf, sizeof buf) > 0);
    check_info(buf, 2, O_RDWR | O_CLOEXEC, st.st_ino);
    int alias = dup(fd);
    CHECK(alias >= 0 && read(alias, buf, 2) == 2 && !memcmp(buf, "rs", 2));
    CHECK(load(info, name, buf, sizeof buf));
    check_info(buf, 4, O_RDWR | O_CLOEXEC, st.st_ino);
    file_link(dir, fd, src);
    CHECK(!rename(src, dst));
    file_link(dir, alias, dst);
    CHECK(load(dir, name, buf, sizeof buf) == 5 && !strcmp(buf, "first"));
    CHECK(lseek(fd, 0, SEEK_CUR) == 4);
    CHECK(!close(alias) && !close(fd));
    FAILS(readlinkat(dir, name, buf, sizeof buf), ENOENT);
    FAILS(openat(info, name, O_RDONLY), ENOENT);
    CHECK(open("/dev/null", O_RDONLY) == fd);
    file_link(dir, fd, "/dev/null");
    CHECK(contents(snapshot, buf, sizeof buf));
    check_info(buf, 5, O_RDWR | O_CLOEXEC, st.st_ino);
    close(snapshot);
    close(fd);
    CHECK(!unlink(dst));

    int pipes[2], sockets[2];
    CHECK(!pipe2(pipes, O_NONBLOCK | O_CLOEXEC));
    CHECK(fcntl(pipes[1], F_SETPIPE_SZ, 4097) == 8192);
    CHECK(write(pipes[1], "queued", 6) == 6);
    CHECK(!fstat(pipes[0], &st) && !fstat(pipes[1], &observed) && st.st_ino == observed.st_ino);
    for (int i = 0; i < 2; ++i) {
        inode_link(dir, pipes[i], "pipe");
        snprintf(name, sizeof name, "%d", pipes[i]);
        CHECK(load(info, name, buf, sizeof buf));
        char *extra = strstr(buf, "pipe-bytes:");
        CHECK(extra && !strcmp(extra, "pipe-bytes:\t6\npipe-size:\t8192\n"));
        *extra = '\0';
        check_info(buf, 0, (i ? O_WRONLY : O_RDONLY) | O_CLOEXEC | O_NONBLOCK, st.st_ino);
        FAILS(openat(dir, name, O_RDWR), ENXIO);
        close(pipes[i]);
    }
    CHECK(!socketpair(AF_UNIX, SOCK_STREAM, 0, sockets));
    for (int i = 0; i < 2; ++i) {
        inode_link(dir, sockets[i], "socket");
        close(sockets[i]);
    }
    int counter = eventfd(0, EFD_NONBLOCK);
    int timer = timerfd_create(CLOCK_MONOTONIC, TFD_CLOEXEC);
    int epoll = epoll_create1(0);
    sigset_t mask;
    sigemptyset(&mask);
    int sig = signalfd(-1, &mask, SFD_CLOEXEC);
    CHECK(counter >= 0 && timer >= 0 && epoll >= 0 && sig >= 0);
    file_link(dir, counter, "anon_inode:[eventfd]");
    file_link(dir, timer, "anon_inode:[timerfd]");
    file_link(dir, epoll, "anon_inode:[eventpoll]");
    file_link(dir, sig, "anon_inode:[signalfd]");
    close(counter);
    close(timer);
    close(epoll);
    close(sig);
    close(dir);
    close(info);
    alarm(0);
    puts("musl procfs descriptor links and snapshots passed");
    return 0;
}

static void reap(pid_t pid, int code) {
    int status = 0;
    CHECK(waitpid(pid, &status, 0) == pid);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == code);
}

int proc_exec_client(const char *image, const char *inherited) {
    char buf[4096];
    const char *execfn = (const char *)getauxval(AT_EXECFN);
    CHECK(execfn && !strcmp(execfn, "/proc/self/exe"));
    int previous = atoi(inherited);
    CHECK(contents(previous, buf, sizeof buf) > 0);
    CHECK(!strcmp(buf + strlen(buf) + 1, "--proc-life"));
    close(previous);
    link_is(AT_FDCWD, "/proc/self/exe", image);
    size_t n = load(AT_FDCWD, "/proc/self/cmdline", buf, sizeof buf);
    static const char prefix[] = "different name\0--proc-exec\0";
    CHECK(n > 2048 && !memcmp(buf, prefix, sizeof prefix - 1));
    const char *later = buf + sizeof prefix + strlen(inherited);
    CHECK(!memcmp(later, "a b\0\0c\nd\0", 9));
    CHECK(buf[n - 1] == 0 && buf[n - 2] == 'x');
    return 47;
}

static void launch(const char *image) {
    const int previous = open("/proc/self/cmdline", O_RDONLY);
    CHECK(previous >= 0);
    char number[24], wide[227];
    snprintf(number, sizeof number, "%d", previous);
    memset(wide, 'x', sizeof wide - 1);
    wide[sizeof wide - 1] = 0;
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        FAILS(execl("/missing", "gone", (char *)0), ENOENT);
        link_is(AT_FDCWD, "/proc/self/exe", image);
        execl("/proc/self/exe", "different name", "--proc-exec", number, "a b", "", "c\nd",
              wide, wide, wide, wide, wide, wide, wide, wide, wide, wide, (char *)0);
        _exit(127);
    }
    close(previous);
    reap(pid, 47);
}

int test_proc_life(const char *image) {
    alarm(15);
    launch(image);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        CHECK(!chdir("/tmp") && !raise(SIGSTOP));
        _exit(39);
    }
    int status;
    CHECK(waitpid(child, &status, WUNTRACED) == child && WIFSTOPPED(status));
    char path[80], buf[2048];
    snprintf(path, sizeof path, "/proc/%d", child);
    int dir = directory(path);
    link_is(dir, "cwd", "/tmp");
    link_is(dir, "exe", image);
    int cwd = openat(dir, "cwd", O_DIRECTORY | O_RDONLY);
    CHECK(cwd >= 0);
    int live = openat(dir, "status", O_RDONLY);
    CHECK(live >= 0);
    CHECK(!kill(child, SIGCONT));
    siginfo_t event;
    CHECK(!waitid(P_PID, child, &event, WEXITED | WNOWAIT) && event.si_status == 39);
    CHECK(load(dir, "status", buf, sizeof buf) && strstr(buf, "State:\tZ (zombie)"));
    CHECK(!load(dir, "cmdline", buf, sizeof buf));
    FAILS(readlinkat(dir, "exe", buf, sizeof buf), ENOENT);
    FAILS(readlinkat(dir, "cwd", buf, sizeof buf), ENOENT);
    int dead = openat(dir, "stat", O_RDONLY);
    CHECK(dead >= 0);
    reap(child, 39);
    FAILS(open(path, O_DIRECTORY | O_RDONLY), ENOENT);
    FAILS(openat(dir, "status", O_RDONLY), ENOENT);
    CHECK(contents(live, buf, sizeof buf) && strstr(buf, "State:\tT (stopped)"));
    check_field(buf, "Pid", child);
    CHECK(contents(dead, buf, sizeof buf) && strstr(buf, ") Z ") && atoi(buf) == child);
    CHECK(atoi(strrchr(buf, ' ') + 1) == (39 << 8));
    struct stat st, want;
    CHECK(!fstat(cwd, &st) && !stat("/tmp", &want) && st.st_ino == want.st_ino);
    close(cwd);
    close(live);
    close(dead);
    close(dir);
    alarm(0);
    puts("musl procfs fork, exec, stop and retained exit records passed");
    return 0;
}

static const int blocked_signals[] = {SIGUSR1, SIGUSR2, SIGWINCH};

struct task_reader {
    pthread_barrier_t *gate;
    pid_t tid;
    int cpu;
};

static void synchronize(pthread_barrier_t *gate) {
    int rc = pthread_barrier_wait(gate);
    CHECK(!rc || rc == PTHREAD_BARRIER_SERIAL_THREAD);
}

static void *thread_view(void *arg) {
    struct task_reader *task = arg;
    cpu_set_t mask;
    CPU_ZERO(&mask);
    CPU_SET(task->cpu, &mask);
    CHECK(!sched_setaffinity(0, sizeof mask, &mask));
    sigset_t block;
    sigemptyset(&block);
    sigaddset(&block, blocked_signals[task->cpu]);
    CHECK(!pthread_sigmask(SIG_BLOCK, &block, NULL));
    task->tid = syscall(SYS_gettid);
    char path[64];
    snprintf(path, sizeof path, "%d", getpid());
    link_is(AT_FDCWD, "/proc/self", path);
    snprintf(path, sizeof path, "%d/task/%d", getpid(), task->tid);
    link_is(AT_FDCWD, "/proc/thread-self", path);
    char buf[1024];
    CHECK(load(AT_FDCWD, "/proc/thread-self/stat", buf, sizeof buf));
    CHECK(atoi(buf) == task->tid);
    synchronize(task->gate);
    synchronize(task->gate);
    return arg;
}

int test_proc_threads(void) {
    alarm(15);
    enum { count = 3 };
    pthread_barrier_t gate;
    struct task_reader workers[count];
    pthread_t threads[count];
    char name[32], path[80], buf[2048];
    CHECK(!pthread_barrier_init(&gate, NULL, count + 1));
    for (int i = 0; i < count; ++i) {
        workers[i] = (struct task_reader){.cpu = i, .gate = &gate};
        CHECK(!pthread_create(&threads[i], NULL, thread_view, &workers[i]));
    }
    synchronize(&gate);
    CHECK(load(AT_FDCWD, "/proc/self/status", buf, sizeof buf));
    check_field(buf, "Threads", count + 1);
    int folder[count], held[count];
    for (int i = 0; i < count; ++i) {
        pid_t tid = workers[i].tid;
        CHECK(tid != getpid());
        snprintf(name, sizeof name, "%d", tid);
        CHECK(!has_entry("/proc", name, DT_DIR));
        CHECK(has_entry("/proc/self/task", name, DT_DIR));
        snprintf(path, sizeof path, "/proc/self/task/%d", tid);
        folder[i] = directory(path);
        snprintf(path, sizeof path, "/proc/%d/status", tid);
        held[i] = open(path, O_RDONLY);
        CHECK(held[i] >= 0);
        CHECK(load(folder[i], "status", buf, sizeof buf));
        check_field(buf, "Pid", tid);
        check_field(buf, "Tgid", getpid());
        check_field(buf, "Threads", count + 1);
        check_field(buf, "Cpus_allowed_list", i);
        const char *mask = strstr(buf, "SigBlk:\t");
        CHECK(mask && (strtoull(mask + 8, NULL, 16) & (1ULL << (blocked_signals[i] - 1))));
    }
    synchronize(&gate);
    for (int i = 0; i < count; ++i) {
        void *result;
        CHECK(!pthread_join(threads[i], &result) && result == &workers[i]);
        CHECK(contents(held[i], buf, sizeof buf));
        check_field(buf, "Pid", workers[i].tid);
        check_field(buf, "Threads", count + 1);
        FAILS(openat(folder[i], "stat", O_RDONLY), ENOENT);
        snprintf(path, sizeof path, "/proc/%d", workers[i].tid);
        FAILS(open(path, O_DIRECTORY | O_RDONLY), ENOENT);
        close(held[i]);
        close(folder[i]);
    }
    CHECK(!pthread_barrier_destroy(&gate));
    CHECK(load(AT_FDCWD, "/proc/self/status", buf, sizeof buf));
    check_field(buf, "Threads", 1);
    alarm(0);
    puts("musl procfs thread aliases, masks and retirement passed");
    return 0;
}

struct fd_swap {
    int a, b, slot;
    atomic_int stop;
    atomic_uint rounds;
};

static void *replace_file(void *state) {
    struct fd_swap *swap = state;
    do {
        CHECK(dup3(swap->a, swap->slot, O_CLOEXEC) == swap->slot);
        CHECK(dup3(swap->b, swap->slot, 0) == swap->slot);
        atomic_fetch_add(&swap->rounds, 1);
        sched_yield();
    } while (!atomic_load(&swap->stop));
    return NULL;
}

int test_proc_race(void) {
    alarm(20);
    static const char a[] = "/etc/motd";
    static const char b[] = "/tmp/fd-changing";
    struct fd_swap swap = {
        .a = open(a, O_RDONLY),
        .b = open(b, O_CREAT | O_EXCL | O_RDWR, 0600),
        .slot = 40,
    };
    CHECK(swap.a >= 0 && swap.b >= 0);
    CHECK(lseek(swap.a, 2, SEEK_SET) == 2 && write(swap.b, "Cater", 5) == 5);
    int dir = directory("/proc/self/fdinfo");
    int fd = directory("/proc/self/fd");
    struct stat left, right;
    CHECK(!fstat(swap.a, &left) && !fstat(swap.b, &right));
    char first[160], second[160], buf[256];
    snprintf(first, sizeof first, "pos:\t2\nflags:\t0%07o\nino:\t%llu\n",
             O_CLOEXEC, (unsigned long long)left.st_ino);
    snprintf(second, sizeof second, "pos:\t5\nflags:\t0%07o\nino:\t%llu\n",
             O_RDWR, (unsigned long long)right.st_ino);
    pthread_t thread;
    CHECK(!pthread_create(&thread, NULL, replace_file, &swap));
    while (!atomic_load(&swap.rounds)) sched_yield();
    unsigned start = atomic_load(&swap.rounds);
    for (int i = 0; i < 96; ++i) {
        CHECK(load(dir, "40", buf, sizeof buf));
        CHECK(!strcmp(buf, first) || !strcmp(buf, second));
        ssize_t n = readlinkat(fd, "40", buf, sizeof buf - 1);
        CHECK(n > 0);
        buf[n] = 0;
        CHECK(!strcmp(buf, a) || !strcmp(buf, b));
        if (!(i % 16)) CHECK(has_entry("/proc/self/fd", "40", DT_LNK));
    }
    CHECK(atomic_load(&swap.rounds) != start);
    atomic_store(&swap.stop, 1);
    CHECK(!pthread_join(thread, NULL));
    close(swap.slot);
    close(swap.a);
    close(swap.b);
    close(dir);
    close(fd);
    CHECK(!unlink(b));

    int retired = -1;
    for (int i = 0; i < 12; ++i) {
        pid_t child = fork();
        CHECK(child >= 0);
        if (!child) _exit(i);
        if (retired >= 0) {
            FAILS(openat(retired, "cmdline", O_RDONLY), ENOENT);
            close(retired);
        }
        snprintf(buf, sizeof buf, "/proc/%d", child);
        retired = directory(buf);
        int record = openat(retired, "stat", O_RDONLY);
        CHECK(record >= 0);
        reap(child, i);
        char line[1024];
        CHECK(contents(record, line, sizeof line) && atoi(line) == child);
        close(record);
    }
    close(retired);
    alarm(0);
    puts("musl procfs descriptor replacement and process reuse passed");
    return 0;
}
