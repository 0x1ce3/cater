/* Linux process creation checks. Only exec and _exit run on a borrowed
 * vfork stack. Explicit clone callbacks use separate writable stacks. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "launch line %d failed (%s), pid=%d errno=%d\n", \
                __LINE__, #expr, getpid(), errno); \
        _exit(1); \
    } \
} while (0)
#define FAILS(expr, error) CHECK((expr) == -1 && errno == (error))

enum { flags = CLONE_VM | CLONE_VFORK | SIGCHLD, stack_size = 64 * 1024 };

static void exited(pid_t pid, int code) {
    int status = 0;
    struct rusage r;
    CHECK(wait4(pid, &status, 0, &r) == pid);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == code && r.ru_maxrss > 0);
}

static char *stack(void) {
    char *base = mmap(NULL, stack_size, PROT_READ | PROT_WRITE,
                      MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK(base != MAP_FAILED);
    return base;
}

static void receive(int fd) {
    struct pollfd p = { .fd = fd, .events = POLLIN };
    int n;
    do n = poll(&p, 1, 5000); while (n < 0 && errno == EINTR);
    char c;
    CHECK(n == 1 && read(fd, &c, 1) == 1 && c == 'g');
}

struct launch {
    int ready[2], release[2];
    atomic_int changed;
    pid_t parent;
    volatile char *page, *shared, *alias;
    int file;
};

static int worker(void *data) {
    struct launch *s = data;
    CHECK(getpid() != s->parent && getppid() == s->parent);
    CHECK(!close(s->ready[0]) && !close(s->release[1]));
    CHECK(!chdir("/bin"));
    CHECK(write(s->ready[1], "g", 1) == 1);
    receive(s->release[0]);
    char *argv[] = { "absent", NULL };
    FAILS(execve("/absent", argv, environ), ENOENT);
    s->page = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK(s->page != MAP_FAILED);
    *s->page = 42;
    s->alias = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, s->file, 0);
    CHECK(s->alias != MAP_FAILED && *s->alias == 'a');
    CHECK(!close(s->file));
    *s->alias = 'b';
    CHECK(*s->shared == 'b');
    atomic_store(&s->changed, 1);
    return 34;
}

static void *release_child(void *data) {
    struct launch *s = data;
    receive(s->ready[0]);
    CHECK(atomic_load(&s->changed) == 0);
    CHECK(write(s->release[1], "g", 1) == 1);
    return NULL;
}

static void borrowed_memory(void) {
    char *base = stack();
    char original[256], after[256];
    CHECK(getcwd(original, sizeof original));
    struct launch s = { .parent = getpid() };
    char name[] = "/data/launch-XXXXXX";
    s.file = mkstemp(name);
    CHECK(s.file >= 0 && !ftruncate(s.file, 4096));
    s.shared = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, s.file, 0);
    CHECK(s.shared != MAP_FAILED);
    *s.shared = 'a';
    CHECK(!pipe(s.ready) && !pipe(s.release));
    pthread_t thread;
    CHECK(!pthread_create(&thread, NULL, release_child, &s));
    pid_t pid = clone(worker, base + stack_size, flags, &s, NULL, NULL, NULL);
    // The creating thread cannot return until the callback exits. Its
    // sibling must remain runnable to complete the pipe handshake.
    CHECK(pid > 0 && atomic_load(&s.changed) == 1 && *s.page == 42);
    CHECK(!pthread_join(thread, NULL));
    CHECK(getcwd(after, sizeof after) && !strcmp(original, after));
    CHECK(!close(s.ready[0]) && !close(s.ready[1]) && !close(s.release[0]) && !close(s.release[1]));
    CHECK(!munmap((void *)s.page, 4096) && !munmap(base, stack_size));
    exited(pid, 34);
    CHECK(*s.shared == 'b' && *s.alias == 'b');
    *s.shared = 'c';
    CHECK(!msync((void *)s.alias, 4096, MS_SYNC));
    CHECK(!munmap((void *)s.shared, 4096) && !munmap((void *)s.alias, 4096));
    CHECK(!close(s.file));
    int fd = open(name, O_RDONLY);
    char stored;
    CHECK(fd >= 0 && read(fd, &stored, 1) == 1 && stored == 'c');
    CHECK(!close(fd) && !unlink(name));
}

int test_vfork(void) {
    FAILS(syscall(SYS_clone, flags, 3, 0, 0, 0), EINVAL);
    FAILS(syscall(SYS_clone, flags | CLONE_FILES, 0, 0, 0, 0), EINVAL);
    char *argv[] = { "busybox", "true", NULL };
    pid_t pid = vfork();
    if (!pid) {
        execve("/bin/busybox", argv, environ);
        _exit(127);
    }
    CHECK(pid > 0);
    exited(pid, 0);
    pid = vfork();
    if (!pid) _exit(18);
    CHECK(pid > 0);
    exited(pid, 18);
    borrowed_memory();
    CHECK(signal(SIGCHLD, SIG_IGN) != SIG_ERR);
    pid = vfork();
    if (!pid) _exit(19);
    CHECK(pid > 0);
    FAILS(waitpid(pid, NULL, WNOHANG), ECHILD);
    puts("musl vfork passed");
    return 0;
}

static int survivor(void *data) {
    int *gate = data;
    const pid_t parent = getppid();
    CHECK(parent > 1 && !kill(parent, SIGKILL));
    receive(gate[0]);
    CHECK(getppid() == 1);
    // The original parent's kernel stack and process have been reaped.
    // The child's shared image, including this stack, must still work.
    char *p = stack();
    *p = 9;
    CHECK(!munmap(p, stack_size));
    CHECK(write(gate[3], "g", 1) == 1);
    return 41;
}

int test_vfork_orphan(void) {
    int gate[4], status;
    CHECK(!pipe(gate) && !pipe(gate + 2));
    pid_t parent = fork();
    CHECK(parent >= 0);
    if (!parent) {
        char *base = stack();
        clone(survivor, base + stack_size, flags, gate, NULL, NULL, NULL);
        _exit(99);
    }
    CHECK(waitpid(parent, &status, 0) == parent && WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL);
    CHECK(write(gate[1], "g", 1) == 1);
    receive(gate[2]);
    for (int i = 0; i < 4; ++i) CHECK(!close(gate[i]));
    puts("musl vfork orphan passed");
    return 0;
}

int spawn_child(void) {
    sigset_t mask;
    char dir[256];
    CHECK(!sigprocmask(SIG_SETMASK, NULL, &mask));
    CHECK(sigismember(&mask, SIGUSR1) && getpgid(0) == getpid());
    CHECK(getcwd(dir, sizeof dir) && !strcmp(dir, "/bin"));
    CHECK(write(1, "g", 1) == 1);
    return 28;
}

int test_spawn(const char *image) {
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    sigset_t mask;
    sigemptyset(&mask);
    sigaddset(&mask, SIGUSR1);
    CHECK(!posix_spawnattr_init(&attr));
    CHECK(!posix_spawnattr_setpgroup(&attr, 0));
    CHECK(!posix_spawnattr_setsigmask(&attr, &mask));
    CHECK(!posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK));
    int fds[2];
    CHECK(!pipe2(fds, O_CLOEXEC));
    CHECK(!posix_spawn_file_actions_init(&actions));
    CHECK(!posix_spawn_file_actions_addclose(&actions, fds[0]));
    CHECK(!posix_spawn_file_actions_adddup2(&actions, fds[1], 1));
    CHECK(!posix_spawn_file_actions_addclose(&actions, fds[1]));
    CHECK(!posix_spawn_file_actions_addchdir_np(&actions, "/bin"));
    char *argv[] = { (char *)image, "--spawn-child", NULL };
    pid_t pid;
    CHECK(!posix_spawn(&pid, image, &actions, &attr, argv, environ));
    CHECK(!close(fds[1]));
    receive(fds[0]);
    exited(pid, 28);
    char c;
    CHECK(!read(fds[0], &c, 1) && !close(fds[0]));
    CHECK(!posix_spawnattr_destroy(&attr) && !posix_spawn_file_actions_destroy(&actions));
    CHECK(posix_spawn(&pid, "/absent", NULL, NULL, argv, environ) == ENOENT);
    FAILS(waitpid(-1, NULL, WNOHANG), ECHILD);
    char *ok[] = { "busybox", "true", NULL };
    CHECK(!posix_spawnp(&pid, "busybox", NULL, NULL, ok, environ));
    exited(pid, 0);
    puts("musl spawn passed");
    return 0;
}
