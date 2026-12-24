/* Linux integration for /bin/script. Run the recorder inside another PTY
 * so signal forwarding and mode restoration can be observed from outside. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pty.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "recording line %d failed (%s), pid=%d errno=%d\n", \
                __LINE__, #expr, getpid(), errno); \
        _exit(1); \
    } \
} while (0)

static const char out[] = "/tmp/record.output";
static const char timing[] = "/tmp/record.time";

static void send_all(int fd, const void *ptr, size_t n) {
    const char *src = ptr;
    while (n) {
        ssize_t k = write(fd, src, n);
        if (k < 0 && errno == EINTR) continue;
        CHECK(k > 0);
        n -= k;
        src += k;
    }
}

static void take(int fd, void *ptr, size_t n) {
    char *dst = ptr;
    while (n) {
        ssize_t k = read(fd, dst, n);
        if (k < 0 && errno == EINTR) continue;
        CHECK(k > 0);
        n -= k;
        dst += k;
    }
}

static void expect(int fd, const char *text) {
    char buf[128];
    size_t n = strlen(text);
    CHECK(n <= sizeof buf);
    take(fd, buf, n);
    if (memcmp(buf, text, n)) {
        fprintf(stderr, "wanted [%s], got [%.*s]\n", text, (int)n, buf);
        _exit(1);
    }
}

static void reap(pid_t pid, int code) {
    int status;
    CHECK(waitpid(pid, &status, 0) == pid);
    if (!WIFEXITED(status) || WEXITSTATUS(status) != code) {
        fprintf(stderr, "recorder wanted %d, status %d\n", code, status);
        _exit(1);
    }
}

static void cleanup(void) {
    CHECK(!unlink(out) && !unlink(timing));
}

static void flags(int fd, int active) {
    struct termios modes;
    CHECK(!tcgetattr(fd, &modes));
    CHECK(!!(modes.c_lflag & ICANON) != active);
    CHECK(!!(modes.c_lflag & ECHO) != active);
    CHECK(!!(modes.c_lflag & ISIG) != active);
    CHECK(!!(modes.c_oflag & OPOST) != active);
}

static pid_t start(int *master, const char *image, const char *mode) {
    struct winsize size = { .ws_row = 27, .ws_col = 82 };
    pid_t pid = forkpty(master, NULL, NULL, &size);
    CHECK(pid >= 0);
    if (!pid) {
        execl("/bin/script", "script", "-qet", timing, out, "--", image,
              "--record-client", mode, (char *)0);
        _exit(127);
    }
    return pid;
}

enum { chunk = 701, blocks = 53 };

static void pattern(unsigned char *buf, unsigned block) {
    for (unsigned i = 0; i < chunk; ++i) buf[i] = (unsigned char)(block * 31 + i * 13);
}

int record_client(const char *mode) {
    alarm(12);
    CHECK(isatty(0) && isatty(1) && isatty(2));
    CHECK(tcgetsid(0) == getpid() && tcgetpgrp(0) == getpid());
    struct termios modes;
    CHECK(!tcgetattr(0, &modes));
    if (!strcmp(mode, "binary")) {
        cfmakeraw(&modes);
        CHECK(!tcsetattr(0, TCSANOW, &modes));
        send_all(1, "raw", 3);
        for (int n = 0; n < blocks; ++n) {
            unsigned char buf[chunk];
            take(0, buf, sizeof buf);
            send_all(n % 2 ? 1 : 2, buf, sizeof buf);
        }
        return 35;
    }
    if (!strcmp(mode, "ignore")) {
        CHECK(signal(SIGTERM, SIG_IGN) != SIG_ERR);
        send_all(1, "hold\n", 5);
        for (;;) pause();
    }
    CHECK(!strcmp(mode, "window"));
    sigset_t set;
    sigemptyset(&set);
    sigaddset(&set, SIGWINCH);
    CHECK(!sigprocmask(SIG_BLOCK, &set, NULL));
    struct winsize ws;
    CHECK(!ioctl(0, TIOCGWINSZ, &ws) && ws.ws_row == 27 && ws.ws_col == 82);
    modes.c_lflag &= ~ECHO;
    CHECK(!tcsetattr(0, TCSANOW, &modes));
    send_all(1, "ready\n", 6);
    CHECK(sigtimedwait(&set, NULL, &(struct timespec){ .tv_sec = 5 }) == SIGWINCH);
    CHECK(!ioctl(0, TIOCGWINSZ, &ws) && ws.ws_row == 41 && ws.ws_col == 108);
    send_all(2, "resized\n", 8);
    expect(0, "private\n");
    CHECK(!raise(SIGSTOP));
    send_all(1, "continued\n", 10);
    expect(0, "next\n");
    send_all(1, "done\n", 5);
    return 37;
}

int test_recording(const char *image) {
    alarm(15);
    int m, status;
    pid_t child = start(&m, image, "window");
    expect(m, "ready\r\n");
    flags(m, 1);
    struct winsize size = { .ws_row = 41, .ws_col = 108 };
    CHECK(!ioctl(m, TIOCSWINSZ, &size));
    expect(m, "resized\r\n");
    send_all(m, "private\n", 8);
    CHECK(waitpid(child, &status, WUNTRACED) == child);
    CHECK(WIFSTOPPED(status) && WSTOPSIG(status) == SIGSTOP);
    flags(m, 0);
    CHECK(!kill(child, SIGCONT));
    expect(m, "continued\r\n");
    flags(m, 1);
    send_all(m, "next\n", 5);
    expect(m, "done\r\n");
    reap(child, 37);
    flags(m, 0);
    close(m);
    int fd = open(out, O_RDONLY);
    CHECK(fd >= 0);
    expect(fd, "ready\r\nresized\r\ncontinued\r\ndone\r\n");
    char c;
    CHECK(read(fd, &c, 1) == 0);
    close(fd);
    cleanup();
    alarm(0);
    puts("musl recording, resize and resume passed");
    return 0;
}

static void stream(int fd) {
    unsigned char actual[chunk], expected[chunk];
    for (int i = 0; i < blocks; ++i) {
        pattern(expected, i);
        take(fd, actual, sizeof actual);
        CHECK(!memcmp(actual, expected, sizeof actual));
    }
}

int test_record_io(const char *image) {
    alarm(20);
    int m;
    pid_t child = start(&m, image, "binary");
    expect(m, "raw");
    flags(m, 1);
    pid_t writer = fork();
    CHECK(writer >= 0);
    if (!writer) {
        for (int i = 0; i < blocks; ++i) {
            unsigned char buf[chunk];
            pattern(buf, i);
            send_all(m, buf, sizeof buf);
        }
        _exit(0);
    }
    stream(m);
    reap(writer, 0);
    reap(child, 35);
    flags(m, 0);
    close(m);
    int fds[2];
    CHECK(!pipe(fds));
    pid_t player = fork();
    CHECK(player >= 0);
    if (!player) {
        close(fds[0]);
        CHECK(dup2(fds[1], 1) == 1);
        close(fds[1]);
        execl("/bin/scriptreplay", "scriptreplay", "-m0", timing, out, (char *)0);
        _exit(127);
    }
    close(fds[1]);
    expect(fds[0], "raw");
    stream(fds[0]);
    char ch;
    CHECK(read(fds[0], &ch, 1) == 0);
    close(fds[0]);
    reap(player, 0);
    cleanup();
    alarm(0);
    puts("musl binary recording and playback passed");
    return 0;
}

static void limited(rlim_t size, const char *word) {
    int m;
    pid_t pid = forkpty(&m, NULL, NULL, NULL);
    CHECK(pid >= 0);
    if (!pid) {
        CHECK(!setrlimit(RLIMIT_FSIZE, &(struct rlimit){ size, size }));
        execl("/bin/script", "script", "-qt", timing, out, "--", "echo", word, (char *)0);
        _exit(127);
    }
    expect(m, "script: WriteFailed\r\n");
    reap(pid, 125);
    flags(m, 0);
    close(m);
    struct stat st;
    CHECK(!stat(out, &st) && st.st_size == 0);
    CHECK(!stat(timing, &st) && st.st_size == 0);
    cleanup();
}

/* Check the already committed offsets when only the timing file would
 * exceed its limit. A faulty rollback can destroy a previous session. */
