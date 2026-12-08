/* Keep libc's stat/statvfs ABI outside Zig. Every query stays bound to the
 * already-open directory used for handle-relative snapshot writes. */
#include <stdint.h>
#include <sys/stat.h>
#include <sys/statvfs.h>

int electrobun_update_snapshot_space(
    int fd,
    uint64_t *available_units,
    uint64_t *fragment_size,
    uint64_t *volume_id,
    int *volume_id_known
) {
    struct statvfs space;
    struct stat identity;

    *volume_id_known = 0;
    if (fstatvfs(fd, &space) != 0) return 0;
    *available_units = (uint64_t)space.f_bavail;
    *fragment_size = (uint64_t)space.f_frsize;
    if (fstat(fd, &identity) == 0) {
        *volume_id = (uint64_t)identity.st_dev;
        *volume_id_known = 1;
    }
    return 1;
}
