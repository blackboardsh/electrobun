// Stay alive even on stdin EOF. Approved quit must terminate and reap us.
#include <stdint.h>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

int main(void) {
    HANDLE out = GetStdHandle(STD_OUTPUT_HANDLE);
    DWORD pid = GetCurrentProcessId(), n;
    if (!WriteFile(out, &pid, sizeof(pid), &n, NULL) || n != sizeof(pid)) return 1;
    unsigned char byte;
    if (ReadFile(GetStdHandle(STD_INPUT_HANDLE), &byte, 1, &n, NULL) && n == 1 &&
        (!WriteFile(out, &byte, 1, &n, NULL) || n != 1)) return 2;
    Sleep(30000);
    return 3;
}
#else
#include <unistd.h>

int main(void) {
    alarm(30);
    uint32_t pid = getpid();
    if (write(1, &pid, sizeof(pid)) != sizeof(pid)) return 1;
    unsigned char byte;
    if (read(0, &byte, 1) == 1 && write(1, &byte, 1) != 1) return 2;
    for (;;) pause();
}
#endif
