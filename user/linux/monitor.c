/* Linux system monitoring acceptance for both musl builds. Each probe
 * owns its mappings and workers. All timing comparisons use monotonic time. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/sysinfo.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "monitor line %d failed (%s), pid=%d errno=%d\n", \
                __LINE__, #expr, getpid(), errno); \
        _exit(1); \
    } \
} while (0)

enum { cores = 4, page = 4096, capacity = 4096 };
typedef unsigned long count_t;

static unsigned contents(int fd, char *buf) {
    size_t total = 0;
    for (;;) {
        /* Split rows even when the entire file fits in one read. */
        ssize_t n = read(fd, buf + total, 23);
        if (n < 0 && errno == EINTR) continue;
        CHECK(n >= 0);
        if (!n) break;
        total += n;
        CHECK(total + 23 < capacity);
    }
    buf[total] = 0;
    CHECK(total && buf[total - 1] == '\n');
    return total;
}

static void load(const char *path, char *buf) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    CHECK(fd >= 0);
    contents(fd, buf);
    CHECK(!close(fd));
}

static count_t value(const char *buf, const char *key) {
    const char *s = strstr(buf, key);
    CHECK(s && (s == buf || s[-1] == '\n'));
    s += strlen(key);
    char *end;
    count_t result = strtoul(s, &end, 10);
    CHECK(s != end && (*end == '\n' || !strncmp(end, " kB\n", 4)));
    return result;
}

struct counters {
    count_t user, nice, system, idle;
};

struct sample {
    struct counters all, cpu[cores];
    count_t switches, intr, created;
};

static void cpu(const char *line, struct counters *out) {
    count_t rest[6];
    CHECK(sscanf(line, "%*s %lu %lu %lu %lu %lu %lu %lu %lu %lu %lu",
                 &out->user, &out->nice, &out->system, &out->idle, &rest[0],
                 &rest[1], &rest[2], &rest[3], &rest[4], &rest[5]) == 10);
    for (int i = 0; i < 6; ++i) CHECK(!rest[i]);
}

static void sample(struct sample *out) {
    char buf[capacity];
    load("/proc/stat", buf);
    CHECK(!strncmp(buf, "cpu ", 4));
    cpu(buf, &out->all);
    struct counters sum = {0};
    for (int i = 0; i < cores; ++i) {
        char key[32];
        snprintf(key, sizeof key, "\ncpu%d ", i);
        const char *row = strstr(buf, key);
        CHECK(row);
        struct counters *at = &out->cpu[i];
        cpu(row + 1, at);
        sum.user += at->user;
        sum.nice += at->nice;
        sum.system += at->system;
        sum.idle += at->idle;
    }
    /* The aggregate is rounded once, each CPU is rounded separately. */
    CHECK(out->all.user - sum.user < cores && out->all.nice - sum.nice < cores);
    CHECK(out->all.system - sum.system < cores && out->all.idle - sum.idle < cores);
    out->switches = value(buf, "ctxt ");
    out->intr = value(buf, "intr ");
    out->created = value(buf, "processes ");
    CHECK(value(buf, "procs_running ") && !value(buf, "procs_blocked "));
}

static count_t hundredths(const char **cursor) {
    const char *s = *cursor;
    char *end;
    count_t whole = strtoul(s, &end, 10);
    CHECK(s != end && *end == '.');
    s = end + 1;
    count_t part = strtoul(s, &end, 10);
    CHECK(end == s + 2 && (*end == ' ' || *end == '\n'));
    *cursor = end + 1;
    return whole * 100 + part;
}

static void loadavg(int positive) {
    char buf[capacity];
    struct sysinfo before, after;
    CHECK(!sysinfo(&before));
    load("/proc/loadavg", buf);
    CHECK(!sysinfo(&after));
    const char *s = buf;
    for (int i = 0; i < 3; ++i) {
        count_t hundred = hundredths(&s);
        count_t a = (before.loads[i] * 100 + 32768) / 65536;
        count_t b = (after.loads[i] * 100 + 32768) / 65536;
        CHECK((a <= hundred && hundred <= b) || (b <= hundred && hundred <= a) ||
              (hundred <= a + 1 && hundred + 1 >= a));
        if (positive) CHECK(after.loads[i] > 0);
    }
    unsigned running, total, last;
    CHECK(sscanf(s, "%u/%u %u", &running, &total, &last) == 3);
    CHECK(running && running <= total && total > 0 && last >= (unsigned)getpid());
}

