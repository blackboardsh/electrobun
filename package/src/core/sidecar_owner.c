// Paired POSIX launcher only. Never invoke another launcher or wait on an
// owner PID in the app. Each start has an independent private reply socket.
#ifndef _GNU_SOURCE
#define _GNU_SOURCE 1
#endif
#ifdef __APPLE__
#define _DARWIN_C_SOURCE 1
#include <sys/event.h>
#else
#include <pthread.h>
#include <stdlib.h>
#include <sys/eventfd.h>
#include <sys/syscall.h>
#endif
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <sys/time.h>
#include <time.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#pragma GCC visibility push(hidden)
enum { LIMIT = 16, MAX_REQUEST = 65536, COOKIE_LEN = 16 };

// Consume the descriptor even on error. No socket or received pipe may
// occupy a previously closed standard stream, even across partial transfer.
static int private_fd(int fd) {
    if (fd < 0) return -1;
    if (fd >= 3 && !fcntl(fd, F_SETFD, FD_CLOEXEC)) return fd;
    int moved = fd < 3 ? fcntl(fd, F_DUPFD_CLOEXEC, 3) : -1;
    close(fd);
    return moved;
}

static int pair(int fds[2]) {
    int type = SOCK_STREAM;
#ifdef __linux__
    type |= SOCK_CLOEXEC;
#endif
    if (socketpair(AF_UNIX, type, 0, fds)) return -1;
    fds[0] = private_fd(fds[0]);
    fds[1] = private_fd(fds[1]);
    if (fds[0] >= 0 && fds[1] >= 0) return 0;
    if (fds[0] >= 0) close(fds[0]);
    if (fds[1] >= 0) close(fds[1]);
    return -1;
}

static int transfer(int fd, void *data, size_t len, int sending) {
    char *p = data;
    while (len) {
        ssize_t n = sending ? send(fd, p, len, MSG_NOSIGNAL) : recv(fd, p, len, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        len -= n;
        p += n;
    }
    return 0;
}

static int timeout(int fd, int seconds) {
    struct timeval tv = { .tv_sec = seconds };
    return setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv) ||
           setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
}

int eb_owner_pair(int fds[2], unsigned char *cookie) {
    if (getuid() != geteuid() || getgid() != getegid()) return -1;
    // Reject automatic reaping. An exited group leader must remain pinned
    // even between a nonblocking waitid probe and the subsequent signal.
    struct sigaction policy;
    if (sigaction(SIGCHLD,NULL,&policy) || policy.sa_handler == SIG_IGN ||
        (policy.sa_flags & SA_NOCLDWAIT)) return -1;
    if (pair(fds)) return -1;
    // Prepublish proof before runtime spawn: no blocking hello, and a stale
    // environment entry can never cause us to close a recycled descriptor.
    if (!transfer(fds[0], cookie, COOKIE_LEN, 1)) return 0;
    close(fds[0]); close(fds[1]);
    return -1;
}

static int verify_peer(int fd, pid_t pid) {
    int type;
    socklen_t size = sizeof type;
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size) || type != SOCK_STREAM) return -1;
    struct sockaddr_un addr;
    socklen_t len = sizeof addr;
    if (getpeername(fd, (struct sockaddr *)&addr, &len) || addr.sun_family != AF_UNIX) return -1;
#ifdef __APPLE__
    pid_t peer;
    len = sizeof peer;
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &len) || peer != pid) return -1;
    uid_t uid; gid_t gid;
    if (getpeereid(fd, &uid, &gid) || uid != getuid()) return -1;
#else
    struct ucred creds;
    len = sizeof creds;
    if (getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &creds, &len) ||
        creds.uid != getuid() || creds.pid != pid) return -1;
#endif
    return 0;
}

int eb_owner_take(int fd, pid_t parent, const unsigned char *cookie) {
    if (fd < 3 || parent != getppid() || getuid() != geteuid() ||
        getgid() != getegid() || verify_peer(fd, parent)) return -1;
    unsigned char bytes[COOKIE_LEN];
    if (recv(fd, bytes, sizeof bytes, MSG_PEEK|MSG_DONTWAIT) != COOKIE_LEN ||
        memcmp(cookie, bytes, COOKIE_LEN) || fcntl(fd, F_SETFD, FD_CLOEXEC)) return -1;
    return recv(fd, bytes, sizeof bytes, MSG_DONTWAIT) == COOKIE_LEN ? fd : -1;
}

