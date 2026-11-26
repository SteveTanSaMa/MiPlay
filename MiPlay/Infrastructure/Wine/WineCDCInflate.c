#include <errno.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <unistd.h>

// These streaming entry points come from the Zstandard decoder bundled with MiPlay.
typedef struct ZSTD_DCtx_s ZSTD_DCtx;
typedef struct { const void *src; size_t size; size_t pos; } ZSTD_inBuffer;
typedef struct { void *dst; size_t size; size_t pos; } ZSTD_outBuffer;
extern ZSTD_DCtx *ZSTD_createDStream(void);
extern size_t ZSTD_freeDStream(ZSTD_DCtx *);
extern size_t ZSTD_DCtx_setParameter(ZSTD_DCtx *, int, int);
extern size_t ZSTD_decompressStream(ZSTD_DCtx *, ZSTD_outBuffer *, ZSTD_inBuffer *);
extern unsigned ZSTD_isError(size_t);

typedef int (*MPWineCDCInput)(void *, const void *, size_t);

static int write_all(int fd, const unsigned char *bytes, size_t size) {
    while (size != 0) {
        ssize_t written = write(fd, bytes, size);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) return written < 0 ? errno : EIO;
        bytes += written;
        size -= (size_t)written;
    }
    return 0;
}

// Accept exactly one frame. The callback verifies the actual compressed bytes
// used by the decoder, even if the supplying pathname is replaced mid-read.
int miplay_wine_cdc_inflate(int input, int output, int64_t maximum_output,
                          int64_t expected_input, MPWineCDCInput inspect,
                          void *context) {
    const size_t capacity = 128 * 1024;
    const int window_log_max_parameter = 100; // ZSTD_d_windowLogMax
    const int maximum_window_log = 25;        // 32 MiB
    unsigned char *buffer = malloc(2 * capacity);
    ZSTD_DCtx *stream = ZSTD_createDStream();
    if (!buffer || !stream) {
        free(buffer);
        ZSTD_freeDStream(stream);
        return ENOMEM;
    }
    int result = 0;
    int64_t input_bytes = 0;
    int64_t output_bytes = 0;
    size_t remaining = ZSTD_DCtx_setParameter(stream, window_log_max_parameter, maximum_window_log);
    if (ZSTD_isError(remaining)) {
        result = EILSEQ;
        goto done;
    }
    int finished = 0;
    for (;;) {
        ssize_t count;
        do { count = read(input, buffer, capacity); } while (count < 0 && errno == EINTR);
        if (count < 0) { result = errno; break; }
        if (count == 0) {
            if (!finished || input_bytes != expected_input) result = EILSEQ;
            break;
        }
        if (finished || count > expected_input - input_bytes) { result = EILSEQ; break; }
        input_bytes += count;
        result = inspect(context, buffer, (size_t)count);
        if (result) break;

        ZSTD_inBuffer source = { buffer, (size_t)count, 0 };
        do {
            const size_t previous = source.pos;
            ZSTD_outBuffer destination = { buffer + capacity, capacity, 0 };
            remaining = ZSTD_decompressStream(stream, &destination, &source);
            if (ZSTD_isError(remaining)) { result = EILSEQ; goto done; }
            if ((int64_t)destination.pos > maximum_output - output_bytes) {
                result = EFBIG;
                goto done;
            }
            result = write_all(output, destination.dst, destination.pos);
            if (result) goto done;
            output_bytes += (int64_t)destination.pos;
            if (remaining == 0) {
                if (source.pos != source.size) { result = EILSEQ; goto done; }
                finished = 1;
                break;
            }
            // The decoder consumed its input and has no buffered output.
            if (source.pos == previous && destination.pos == 0) {
                if (source.pos != source.size) { result = EILSEQ; goto done; }
                break;
            }
            if (source.pos == source.size && destination.pos < destination.size) break;
        } while (1);
    }

done:
    free(buffer);
    ZSTD_freeDStream(stream);
    return result;
}
