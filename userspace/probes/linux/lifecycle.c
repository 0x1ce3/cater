/* Exercise thread group lifetime through Linux interfaces alone. */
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
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "lifecycle line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        _exit(1); \
    } \
} while (0)

static atomic_int stage;
static volatile unsigned char *page;
static int pipefd[2], reply[2];

static void await(int state) {
    while (atomic_load(&stage) < state) CHECK(!sched_yield());
}

static void *fork_worker(void *arg) {
    int fd = *(int *)arg;
    CHECK(getpid() != syscall(SYS_gettid));
    CHECK(!close(fd));
    page[0] = 23;
    atomic_store(&stage, 1);
    await(2);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        CHECK(getpid() == syscall(SYS_gettid));
        CHECK(page[0] == 23 && page[1] == 42);
        CHECK(write(pipefd[1], "F", 1) == 1);
        char c;
        CHECK(read(reply[0], &c, 1) == 1 && c == 'G');
        CHECK(page[0] == 23 && page[1] == 42);
        page[0] = 90;
        _exit(33);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 33);
    CHECK(page[0] == 24 && page[1] == 42);
    return arg;
}

static void fork_from_thread(void) {
    pthread_t thread;
    int fd = open("/etc/motd", O_RDONLY);
    CHECK(fd >= 0 && !pipe(pipefd) && !pipe(reply));
    page = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_ANONYMOUS | MAP_PRIVATE, -1, 0);
    CHECK(page != MAP_FAILED);
    CHECK(!pthread_create(&thread, NULL, fork_worker, &fd));
    await(1);
    CHECK(close(fd) == -1 && errno == EBADF && page[0] == 23);
    page[1] = 42;
    atomic_store(&stage, 2);
    char c;
    CHECK(read(pipefd[0], &c, 1) == 1 && c == 'F');
    page[0] = 24;
    CHECK(write(reply[1], "G", 1) == 1);
    void *out;
    CHECK(!pthread_join(thread, &out) && out == &fd);
    CHECK(!close(pipefd[0]) && !close(pipefd[1]));
    CHECK(!close(reply[0]) && !close(reply[1]));
    CHECK(!munmap((void *)page, 4096));
}

enum action { EXIT_GROUP, EXIT_LEADER, EXEC_WORKER, FATAL_SIGNAL, PROTECTION, REPLACEMENT };
static void *leaving(void *arg) {
    enum action mode = (uintptr_t)arg;
    CHECK(getpid() != syscall(SYS_gettid));
    if (mode == PROTECTION || mode == REPLACEMENT) page[0] = 45;
    atomic_store(&stage, 1);
    await(2);
    switch (mode) {
    case EXIT_GROUP:
        syscall(SYS_exit_group, 47);
        break;
    case EXIT_LEADER:
        while (syscall(SYS_tkill, getpid(), 0) == 0) sched_yield();
        CHECK(errno == ESRCH && getpid() != syscall(SYS_gettid));
        syscall(SYS_exit, 48);
        break;
    case EXEC_WORKER: {
        char *argv[] = { "musl-test", "--thread-exec", NULL };
        char *envp[] = { "PATH=/bin", NULL };
        CHECK(execve("/bin/missing", argv, envp) == -1 && errno == ENOENT);
        CHECK(syscall(SYS_tkill, getpid(), 0) == 0);
        execve("/bin/musl-test", argv, envp);
        break;
    }
    case FATAL_SIGNAL:
        CHECK(!syscall(SYS_tgkill, getpid(), syscall(SYS_gettid), SIGTERM));
        break;
    case PROTECTION:
        page[0] = 99;
        break;
    case REPLACEMENT:
        CHECK(page[0] == 67);
        page[1] = 78;
        return arg;
    }
    _exit(96);
}

