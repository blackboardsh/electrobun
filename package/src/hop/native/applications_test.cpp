// Run in an interactive Windows desktop or an isolated Linux XDG fixture.
// On Windows intercept ShellExecuteExW to check the registered PIDL without
// opening an arbitrary installed application.
#include <assert.h>
#include <stdio.h>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <shlobj.h>
#include <shellapi.h>
static int launches;
static BOOL WINAPI inspectLaunch(SHELLEXECUTEINFOW *action) {
    assert(action->lpIDList && (action->fMask & SEE_MASK_IDLIST));
    assert(!action->lpFile && !action->lpParameters);
    ++launches;
    return TRUE;
}
#define ShellExecuteExW inspectLaunch
#endif
#include "applications.h"

int main() {
    const uint8_t test[] = "Spark fixture";
    SparkApplications::Selection s{test, sizeof(test)-1, nullptr, 0};
    assert(s.visit("Spark fixture"));
    assert(!s.visit("Spark fixture --debug"));
    assert(!s.visit("Spark fixture\n"));
    assert(!s.visit("/tmp/Spark fixture"));

    uint8_t out[65537];
    int32_t n = hopApplicationNames(out, 65536);
    assert(n > 0 && n <= 65536);
    out[n] = 0;
    assert(!strchr((char *)out, '\r'));
    assert(!strstr((char *)out, "\n\n"));
    printf("%d bytes of application names\n", n);
    uint8_t shortBuffer[] = {42, 42};
    assert(hopApplicationNames(shortBuffer, 1) <= 1 && shortBuffer[1] == 42);

#ifdef _WIN32
    const uint8_t unknown[] = "fake/path\nno launch";
    hopLaunchApplication(unknown, sizeof(unknown)-1);
    assert(!launches);
    hopLaunchApplication(out, strcspn((char *)out, "\n"));
    assert(launches == 1);
#else
    assert(!strcmp((char *)out, "Spark fixture"));
    hopLaunchApplication(test, sizeof(test)-1);
#endif
}