int test_system_info(void) {
    alarm(15);
    char buf[capacity], again[capacity];
    struct sample a, b;
    sample(&a);
    int fd = open("/proc/uptime", O_RDONLY);
    CHECK(fd >= 0);
    unsigned len = contents(fd, buf);
    const char *s = buf;
    count_t up = hundredths(&s);
    count_t idle = hundredths(&s);
    CHECK(!*s && idle <= up * cores + cores && idle >= a.all.idle);
    CHECK(!usleep(30000));
    CHECK(lseek(fd, 0, SEEK_SET) == 0);
    CHECK(contents(fd, again) == len && !strcmp(again, buf) && !close(fd));
    load("/proc/uptime", buf);
    s = buf;
    CHECK(hundredths(&s) > up);
    sample(&b);
    CHECK(b.all.idle >= idle && b.intr > a.intr && b.switches > a.switches);
    load("/proc/cpuinfo", buf);
    for (int i = 0; i < cores; ++i) {
        char key[32];
        snprintf(key, sizeof key, "processor\t: %d\n", i);
        CHECK(strstr(buf, key));
    }
    CHECK(strstr(buf, "hardware id\t: ") && strstr(buf, "timebase\t: "));
    load("/proc/interrupts", buf);
    CHECK(strstr(buf, "CPU3") && strstr(buf, "TIMER:") && strstr(buf, "IPI:") && strstr(buf, "EXT:"));
    struct utsname uts;
    CHECK(!uname(&uts));
    load("/proc/version", buf);
    CHECK(strstr(buf, uts.sysname) && strstr(buf, uts.release) && strstr(buf, uts.machine));
    CHECK(open("/proc/stat", O_WRONLY) < 0 && errno == EROFS);
    loadavg(0);
    alarm(0);
    puts("musl uptime, loads, interrupts and CPU records passed");
    return 0;
}

struct work {
    int id;
    atomic_int *stop;
    pthread_barrier_t *gate;
    count_t iterations;
};

static void synchronize(pthread_barrier_t *gate) {
    int rc = pthread_barrier_wait(gate);
    CHECK(!rc || rc == PTHREAD_BARRIER_SERIAL_THREAD);
}

static void *burn(void *arg) {
    struct work *w = arg;
    cpu_set_t cpus;
    CPU_ZERO(&cpus);
    CPU_SET(w->id, &cpus);
    CHECK(!sched_setaffinity(0, sizeof cpus, &cpus));
    if (w->id & 1) CHECK(!setpriority(PRIO_PROCESS, 0, 5));
    synchronize(w->gate);
    count_t n = 0;
    while (!atomic_load_explicit(w->stop, memory_order_relaxed)) ++n;
    w->iterations = n;
    return w;
}

int test_system_cpu(void) {
    alarm(20);
    struct work workers[cores];
    pthread_t threads[cores];
    pthread_barrier_t gate;
    atomic_int stop = 0;
    struct sample before, running, after;
    struct sysinfo base, during;
    CHECK(!pthread_barrier_init(&gate, NULL, cores + 1));
    CHECK(!sysinfo(&base));
    sample(&before);
    for (int i = 0; i < cores; ++i) {
        workers[i] = (struct work){.id = i, .gate = &gate, .stop = &stop};
        CHECK(!pthread_create(&threads[i], NULL, burn, &workers[i]));
    }
    synchronize(&gate);
    /* Cross at least one load update regardless of the boot-time phase. */
    struct timespec duration = {.tv_sec = 1, .tv_nsec = 250000000};
    CHECK(!nanosleep(&duration, NULL));
    sample(&running);
    CHECK(running.created >= before.created + cores);
    CHECK(!sysinfo(&during) && during.procs >= base.procs + cores);
    loadavg(1);
    atomic_store(&stop, 1);
    for (int i = 0; i < cores; ++i) {
        void *result;
        CHECK(!pthread_join(threads[i], &result));
        CHECK(result == &workers[i] && workers[i].iterations);
        const struct counters *a = &before.cpu[i], *b = &running.cpu[i];
        if (i & 1) CHECK(b->nice >= a->nice + 5);
        else CHECK(b->user >= a->user + 5);
    }
    CHECK(!pthread_barrier_destroy(&gate));
    CHECK(!usleep(50000));
    sample(&after);
    CHECK(after.all.nice >= running.all.nice && after.all.user >= running.all.user);
    CHECK(after.switches > running.switches && after.all.idle > running.all.idle);
    alarm(0);
    puts("musl four-core work, priority buckets and load averages passed");
    return 0;
}

static count_t cache_kib(void) {
    char buf[capacity];
    load("/proc/meminfo", buf);
    CHECK(value(buf, "MemFree:") == value(buf, "MemAvailable:"));
    CHECK(value(buf, "Slab:") == value(buf, "SUnreclaim:") && value(buf, "Slab:") > 0);
    CHECK(!value(buf, "SwapTotal:") && !value(buf, "SwapFree:"));
    return value(buf, "Cached:");
}