void eb_owner_interrupt(int fd) { shutdown(fd, SHUT_RDWR); }
void eb_owner_cancel(int fd) { shutdown(fd, SHUT_WR); }
int eb_owner_status(int fd, int *status) { return transfer(fd, status, sizeof *status, 0); }

union ancillary {
    struct cmsghdr align;
    unsigned char bytes[CMSG_SPACE(3 * sizeof(int))];
};

static int publish(int fd, uint8_t status, int *fds, size_t count) {
    union ancillary control = {0};
    struct iovec iov = { &status, 1 };
    struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1 };
    if (count) {
        msg.msg_control = control.bytes;
        msg.msg_controllen = CMSG_SPACE(count * sizeof(int));
        struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
        c->cmsg_len = CMSG_LEN(count * sizeof(int));
        c->cmsg_level = SOL_SOCKET;
        c->cmsg_type = SCM_RIGHTS;
        memcpy(CMSG_DATA(c), fds, count * sizeof(int));
    }
    ssize_t n;
    do { n = sendmsg(fd, &msg, MSG_NOSIGNAL|MSG_DONTWAIT); } while (n < 0 && errno == EINTR);
    return n == 1 ? 0 : -1;
}

static int receive(int fd, int *fds, size_t expected) {
    uint8_t status;
    union ancillary control = {0};
    struct iovec iov = { &status, 1 };
    struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = control.bytes, .msg_controllen = sizeof control.bytes };
    int flags = 0;
#ifdef __linux__
    flags = MSG_CMSG_CLOEXEC;
#endif
    ssize_t n;
    do { n = recvmsg(fd, &msg, flags); } while (n < 0 && errno == EINTR);
    if (n == 0) return -2;
    if (n != 1) return -1;
    size_t count = 0;
    int bad = msg.msg_flags & MSG_CTRUNC;
    for (struct cmsghdr *c = CMSG_FIRSTHDR(&msg); c; c = CMSG_NXTHDR(&msg,c)) {
        if (c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_RIGHTS) { bad = 1; continue; }
        size_t bytes = c->cmsg_len - CMSG_LEN(0);
        for (size_t i = 0; i + sizeof(int) <= bytes; i += sizeof(int)) {
            int got;
            memcpy(&got, CMSG_DATA(c)+i, sizeof got);
            got = private_fd(got);
            if (got < 0) bad = 1;
            else if (count >= expected) { close(got); bad = 1; }
            else fds[count++] = got;
        }
    }
    if (!bad && count == (status ? 0 : expected)) return status;
    while (count) close(fds[--count]);
    return -1;
}

// No framed data or replies on the persistent channel: every byte transfers
// exactly one independent request socket. Dropping a truncated message or a
// timed-out reply can cancel only that launch, never any existing helper.
int eb_owner_start(int fd, const void *request, uint32_t len, int fds[4]) {
    int channel[2];
    if (pair(channel)) return 4;
    int client = channel[0];
    int sent = publish(fd, 0, &channel[1], 1);
    close(channel[1]);
    int status = 4;
    if (!sent && !timeout(client, 10) && !transfer(client, &len, sizeof len, 1) &&
        !transfer(client, (void *)request, len, 1)) {
        status = receive(client, fds, 3);
        if (!status) {
            if (!timeout(client, 0)) {
                fds[3] = client;
                return 0;
            }
            for (int i = 0; i < 3; ++i) close(fds[i]);
            status = 4;
        }
    }
    close(client);
    return status < 0 ? 4 : status;
}

#ifdef __linux__
// A seccomp filter may kill the launcher for even probing pidfd_open.
// Use the conservative path when the owner thread's policy is unknown.
static int allow_pidfd(void) {
#if defined(SYS_pidfd_open) && !defined(EB_TEST_FORCE_WAITID)
    int fd = private_fd(open("/proc/thread-self/status", O_RDONLY|O_CLOEXEC));
    if (fd < 0) return 0;
    char buf[4096];
    ssize_t n = read(fd, buf, sizeof buf - 1);
    close(fd);
    if (n <= 0) return 0;
    buf[n] = 0;
    return strstr(buf, "\nSeccomp:\t0\n") != NULL;
#else
    return 0;
#endif
}

// The owner compacts its helper array on every exit. Keep the observer's
// immutable arguments at a stable address until the thread has joined.
struct observer {
    pthread_t thread;
    pid_t pid;
    int event;
};