static void action_child(enum action mode) {
    pthread_t thread;
    atomic_store(&stage, 0);
    CHECK(!pipe(pipefd));
    if (mode == PROTECTION || mode == REPLACEMENT) {
        page = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_ANONYMOUS | MAP_PRIVATE, -1, 0);
        CHECK(page != MAP_FAILED);
    }
    CHECK(!pthread_create(&thread, NULL, leaving, (void *)(uintptr_t)mode));
    await(1);
    if (mode == PROTECTION) {
        CHECK(page[0] == 45);
        CHECK(!mprotect((void *)page, 4096, PROT_READ));
    }
    if (mode == REPLACEMENT) {
        CHECK(page[0] == 45);
        void *new_page = mmap((void *)page, 4096, PROT_READ | PROT_WRITE,
                              MAP_ANONYMOUS | MAP_PRIVATE | MAP_FIXED, -1, 0);
        CHECK(new_page == page && page[0] == 0);
        page[0] = 67;
    }
    atomic_store(&stage, 2);
    if (mode == EXIT_LEADER) syscall(SYS_exit, 11);
    if (mode == REPLACEMENT) {
        CHECK(!pthread_join(thread, NULL) && page[1] == 78);
        _exit(49);
    }
    char c;
    read(pipefd[0], &c, 1);
    _exit(97);
}

static void check_action(enum action mode, int expected) {
    const pid_t child = fork();
    CHECK(child >= 0);
    if (!child) action_child(mode);
    int status;
    CHECK(waitpid(child, &status, 0) == child);
    if (expected < 0) {
        CHECK(WIFSIGNALED(status) && WTERMSIG(status) == -expected);
    } else {
        CHECK(WIFEXITED(status) && WEXITSTATUS(status) == expected);
    }
    CHECK(waitpid(child, &status, WNOHANG) == -1 && errno == ECHILD);
}

enum { peers = 4, pages = 12, page_size = 4096 };
static pthread_barrier_t mapped_start;
static int data_fd;

static void *mapping_worker(void *arg) {
    const unsigned index = (uintptr_t)arg;
    const int rc = pthread_barrier_wait(&mapped_start);
    CHECK(!rc || rc == PTHREAD_BARRIER_SERIAL_THREAD);
    for (unsigned i = 0; i < pages; i++) {
        const size_t offset = i * page_size;
        /* Race first faults on one VMA, each worker writing a separate byte. */
        CHECK(page[offset + index] == 0);
        page[offset + index] = (unsigned char)(1 + i * peers + index);
        unsigned char *alias = mmap(NULL, page_size, PROT_READ, MAP_SHARED, data_fd, offset);
        CHECK(alias != MAP_FAILED && alias[index] == page[offset + index]);
        CHECK(!munmap(alias, page_size));
    }
    return NULL;
}

int test_thread_mappings(void) {
    char name[] = "/data/cater-map-XXXXXX";
    data_fd = mkstemp(name);
    CHECK(data_fd >= 0 && !ftruncate(data_fd, pages * page_size));
    page = mmap(NULL, pages * page_size, PROT_READ | PROT_WRITE, MAP_SHARED, data_fd, 0);
    CHECK(page != MAP_FAILED);
    CHECK(!pthread_barrier_init(&mapped_start, NULL, peers));
    pthread_t threads[peers];
    for (unsigned i = 0; i < peers; i++)
        CHECK(!pthread_create(&threads[i], NULL, mapping_worker, (void *)(uintptr_t)i));
    for (unsigned i = 0; i < peers; i++) CHECK(!pthread_join(threads[i], NULL));
    CHECK(!pthread_barrier_destroy(&mapped_start));
    CHECK(!msync((void *)page, pages * page_size, MS_SYNC));
    CHECK(!munmap((void *)page, pages * page_size));
    CHECK(!close(data_fd));
    data_fd = open(name, O_RDONLY);
    CHECK(data_fd >= 0);
    for (unsigned i = 0; i < pages; i++) {
        unsigned char bytes[peers];
        CHECK(pread(data_fd, bytes, sizeof bytes, i * page_size) == peers);
        for (unsigned j = 0; j < peers; j++) CHECK(bytes[j] == 1 + i * peers + j);
    }
    CHECK(!close(data_fd) && !unlink(name));
    puts("musl concurrent mappings passed");
    return 0;
}

int test_lifecycle(void) {
    fork_from_thread();
    check_action(EXIT_GROUP, 47);
    check_action(EXIT_LEADER, 48);
    check_action(EXEC_WORKER, 51);
    check_action(FATAL_SIGNAL, -SIGTERM);
    check_action(PROTECTION, -SIGSEGV);
    check_action(REPLACEMENT, 49);
    puts("musl lifecycle passed");
    return 0;
}
