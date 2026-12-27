// Test the production descriptor transport with a real private echo helper.
// Resource limits and closed stdio only affect disposable forked processes.
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <unistd.h>

typedef uint8_t (*launch_fn)(const void *, uint32_t, pid_t *, int *);
extern void eb_owner_loop(int,pid_t,launch_fn);
extern int eb_owner_pair(int *,unsigned char *);
extern int eb_owner_take(int,pid_t,const unsigned char *);
extern int eb_owner_start(int,const void *,uint32_t,int *);
extern void eb_owner_cancel(int);
extern int eb_owner_status(int,int *);
extern int electrobun_sidecar_spawn(char *const [],char *const [],const char *,pid_t *,int *);

static char *self;
static void restrict_fds(void) {
    struct rlimit max;
    assert(!getrlimit(RLIMIT_NOFILE,&max));
    if (max.rlim_cur>64) max.rlim_cur=64;
    assert(!setrlimit(RLIMIT_NOFILE,&max));
}

static uint8_t launch(const void *data, uint32_t len, pid_t *pid, int *pipes) {
    if (len!=1) return 5;
    if (*(const char*)data=='F') {
        // Leave the existing helper running, but exhaust every spare slot
        // in this disposable owner. The next spawn must fail independently.
        restrict_fds();
        while (open("/dev/null",O_RDONLY)>=0) {}
        assert(errno==EMFILE);
        return 2; // Distinguish completion of the fixture from a transport failure.
    }
    char *args[]={self,"echo",NULL}, *env[]={NULL};
    return electrobun_sidecar_spawn(args,env,"/",pid,pipes)?4:0;
}

static void ping(int *fds) {
    char c;
    assert(write(fds[0],"x",1)==1);
    assert(read(fds[1],&c,1)==1 && c=='x');
}

// Simulate an incomplete request while retaining both socket ends. The
// launcher must reject it under one deadline and resume handling starts.
static void partial_request(int endpoint) {
    int channel[2];
    assert(!socketpair(AF_UNIX,SOCK_STREAM,0,channel));
    unsigned char token=0;
    struct iovec iov={&token,1};
    union { struct cmsghdr align; unsigned char bytes[CMSG_SPACE(sizeof(int))]; } rights={0};
    struct msghdr msg={.msg_iov=&iov,.msg_iovlen=1,.msg_control=rights.bytes,.msg_controllen=sizeof rights.bytes};
    struct cmsghdr *c=CMSG_FIRSTHDR(&msg);
    c->cmsg_level=SOL_SOCKET; c->cmsg_type=SCM_RIGHTS; c->cmsg_len=CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(c),&channel[1],sizeof(int));
    assert(sendmsg(endpoint,&msg,MSG_NOSIGNAL)==1);
    close(channel[1]);
    struct pollfd pending={channel[0],POLLIN,0};
    uint32_t len=256;
    assert(write(channel[0],&len,sizeof len)==sizeof len);
    for (int i=0;i<8;i++) {
        if (poll(&pending,1,200)>0) break;
        send(channel[0],"x",1,MSG_NOSIGNAL);
    }
    assert(pending.revents);
    close(channel[0]);
}

