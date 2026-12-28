// The installed executable, not its caller, identifies the running release.
// All six fixture targets use little-endian 32-bit process IDs.
#include <stdint.h>
#include <string.h>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <unistd.h>
#endif

int main(void) {
    _Static_assert(sizeof(WITNESS_VERSION) == 6, "fixture versions must be five bytes");
    unsigned char reply[10] = WITNESS_VERSION;
#ifdef _WIN32
    uint32_t pid = GetCurrentProcessId();
    DWORD n;
    memcpy(reply + 6, &pid, sizeof(pid));
    while (ReadFile(GetStdHandle(STD_INPUT_HANDLE), reply + 5, 1, &n, NULL) && n == 1) {
        if (!WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), reply, sizeof(reply), &n, NULL) || n != sizeof(reply)) return 1;
    }
    // Closing the pipes alone must not satisfy the supervisor cleanup check.
    Sleep(120000);
#else
    uint32_t pid = getpid();
    memcpy(reply + 6, &pid, sizeof(pid));
    while (read(0, reply + 5, 1) == 1) {
        if (write(1, reply, sizeof(reply)) != sizeof(reply)) return 1;
    }
    sleep(120);
#endif
    return 2;
}
