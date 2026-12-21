/* End-to-end tests of anonymous local sockets with both Linux runtimes.
 * Keep queues and descriptor tables local to each probe process. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/resource.h>
#include <sys/mman.h>
#include <stdlib.h>
#include <time.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "local line %d failed (%s), errno=%d\n", __LINE__, #expr, errno); \
        _exit(1); \
    } \
} while (0)

static void close_pair(int pair[2]) {
    CHECK(!close(pair[0]) && !close(pair[1]));
}

static void wait_ok(pid_t pid) {
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
}

static void check_option(int fd, int name, int expected) {
    int value = -1;
    socklen_t length = sizeof value;
    CHECK(!getsockopt(fd, SOL_SOCKET, name, &value, &length));
    CHECK(value == expected && length == sizeof value);
}

static void named_options(int type) {
    int p[2];
    CHECK(!socketpair(AF_UNIX, type | SOCK_NONBLOCK | SOCK_CLOEXEC, 0, p));
    for (int i = 0; i < 2; ++i) {
        check_option(p[i], SO_TYPE, type);
        check_option(p[i], SO_DOMAIN, AF_UNIX);
        check_option(p[i], SO_PROTOCOL, 0);
        check_option(p[i], SO_ERROR, 0);
        check_option(p[i], SO_ACCEPTCONN, 0);
        check_option(p[i], SO_PASSCRED, 0);
        struct stat st;
        CHECK(!fstat(p[i], &st) && S_ISSOCK(st.st_mode));
        CHECK(fcntl(p[i], F_GETFD) == FD_CLOEXEC);
        CHECK(fcntl(p[i], F_GETFL) & O_NONBLOCK);
        struct sockaddr_un name = {0};
        socklen_t length = sizeof name;
        CHECK(!getsockname(p[i], (void *)&name, &length));
        CHECK(length == sizeof(sa_family_t) && name.sun_family == AF_UNIX);
        name.sun_family = 0;
        length = sizeof name;
        CHECK(!getpeername(p[i], (void *)&name, &length));
        CHECK(length == sizeof(sa_family_t) && name.sun_family == AF_UNIX);
        struct ucred peer;
        length = sizeof peer;
        CHECK(!getsockopt(p[i], SOL_SOCKET, SO_PEERCRED, &peer, &length));
        CHECK(length == sizeof peer && peer.pid == getpid() && peer.uid == getuid() && peer.gid == getgid());
    }
    char buf[4];
    CHECK(read(p[0], buf, 1) == -1 && errno == EAGAIN);
    CHECK(!fcntl(p[0], F_SETFL, 0) && (fcntl(p[1], F_GETFL) & O_NONBLOCK));
    CHECK(write(p[0], "ping", 4) == 4 && write(p[1], "pong", 4) == 4);
    CHECK(read(p[0], buf, 4) == 4 && !memcmp(buf, "pong", 4));
    CHECK(read(p[1], buf, 4) == 4 && !memcmp(buf, "ping", 4));
    close_pair(p);
}

static void stream(void) {
    int p[2];
    CHECK(!socketpair(AF_UNIX, SOCK_STREAM, 0, p));
    struct iovec in[2] = { {"one", 3}, {"two", 3} };
    CHECK(writev(p[0], in, 2) == 6 && send(p[0], "!", 1, 0) == 1);
    char buf[8] = {0};
    CHECK(recv(p[1], buf, 3, MSG_PEEK) == 3 && !memcmp(buf, "one", 3));
    CHECK(syscall(SYS_read, p[1], 1, 3) == -1 && errno == EFAULT);
    struct iovec out[2] = { {buf, 2}, {buf + 2, 3} };
    CHECK(readv(p[1], out, 2) == 5 && !memcmp(buf, "onetw", 5));
    CHECK(!shutdown(p[0], SHUT_WR));
    struct pollfd watch = { p[1], POLLIN | POLLRDHUP, 0 };
    CHECK(poll(&watch, 1, 0) == 1 && (watch.revents & POLLRDHUP) && (watch.revents & POLLIN));
    CHECK(read(p[1], buf, sizeof buf) == 2 && !memcmp(buf, "o!", 2));
    CHECK(read(p[1], buf, 1) == 0);
    CHECK(write(p[1], "ok", 2) == 2 && read(p[0], buf, 2) == 2);
    CHECK(send(p[0], "x", 1, MSG_NOSIGNAL) == -1 && errno == EPIPE);
    CHECK(!close(p[0]));
    CHECK(poll(&watch, 1, 0) == 1 && (watch.revents & POLLHUP));
    CHECK(!close(p[1]));
}

static void records(int type) {
    int p[2];
    CHECK(!socketpair(AF_UNIX, type, 0, p));
    struct iovec vectors[3] = { {"first", 5}, {"", 0}, {"third", 5} };
    struct mmsghdr out[3] = {0}, in[3] = {0};
    char buf[3][4] = {0};
    for (int i = 0; i < 3; ++i) {
        out[i].msg_hdr.msg_iov = &vectors[i];
        out[i].msg_hdr.msg_iovlen = 1;
    }
    CHECK(syscall(SYS_sendmmsg, p[0], out, 3, 0) == 3);
    CHECK(out[0].msg_len == 5 && !out[1].msg_len && out[2].msg_len == 5);
    for (int i = 0; i < 3; ++i) {
        vectors[i] = (struct iovec){buf[i], 4};
        in[i].msg_hdr.msg_iov = &vectors[i];
        in[i].msg_hdr.msg_iovlen = 1;
    }
    CHECK(recv(p[1], buf[0], 1, MSG_PEEK | MSG_TRUNC) == 5 && buf[0][0] == 'f');
    CHECK(recvmmsg(p[1], in, 3, MSG_TRUNC, NULL) == 3);
    CHECK(!memcmp(buf[0], "firs", 4) && !memcmp(buf[2], "thir", 4));
    CHECK(in[0].msg_len == 5 && !in[1].msg_len && in[2].msg_len == 5);
    CHECK(in[0].msg_hdr.msg_flags == MSG_TRUNC && !in[1].msg_hdr.msg_flags && in[2].msg_hdr.msg_flags == MSG_TRUNC);
    CHECK(syscall(SYS_sendto, p[0], 1, 4097, 0, 0, 0) == -1 && errno == EMSGSIZE);
    CHECK(!shutdown(p[1], SHUT_RD));
    CHECK(send(p[0], "x", 1, MSG_NOSIGNAL) == -1 && errno == EPIPE);
    CHECK(!recv(p[1], buf[0], 4, 0));
    close_pair(p);
}

static void pressure(void) {
    int p[2];
    CHECK(!socketpair(AF_UNIX, SOCK_SEQPACKET, 0, p));
    struct timeval short_wait = { .tv_usec = 20000 };
    CHECK(!setsockopt(p[0], SOL_SOCKET, SO_SNDTIMEO, &short_wait, sizeof short_wait));
    CHECK(!setsockopt(p[1], SOL_SOCKET, SO_RCVTIMEO, &short_wait, sizeof short_wait));
    char data;
    CHECK(read(p[1], &data, 1) == -1 && errno == EAGAIN);
    for (char i = 0; i < 8; ++i) CHECK(send(p[0], &i, 1, MSG_DONTWAIT) == 1);
    struct pollfd watch = {p[0], POLLOUT, 0};
    CHECK(!poll(&watch, 1, 0));
    CHECK(send(p[0], "x", 1, MSG_DONTWAIT) == -1 && errno == EAGAIN);
    CHECK(write(p[0], "x", 1) == -1 && errno == EAGAIN);
    CHECK(read(p[1], &data, 1) == 1 && !data);
    CHECK(poll(&watch, 1, 0) == 1 && (watch.revents & POLLOUT));
    for (char i = 1; i < 8; ++i) CHECK(read(p[1], &data, 1) == 1 && data == i);
    close_pair(p);
}

int test_local(void) {
    int p[2] = {-1, -1};
    CHECK(socketpair(AF_INET, SOCK_STREAM, 0, p) == -1 && errno == EAFNOSUPPORT);
    CHECK(socketpair(AF_UNIX, SOCK_RAW, 0, p) == -1 && errno == ESOCKTNOSUPPORT);
    CHECK(socketpair(AF_UNIX, SOCK_DGRAM, 9, p) == -1 && errno == EPROTONOSUPPORT);
    CHECK(syscall(SYS_socketpair, AF_UNIX, SOCK_STREAM, 0, 1) == -1 && errno == EFAULT);
    CHECK(syscall(SYS_pipe2, 1, 0) == -1 && errno == EFAULT);
    named_options(SOCK_STREAM);
    named_options(SOCK_DGRAM);
    named_options(SOCK_SEQPACKET);
    stream();
    records(SOCK_DGRAM);
    records(SOCK_SEQPACKET);
    pressure();
    puts("musl local sockets passed");
    return 0;
}

union control {
    struct cmsghdr header;
    unsigned char bytes[320];
};

static ssize_t send_control(int fd, int type, const void *data, size_t length, const char *payload) {
    union control buffer = {0};
    struct iovec iov = {(void *)payload, strlen(payload)};
    struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1,
        .msg_control = &buffer, .msg_controllen = CMSG_SPACE(length) };
    buffer.header.cmsg_len = CMSG_LEN(length);
    buffer.header.cmsg_level = SOL_SOCKET;
    buffer.header.cmsg_type = type;
    memcpy(CMSG_DATA(&buffer.header), data, length);
    return sendmsg(fd, &msg, MSG_NOSIGNAL);
}

static void pass(int fd, int file) {
    CHECK(send_control(fd, SCM_RIGHTS, &file, sizeof file, "abc") == 3);
}

static int take(int fd, int flags) {
    union control buffer = {0};
    char data[3];
    struct iovec iov = {data, sizeof data};
    struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1,
        .msg_control = &buffer, .msg_controllen = sizeof buffer };
    CHECK(recvmsg(fd, &msg, flags) == 3 && !memcmp(data, "abc", 3));
    CHECK(!(msg.msg_flags & MSG_CTRUNC));
    CHECK(buffer.header.cmsg_level == SOL_SOCKET && buffer.header.cmsg_type == SCM_RIGHTS);
    CHECK(buffer.header.cmsg_len == CMSG_LEN(sizeof(int)));
    int result;
    memcpy(&result, CMSG_DATA(&buffer.header), sizeof result);
    CHECK(fcntl(result, F_GETFD) == ((flags & MSG_CMSG_CLOEXEC) ? FD_CLOEXEC : 0));
    return result;
}

static void file_offsets(void) {
    int p[2];
    CHECK(!socketpair(AF_UNIX, SOCK_SEQPACKET, 0, p));
    int file = open("/bin/musl-test", O_RDONLY | O_CLOEXEC);
    CHECK(file >= 0);
    int invalid[2] = {file, -1};
    CHECK(send_control(p[0], SCM_RIGHTS, invalid, sizeof invalid, "abc") == -1 && errno == EBADF);
    pass(p[0], file);
    CHECK(!close(file));
    int first = take(p[1], MSG_PEEK | MSG_CMSG_CLOEXEC);
    int second = take(p[1], 0);
    CHECK(first != second);
    char bytes[4];
    CHECK(read(first, bytes, 2) == 2 && read(second, bytes + 2, 2) == 2);
    CHECK(!memcmp(bytes, "\177ELF", 4));
    CHECK(!close(first) && !close(second));
    close_pair(p);
}

static void credentials(void) {
    int p[2], enabled = 1;
    CHECK(!socketpair(AF_UNIX, SOCK_DGRAM, 0, p));
    CHECK(!setsockopt(p[1], SOL_SOCKET, SO_PASSCRED, &enabled, sizeof enabled));
    const struct ucred forged = {getpid() + 123, 0, 0};
    CHECK(send_control(p[0], SCM_CREDENTIALS, &forged, sizeof forged, "x") == -1 && errno == EPERM);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        CHECK(!close(p[1]));
        const struct ucred actual = {getpid(), getuid(), getgid()};
        CHECK(send_control(p[0], SCM_CREDENTIALS, &actual, sizeof actual, "c") == 1);
        CHECK(write(p[0], "d", 1) == 1);
        _exit(0);
    }
    CHECK(!close(p[0]));
    for (int i = 0; i < 2; ++i) {
        union control buffer = {0};
        char data;
        struct iovec iov = {&data, 1};
        struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = &buffer, .msg_controllen = sizeof buffer };
        CHECK(recvmsg(p[1], &msg, 0) == 1 && data == 'c' + i);
        CHECK(buffer.header.cmsg_level == SOL_SOCKET && buffer.header.cmsg_type == SCM_CREDENTIALS);
        struct ucred actual;
        CHECK(buffer.header.cmsg_len == CMSG_LEN(sizeof actual));
        memcpy(&actual, CMSG_DATA(&buffer.header), sizeof actual);
        CHECK(actual.pid == pid && actual.uid == 0 && actual.gid == 0);
    }
    struct ucred peer;
    socklen_t length = sizeof peer;
    CHECK(!getsockopt(p[1], SOL_SOCKET, SO_PEERCRED, &peer, &length) && peer.pid == getpid());
    wait_ok(pid);
    CHECK(!close(p[1]));
}

static void rollback(void) {
    int p[2], pipefd[2];
    CHECK(!socketpair(AF_UNIX, SOCK_STREAM, 0, p) && !pipe(pipefd));
    int first_free = dup(p[0]);
    CHECK(first_free >= 0 && !close(first_free));
    pass(p[0], pipefd[1]);
    union control buffer = {0};
    char bytes[3] = {0};
    struct iovec iov = {bytes, 1};
    struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = (void *)(uintptr_t)1, .msg_controllen = sizeof buffer };
    CHECK(recvmsg(p[1], &msg, 0) == -1 && errno == EFAULT);
    CHECK(dup(p[0]) == first_free && !close(first_free));
    msg.msg_control = &buffer;
    /* Fail after reserving rights, even when the payload is writable. */
    struct msghdr *readonly = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK(readonly != MAP_FAILED);
    *readonly = msg;
    CHECK(!mprotect(readonly, 4096, PROT_READ));
    CHECK(syscall(SYS_recvmsg, p[1], readonly, 0) == -1 && errno == EFAULT);
    CHECK(!munmap(readonly, 4096));
    CHECK(dup(p[0]) == first_free && !close(first_free));
    CHECK(recvmsg(p[1], &msg, 0) == 1 && bytes[0] == 'a');
    CHECK(buffer.header.cmsg_type == SCM_RIGHTS && buffer.header.cmsg_len == CMSG_LEN(sizeof(int)));
    int passed;
    memcpy(&passed, CMSG_DATA(&buffer.header), sizeof passed);
    CHECK(passed == first_free);
    iov.iov_len = 2;
    msg.msg_controllen = sizeof buffer;
    CHECK(recvmsg(p[1], &msg, 0) == 2 && !memcmp(bytes, "bc", 2));
    CHECK(!msg.msg_controllen && !msg.msg_flags);
    CHECK(write(passed, "x", 1) == 1 && read(pipefd[0], bytes, 1) == 1 && *bytes == 'x');
    CHECK(!close(passed) && !close(pipefd[1]));
    CHECK(read(pipefd[0], bytes, 1) == 0 && !close(pipefd[0]));
    close_pair(p);
}