static void *await_exit(void *arg) {
    struct observer *watch = arg;
    siginfo_t info;
    while (waitid(P_PID, watch->pid, &info, WEXITED|WNOWAIT) && errno == EINTR) {}
    uint64_t one = 1;
    while (write(watch->event, &one, sizeof one) < 0 && errno == EINTR) {}
    return NULL;
}
#endif

struct helper {
    int control;
    pid_t pid;
#ifndef __APPLE__
    int exit_fd;
    struct observer *watch;
#endif
};

#ifdef __linux__
static int observe_exit(struct helper *child, int use_pidfd) {
    child->watch = NULL;
#ifdef SYS_pidfd_open
    if (use_pidfd) {
        int fd = syscall(SYS_pidfd_open, child->pid, 0);
        if (fd >= 0) return private_fd(fd);
        if (errno != ENOSYS && errno != EPERM && errno != EACCES && errno != EINVAL)
            return -1;
    }
#else
    (void)use_pidfd;
#endif
    int event = private_fd(eventfd(0, EFD_CLOEXEC));
    if (event < 0) return -1;
    struct observer *watch = malloc(sizeof *watch);
    pthread_attr_t attr;
    if (watch && !pthread_attr_init(&attr)) {
        watch->pid = child->pid;
        watch->event = event;
        // glibc fits static TLS into the pthread stack mapping. Zig's
        // launcher alone reserves 256 KiB for its thread-local signal stack.
        int rc = pthread_attr_setstacksize(&attr, 1024 * 1024);
        if (!rc) rc = pthread_create(&watch->thread, &attr, await_exit, watch);
        pthread_attr_destroy(&attr);
        if (!rc) {
            child->watch = watch;
            return event;
        }
    }
    free(watch);
    close(event);
    return -1;
}
#endif

// Only this launcher thread reaps helper PIDs. The launcher's main thread
// waits on the specific app PID. No signal handler installation or polling.
static void finish(int queue, struct helper child) {
#ifdef __APPLE__
    // Drop queued process notifications before reaping makes a PID reusable.
    struct kevent event;
    EV_SET(&event, child.pid, EVFILT_PROC, EV_DELETE, 0, 0, NULL);
    while (kevent(queue, &event, 1, NULL, 0, NULL) < 0 && errno == EINTR) {}
#else
    (void)queue;
#endif
    siginfo_t info = {0};
    int rc;
    do { rc = waitid(P_PID, child.pid, &info, WEXITED|WNOWAIT|WNOHANG); } while (rc && errno == EINTR);
    // Keep the leader unreaped until we have signalled its group and
    // the observer can no longer wait on a potentially recycled PID.
    if (!rc) kill(-child.pid, SIGKILL);
#ifdef __linux__
    if (child.watch) {
        pthread_join(child.watch->thread, NULL);
        free(child.watch);
    }
#endif
    if (!rc) {
        int status;
        pid_t result;
        do { result = waitpid(child.pid, &status, 0); } while (result < 0 && errno == EINTR);
        if (result == child.pid) transfer(child.control, &status, sizeof status, 1);
    }
#ifndef __APPLE__
    if (child.exit_fd >= 0) close(child.exit_fd);
#endif
    close(child.control);
}

#ifdef __APPLE__
static int observe(int queue, int fd, pid_t pid) {
    struct kevent event;
    if (pid) EV_SET(&event, pid, EVFILT_PROC, EV_ADD|EV_ONESHOT, NOTE_EXIT, 0, NULL);
    else EV_SET(&event, fd, EVFILT_READ, EV_ADD, 0, 0, NULL);
    int rc;
    do { rc = kevent(queue, &event, 1, NULL, 0, NULL); } while (rc < 0 && errno == EINTR);
    return rc;
}
#endif

// Return the index of an exiting/cancelled helper, or used for a request.
static int next_event(int queue, int fd, struct helper *children, int used) {
#ifdef __APPLE__
    for (;;) {
        struct kevent ev;
        int n = kevent(queue, NULL, 0, &ev, 1, NULL);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0 || ev.flags & EV_ERROR) return -1;
        if (ev.filter == EVFILT_READ && ev.ident == (uintptr_t)fd)
            return ev.flags & EV_EOF ? -1 : used;
        for (int i=0; i<used; ++i) {
            if ((ev.filter == EVFILT_READ && ev.ident == (uintptr_t)children[i].control) ||
                (ev.filter == EVFILT_PROC && ev.ident == (uintptr_t)children[i].pid)) return i;
        }
    }
