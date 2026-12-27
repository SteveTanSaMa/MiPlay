#ifndef MIPLAY_ZSTD_STREAM_H
#define MIPLAY_ZSTD_STREAM_H

#include <stddef.h>

/* Streaming ABI provided by the bundled zstddeclib.c. */
typedef struct ZSTD_DCtx_s ZSTD_DCtx;
typedef struct { const void *src; size_t size; size_t pos; } ZSTD_inBuffer;
typedef struct { void *dst; size_t size; size_t pos; } ZSTD_outBuffer;
extern ZSTD_DCtx *ZSTD_createDStream(void);
extern size_t ZSTD_freeDStream(ZSTD_DCtx *);
extern size_t ZSTD_decompressStream(ZSTD_DCtx *, ZSTD_outBuffer *, ZSTD_inBuffer *);
extern size_t ZSTD_DCtx_setParameter(ZSTD_DCtx *, int, int);
extern unsigned ZSTD_isError(size_t);

#endif