static void truncation(void) {
    int p[2], pipefd[2];
    CHECK(!socketpair(AF_UNIX, SOCK_DGRAM, 0, p) && !pipe(pipefd));
    int files[2] = {pipefd[1], pipefd[1]};
    char byte;
    struct iovec iov = {&byte, 1};
    union control buffer = {0};
    struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = &buffer };
    for (int length = 15; length <= 23; ++length) {
        CHECK(send_control(p[0], SCM_RIGHTS, files, sizeof files, "") == 0);
        msg.msg_controllen = length;
        CHECK(recvmsg(p[1], &msg, 0) == 0 && (msg.msg_flags & MSG_CTRUNC));
        if (length < 20) {
            CHECK(msg.msg_controllen == 0);
        } else {
            CHECK(msg.msg_controllen == (unsigned)length && buffer.header.cmsg_len == 20);
            int passed;
            memcpy(&passed, CMSG_DATA(&buffer.header), sizeof passed);
            CHECK(!close(passed));
        }
    }
    pass(p[0], pipefd[1]);
    CHECK(recv(p[1], &byte, 1, 0) == 1);
    pass(p[0], pipefd[1]);
    CHECK(!close(pipefd[1]) && !close(p[1]));
    CHECK(!fcntl(pipefd[0], F_SETFL, O_NONBLOCK));
    CHECK(!read(pipefd[0], &byte, 1));
    CHECK(!close(pipefd[0]) && !close(p[0]));
}

