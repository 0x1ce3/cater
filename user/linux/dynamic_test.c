/* Exercise the real Linux musl interpreter, startup DSO and dlopen. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <elf.h>
#include <errno.h>
#include <link.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/auxv.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "dynamic-test line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        return 1; \
    } \
} while (0)

int counter_add(int);
static _Thread_local volatile int value = 7;

static int inspect(struct dl_phdr_info *info, size_t size, void *context) {
    (void)size;
    if ((uintptr_t)info->dlpi_phdr != getauxval(AT_PHDR)) return 0;
    int entry_found = 0;
    const uintptr_t entry = getauxval(AT_ENTRY);
    for (size_t i = 0; i < info->dlpi_phnum; i++) {
        const Elf64_Phdr *ph = info->dlpi_phdr + i;
        uintptr_t address = info->dlpi_addr + ph->p_vaddr;
        if (ph->p_type == PT_LOAD && (ph->p_flags & PF_X) && entry >= address &&
            entry - address < ph->p_filesz) entry_found = 1;
        if (ph->p_type == PT_GNU_RELRO && ph->p_memsz)
            *(void **)context = (void *)address;
    }
    return entry_found;
}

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

int main(int argc, char **argv) {
    if (argc == 4 && !strcmp(argv[1], "--received-exec")) return test_received_exec(argv[2], argv[3]);
    if (argc == 2 && !strcmp(argv[1], "--local-life")) return test_local_life("/bin/dynamic-test");
    if (argc == 2 && !strcmp(argv[1], "--unix-dgram")) return test_unix_dgram();
    if (argc == 2 && !strcmp(argv[1], "--unix-life")) return test_unix_life("/bin/dynamic-test");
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
    if (argc == 2 && !strcmp(argv[1], "--threads")) return test_threads(counter_add);
    const Elf64_Ehdr *loader = (const Elf64_Ehdr *)getauxval(AT_BASE);
    const Elf64_Phdr *ph = (const Elf64_Phdr *)getauxval(AT_PHDR);
    const uintptr_t entry = getauxval(AT_ENTRY);
    CHECK(loader && !memcmp(loader->e_ident, ELFMAG, SELFMAG) && loader->e_type == ET_DYN);
    CHECK(ph && getauxval(AT_PHENT) == sizeof *ph && entry);
    CHECK(entry != (uintptr_t)loader + loader->e_entry);
    void *relro = NULL;
    CHECK(dl_iterate_phdr(inspect, &relro) == 1 && relro);
    int fds[2];
    CHECK(pipe(fds) == 0);
    CHECK(write(fds[1], relro, 1) == 1);
    CHECK(read(fds[0], relro, 1) == -1 && errno == EFAULT);
    CHECK(!close(fds[0]) && !close(fds[1]));
    CHECK(value == 7 && counter_add(1) == 11);
    value++;
    CHECK(!dlopen("/lib/missing.so", RTLD_NOW) && dlerror());
    void *handle = dlopen("libplugin.so", RTLD_NOW | RTLD_LOCAL);
    if (!handle) fprintf(stderr, "dlopen failed (%s)\n", dlerror());
    CHECK(handle);
    CHECK(!dlsym(handle, "missing_function") && dlerror());
    int (*apply)(int) = (int (*)(int))dlsym(handle, "plugin_apply");
    CHECK(apply && !dlerror());
    CHECK(apply(counter_add(3)) == 42);
    CHECK(dlclose(handle) == 0);

    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) _exit(value == 8 && counter_add(4) == 18 ? 0 : 1);
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(counter_add(1) == 15 && value == 8);
    puts("musl dynamic linking passed");
    return 0;
}