static void append_limit(void) {
    const char *original[] = { "keep", "0.500000 4\n" };
    const char *path[] = { out, timing };
    for (int i = 0; i < 2; ++i) {
        int fd = open(path[i], O_CREAT | O_EXCL | O_WRONLY, 0600);
        CHECK(fd >= 0);
        send_all(fd, original[i], strlen(original[i]));
        close(fd);
    }
    int m;
    pid_t pid = forkpty(&m, NULL, NULL, NULL);
    CHECK(pid >= 0);
    if (!pid) {
        CHECK(!setrlimit(RLIMIT_FSIZE, &(struct rlimit){ 16, 16 }));
        execl("/bin/script", "script", "-qat", timing, out, "--", "echo", "ok", (char *)0);
        _exit(127);
    }
    expect(m, "script: WriteFailed\r\n");
    reap(pid, 125);
    flags(m, 0);
    close(m);
    for (int i = 0; i < 2; ++i) {
        int fd = open(path[i], O_RDONLY);
        CHECK(fd >= 0);
        expect(fd, original[i]);
        char c;
        CHECK(!read(fd, &c, 1));
        close(fd);
    }
    cleanup();
}

/* Keep a terminal on stdin and stderr while the final consumer disappears.
 * Closing the read end before fork makes the write error deterministic. */
static void broken_pipe(const char *image) {
    int m, pipefd[2];
    CHECK(!pipe(pipefd));
    close(pipefd[0]);
    pid_t pid = forkpty(&m, NULL, NULL, NULL);
    CHECK(pid >= 0);
    if (!pid) {
        CHECK(dup2(pipefd[1], 1) == 1);
        close(pipefd[1]);
        execl("/bin/script", "script", "-qet", timing, out, "--", image,
              "--record-client", "ignore", (char *)0);
        _exit(127);
    }
    close(pipefd[1]);
    expect(m, "script: Write\r\n");
    reap(pid, 125);
    flags(m, 0);
    close(m);
    int fd = open(out, O_RDONLY);
    CHECK(fd >= 0);
    expect(fd, "hold\r\n");
    close(fd);
    cleanup();
}

int test_record_shutdown(const char *image) {
    alarm(15);
    int m;
    pid_t child = start(&m, image, "ignore");
    expect(m, "hold\r\n");
    flags(m, 1);
    CHECK(!kill(child, SIGTERM));
    reap(child, 128 + SIGKILL);
    flags(m, 0);
    close(m);
    cleanup();

    /* The first limit interrupts the data block. The second permits all
     * output but cuts through its timing entry. Both files must roll back. */
    limited(2, "data");
    limited(6, "ok");
    append_limit();
    broken_pipe(image);

    child = start(&m, image, "ignore");
    expect(m, "hold\r\n");
    CHECK(!kill(child, SIGINT));
    reap(child, 128 + SIGINT);
    flags(m, 0);
    close(m);
    cleanup();
    alarm(0);
    puts("musl recorder shutdown and write rollback passed");
    return 0;
}