int test_system_memory(void) {
    alarm(20);
    char buf[capacity];
    struct sysinfo a, b, c;
    load("/proc/meminfo", buf);
    CHECK(!sysinfo(&a) && a.mem_unit == 1 && value(buf, "MemTotal:") * 1024 == a.totalram);
    CHECK(value(buf, "MemFree:") > 0 && value(buf, "MemFree:") < value(buf, "MemTotal:"));
    const size_t length = 1024 * page;
    volatile unsigned char *anon = mmap(NULL, length, PROT_READ | PROT_WRITE, MAP_ANONYMOUS | MAP_PRIVATE, -1, 0);
    CHECK(anon != MAP_FAILED);
    for (size_t off = 0; off < length; off += page) anon[off] = 1;
    CHECK(!sysinfo(&b) && b.totalram == a.totalram && b.freeram + length / 2 < a.freeram);
    CHECK(!munmap((void *)anon, length));
    CHECK(!sysinfo(&c) && c.totalram == a.totalram && c.freeram > b.freeram + length / 2);

    /* One file has at most 64 resident slots even when two mappings alias it.
     * Force replacement, truncation, regrowth and final cache retirement. */
    const char *path = "/data/moncache.bin";
    const count_t baseline = cache_kib();
    int fd = open(path, O_CREAT | O_RDWR | O_EXCL, 0600);
    CHECK(fd >= 0 && !ftruncate(fd, 66 * page));
    volatile unsigned char *x = mmap(NULL, 66 * page, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    volatile unsigned char *y = mmap(NULL, 66 * page, PROT_READ, MAP_SHARED, fd, 0);
    CHECK(x != MAP_FAILED && y != MAP_FAILED);
    CHECK(cache_kib() == baseline);
    x[0] = 71;
    CHECK(y[0] == 71 && cache_kib() == baseline + 4);
    for (int i = 1; i < 66; ++i) CHECK(!x[i * page]);
    CHECK(cache_kib() == baseline + 64 * 4 && y[0] == 71);
    CHECK(!ftruncate(fd, page) && cache_kib() == baseline + 4);
    CHECK(!ftruncate(fd, 2 * page) && !y[page] && cache_kib() == baseline + 8);
    CHECK(!close(fd) && !munmap((void *)x, 66 * page));
    CHECK(cache_kib() == baseline + 8);
    CHECK(!munmap((void *)y, 66 * page));
    CHECK(cache_kib() == baseline && !unlink(path));
    alarm(0);
    puts("musl memory pressure, shared cache, eviction and release passed");
    return 0;
}

struct churn {
    atomic_uint reads;
    atomic_int done;
};

static void *observe(void *arg) {
    struct churn *state = arg;
    struct sample last = {0};
    do {
        struct sample now;
        sample(&now);
        CHECK(now.intr >= last.intr && now.switches >= last.switches && now.created >= last.created);
        for (int i = 0; i < cores; ++i) {
            const struct counters *a = &last.cpu[i], *b = &now.cpu[i];
            CHECK(b->user >= a->user && b->nice >= a->nice && b->system >= a->system && b->idle >= a->idle);
        }
        last = now;
        atomic_fetch_add(&state->reads, 1);
        sched_yield();
    } while (!atomic_load(&state->done));
    return arg;
}

int test_system_churn(void) {
    alarm(20);
    int fd = open("/proc/stat", O_RDONLY);
    CHECK(fd >= 0);
    char saved[capacity], reread[capacity];
    unsigned n = contents(fd, saved);
    struct churn state = {0};
    pthread_t watcher;
    CHECK(!pthread_create(&watcher, NULL, observe, &state));
    while (!atomic_load(&state.reads)) sched_yield();
    enum { children = 16 };
    for (int i = 0; i < children; ++i) {
        pid_t child = fork();
        CHECK(child >= 0);
        if (!child) _exit(i);
        cpu_set_t mask;
        CPU_ZERO(&mask);
        CPU_SET(i % cores, &mask);
        CHECK(!sched_setaffinity(0, sizeof mask, &mask));
        int status;
        CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == i);
    }
    atomic_store(&state.done, 1);
    CHECK(!pthread_join(watcher, NULL) && atomic_load(&state.reads) > 1);
    CHECK(pread(fd, reread, sizeof reread, 0) == n && !memcmp(saved, reread, n));
    CHECK(!close(fd));
    struct sample after;
    sample(&after);
    /* An affinity move, context switch or read must never create a task. */
    CHECK(after.created == value(saved, "processes ") + 1 + children);
    CHECK(after.switches > value(saved, "ctxt "));
    alarm(0);
    puts("musl concurrent counters, migration and process turnover passed");
    return 0;
}