static void run_client(int endpoint,unsigned char *cookie,int mask) {
    alarm(6);
    cookie[0]^=1;
    assert(eb_owner_take(endpoint,getppid(),cookie)<0);
    cookie[0]^=1;
    assert(eb_owner_take(endpoint,getppid(),cookie)==endpoint);
    int first[4], second[4];
    assert(!eb_owner_start(endpoint,"a",1,first));
    for (int i=0;i<4;i++) {
        assert(first[i]>2 && fcntl(first[i],F_GETFD)==FD_CLOEXEC);
    }
    for (int i=0;i<3;i++) if (mask&(1<<i)) assert(fcntl(i,F_GETFD)==-1 && errno==EBADF);
    ping(first);
    if (!mask) {
        pid_t descendant=fork();
        assert(descendant>=0);
        if (!descendant) {
            alarm(3);
            // Inherited socket, same UID but not the registered app PID.
            _exit(eb_owner_start(endpoint,"b",1,second)==0);
        }
        int result;
        assert(waitpid(descendant,&result,0)==descendant && WIFEXITED(result) && WEXITSTATUS(result)==0);
        partial_request(endpoint);
        ping(first);
        // Keep the control socket open, so only the exit notification can
        // complete status(). Removing a middle slot must leave the former
        // last helper's observer valid, including during cancellation.
        int third[4], status;
        assert(!eb_owner_start(endpoint,"b",1,second));
        assert(!eb_owner_start(endpoint,"c",1,third));
        ping(second);
        ping(third);
        close(second[0]);
        assert(!eb_owner_status(second[3],&status) && WIFEXITED(status) && WEXITSTATUS(status)==0);
        for (int i=1;i<4;i++) close(second[i]);
        ping(third);
        eb_owner_cancel(third[3]);
        assert(!eb_owner_status(third[3],&status) && WIFSIGNALED(status) && WTERMSIG(status)==SIGKILL);
        for (int i=0;i<4;i++) close(third[i]);
        ping(first);
        restrict_fds();
        int fill[64],count=0,fd;
        while ((fd=open("/dev/null",O_RDONLY))>=0) fill[count++]=fd;
        assert(errno==EMFILE && count>=2);
        assert(eb_owner_start(endpoint,"b",1,second)==4); // socketpair fails
        ping(first);
        // Enough space for the pair, insufficient for three received pipes.
        close(fill[--count]); close(fill[--count]);
        assert(eb_owner_start(endpoint,"c",1,second)==4);
        ping(first);
        while (count) close(fill[--count]);
        assert(!eb_owner_start(endpoint,"d",1,second));
        ping(second);
        for (int i=0;i<4;i++) close(second[i]);
    } else if (mask==1) {
        // Use a fresh owner with no asynchronous retirements from the
        // truncation test that could free descriptors after EMFILE.
        assert(eb_owner_start(endpoint,"F",1,second)==2);
        assert(eb_owner_start(endpoint,"e",1,second)==4);
        ping(first);
    }
    // Losing the shared endpoint must also wake the owner and join a
    // blocked observer, even while the per-helper channel is still open.
    if (mask==7) close(endpoint);
    else eb_owner_cancel(first[3]);
    int status;
    assert(!eb_owner_status(first[3],&status) && WIFSIGNALED(status) && WTERMSIG(status)==SIGKILL);
    for (int i=0;i<4;i++) close(first[i]);
    if (mask!=7) close(endpoint);
}

static void scenario(int mask) {
    alarm(8);
    for (int i=0;i<3;i++) if (mask&(1<<i)) close(i);
    unsigned char cookie[16]={1};
    int sockets[2];
    if (!mask) {
        signal(SIGCHLD,SIG_IGN);
        assert(eb_owner_pair(sockets,cookie)<0);
        signal(SIGCHLD,SIG_DFL);
    }
    assert(!eb_owner_pair(sockets,cookie));
    assert(sockets[0]>2 && sockets[1]>2);
    pid_t client=fork();
    assert(client>=0);
    if (!client) {
        close(sockets[0]);
        run_client(sockets[1],cookie,mask);
        _exit(0);
    }
    close(sockets[1]);
    eb_owner_loop(sockets[0],client,launch);
    int status;
    assert(waitpid(client,&status,0)==client && WIFEXITED(status) && !WEXITSTATUS(status));
    assert(waitpid(-1,&status,WNOHANG)==-1 && errno==ECHILD);
}

int main(int argc,char **argv) {
#if defined(__linux__) && defined(EB_TEST_FORCE_WAITID)
    // Match Zig's static TLS footprint even when testing with a C launcher.
    // glibc can reject pthread_create before clone if this does not fit.
    static _Thread_local volatile unsigned char signal_stack[256 * 1024];
    signal_stack[argc] = 1;
#endif
    if (argc==2 && !strcmp(argv[1],"echo")) {
        alarm(5);
        char c;
        while (read(0,&c,1)==1) if(write(1,&c,1)!=1) return 1;
        return 0;
    }
    assert(argc==1 && argv[0][0]=='/');
    self=argv[0];
    for (int mask=0;mask<8;mask++) {
        pid_t child=fork();
        assert(child>=0);
        if (!child) { scenario(mask); _exit(0); }
        int status;
        assert(waitpid(child,&status,0)==child && WIFEXITED(status) && !WEXITSTATUS(status));
    }
}