static void limits(void) {
    int p[2], extra[64], count = 0;
    CHECK(!socketpair(AF_UNIX, SOCK_DGRAM, 0, p));
    int file = open("/dev/null", O_RDONLY);
    CHECK(file >= 0);
    int pair[2] = {file, file};
    CHECK(send_control(p[0], SCM_RIGHTS, pair, sizeof pair, "x") == 1);
    while (count < 64 && (extra[count] = dup(file)) >= 0) ++count;
    CHECK(errno == EMFILE && count >= 2);
    CHECK(!close(extra[--count]));
    int other[2];
    CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, other) == -1 && errno == EMFILE);
    CHECK(pipe(other) == -1 && errno == EMFILE);
    char data;
    struct iovec iov = {&data, 1};
    union control buffer = {0};
    struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = &buffer, .msg_controllen = sizeof buffer };
    CHECK(recvmsg(p[1], &msg, 0) == 1 && data == 'x' && (msg.msg_flags & MSG_CTRUNC));
    int given;
    CHECK(buffer.header.cmsg_len == CMSG_LEN(sizeof given));
    memcpy(&given, CMSG_DATA(&buffer.header), sizeof given);
    CHECK(given == extra[count]);
    pass(p[0], file);
    msg.msg_controllen = sizeof buffer;
    CHECK(recvmsg(p[1], &msg, 0) == 1 && !msg.msg_controllen && (msg.msg_flags & MSG_CTRUNC));
    CHECK(!close(given) && !close(file));
    while (count) CHECK(!close(extra[--count]));
    close_pair(p);
}

