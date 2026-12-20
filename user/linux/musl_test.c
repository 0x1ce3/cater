/* Static Linux userspace probe. Use only musl and the Linux userspace ABI. */
#define _GNU_SOURCE
#include <elf.h>
#include <errno.h>
#include <fcntl.h>
#include <fenv.h>
#include <sched.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/auxv.h>
#include <sys/mman.h>
#include <sys/random.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "musl-test line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        return 1; \
    } \
} while (0)

static _Thread_local volatile unsigned initialized = 0x31415926;
static _Thread_local volatile unsigned zeroed;
static const char image[] = "/bin/musl-test";
int test_signals(void);
int test_threads(int (*dso_add)(int));
int test_futex(void);
int test_lifecycle(void);
int test_thread_mappings(void);
int test_udp_controls(const char *gateway);
int test_unix_dgram(void);
int test_unix_life(const char *image);
int unix_client(const char *closed_fd);
int test_eventfd(void);
int test_timerfd(void);
int test_epoll(void);
int test_epoll_wait(void);
int test_pselect(void);
int test_unix(void);
int test_local(void);
int test_rights(void);
int test_local_life(const char *image);
int test_received_exec(const char *keep, const char *drop);
int after_signal_exec(void);

static int startup(void) {
    CHECK(initialized == 0x31415926 && zeroed == 0);
    CHECK(fegetround() == FE_TONEAREST);
    CHECK(getauxval(AT_PAGESZ) == 4096 && getauxval(AT_CLKTCK) == 100);
    CHECK(getuid() == 0 && geteuid() == 0 && getgid() == 0 && getegid() == 0);
    CHECK(syscall(SYS_gettid) == getpid());
    const unsigned long zero_tags[] = {AT_UID, AT_EUID, AT_GID, AT_EGID, AT_SECURE, AT_BASE, AT_FLAGS};
    for (size_t i = 0; i < sizeof zero_tags / sizeof zero_tags[0]; i++) {
        errno = 0;
        CHECK(getauxval(zero_tags[i]) == 0 && errno == 0);
    }
    const char *path = (const char *)getauxval(AT_EXECFN);
    CHECK(path && !strcmp(path, image));
    const Elf64_Phdr *ph = (const Elf64_Phdr *)getauxval(AT_PHDR);
    const size_t count = getauxval(AT_PHNUM);
    const uintptr_t entry = getauxval(AT_ENTRY);
    CHECK(ph && count && getauxval(AT_PHENT) == sizeof *ph);
    int tls = 0, executable = 0;
    for (size_t i = 0; i < count; i++) {
        if (ph[i].p_type == PT_TLS)
            tls = ph[i].p_filesz > 0 && ph[i].p_memsz > ph[i].p_filesz;
        if (ph[i].p_type != PT_LOAD || !(ph[i].p_flags & PF_X)) continue;
        if (entry >= ph[i].p_vaddr && entry - ph[i].p_vaddr < ph[i].p_filesz)
            executable = 1;
    }
    CHECK(tls && executable);
    return 0;
}

static int exercise_memory(void) {
    unsigned char *p = malloc(65539);
    CHECK(p);
    for (size_t i = 0; i < 65539; i++) p[i] = (unsigned char)(i * 13);
    CHECK(sched_yield() == 0);
    for (size_t i = 0; i < 65539; i++) CHECK(p[i] == (unsigned char)(i * 13));
    free(p);
    void *map = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK(map != MAP_FAILED && *(volatile int *)map == 0);
    CHECK(munmap(map, 4096) == 0);
    CHECK(open("/etc/no-such-file", O_RDONLY) == -1 && errno == ENOENT);
    CHECK(close(-1) == -1 && errno == EBADF);
    CHECK(syscall(0x7fff) == -1 && errno == ENOSYS);
    return 0;
}