#else
    (void)queue;
    struct pollfd watches[1+2*LIMIT] = {{fd,POLLIN,0}};
    for (int i=0; i<used; ++i) {
        watches[1+i*2] = (struct pollfd){children[i].control,POLLIN,0};
        watches[2+i*2] = (struct pollfd){children[i].exit_fd,POLLIN,0};
    }
    int n;
    do { n = poll(watches, 1+2*used, -1); } while (n < 0 && errno == EINTR);
    if (n < 0 || watches[0].revents & (POLLHUP|POLLERR|POLLNVAL)) return -1;
    for (int i=0; i<used; ++i)
        if (watches[1+i*2].revents || watches[2+i*2].revents) return i;
    return used;
#endif
}

typedef uint8_t (*launch_fn)(const void *, uint32_t, pid_t *, int *);
static int64_t monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts)) return -1;
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

// A fork-only descendant might retain both sockets when the runtime dies.
// Bound the *whole* request, and let shutdown(local) interrupt a partial read.
static int read_until(int main_fd, int request_fd, void *buf, size_t len, int64_t deadline) {
    unsigned char *p = buf;
    while (len) {
        int64_t now = monotonic_ms();
        if (now < 0 || now >= deadline) return -1;
        struct pollfd fds[2] = {{main_fd,POLLIN,0},{request_fd,POLLIN,0}};
        int n = poll(fds, 2, (int)(deadline-now));
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0 || fds[0].revents || !(fds[1].revents & POLLIN)) return -1;
        ssize_t got = recv(request_fd,p,len,MSG_DONTWAIT);
        if (got < 0 && (errno == EINTR || errno == EAGAIN)) continue;
        if (got <= 0) return -1;
        p += got;
        len -= got;
    }
    return 0;
}

static int start_one(int backend, int fd, pid_t host, struct helper *child, launch_fn launch) {
    int control;
    int received = receive(fd,&control,1);
    if (received == -2) return -1;
    if (received != 0) return 0;
    if (verify_peer(control,host)) { close(control); return 0; }
    uint8_t status = 4;
    int pipes[3];
    uint32_t len;
    unsigned char request[MAX_REQUEST];
    int64_t start = monotonic_ms();
    if (start < 0 || read_until(fd, control, &len, sizeof len, start+1000) ||
        !len || len > MAX_REQUEST || read_until(fd, control, request, len, start+1000)) goto reject;
    if (!child) { status = 8; goto reject; }
    status = launch(request, len, &child->pid, pipes);
    if (status) goto reject;
    child->control = control;
    int ready;
#ifdef __APPLE__
    ready = !observe(backend,control,0) && !observe(backend,-1,child->pid);
    // A very short-lived helper may exit before NOTE_EXIT registration.
    if (!ready) {
        siginfo_t info = {0};
        int rc;
        do { rc = waitid(P_PID,child->pid,&info,WEXITED|WNOWAIT|WNOHANG); } while (rc && errno == EINTR);
        ready = !rc && info.si_pid == child->pid ? 2 : 0;
    }
#else
    child->exit_fd = observe_exit(child, backend);
    ready = child->exit_fd >= 0;
#endif
    int accepted = ready && !publish(control,0,pipes,3);
    for (int i = 0; i < 3; i++) close(pipes[i]);
    if (!accepted || ready == 2) {
        finish(backend,*child);
        return 0;
    }
    return 1;
reject:
    publish(control, status, NULL, 0);
    close(control);
    return 0;
}

void eb_owner_loop(int fd, pid_t host, launch_fn launch) {
#ifdef __APPLE__
    int backend = private_fd(kqueue());
    if (backend < 0) return;
    if (observe(backend,fd,0)) { close(backend); return; }
#else
    int backend = allow_pidfd();
#endif
    struct helper children[LIMIT];
    int used = 0;
    for (;;) {
        int i = next_event(backend, fd, children, used);
        if (i < 0) break;
        if (i < used) {
            finish(backend,children[i]);
            children[i] = children[--used];
        } else {
            int added = start_one(backend,fd,host,used == LIMIT ? NULL : children+used,launch);
            if (added < 0) break;
            used += added;
        }
    }
    for (int i = 0; i < used; ++i) finish(backend,children[i]);
#ifdef __APPLE__
    close(backend);
#endif
}
#pragma GCC visibility pop