static void in_flight(void) {
    int p[2], other[2], pipefd[2];
    CHECK(!socketpair(AF_UNIX, SOCK_STREAM, 0, p));
    CHECK(!socketpair(AF_UNIX, SOCK_DGRAM, 0, other));
    CHECK(!pipe(pipefd));
    const int pair[2] = {pipefd[1], pipefd[1]};
    struct rlimit old;
    CHECK(!getrlimit(RLIMIT_NOFILE, &old));
    CHECK(!setrlimit(RLIMIT_NOFILE, &(struct rlimit){1, old.rlim_max}));
    CHECK(send_control(p[0], SCM_RIGHTS, pair, sizeof pair, "abc") == 3);
    // An ordinary write is still allowed. A peek with no descriptor
    // space reports truncation but leaves the pending rights charged.
    CHECK(write(other[0], "z", 1) == 1);
    char c;
    CHECK(read(other[1], &c, 1) == 1 && c == 'z');
    union control buffer = {0};
    struct iovec iov = {&c, 1};
    struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1,
        .msg_control = &buffer, .msg_controllen = sizeof buffer };
    CHECK(recvmsg(p[1], &msg, MSG_PEEK) == 1 && c == 'a' && !msg.msg_controllen);
    CHECK(msg.msg_flags & MSG_CTRUNC);
    CHECK(send_control(other[0], SCM_RIGHTS, pair, sizeof pair, "x") == -1 && errno == ETOOMANYREFS);
    msg.msg_controllen = sizeof buffer;
    CHECK(recvmsg(p[1], &msg, 0) == 1 && c == 'a' && (msg.msg_flags & MSG_CTRUNC));
    CHECK(send_control(other[0], SCM_RIGHTS, pair, sizeof pair, "x") == 1);
    CHECK(send_control(p[0], SCM_RIGHTS, pair, sizeof pair, "y") == -1 && errno == ETOOMANYREFS);
    close_pair(other);
    // Closing the receiver drops the entire unread datagram's charge.
    pass(p[0], pipefd[1]);
    CHECK(!close(pipefd[1]));
    close_pair(p);
    CHECK(read(pipefd[0], &c, 1) == 0 && !close(pipefd[0]));
    CHECK(!setrlimit(RLIMIT_NOFILE, &old));
}