/* A failed exec must leave this image and its close-on-exec descriptor live. */
static int rejected_images(void) {
    const char *path = "/tmp/musl-invalid";
    int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    CHECK(fd >= 0);
    struct {
        Elf64_Ehdr eh;
        Elf64_Phdr ph[2];
    } test = {
        .eh = {
            .e_ident = {ELFMAG0, ELFMAG1, ELFMAG2, ELFMAG3, ELFCLASS64, ELFDATA2LSB, EV_CURRENT},
            .e_type = ET_EXEC, .e_machine = EM_RISCV, .e_version = EV_CURRENT,
            .e_entry = 0x10000, .e_phoff = sizeof(Elf64_Ehdr), .e_ehsize = sizeof(Elf64_Ehdr),
            .e_phentsize = sizeof(Elf64_Phdr), .e_phnum = 2,
        },
        .ph = {
            {.p_type = PT_LOAD, .p_flags = PF_R | PF_X, .p_vaddr = 0x10000,
             .p_filesz = sizeof test, .p_memsz = sizeof test, .p_align = 4096},
            {.p_type = PT_INTERP},
        },
    };
    char *args[] = {"bad", NULL};
    for (int variant = 0; variant < 5; variant++) {
        if (variant == 1) {
            test.ph[1].p_type = PT_NULL;
            test.ph[0].p_flags |= PF_W;
        } else if (variant == 2) {
            test.ph[0].p_flags = PF_R;
        } else if (variant == 3) {
            test.ph[0].p_flags |= PF_X;
            test.ph[0].p_filesz--;
        } else if (variant == 4) {
            test.ph[0].p_filesz++;
            test.ph[0].p_memsz = UINT64_MAX - 0x10000;
        }
        CHECK(lseek(fd, 0, SEEK_SET) == 0);
        CHECK(write(fd, &test, sizeof test) == sizeof test);
        CHECK(execve(path, args, args + 1) == -1 && errno == ENOEXEC);
        CHECK(fcntl(fd, F_GETFD) == FD_CLOEXEC);
    }
    struct with_interp {
        Elf64_Ehdr eh;
        Elf64_Phdr ph[3];
        char name[64];
    } interp = {
        .eh = test.eh,
        .ph = {
            {.p_type = PT_LOAD, .p_flags = PF_R | PF_X, .p_vaddr = 0x10000,
             .p_filesz = sizeof interp, .p_memsz = sizeof interp, .p_align = 4096},
            {.p_type = PT_INTERP, .p_offset = offsetof(struct with_interp, name)},
        },
    };
    interp.eh.e_phnum = 3;
    const char *paths[] = {"/missing-loader", "/bin/dynamic-test", "/bin/echo",
                           "/lib/ld-musl-riscv64.so.1", "relative", "/unterminated"};
    for (size_t i = 0; i < sizeof paths / sizeof *paths; i++) {
        strcpy(interp.name, paths[i]);
        interp.ph[1].p_filesz = strlen(paths[i]) + (i != 5);
        interp.ph[2] = i == 3 ? interp.ph[1] : (Elf64_Phdr){0};
        CHECK(lseek(fd, 0, SEEK_SET) == 0);
        CHECK(write(fd, &interp, sizeof interp) == sizeof interp);
        CHECK(execve(path, args, args + 1) == -1 && errno == (i == 0 ? ENOENT : ENOEXEC));
        CHECK(fcntl(fd, F_GETFD) == FD_CLOEXEC);
    }
    CHECK(close(fd) == 0 && unlink(path) == 0);
    return 0;
}

static int blocked(void) {
    sigset_t observed;
    if (sigprocmask(SIG_SETMASK, NULL, &observed) != 0) return 0;
    return sigismember(&observed, SIGUSR1) == 1;
}

static int entropy(int after_exec) {
    unsigned char block[16], bytes[256];
    errno = 0;
    const unsigned char *random = (const unsigned char *)getauxval(AT_RANDOM);
    if (!random) {
        CHECK(!after_exec && errno == ENOENT);
        CHECK(getrandom(bytes, sizeof bytes, 0) == -1 && errno == ENODEV);
        CHECK(open("/dev/urandom", O_RDONLY) == -1 && errno == ENOENT);
        puts("musl entropy unavailable");
        return 0;
    }
    CHECK((uintptr_t)random % 16 == 0);
    if (after_exec) {
        CHECK(read(STDIN_FILENO, block, sizeof block) == sizeof block);
        CHECK(memcmp(random, block, sizeof block) != 0);
        return 0;
    }
    memcpy(block, random, sizeof block);
    CHECK(getrandom(bytes, sizeof bytes, 0) == sizeof bytes);
    CHECK(memcmp(bytes, block, sizeof block) != 0);
    int fds[2];
    CHECK(pipe(fds) == 0);
    CHECK(write(fds[1], block, sizeof block) == sizeof block);
    CHECK(close(fds[1]) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        CHECK(!memcmp((void *)getauxval(AT_RANDOM), block, sizeof block));
        CHECK(dup2(fds[0], STDIN_FILENO) == STDIN_FILENO);
        if (fds[0] != STDIN_FILENO) CHECK(close(fds[0]) == 0);
        execl(image, image, "--entropy-exec", (char *)NULL);
        _exit(127);
    }
    CHECK(close(fds[0]) == 0);
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(!memcmp(random, block, sizeof block));
    puts("musl entropy passed");
    return 0;
}

