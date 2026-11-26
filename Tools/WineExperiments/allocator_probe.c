// Synthetic native allocation churn. Build and run in separate processes for each libmalloc mode.
#include <libproc.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

enum { block_count = 16384, round_count = 8, max_block_size = 32768 };
static const size_t sizes[] = {96, 256, 1024, 4096, 16384, max_block_size};
static unsigned char pattern[max_block_size];
static void *blocks[block_count];

static uint64_t footprint(void) {
    struct rusage_info_v0 usage;
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V0, (rusage_info_t *)&usage)) {
        perror("proc_pid_rusage");
        exit(1);
    }
    return usage.ri_phys_footprint;
}

static double seconds(void) {
    struct timespec time;
    if (clock_gettime(CLOCK_MONOTONIC, &time)) {
        perror("clock_gettime");
        exit(1);
    }
    return time.tv_sec + time.tv_nsec * 1e-9;
}

int main(void) {
    uint32_t seed = 1;
    for (size_t i = 0; i < sizeof(pattern); i++) {
        seed = seed * 1664525u + 1013904223u;
        pattern[i] = (unsigned char)(seed >> 24);
    }

    uint64_t peak = footprint(), partial_sum = 0;
    double start = seconds();
    for (unsigned round = 0; round < round_count; round++) {
        uint32_t state = 1 + round;
        for (size_t i = 0; i < block_count; i++) {
            state = state * 1664525u + 1013904223u;
            size_t size = sizes[(state >> 16) % (sizeof(sizes) / sizeof(sizes[0]))];
            blocks[i] = malloc(size);
            if (!blocks[i]) return 2;
            memcpy(blocks[i], pattern, size);
        }
        uint64_t used = footprint();
        if (used > peak) peak = used;
        for (size_t i = 0; i < block_count; i++) {
            if (i % 8 != 0) free(blocks[i]);
        }
        partial_sum += footprint();
        for (size_t i = 0; i < block_count; i += 8) {
            if (memcmp(blocks[i], pattern, sizes[0]) != 0) return 3;
            free(blocks[i]);
        }
    }
    double elapsed = seconds() - start;
    usleep(100000);
    printf("{\"peak_bytes\":%llu,\"partially_freed_mean_bytes\":%llu,"
           "\"end_bytes\":%llu,\"workload_seconds\":%.6f}\n",
           peak, partial_sum / round_count, footprint(), elapsed);
    return 0;
}
