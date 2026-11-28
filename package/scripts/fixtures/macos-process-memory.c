#include <errno.h>
#include <inttypes.h>
#include <libproc.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>

int main(int argc, char **argv) {
  if (argc != 2) {
    fprintf(stderr, "usage: macos-process-memory <pid>\n");
    return 2;
  }
  char *end = NULL;
  errno = 0;
  const long pid = strtol(argv[1], &end, 10);
  if (errno || !end || *end || pid <= 0 || pid > INT_MAX) {
    fprintf(stderr, "invalid pid\n");
    return 2;
  }
  struct rusage_info_v4 usage = {0};
  if (proc_pid_rusage((int)pid, RUSAGE_INFO_V4, (rusage_info_t *)&usage) != 0) {
    perror("proc_pid_rusage");
    return 1;
  }
  printf("{\"pid\":%ld,\"startTime\":\"%" PRIu64 "\",\"footprintBytes\":%" PRIu64 ",\"residentBytes\":%" PRIu64 "}\n",
         pid, usage.ri_proc_start_abstime, usage.ri_phys_footprint, usage.ri_resident_size);
  return 0;
}
