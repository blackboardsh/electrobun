// Test only. Compile once as the ABI host and as a bounded private helper.
#include <assert.h>
#include <errno.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <time.h>
#include <unistd.h>

#define API(name, args) uint32_t (*name) args = dlsym(lib,"electrobunSidecar" #name); assert(name)
static double now(void) {
    struct timespec t;
    assert(!clock_gettime(CLOCK_MONOTONIC, &t));
    return t.tv_sec * 1000.0 + t.tv_nsec / 1e6;
}

static int helper(const char *lease) {
    assert(!getenv("PRIVATE_HOST_VALUE"));
    assert(!getenv("ELECTROBUN_SIDECAR_OWNER_V1"));
    if (!strcmp(lease,"echo")) {
        char byte;
        assert(read(0,&byte,1)==1);
        assert(write(2,&byte,1)==1);
        return 23;
    }
    assert(!strcmp(lease,"one") || !strcmp(lease,"two"));
    int fd = open(lease,O_CREAT|O_EXCL|O_RDWR,0600);
    assert(fd >= 0 && !flock(fd,LOCK_EX|LOCK_NB));
    pid_t child=fork();
    assert(child>=0);
    // A lock inherited by both processes is released only after both exit.
    // Neither depends on EOF, and even an orphan expires without intervention.
    alarm(5);
    if (child) {
        pid_t owner=getppid();
        assert(write(1,&owner,sizeof owner)==sizeof owner);
    }
    for (;;) pause();
}

// Use the real launcher's one-shot mailbox just like relaunch.zig. The
// replacement verifies that the previous generation released its helpers.
static int restart(const char *library) {
    const char *ticket=getenv("ELECTROBUN_RELAUNCH_V1");
    assert(ticket && ticket[26]==':' && strspn(ticket,"0123456789abcdef")==26);
    char name[64], json[256];
    assert(!strncmp(library,"./libElectrobunSidecars.",24));
    int n=snprintf(json,sizeof json,"[\"%s\",\"replacement\"]",library);
    assert(n>0 && (size_t)n<sizeof json);
    uint32_t header[2]={(uint32_t)getpid(),(uint32_t)n};
#ifdef __APPLE__
    snprintf(name,sizeof name,"/eb-%.26s",ticket);
    int fd=shm_open(name,O_RDWR|O_CREAT|O_EXCL,0600);
    assert(fd>=0 && !ftruncate(fd,65544));
    char *data=mmap(NULL,65544,PROT_WRITE|PROT_READ,MAP_SHARED,fd,0);
    assert(data!=MAP_FAILED);
    memcpy(data+8,json,n);
    memcpy(data,header,8);
    munmap(data,65544);
#else
    snprintf(name,sizeof name,"/dev/shm/eb-%.26s",ticket);
    int fd=open(name,O_RDWR|O_CREAT|O_EXCL,0600);
    assert(fd>=0 && pwrite(fd,json,n,8)==n && pwrite(fd,header,8,0)==8);
#endif
    close(fd);
    return 217;
}

static void old_leases_released(void) {
    const char *paths[]={"../Resources/sidecars/probe/one","../Resources/sidecars/probe/two"};
    for (int i=0;i<2;i++) {
        int fd=open(paths[i],O_RDONLY);
        assert(fd>=0 && !flock(fd, LOCK_EX|LOCK_NB));
        close(fd);
    }
}

