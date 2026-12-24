/* Linux mapping budgets. Measure the running image through ordinary
 * mappings so these checks also cover a PIE interpreter and its libraries. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "memory line %d failed (%s), pid=%d errno=%d\n", \
                __LINE__, #expr, getpid(), errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, code) CHECK((expr) == -1 && errno == (code))
#define DENIED(expr) CHECK((expr) == MAP_FAILED && errno == ENOMEM)
#define RW (PROT_READ | PROT_WRITE)
#define ANON (MAP_PRIVATE | MAP_ANONYMOUS)
enum { page = 4096 };

static struct rlimit limit(int resource) {
    struct rlimit r;
    CHECK(!getrlimit(resource, &r));
    return r;
}

static void soft(int resource, rlim_t bytes) {
    struct rlimit r = limit(resource);
    r.rlim_cur = bytes;
    CHECK(!setrlimit(resource, &r));
}

static void reaped(pid_t pid, int code) {
    int status = -1;
    CHECK(waitpid(pid, &status, 0) == pid);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == code);
}

// The first ceiling permitting a one-page mapping is one page above
// current use. No kernel-private addresses or program sizes are assumed.
static rlim_t measure(int resource) {
    rlim_t saved = limit(resource).rlim_cur;
    size_t lo = 0, hi = 1u << 16;
    int prot = resource == RLIMIT_DATA ? RW : PROT_NONE;
    while (hi - lo > 1) {
        size_t mid = (lo + hi) / 2;
        soft(resource, mid * page);
        void *p = mmap(NULL, page, prot, ANON, -1, 0);
        if (p == MAP_FAILED) {
            CHECK(errno == ENOMEM);
            lo = mid;
        } else {
            CHECK(!munmap(p, page));
            hi = mid;
        }
    }
    soft(resource, saved);
    CHECK(hi < (1u << 16));
    return lo * page;
}

static void heap(rlim_t address, rlim_t data) {
    uintptr_t initial = syscall(SYS_brk, 0);
    CHECK(initial && initial % page == 0);
    soft(RLIMIT_DATA, data + 2 * page - 1);
    CHECK(syscall(SYS_brk, initial + 3) == (long)initial + 3);
    CHECK(syscall(SYS_brk, initial + page + 1) == (long)initial + 3);
    CHECK(syscall(SYS_brk, initial + page) == (long)initial + page);
    *(volatile char *)initial = 71;
    soft(RLIMIT_DATA, RLIM_INFINITY);
    soft(RLIMIT_AS, address + page);
    CHECK(syscall(SYS_brk, initial + 2 * page) == (long)initial + page);
    CHECK(*(volatile char *)initial == 71);
    CHECK(syscall(SYS_brk, initial) == (long)initial);
    soft(RLIMIT_AS, RLIM_INFINITY);
}

int test_vm_limits(void) {
    rlim_t address = measure(RLIMIT_AS), data = measure(RLIMIT_DATA);
    CHECK(address >= data + 16 * page && data > 0);
    heap(address, data);
    soft(RLIMIT_AS, address + 4 * page - 1);
    unsigned char *a = mmap(NULL, 2 * page + 1, RW, ANON, -1, 0);
    CHECK(a != MAP_FAILED);
    a[0] = 7;
    a[page] = 23;
    a[2 * page] = 91;
    DENIED(mmap(NULL, 1, PROT_NONE, ANON, -1, 0));
    DENIED(mmap(a, 4 * page, RW, ANON | MAP_FIXED, -1, 0));
    CHECK(a[0] == 7 && a[page] == 23 && a[2 * page] == 91);
    CHECK(!mprotect(a + page, page, PROT_READ));
    soft(RLIMIT_DATA, data + 3 * page - 1);
    FAILS(mprotect(a, 3 * page, RW), ENOMEM);
    DENIED(mmap(a, 3 * page, RW, ANON | MAP_FIXED, -1, 0));
    CHECK(a[0] == 7 && a[page] == 23 && a[2 * page] == 91);
    // A failed protection change must leave the middle page read-only.
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        *(volatile unsigned char *)(a + page) = 9;
        _exit(1);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && WIFSIGNALED(status) && WTERMSIG(status) == SIGSEGV);

    // Replacing two pages takes credit for exactly the writable subset.
    CHECK(mmap(a, 2 * page, PROT_READ, ANON | MAP_FIXED, -1, 0) == a);
    CHECK(a[0] == 0 && a[page] == 0 && a[2 * page] == 91);
    CHECK(!mprotect(a + page, page, RW));
    FAILS(mprotect(a, page, RW), ENOMEM);
    CHECK(!munmap(a + page, page));
    CHECK(!mprotect(a, page, RW));
    DENIED(mmap(NULL, page, RW, ANON, -1, 0));
    CHECK(mmap(a + page, page, RW, MAP_ANONYMOUS | MAP_SHARED | MAP_FIXED, -1, 0) == a + page);
    soft(RLIMIT_AS, 0);
    soft(RLIMIT_DATA, 0);
    CHECK(!mprotect(a, page, RW));
    CHECK(!mprotect(a, page, PROT_READ));
    FAILS(mprotect(a, page, RW), ENOMEM);
    CHECK(mmap(a, page, PROT_NONE, ANON | MAP_FIXED, -1, 0) == a);
    CHECK(!munmap(a, 3 * page));
    soft(RLIMIT_AS, RLIM_INFINITY);
    soft(RLIMIT_DATA, RLIM_INFINITY);
    CHECK(measure(RLIMIT_AS) == address && measure(RLIMIT_DATA) == data);
    puts("musl mapping limits passed");
    return 0;
}

int test_vm_files(void) {
    const char *path = "/data/vmlimit.bin";
    int fd = open(path, O_CREAT | O_RDWR | O_TRUNC, 0600);
    CHECK(fd >= 0 && !ftruncate(fd, page));
    CHECK(pwrite(fd, "ab", 2, 0) == 2);
    rlim_t address = measure(RLIMIT_AS), data = measure(RLIMIT_DATA);
    soft(RLIMIT_AS, address + 4 * page);
    soft(RLIMIT_DATA, 0);
    // A sparse shared mapping reserves every address, even before faults.
    volatile unsigned char *s = mmap(NULL, 4 * page, RW, MAP_SHARED, fd, 0);
    CHECK(s != MAP_FAILED);
    unsigned char state[4] = { 1, 1, 1, 1 };
    CHECK(!mincore((void *)s, 4 * page, state));
    CHECK(!state[0] && !state[1] && !state[2] && !state[3]);
    DENIED(mmap(NULL, page, PROT_READ, MAP_PRIVATE, fd, 0));
    DENIED(mmap(NULL, page, RW, MAP_SHARED, fd, 0));
    CHECK(s[0] == 'a');
    CHECK(!mincore((void *)s, 4 * page, state) && state[0] && !state[1]);
    CHECK(!munmap((void *)(s + page), 2 * page));
    // Private snapshots charge their reserved suffix beyond the file too.
    DENIED(mmap(NULL, 2 * page, RW, MAP_PRIVATE, fd, 0));
    unsigned char *p = mmap(NULL, 2 * page, PROT_READ, MAP_PRIVATE, fd, 0);
    CHECK(p != MAP_FAILED && p[1] == 'b');
    FAILS(mprotect(p, page, RW), ENOMEM);
    soft(RLIMIT_DATA, data + page);
    FAILS(mprotect(p, 2 * page, RW), ENOMEM);
    CHECK(!mprotect(p, page, RW));
    p[0] = 'X';
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        CHECK(limit(RLIMIT_AS).rlim_cur == address + 4 * page);
        CHECK(limit(RLIMIT_DATA).rlim_cur == data + page);
        DENIED(mmap(NULL, page, PROT_READ, ANON, -1, 0));
        CHECK(!munmap(p + page, page));
        DENIED(mmap(NULL, page, RW, ANON, -1, 0));
        CHECK(!mprotect(p, page, PROT_READ));
        CHECK(mmap(NULL, page, RW, ANON, -1, 0) != MAP_FAILED);
        s[1] = 'Y';
        CHECK(p[0] == 'X' && p[1] == 'b');
        _exit(0);
    }
    reaped(child, 0);
    CHECK(s[1] == 'Y' && p[0] == 'X' && p[1] == 'b');
    DENIED(mmap(NULL, page, PROT_READ, ANON, -1, 0));
    CHECK(!msync((void *)s, page, MS_SYNC));
    CHECK(!munmap(p, 2 * page));
    CHECK(!munmap((void *)s, 4 * page));
    soft(RLIMIT_AS, RLIM_INFINITY);
    soft(RLIMIT_DATA, RLIM_INFINITY);
    CHECK(measure(RLIMIT_AS) == address && measure(RLIMIT_DATA) == data);
    char buf[2];
    CHECK(pread(fd, buf, 2, 0) == 2 && !memcmp(buf, "aY", 2));
    CHECK(!close(fd) && !unlink(path));
    puts("musl file mapping limits passed");
    return 0;
}

// Contend for the same remaining pages using different system calls.
// All workers stay alive until the coordinator has checked the totals.
enum { workers = 6, rounds = 6 };
static pthread_barrier_t gate;
static char *reserved;
static uintptr_t initial_break;
static void *result[workers];

static void step(void) {
    int rc = pthread_barrier_wait(&gate);
    CHECK(!rc || rc == PTHREAD_BARRIER_SERIAL_THREAD);
}

static void *compete(void *arg) {
    size_t i = (uintptr_t)arg;
    for (int round = 0; round < rounds; ++round) {
        int data = round & 1;
        step();
        if (data && !i) {
            uintptr_t end = syscall(SYS_brk, initial_break + page);
            CHECK(end == initial_break || end == initial_break + page);
            result[i] = end == initial_break ? NULL : (void *)initial_break;
        } else if (data && i < 4) {
            char *target = reserved + i * page;
            int rc = mprotect(target, page, RW);
            CHECK(rc == 0 || (rc == -1 && errno == ENOMEM));
            result[i] = rc == 0 ? target : NULL;
        } else {
            void *p = mmap(NULL, page, RW, ANON, -1, 0);
            CHECK(p != MAP_FAILED || errno == ENOMEM);
            result[i] = p == MAP_FAILED ? NULL : p;
        }
        if (result[i]) *(volatile unsigned char *)result[i] = 90 + i;
        step();
        step();
    }
    return NULL;
}

int test_vm_race(void) {
    reserved = mmap(NULL, workers * page, PROT_NONE, ANON, -1, 0);
    CHECK(reserved != MAP_FAILED);
    initial_break = syscall(SYS_brk, 0);
    CHECK(initial_break && initial_break % page == 0);
    pthread_t threads[workers];
    CHECK(!pthread_barrier_init(&gate, NULL, workers + 1));
    for (size_t i = 0; i < workers; ++i)
        CHECK(!pthread_create(&threads[i], NULL, compete, (void *)i));
    rlim_t address = measure(RLIMIT_AS), data = measure(RLIMIT_DATA);
    for (int round = 0; round < rounds; ++round) {
        int private_limit = round & 1;
        int resource = private_limit ? RLIMIT_DATA : RLIMIT_AS;
        int wanted = 1 + round % (workers - 1);
        soft(resource, (private_limit ? data : address) + wanted * page);
        step();
        step();
        int winners = 0;
        for (size_t i = 0; i < workers; ++i) {
            if (!result[i]) continue;
            ++winners;
            CHECK(*(volatile unsigned char *)result[i] == 90 + i);
        }
        CHECK(winners == wanted);
        DENIED(mmap(NULL, page, RW, ANON, -1, 0));
        soft(resource, RLIM_INFINITY);
        for (size_t i = 0; i < workers; ++i) {
            if (!result[i]) continue;
            if (private_limit && !i) {
                CHECK(syscall(SYS_brk, initial_break) == (long)initial_break);
            } else if (private_limit && i < 4) {
                CHECK(!mprotect(result[i], page, PROT_NONE));
            } else CHECK(!munmap(result[i], page));
        }
        CHECK(measure(RLIMIT_AS) == address && measure(RLIMIT_DATA) == data);
        step();
    }
    for (int i = 0; i < workers; ++i) CHECK(!pthread_join(threads[i], NULL));
    CHECK(!pthread_barrier_destroy(&gate));
    CHECK(!munmap(reserved, workers * page));
    puts("musl concurrent mapping limits passed");
    return 0;
}

// Touch the whole frame in a separate call so only the replacement image
// needs this much stack. A guard violation must stay local to the child.
__attribute__((noinline)) static int fill_stack(void) {
    volatile unsigned char frame[96 * 1024];
    for (size_t i = 0; i < sizeof frame; i += page) frame[i] = (unsigned char)(i / page);
    for (size_t i = 0; i < sizeof frame; i += page) CHECK(frame[i] == i / page);
    return 46;
}

int test_vm_stack(void) {
    CHECK(limit(RLIMIT_AS).rlim_cur == 16u * 1024 * 1024);
    CHECK(limit(RLIMIT_DATA).rlim_cur == 4u * 1024 * 1024);
    return fill_stack();
}

static int borrowed(void *arg) {
    char *image = arg;
    char *argv[] = { image, "--vm-stack", NULL };
    soft(RLIMIT_AS, 0);
    DENIED(mmap(NULL, page, PROT_READ, ANON, -1, 0));
    FAILS(execve(image, argv, environ), ENOMEM);
    return 47;
}

int test_vm_exec(const char *image) {
    struct rlimit stack = limit(RLIMIT_STACK);
    FAILS(setrlimit(RLIMIT_STACK, &(struct rlimit){ page, stack.rlim_max + page }), EPERM);
    int fd = open("/etc/motd", O_RDONLY | O_CLOEXEC);
    CHECK(fd >= 0);
    char *args[] = { (char *)image, "--vm-stack", NULL };
    soft(RLIMIT_AS, page);
    FAILS(execve(image, args, environ), ENOMEM);
    soft(RLIMIT_AS, RLIM_INFINITY);
    soft(RLIMIT_DATA, 0);
    FAILS(execve(image, args, environ), ENOMEM);
    soft(RLIMIT_DATA, RLIM_INFINITY);
    soft(RLIMIT_STACK, page - 1);
    FAILS(execve(image, args, environ), E2BIG);
    soft(RLIMIT_STACK, page);
    char text[240], *many[25];
    memset(text, 'a', sizeof text - 1);
    text[sizeof text - 1] = 0;
    for (int i = 0; i < 24; ++i) many[i] = text;
    many[24] = NULL;
    FAILS(execve(image, many, environ), E2BIG);
    FAILS(execve(image, args, many), E2BIG);
    soft(RLIMIT_STACK, stack.rlim_cur);
    char byte;
    CHECK(fcntl(fd, F_GETFD) == FD_CLOEXEC && read(fd, &byte, 1) == 1);
    CHECK(!close(fd));

    // The borrowed image survives a child changing its own VM ceilings.
    const size_t size = 64 * 1024;
    char *base = mmap(NULL, size, RW, ANON, -1, 0);
    CHECK(base != MAP_FAILED);
    pid_t pid = clone(borrowed, base + size, CLONE_VM | CLONE_VFORK | SIGCHLD, (void *)image);
    CHECK(pid > 0);
    reaped(pid, 47);
    CHECK(limit(RLIMIT_AS).rlim_cur == RLIM_INFINITY);
    CHECK(!munmap(base, size));

    for (int grow = 0; grow < 2; ++grow) {
        pid = fork();
        CHECK(pid >= 0);
        if (!pid) {
            soft(RLIMIT_AS, 16u * 1024 * 1024);
            soft(RLIMIT_DATA, 4u * 1024 * 1024);
            soft(RLIMIT_STACK, grow ? 192 * 1024 + 17 : 48 * 1024);
            execve(image, args, environ);
            _exit(127);
        }
        if (grow) reaped(pid, 46);
        else {
            int status;
            CHECK(waitpid(pid, &status, 0) == pid);
            CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGSEGV);
        }
    }
    CHECK(limit(RLIMIT_STACK).rlim_cur == stack.rlim_cur);
    puts("musl image limits passed");
    return 0;
}
