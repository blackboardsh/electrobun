#define WIN32_LEAN_AND_MEAN
#define _WIN32_WINNT 0x0A00
#include <windows.h>
#include <stdlib.h>
#include <wchar.h>

/* Private HTTP subprocess. Assign the noninherited kill-on-close job atomically
 * at CreateProcess, so even abrupt owner termination cannot orphan a worker. */
typedef struct {
    HANDLE process;
    HANDLE job;
    HANDLE input;
    HANDLE output;
    HANDLE error;
} electrobun_http_child;

static void close_handle(HANDLE *handle) {
    if (*handle) CloseHandle(*handle);
    *handle = NULL;
}

DWORD electrobun_http_spawn(const wchar_t *executable, const wchar_t *mode,
                           electrobun_http_child *child) {
    HANDLE input_read = NULL, output_write = NULL, error_write = NULL;
    SECURITY_ATTRIBUTES security = { sizeof(security), NULL, TRUE };
    STARTUPINFOEXW startup = {0};
    PROCESS_INFORMATION process = {0};
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {0};
    SIZE_T attribute_size = 0;
    DWORD failure = ERROR_NOT_ENOUGH_MEMORY;
    BOOL attributes_initialized = FALSE;
    wchar_t *command = NULL;
    ZeroMemory(child, sizeof(*child));
    startup.StartupInfo.cb = sizeof(startup);

    child->job = CreateJobObjectW(NULL, NULL);
    if (!child->job) goto system_failure;
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (!SetInformationJobObject(child->job, JobObjectExtendedLimitInformation,
                                 &limits, sizeof(limits))) goto system_failure;
    if (!CreatePipe(&input_read, &child->input, &security, 4096) ||
        !CreatePipe(&child->output, &output_write, &security, 0) ||
        !CreatePipe(&child->error, &error_write, &security, 0)) goto system_failure;
    if (!SetHandleInformation(child->input, HANDLE_FLAG_INHERIT, 0) ||
        !SetHandleInformation(child->output, HANDLE_FLAG_INHERIT, 0) ||
        !SetHandleInformation(child->error, HANDLE_FLAG_INHERIT, 0)) goto system_failure;

    InitializeProcThreadAttributeList(NULL, 2, 0, &attribute_size);
    startup.lpAttributeList = malloc(attribute_size);
    if (!startup.lpAttributeList) goto cleanup;
    if (!InitializeProcThreadAttributeList(startup.lpAttributeList, 2, 0,
                                           &attribute_size)) goto system_failure;
    attributes_initialized = TRUE;
    HANDLE inherited[] = { input_read, output_write, error_write };
    if (!UpdateProcThreadAttribute(startup.lpAttributeList, 0,
            PROC_THREAD_ATTRIBUTE_HANDLE_LIST, inherited, sizeof(inherited), NULL, NULL) ||
        !UpdateProcThreadAttribute(startup.lpAttributeList, 0,
            PROC_THREAD_ATTRIBUTE_JOB_LIST, &child->job, sizeof(child->job), NULL, NULL))
        goto system_failure;
    startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    startup.StartupInfo.hStdInput = input_read;
    startup.StartupInfo.hStdOutput = output_write;
    startup.StartupInfo.hStdError = error_write;
    const size_t command_count = wcslen(executable) + wcslen(mode) + 5;
    command = malloc(command_count * sizeof(wchar_t));
    if (!command) goto cleanup;
    /* Both strings are internal: a canonical executable path and a fixed mode.
     * Windows paths cannot contain quotes; mode never contains user input. */
    if (wcschr(executable, L'"') || wcschr(mode, L'"') || wcschr(mode, L' ')) {
        failure = ERROR_INVALID_PARAMETER;
        goto cleanup;
    }
    swprintf(command, command_count, L"\"%ls\" %ls", executable, mode);
    if (!CreateProcessW(executable, command, NULL, NULL, TRUE,
            CREATE_NO_WINDOW | EXTENDED_STARTUPINFO_PRESENT,
            NULL, NULL, &startup.StartupInfo, &process)) goto system_failure;
    child->process = process.hProcess;
    CloseHandle(process.hThread);
    failure = ERROR_SUCCESS;
    goto cleanup;

system_failure:
    failure = GetLastError();
cleanup:
    close_handle(&input_read);
    close_handle(&output_write);
    close_handle(&error_write);
    if (attributes_initialized) DeleteProcThreadAttributeList(startup.lpAttributeList);
    free(startup.lpAttributeList);
    free(command);
    if (failure != ERROR_SUCCESS) {
        close_handle(&child->input);
        close_handle(&child->output);
        close_handle(&child->error);
        close_handle(&child->process);
        close_handle(&child->job);
    }
    return failure;
}

/* Poll without releasing the process handle. Only the Zig owner disposes it,
 * after joining all tasks that can use the handle or pipes. */
DWORD electrobun_http_poll(HANDLE process, DWORD *exit_code) {
    DWORD result = WaitForSingleObject(process, 0);
    if (result == WAIT_TIMEOUT) return 1;
    if (result != WAIT_OBJECT_0 || !GetExitCodeProcess(process, exit_code)) return 2;
    return 0;
}

void electrobun_http_terminate(electrobun_http_child *child) {
    if (!child->process) return;
    /* A completed worker retains its real status when its job is terminated.
     * Only this owner can close its handle: no PID reuse or waiter races. */
    if (child->job) TerminateJobObject(child->job, 1);
    if (WaitForSingleObject(child->process, 5000) == WAIT_OBJECT_0) return;
    TerminateProcess(child->process, 1);
    close_handle(&child->job); /* independent kill-on-close fallback */
    if (WaitForSingleObject(child->process, 5000) == WAIT_OBJECT_0) return;
    /* This module is linked only into disposable executables, never Core.
     * Returning would leave live pipe tasks referring to caller-owned memory.
     * Even failed OS termination must not turn cleanup into an infinite wait. */
    /* 126 distinguishes an unreapable worker from normal transport failure.
     * Do not write to stderr here: a full pipe could itself block forever. */
    TerminateProcess(GetCurrentProcess(), 126);
    ExitProcess(126);
}

void electrobun_http_close(electrobun_http_child *child) {
    close_handle(&child->input);
    close_handle(&child->output);
    close_handle(&child->error);
    close_handle(&child->process);
    close_handle(&child->job);
}