int main(int argc, char **argv) {
    alarm(10);
    if (argc==2) return helper(argv[1]);
    assert(argc==3);
    const char *mode=argv[2];
    const int legacy=!strcmp(mode,"legacy") || !strcmp(mode,"oversized");
    if (!strcmp(mode,"fork")) {
        int lease=open("keeper",O_CREAT|O_EXCL|O_RDWR,0600);
        assert(lease>=0 && !flock(lease,LOCK_EX));
        pid_t keeper=fork();
        assert(keeper>=0);
        if (!keeper) {
            close(0); close(1); close(2);
            alarm(4);
            for (;;) pause(); // Intentionally retain every inherited non-stdio fd.
        }
        close(lease);
    }
    if (!strcmp(mode,"external")) {
        // An unrelated thread could consume any host child. This host has
        // no owner PID to wait on, signal, or reap.
        signal(SIGCHLD,SIG_IGN);
    }
    void *lib=dlopen(argv[1],RTLD_NOW|RTLD_LOCAL);
    assert(lib);
    API(Start,(const char *,uint32_t,uint64_t *));
    API(Read,(uint64_t,uint32_t,void *,uint32_t,uint32_t *));
    API(Write,(uint64_t,const void *,uint32_t,uint32_t *));
    API(Ready,(uint64_t,uint32_t));
    API(Wait,(uint64_t,uint32_t,uint32_t *,uint32_t *));
    API(Cancel,(uint64_t));
    API(Release,(uint64_t));
    API(Shutdown,(uint32_t));
    if (!strcmp(mode,"downgrade")) {
        assert(!rename("../Resources/legacy","../Resources/build.json"));
    }
    uint64_t id=0;
    const char *denied="{\"name\":\"absent\"}";
    if (!strcmp(mode,"unsupported")) return Start(denied,strlen(denied),&id)!=4 || id!=0;
    assert(Start(denied,strlen(denied),&id)==2 && !id);
    uint32_t used=0,kind=0,code=0;
    const char *echo="{\"name\":\"probe\",\"args\":[\"echo\"]}";
    if (!strcmp(mode,"missing")) return Start(echo,strlen(echo),&id)!=1 || id!=0;
    if (!strcmp(mode,"replaced") || !strcmp(mode,"downgrade")) {
        if (!strcmp(mode,"replaced")) assert(!rename("../Resources/replacement","../Resources/sidecars/sidecars.json"));
        assert(Start(echo,strlen(echo),&id)==1 && !id);
        puts("generation rejected");
        return 0;
    }
    if (!strcmp(mode,"replacement")) old_leases_released();
    double initial = now();
    uint32_t started=Start(echo,strlen(echo),&id);
    if (started) fprintf(stderr,"%s echo start status=%u owner ticket present=%d\n",
                        mode,started,getenv("ELECTROBUN_SIDECAR_OWNER_V1")!=NULL);
    assert(!started);
    printf("cold start %.3f ms\n", now()-initial);
    assert(!Write(id,"!",1,&used) && used==1);
    char byte=0;
    assert(!Ready(id,2));
    assert(!Read(id,2,&byte,1,&used) && used==1 && byte=='!');
    assert(!Wait(id,3000,&kind,&code) && kind==1 && code==23);
    assert(!Release(id));
    if (!strcmp(mode,"replacement")) {
        puts("replacement generation ok");
        return Shutdown(0)!=0;
    }
    pid_t owner=0;
    for (int i=0;i<2;i++) {
        char request[128];
        int n=snprintf(request,sizeof request,"{\"name\":\"probe\",\"args\":[\"%s\"]}",i?"two":"one");
        double t=now();
        assert(!Start(request,n,&id));
        printf("warm start %.3f ms\n",now()-t);
        assert(!Ready(id,1));
        pid_t parent;
        assert(!Read(id,1,&parent,sizeof parent,&used) && used==sizeof parent);
        assert(parent==(legacy?getpid():getppid()));
        if (i) assert(parent==owner);
        owner=parent;
    }
    printf("ready %d\n",owner);
    fflush(stdout);
    if (!strcmp(mode,"restart")) return restart(argv[1]);
    if (!strcmp(mode,"crash") || !strcmp(mode,"fork")) raise(SIGKILL); // Only this host, never a supplied PID.
    assert(!Cancel(id));
    assert(!Wait(id,3000,&kind,&code) && kind==2 && code==SIGKILL);
    assert(!Release(id));
    assert(Cancel(id)==6);
    assert(!Shutdown(0));
    assert(!Shutdown(0));
    return 0;
}
