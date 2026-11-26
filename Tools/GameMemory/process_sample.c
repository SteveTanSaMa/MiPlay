/* Read-only per-PID footprint. No task port, injection, signals, or relief. */
#include <errno.h>
#include <inttypes.h>
#include <libproc.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/proc.h>
#include <sys/proc_info.h>
#include <sys/resource.h>
#include <unistd.h>

static int failure(const char *reason) {
    printf("{\"version\":1,\"error\":\"%s\"}\n", reason);
    return 2;
}

int main(int argc, char **argv) {
    if (argc != 2) return failure("invalid_pid");
    char *end = NULL;
    errno = 0;
    long requested = strtol(argv[1], &end, 10);
    if (errno || !end || *end || requested <= 0 || requested > INT_MAX)
        return failure("invalid_pid");
    pid_t pid = (pid_t)requested;
    struct proc_bsdinfo before = {0}, after = {0};
    struct rusage_info_v0 usage = {0};
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &before, sizeof(before)) != sizeof(before))
        return failure("process_unavailable");
    if (before.pbi_uid != getuid() || before.pbi_ruid != getuid())
        return failure("owner_mismatch");
    if (before.pbi_status == SZOMB) return failure("process_exited");
    if (proc_pid_rusage(pid, RUSAGE_INFO_V0, (rusage_info_t *)&usage) != 0)
        return failure("sampling_failed");
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &after, sizeof(after)) != sizeof(after))
        return failure("process_unavailable");
    if (before.pbi_pid != after.pbi_pid || before.pbi_uid != after.pbi_uid ||
        before.pbi_ruid != after.pbi_ruid || before.pbi_start_tvsec != after.pbi_start_tvsec ||
        before.pbi_start_tvusec != after.pbi_start_tvusec)
        return failure("identity_changed");
    if (after.pbi_status == SZOMB || usage.ri_proc_exit_abstime != 0)
        return failure("process_exited");
    if (usage.ri_proc_start_abstime == 0 || before.pbi_start_tvusec >= 1000000 ||
        before.pbi_start_tvsec > (UINT64_MAX - 999999999) / 1000000000)
        return failure("identity_unavailable");
    uint64_t start_ns = before.pbi_start_tvsec * UINT64_C(1000000000)
        + before.pbi_start_tvusec * UINT64_C(1000);
    printf("{\"version\":1,\"pid\":%d,\"uid\":%u,\"process_start_unix_ns\":%" PRIu64
           ",\"process_start_abstime\":%" PRIu64 ",\"phys_footprint_bytes\":%" PRIu64
           ",\"resident_bytes\":%" PRIu64 "}\n",
           pid, (unsigned)before.pbi_uid, start_ns, usage.ri_proc_start_abstime,
           usage.ri_phys_footprint, usage.ri_resident_size);
    return 0;
}
