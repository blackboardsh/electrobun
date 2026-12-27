// Stay alive even on stdin EOF. Approved quit must terminate and reap us.
#include <stdint.h>
#include <unistd.h>

int main(void) {
    alarm(30);
    uint32_t pid = getpid();
    if (write(1, &pid, sizeof(pid)) != sizeof(pid)) return 1;
    unsigned char byte;
    if (read(0, &byte, 1) == 1 && write(1, &byte, 1) != 1) return 2;
    for (;;) pause();
}