int main(int argc, char **argv) {
    CHECK(startup() == 0);
    if (argc == 2 && !strcmp(argv[1], "--thread-exec")) return 51;
    if (argc == 2 && !strcmp(argv[1], "--entropy")) return entropy(0);
    if (argc == 2 && !strcmp(argv[1], "--entropy-exec")) return entropy(1);
    if (argc == 4 && !strcmp(argv[1], "--received-exec")) return test_received_exec(argv[2], argv[3]);
    if (argc == 2 && !strcmp(argv[1], "--local-life")) return test_local_life("/bin/musl-test");
    if (argc == 2 && !strcmp(argv[1], "--unix-dgram")) return test_unix_dgram();
    if (argc == 2 && !strcmp(argv[1], "--unix-life")) return test_unix_life("/bin/musl-test");
    if (argc == 3 && !strcmp(argv[1], "--unix-client")) return unix_client(argv[2]);
    if (argc == 2 && !strcmp(argv[1], "--eventfd")) return test_eventfd();
    if (argc == 2 && !strcmp(argv[1], "--timerfd")) return test_timerfd();
    if (argc == 2 && !strcmp(argv[1], "--epoll")) return test_epoll();
    if (argc == 2 && !strcmp(argv[1], "--epoll-wait")) return test_epoll_wait();
    if (argc == 2 && !strcmp(argv[1], "--pselect")) return test_pselect();
    if (argc == 2 && !strcmp(argv[1], "--unix")) return test_unix();
    if (argc == 2 && !strcmp(argv[1], "--local")) return test_local();
    if (argc == 2 && !strcmp(argv[1], "--rights")) return test_rights();
    if (argc == 3 && !strcmp(argv[1], "--udp")) return test_udp_controls(argv[2]);
    if (argc == 2 && !strcmp(argv[1], "--thread-mappings")) return test_thread_mappings();
    if (argc == 2 && !strcmp(argv[1], "--lifecycle")) return test_lifecycle();
    if (argc == 2 && !strcmp(argv[1], "--futex")) return test_futex();
    if (argc == 2 && !strcmp(argv[1], "--threads")) return test_threads(NULL);
    if (argc == 2 && !strcmp(argv[1], "--signals")) return test_signals();
    if (argc == 2 && !strcmp(argv[1], "--signal-exec")) return after_signal_exec();
    if (argc == 2 && !strcmp(argv[1], "--after-exec")) {
        CHECK(!strcmp(argv[0], "renamed") && blocked() && umask(0) == 0077);
        CHECK(getenv("MUSL_CHILD") && !strcmp(getenv("MUSL_CHILD"), "yes"));
        CHECK(!getenv("PATH"));
        return 23;
    }
    CHECK(argc == 1 || (argc == 3 && !strcmp(argv[1], "two words") && !argv[2][0]));
    CHECK(!argv[argc] && getenv("PATH") && !strcmp(getenv("PATH"), "/bin"));
    CHECK(exercise_memory() == 0);
    if (argc == 3) CHECK(rejected_images() == 0);

    sigset_t block;
    sigemptyset(&block);
    sigaddset(&block, SIGUSR1);
    CHECK(sigprocmask(SIG_BLOCK, &block, NULL) == 0 && blocked());
    CHECK(umask(0077) == 0022);
    initialized = 42;
    zeroed = 77;
    CHECK(fesetround(FE_DOWNWARD) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(initialized == 42 && zeroed == 77 && blocked());
        CHECK(fegetround() == FE_DOWNWARD);
        initialized = 99;
        CHECK(fesetround(FE_UPWARD) == 0);
        for (int i = 0; i < 16; i++) CHECK(sched_yield() == 0 && fegetround() == FE_UPWARD);
        CHECK(initialized == 99);
        char *args[] = {"renamed", "--after-exec", NULL};
        char *env[] = {"MUSL_CHILD=yes", NULL};
        execve(image, args, env);
        return 2;
    }
    for (int i = 0; i < 16; i++) CHECK(sched_yield() == 0 && fegetround() == FE_DOWNWARD);
    int status;
    CHECK(waitpid(child, &status, 0) == child);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 23);
    CHECK(initialized == 42 && zeroed == 77 && fegetround() == FE_DOWNWARD);
    puts("musl-test passed");
    return 0;
}
