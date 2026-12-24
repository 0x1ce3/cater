/* Static Linux userspace probe. Use only musl and the Linux userspace ABI. */
#define _GNU_SOURCE
#if defined(__x86_64__)
#include <asm/prctl.h>
#endif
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
#include "probes.h"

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
int after_signal_exec(void);

static int startup(const char *execfn) {
    CHECK(initialized == 0x31415926 && zeroed == 0);
#if defined(__x86_64__)
    /* Failed operations must leave the live musl TLS base intact. */
    uintptr_t fs, observed;
    CHECK(syscall(SYS_arch_prctl, ARCH_GET_FS, &fs) == 0 && fs != 0);
    CHECK(syscall(SYS_arch_prctl, ARCH_SET_FS, fs) == 0);
    CHECK(syscall(SYS_arch_prctl, ARCH_SET_FS, UINTPTR_MAX) == -1 && errno == EPERM);
    CHECK(syscall(SYS_arch_prctl, ARCH_GET_FS, NULL) == -1 && errno == EFAULT);
    CHECK(syscall(SYS_arch_prctl, -1, 0) == -1 && errno == EINVAL);
    CHECK(syscall(SYS_arch_prctl, ARCH_GET_FS, &observed) == 0 && observed == fs);
    CHECK(initialized == 0x31415926 && zeroed == 0);
#endif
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
    CHECK(path && !strcmp(path, execfn));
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

#if defined(__x86_64__)
#define GUEST_MACHINE EM_X86_64
#define GUEST_INTERP "/lib/ld-musl-x86_64.so.1"
#elif defined(__aarch64__)
#define GUEST_MACHINE EM_AARCH64
#define GUEST_INTERP "/lib/ld-musl-aarch64.so.1"
#elif defined(__riscv)
#define GUEST_MACHINE EM_RISCV
#define GUEST_INTERP "/lib/ld-musl-riscv64.so.1"
#endif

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
            .e_type = ET_EXEC, .e_machine = GUEST_MACHINE, .e_version = EV_CURRENT,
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
    CHECK(execve(path, args, args + 1) == -1 && errno == EACCES);
    CHECK(fchmod(fd, 0700) == 0);
    for (int variant = 0; variant < 6; variant++) {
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
        } else if (variant == 5) {
            /* Restore a valid load segment so only the machine differs. */
            test.ph[0].p_memsz = sizeof test;
            test.eh.e_machine = GUEST_MACHINE == EM_X86_64 ? EM_AARCH64 : EM_X86_64;
        }
        CHECK(lseek(fd, 0, SEEK_SET) == 0);
        CHECK(write(fd, &test, sizeof test) == sizeof test);
        CHECK(execve(path, args, args + 1) == -1 && errno == ENOEXEC);
        CHECK(fcntl(fd, F_GETFD) == FD_CLOEXEC);
    }
    test.eh.e_machine = GUEST_MACHINE;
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
                           GUEST_INTERP, "relative", "/unterminated"};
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
    const char *execfn = argc == 16 && !strcmp(argv[1], "--proc-exec") ? "/proc/self/exe" : image;
    CHECK(startup(execfn) == 0);
    if (argc == 2 && !strcmp(argv[1], "--thread-exec")) return 51;
    if (argc == 2 && !strcmp(argv[1], "--entropy")) return entropy(0);
    if (argc == 2 && !strcmp(argv[1], "--entropy-exec")) return entropy(1);
    const int result = run_probe(argc, argv, image, NULL);
    if (result >= 0) return result;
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
