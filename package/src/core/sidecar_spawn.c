#ifndef _GNU_SOURCE
#define _GNU_SOURCE 1
#endif
#ifdef __APPLE__
#define _DARWIN_C_SOURCE 1
#endif
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <unistd.h>

// Reserve 0..2 for the child even when stdio was closed in the host.
// Only change flags on pipes we own. Never sweep the host's descriptor table.
static int make_pipe(int pair[2]) {
#ifdef __linux__
    if (pipe2(pair, O_CLOEXEC) < 0) return errno;
#else
    if (pipe(pair) < 0) return errno;
#endif
    for (int i = 0; i < 2; ++i) {
        if (pair[i] < 3) {
            int moved = fcntl(pair[i], F_DUPFD_CLOEXEC, 3);
            if (moved < 0) return errno;
            close(pair[i]);
            pair[i] = moved;
        }
#ifndef __linux__
        if (fcntl(pair[i], F_SETFD, FD_CLOEXEC) < 0) return errno;
#endif
    }
    return 0;
}

// On success transfer only the three parent ends to std.process.Child.
// Keep spawn attributes opaque to Zig (different ABI on Darwin and glibc).
__attribute__((visibility("hidden")))
int electrobun_sidecar_spawn(char *const argv[], char *const envp[], const char *cwd,
                             pid_t *pid, int parent[3]) {
    int pipes[3][2] = {{-1, -1}, {-1, -1}, {-1, -1}};
    posix_spawnattr_t attr;
    posix_spawn_file_actions_t actions;
    int result = posix_spawnattr_init(&attr);
    if (result) return result;
    result = posix_spawn_file_actions_init(&actions);
    if (result) goto destroy_attr;

    short flags = POSIX_SPAWN_SETPGROUP;
#ifdef __APPLE__
    flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
#endif
    result = posix_spawnattr_setflags(&attr, flags);
    if (result) goto cleanup;
    result = posix_spawnattr_setpgroup(&attr, 0);
    if (result) goto cleanup;
    result = posix_spawn_file_actions_addchdir_np(&actions, cwd);
    if (result) goto cleanup;
    // stdin reads from its pipe, stdout and stderr write to theirs.
    const int child_end[3] = {0, 1, 1};
    for (int i = 0; i < 3; ++i) {
        result = make_pipe(pipes[i]);
        if (result) goto cleanup;
        result = posix_spawn_file_actions_adddup2(&actions, pipes[i][child_end[i]], i);
        if (result) goto cleanup;
    }
#ifdef __linux__
    // Run after dup2, in the child. This includes unrelated descriptors
    // opened concurrently with the spawn.
    result = posix_spawn_file_actions_addclosefrom_np(&actions, 3);
    if (result) goto cleanup;
#endif
    result = posix_spawn(pid, argv[0], &actions, &attr, argv, envp);
    if (!result) {
        for (int i = 0; i < 3; ++i) {
            int end = 1 - child_end[i];
            parent[i] = pipes[i][end];
            pipes[i][end] = -1;
        }
    }

cleanup:
    for (int i = 0; i < 3; ++i)
        for (int j = 0; j < 2; ++j)
            if (pipes[i][j] >= 0) close(pipes[i][j]);
    posix_spawn_file_actions_destroy(&actions);
destroy_attr:
    posix_spawnattr_destroy(&attr);
    return result;
}
