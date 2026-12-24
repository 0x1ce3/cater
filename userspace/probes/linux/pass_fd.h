/* Transfer a single descriptor through a connected local socket.
 * Include after the probe's CHECK macro. Verify the entire control record. */
#ifndef CATER_PROBE_PASS_FD_H
#define CATER_PROBE_PASS_FD_H

#include <string.h>
#include <sys/socket.h>

static void pass_fd(int sock, int fd) {
    char mark = 'x';
    struct iovec vec = { .iov_base = &mark, .iov_len = 1 };
    union { struct cmsghdr align; unsigned char data[CMSG_SPACE(sizeof(int))]; } control = {0};
    struct msghdr msg = {
        .msg_iov = &vec, .msg_iovlen = 1,
        .msg_control = control.data, .msg_controllen = sizeof control.data,
    };
    struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
    c->cmsg_level = SOL_SOCKET;
    c->cmsg_type = SCM_RIGHTS;
    c->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(c), &fd, sizeof fd);
    CHECK(sendmsg(sock, &msg, 0) == 1);
}

static int get_fd(int sock) {
    int fd;
    char mark;
    struct iovec vec = { .iov_base = &mark, .iov_len = 1 };
    union { struct cmsghdr align; unsigned char data[CMSG_SPACE(sizeof(int))]; } control = {0};
    struct msghdr msg = {
        .msg_iov = &vec, .msg_iovlen = 1,
        .msg_control = control.data, .msg_controllen = sizeof control.data,
    };
    CHECK(recvmsg(sock, &msg, 0) == 1 && mark == 'x' && !(msg.msg_flags & MSG_CTRUNC));
    struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
    CHECK(c && c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_RIGHTS);
    CHECK(c->cmsg_len == CMSG_LEN(sizeof fd));
    memcpy(&fd, CMSG_DATA(c), sizeof fd);
    return fd;
}

#endif