static void nested(void) {
    int a[2], b[2];
    CHECK(!socketpair(AF_UNIX, SOCK_DGRAM, 0, a) && !socketpair(AF_UNIX, SOCK_STREAM, 0, b));
    CHECK(send_control(a[0], SCM_RIGHTS, a + 1, sizeof(int), "x") == -1 && errno == ELOOP);
    pass(a[0], b[1]);
    CHECK(send_control(b[0], SCM_RIGHTS, a + 1, sizeof(int), "x") == -1 && errno == ELOOP);
    CHECK(!close(b[1]));
    int moved = take(a[1], 0);
    CHECK(write(b[0], "hello", 5) == 5);
    char buf[5];
    CHECK(read(moved, buf, sizeof buf) == 5 && !memcmp(buf, "hello", 5));
    CHECK(!close(moved) && !close(b[0]));
    close_pair(a);
}

int test_rights(void) {
    file_offsets();
    credentials();
    rollback();
    truncation();
    limits();
    in_flight();
    nested();
    puts("musl local rights passed");
    return 0;
}

static void close_chain(void) {
    enum { length = 24 };
    int pairs[length][2], pipefd[2];
    CHECK(!pipe2(pipefd, O_NONBLOCK));
    for (int i = 0; i < length; ++i) CHECK(!socketpair(AF_UNIX, SOCK_DGRAM, 0, pairs[i]));
    for (int i = 1; i < length; ++i) pass(pairs[i - 1][0], pairs[i][1]);
    CHECK(send_control(pairs[length - 1][0], SCM_RIGHTS, &pairs[0][1], sizeof(int), "x") == -1 && errno == ELOOP);
    pass(pairs[length - 1][0], pipefd[1]);
    CHECK(!close(pipefd[1]));
    for (int i = 1; i < length; ++i) close_pair(pairs[i]);
    char data;
    CHECK(read(pipefd[0], &data, 1) == -1 && errno == EAGAIN);
    close_pair(pairs[0]);
    CHECK(read(pipefd[0], &data, 1) == 0);
    CHECK(!close(pipefd[0]));
}

