/* Shared Linux test helpers for advancing through socket control messages. */
#ifndef CATER_CMSG_HELPERS_H
#define CATER_CMSG_HELPERS_H
#include <sys/socket.h>

/* musl's macro compares an unsigned length with a signed pointer delta. */
static inline struct cmsghdr *next_header(struct msghdr *msg, struct cmsghdr *c) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wsign-compare"
    return CMSG_NXTHDR(msg, c);
#pragma clang diagnostic pop
}

#endif
