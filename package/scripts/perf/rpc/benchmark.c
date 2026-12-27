// A real main queue and clock, with a simulated guest and page.
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <libproc.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

extern void nativeSetup(void);
extern uint64_t nativeTicks(void);
extern uint64_t nativeEvents(void);
extern void nativeRequest(int view, int id, int delay);
extern void nativeDelete(void);

struct sample {
    uint64_t wall, cpu, wake, idle, ticks, events, switches;
};
static struct sample begin;
static unsigned registrations, cancellations, deletions, replies, width;
static int silence, delayed, burst, done;

static struct sample read_sample(void) {
    struct rusage_info_v4 r;
    struct rusage ru;
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&r) || getrusage(RUSAGE_SELF, &ru)) {
        perror("rusage");
        exit(1);
    }
    return (struct sample){
        .wall = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW),
        .cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID),
        .wake = r.ri_interrupt_wkups, .idle = r.ri_pkg_idle_wkups,
        .ticks = nativeTicks(), .events = nativeEvents(),
        .switches = ru.ru_nvcsw + ru.ru_nivcsw,
    };
}

static void post(unsigned ms, dispatch_function_t work) {
    dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (int64_t)ms * NSEC_PER_MSEC),
                     dispatch_get_main_queue(), NULL, work);
}

static void finish(void *unused) {
    (void)unused;
    struct sample end = read_sample();
    printf("%u,%u,%u,%llu,%llu,%llu,%llu,%llu,%llu,%llu\n",
           registrations, cancellations, deletions, end.wall - begin.wall,
           end.cpu - begin.cpu, end.wake - begin.wake, end.idle - begin.idle,
           end.ticks - begin.ticks, end.events - begin.events, end.switches - begin.switches);
    done = 1;
    CFRunLoopStop(CFRunLoopGetMain());
}

static void issue(int delay) {
    for (unsigned i = 1; i <= width; i++) {
        nativeRequest(1, i, delay);
        if (delay) registrations++;
        else cancellations++;
    }
}

static void reply(void *unused) {
    (void)unused;
    issue(0);
    if (++replies == 500 || delayed) post(60, finish);
    else {
        issue(5000);
        post(1, reply);
    }
}

static void delete_view(void *unused) {
    (void)unused;
    nativeDelete();
    deletions++;
}

static void start(void *unused) {
    (void)unused;
    begin = read_sample();
    if (silence) {
        for (int view = 1; view <= 2; view++) {
            nativeRequest(view, 1, 5000);
            registrations++;
        }
        post(5, delete_view);
        post(5600, finish);
    } else if (burst) {
        for (unsigned i = 0; i < 64000 / width; i++) {
            issue(5000);
            issue(0);
        }
        // Include maintenance posted to this queue during the burst on both sides.
        dispatch_async_f(dispatch_get_main_queue(), NULL, finish);
    } else {
        issue(5000);
        post(delayed ? 1000 : 1, reply);
    }
}

int main(int argc, char **argv) {
    if (argc != 2) return 1;
    const char *scenario = argv[1];
    silence = !strcmp(scenario, "silent");
    delayed = !strcmp(scenario, "delayed");
    burst = !strcmp(scenario, "burst1") || !strcmp(scenario, "burst32");
    if (!silence && !delayed && !burst && strcmp(scenario, "rapid1") && strcmp(scenario, "rapid32")) return 1;
    width = strstr(scenario, "32") ? 32 : 1;
    nativeSetup();
    for (int i = 0; i < 100; i++) {
        nativeRequest(1, 1, 5000);
        nativeRequest(1, 1, 0);
    }
    (void)read_sample();
    post(100, start);
    while (!done) {
        if (CFRunLoopRunInMode(kCFRunLoopDefaultMode, 30, false) == kCFRunLoopRunTimedOut && !done) return 3;
    }
    return 0;
}