int test_received_exec(const char *keep, const char *drop) {
    int visible = atoi(keep), hidden = atoi(drop);
    CHECK(visible >= 3 && hidden >= 3 && visible != hidden);
    CHECK(fcntl(hidden, F_GETFD) == -1 && errno == EBADF);
    CHECK(fcntl(visible, F_GETFD) == 0);
    char header[4];
    CHECK(read(visible, header, 4) == 4 && !memcmp(header, "\177ELF", 4));
    CHECK(!close(visible));
    return 0;
}

static void receive_exec(const char *image) {
    int p[2];
    CHECK(!socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, p));
    const pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        CHECK(!close(p[0]));
        int hidden = take(p[1], MSG_CMSG_CLOEXEC);
        int visible = take(p[1], 0);
        char keep[16], drop[16];
        snprintf(keep, sizeof keep, "%d", visible);
        snprintf(drop, sizeof drop, "%d", hidden);
        char *argv[] = {(char *)image, "--received-exec", keep, drop, NULL};
        char *env[] = {"PATH=/bin", NULL};
        execve(image, argv, env);
        _exit(125);
    }
    CHECK(!close(p[1]));
    const int file = open("/bin/musl-test", O_RDONLY);
    CHECK(file >= 0);
    pass(p[0], file);
    pass(p[0], file);
    CHECK(!close(file) && !close(p[0]));
    wait_ok(pid);
}

enum { workers = 3, rounds = 36 };
struct transfer {
    int fd, file;
};

static void *produce(void *arg) {
    struct transfer *t = arg;
    for (int i = 0; i < rounds; ++i) pass(t->fd, t->file);
    return NULL;
}

static void concurrent(void) {
    int p[2];
    CHECK(!socketpair(AF_UNIX, SOCK_SEQPACKET, 0, p));
    struct timeval timeout = { .tv_sec = 5 };
    CHECK(!setsockopt(p[0], SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout));
    CHECK(!setsockopt(p[1], SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout));
    struct transfer record = {p[0], open("/dev/zero", O_RDONLY)};
    CHECK(record.file >= 0);
    pthread_t threads[workers];
    for (int i = 0; i < workers; ++i) CHECK(!pthread_create(threads + i, NULL, produce, &record));
    for (int i = 0; i < workers * rounds; ++i) {
        const int fd = take(p[1], MSG_CMSG_CLOEXEC);
        unsigned char byte = 1;
        CHECK(read(fd, &byte, 1) == 1 && !byte && !close(fd));
    }
    for (int i = 0; i < workers; ++i) CHECK(!pthread_join(threads[i], NULL));
    CHECK(!close(record.file));
    close_pair(p);
}

static volatile sig_atomic_t broken;
static void count_pipe(int sig) {
    if (sig == SIGPIPE) ++broken;
}

static void broken_pipe(void) {
    int p[2];
    CHECK(!socketpair(AF_UNIX, SOCK_STREAM, 0, p));
    struct sigaction action = { .sa_handler = count_pipe };
    CHECK(!sigaction(SIGPIPE, &action, NULL));
    CHECK(!close(p[1]));
    CHECK(send(p[0], "x", 1, MSG_NOSIGNAL) < 0 && errno == EPIPE && !broken);
    CHECK(write(p[0], "x", 1) < 0 && errno == EPIPE && broken == 1);
    CHECK(!close(p[0]));
}

static volatile sig_atomic_t hits;
static void interrupted(int sig) {
    if (sig == SIGUSR1) ++hits;
}

static void interrupt_wait(int sending) {
    int p[2], control[2];
    CHECK(!socketpair(AF_UNIX, SOCK_SEQPACKET, 0, p));
    CHECK(!pipe2(control, O_NONBLOCK));
    const struct timeval timeout = { .tv_sec = 2 };
    CHECK(!setsockopt(p[0], SOL_SOCKET, sending ? SO_SNDTIMEO : SO_RCVTIMEO, &timeout, sizeof timeout));
    if (sending) {
        for (int i = 0; i < 8; ++i) CHECK(write(p[0], "a", 1) == 1);
    }
    const struct sigaction action = { .sa_handler = interrupted, .sa_flags = SA_RESTART };
    CHECK(!sigaction(SIGUSR1, &action, NULL));
    const pid_t parent = getpid();
    pid_t child = fork();
    CHECK(child >= 0);
    char data;
    if (!child) {
        CHECK(!close(control[1]));
        const struct timespec delay = { .tv_nsec = 20000000 };
        for (int i = 0; i < 16; ++i) {
            nanosleep(&delay, NULL);
            if (read(control[0], &data, 1) == 0) _exit(0);
            CHECK(!kill(parent, SIGUSR1));
        }
        _exit(2);
    }
    CHECK(!close(control[0]));
    hits = 0;
    const ssize_t rc = sending ? send_control(p[0], SCM_RIGHTS, control + 1, sizeof(int), "x") : read(p[0], &data, 1);
    CHECK(rc == -1 && errno == EINTR && hits);
    /* A retained control descriptor would keep the child's pipe open. */
    CHECK(!close(control[1]));
    int status;
    while (waitpid(child, &status, 0) < 0) CHECK(errno == EINTR);
    CHECK(status == 0);
    close_pair(p);
}

int test_local_life(const char *image) {
    interrupt_wait(0);
    interrupt_wait(1);
    close_chain();
    receive_exec(image);
    concurrent();
    broken_pipe();
    puts("musl local lifetime passed");
    return 0;
}
