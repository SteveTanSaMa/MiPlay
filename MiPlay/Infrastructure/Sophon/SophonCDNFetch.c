#include <arpa/inet.h>
#include <curl/curl.h>
#include <limits.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

typedef int (*MPCancelled)(void *);
typedef int (*MPHeaders)(void *, long, const char *, const char *, const char *, int64_t, size_t *);

// An easy handle owns its own connection cache. Reuse it only for the same
// verified hostname and selected address, including after a new DNS ranking.
enum { poolSize = 16, hostCapacity = 256 };
typedef struct {
    CURL *easy;
    char host[hostCapacity];
    char address[INET6_ADDRSTRLEN];
    uint64_t used;
} MPConnection;

static pthread_mutex_t poolLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_once_t curlOnce = PTHREAD_ONCE_INIT;
static CURLcode initialization;
static MPConnection pool[poolSize];
static uint64_t lastUse;

static void mp_init_curl(void) { initialization = curl_global_init(CURL_GLOBAL_DEFAULT); }

static CURL *mp_checkout(const char *host, const char *address) {
    CURL *easy = NULL;
    pthread_mutex_lock(&poolLock);
    for (size_t i = 0; i < poolSize; ++i) {
        if (pool[i].easy && !strcasecmp(pool[i].host, host) && !strcmp(pool[i].address, address)) {
            easy = pool[i].easy;
            pool[i].easy = NULL;
            break;
        }
    }
    pthread_mutex_unlock(&poolLock);
    return easy ? easy : curl_easy_init();
}

static void mp_checkin(CURL *easy, const char *host, const char *address) {
    curl_easy_reset(easy);
    pthread_mutex_lock(&poolLock);
    size_t slot = 0;
    for (size_t i = 0; i < poolSize; ++i) {
        if (!pool[i].easy) { slot = i; break; }
        if (pool[i].used < pool[slot].used) slot = i;
    }
    CURL *old = pool[slot].easy;
    pool[slot].easy = easy;
    pool[slot].used = ++lastUse;
    strlcpy(pool[slot].host, host, sizeof(pool[slot].host));
    strlcpy(pool[slot].address, address, sizeof(pool[slot].address));
    pthread_mutex_unlock(&poolLock);
    if (old) curl_easy_cleanup(old);
}

typedef struct {
    void *context;
    MPCancelled cancelled;
    MPHeaders headers;
    long status;
    char range[128];
    char encoding[64];
    char etag[512];
    int sawETag;
    int64_t contentLength;
    int accepted;
    unsigned char *data;
    size_t size;
    size_t capacity;
    size_t limit;
} MPTransfer;

static int mp_decimal(const char *bytes, size_t length, int64_t *value) {
    if (!length) return 0;
    int64_t number = 0;
    for (size_t i = 0; i < length; ++i) {
        int digit = bytes[i] - '0';
        if (digit < 0 || digit > 9 || number > (INT64_MAX - digit) / 10) return 0;
        number = number * 10 + digit;
    }
    *value = number;
    return 1;
}

static int mp_field(const char *bytes, size_t length, char *dest, size_t capacity) {
    if (dest[0] || !length || length >= capacity || memchr(bytes, '\0', length)) return 0;
    memcpy(dest, bytes, length);
    dest[length] = '\0';
    return 1;
}

static size_t mp_header(char *bytes, size_t size, size_t count, void *opaque) {
    MPTransfer *t = opaque;
    size_t n = size * count;
    if (n >= 5 && !memcmp(bytes, "HTTP/", 5)) {
        const char *space = memchr(bytes, ' ', n);
        int64_t status;
        if (t->accepted || !space || bytes + n - space < 4 || !mp_decimal(space + 1, 3, &status)) return 0;
        t->status = (long)status;
        t->range[0] = t->encoding[0] = t->etag[0] = '\0';
        t->sawETag = 0;
        t->contentLength = -1;
        return n;
    }
    if (t->accepted) return n; // Trailers cannot change the accepted response.
    size_t length = n;
    while (length && (bytes[length - 1] == '\r' || bytes[length - 1] == '\n')) --length;
    if (!length) {
        if (t->status >= 100 && t->status < 200) return n;
        size_t limit = t->limit;
        if (t->status < 200 || !t->headers(t->context, t->status, t->range, t->encoding, t->etag, t->contentLength, &limit)
            || limit > t->limit || (t->contentLength >= 0 && (uint64_t)t->contentLength > limit)) return 0;
        t->limit = limit;
        t->accepted = 1;
        return n;
    }
    const char *colon = memchr(bytes, ':', length);
    if (!colon) return 0;
    size_t key = (size_t)(colon - bytes);
    const char *start = colon + 1, *end = bytes + length;
    while (start < end && (*start == ' ' || *start == '\t')) ++start;
    while (end > start && (end[-1] == ' ' || end[-1] == '\t')) --end;
    size_t len = (size_t)(end - start);
    if (key == 13 && !strncasecmp(bytes, "Content-Range", key)) {
        if (!mp_field(start, len, t->range, sizeof(t->range))) return 0;
    } else if (key == 16 && !strncasecmp(bytes, "Content-Encoding", key)) {
        if (!mp_field(start, len, t->encoding, sizeof(t->encoding))) return 0;
    } else if (key == 4 && !strncasecmp(bytes, "ETag", key)) {
        // A repeated or oversized validator is unusable for If-Range.
        if (t->sawETag || !mp_field(start, len, t->etag, sizeof(t->etag))) t->etag[0] = '\0';
        for (size_t i = 0; t->etag[i]; ++i) {
            if ((unsigned char)t->etag[i] < 32 || (unsigned char)t->etag[i] > 126) { t->etag[0] = '\0'; break; }
        }
        t->sawETag = 1;
    } else if (key == 14 && !strncasecmp(bytes, "Content-Length", key)) {
        int64_t value;
        if (!mp_decimal(start, len, &value) || (t->contentLength >= 0 && value != t->contentLength)) return 0;
        t->contentLength = value;
    }
    return n;
}

static size_t mp_body(char *bytes, size_t size, size_t count, void *opaque) {
    MPTransfer *t = opaque;
    size_t n = size * count;
    if (!t->accepted || n > t->limit - t->size || (t->cancelled && t->cancelled(t->context))) return 0;
    if (!n) return 0;
    size_t needed = t->size + n;
    if (needed > t->capacity) {
        size_t capacity;
        if (t->contentLength >= 0) capacity = (size_t)t->contentLength;
        else capacity = t->capacity > t->limit / 2 ? t->limit : t->capacity * 2;
        if (capacity < needed) capacity = needed;
        unsigned char *data = realloc(t->data, capacity);
        if (!data) return 0;
        t->data = data;
        t->capacity = capacity;
    }
    memcpy(t->data + t->size, bytes, n);
    t->size = needed;
    return n;
}

static int mp_progress(void *opaque, curl_off_t total, curl_off_t received, curl_off_t up, curl_off_t sent) {
    (void)total; (void)received; (void)up; (void)sent;
    MPTransfer *t = opaque;
    return t->cancelled && t->cancelled(t->context);
}

static int mp_part_matches(CURLU *url, CURLUPart part, const char *expected, unsigned int flags) {
    char *value = NULL;
    CURLUcode rc = curl_url_get(url, part, &value, flags);
    int match = rc == CURLUE_OK && !strcasecmp(value, expected);
    curl_free(value);
    return match;
}

// Returns a CURLcode. Callers own *body on success; no partial body escapes on
// failure. Each request preserves the official HTTPS hostname for TLS and HTTP.
// The Swift layer enables node selection only when the system route allows it.
int miplay_cdn_fetch(const char *url, const char *host, const char *address, const char *range, const char *ifRange,
                     size_t limit, int timeoutSeconds, void *context, MPCancelled cancelled, MPHeaders onHeaders,
                     unsigned char **body, size_t *length) {
    if (!body || !length) return CURLE_BAD_FUNCTION_ARGUMENT;
    *body = NULL;
    *length = 0;
    if (!url || !host || !address || !onHeaders || !*host || strlen(host) >= hostCapacity
        || strlen(address) >= INET6_ADDRSTRLEN || timeoutSeconds < 1) return CURLE_BAD_FUNCTION_ARGUMENT;
    struct in6_addr numericAddress;
    int family = inet_pton(AF_INET, address, &numericAddress) == 1 ? AF_INET : AF_INET6;
    if (family == AF_INET6 && inet_pton(AF_INET6, address, &numericAddress) != 1) return CURLE_BAD_FUNCTION_ARGUMENT;
    if (range && (!*range || strspn(range, "0123456789-") != strlen(range))) return CURLE_BAD_FUNCTION_ARGUMENT;
    char ifRangeHeader[sizeof("If-Range: ") + sizeof(((MPTransfer *)0)->etag)];
    if (ifRange) {
        size_t n = strnlen(ifRange, sizeof(((MPTransfer *)0)->etag));
        if (!range || n < 2 || n >= sizeof(((MPTransfer *)0)->etag) || ifRange[0] != '"' || ifRange[n-1] != '"')
            return CURLE_BAD_FUNCTION_ARGUMENT;
        for (size_t i = 1; i < n - 1; ++i) {
            unsigned char c = (unsigned char)ifRange[i];
            if (c < 0x21 || c > 0x7e || c == '"') return CURLE_BAD_FUNCTION_ARGUMENT;
        }
        snprintf(ifRangeHeader, sizeof(ifRangeHeader), "If-Range: %s", ifRange);
    }
    if (cancelled && cancelled(context)) return CURLE_ABORTED_BY_CALLBACK;
    pthread_once(&curlOnce, mp_init_curl);
    if (initialization != CURLE_OK) return (int)initialization;

    CURLU *parsed = curl_url();
    if (!parsed) return CURLE_OUT_OF_MEMORY;
    int allowed = curl_url_set(parsed, CURLUPART_URL, url, CURLU_DISALLOW_USER) == CURLUE_OK
        && mp_part_matches(parsed, CURLUPART_SCHEME, "https", 0)
        && mp_part_matches(parsed, CURLUPART_HOST, host, 0)
        && mp_part_matches(parsed, CURLUPART_PORT, "443", CURLU_DEFAULT_PORT);
    curl_url_cleanup(parsed);
    if (!allowed) return CURLE_URL_MALFORMAT;

    char mapping[hostCapacity + INET6_ADDRSTRLEN + 10];
    snprintf(mapping, sizeof(mapping), family == AF_INET ? "%s:443:%s" : "%s:443:[%s]", host, address);
    struct curl_slist *resolve = curl_slist_append(NULL, mapping);
    if (!resolve) return CURLE_OUT_OF_MEMORY;
    struct curl_slist *headers = ifRange ? curl_slist_append(NULL, ifRangeHeader) : NULL;
    CURL *easy = (ifRange && !headers) ? NULL : mp_checkout(host, address);
    if (!easy) { curl_slist_free_all(resolve); curl_slist_free_all(headers); return CURLE_OUT_OF_MEMORY; }
    MPTransfer transfer = { .context = context, .cancelled = cancelled, .headers = onHeaders,
                            .limit = limit, .contentLength = -1 };
    CURLcode rc;
#define MP_SET(option, value) do { rc = curl_easy_setopt(easy, CURLOPT_##option, value); if (rc != CURLE_OK) goto finished; } while (0)
    MP_SET(URL, url);
    MP_SET(RESOLVE, resolve);
    if (headers) MP_SET(HTTPHEADER, headers);
    MP_SET(IPRESOLVE, family == AF_INET ? (long)CURL_IPRESOLVE_V4 : (long)CURL_IPRESOLVE_V6);
    MP_SET(PROTOCOLS_STR, "https");
    MP_SET(FOLLOWLOCATION, 0L);
    MP_SET(PROXY, "");
    MP_SET(NOPROXY, "*");
    MP_SET(SSL_VERIFYHOST, 2L);
    MP_SET(SSL_VERIFYPEER, 1L);
    MP_SET(NOSIGNAL, 1L);
    MP_SET(CONNECTTIMEOUT, (long)(timeoutSeconds < 6 ? timeoutSeconds : 6));
    MP_SET(TIMEOUT, (long)timeoutSeconds);
    MP_SET(MAXCONNECTS, 1L);
    MP_SET(MAXAGE_CONN, 60L);
    MP_SET(ACCEPT_ENCODING, "identity");
    MP_SET(HTTP_CONTENT_DECODING, 0L);
    if (range) MP_SET(RANGE, range);
    MP_SET(HEADERFUNCTION, mp_header);
    MP_SET(HEADERDATA, &transfer);
    MP_SET(WRITEFUNCTION, mp_body);
    MP_SET(WRITEDATA, &transfer);
    MP_SET(NOPROGRESS, 0L);
    MP_SET(XFERINFOFUNCTION, mp_progress);
    MP_SET(XFERINFODATA, &transfer);
    rc = curl_easy_perform(easy);
    if (cancelled && cancelled(context)) rc = CURLE_ABORTED_BY_CALLBACK;
    if (rc == CURLE_OK && !transfer.accepted) rc = CURLE_WEIRD_SERVER_REPLY;
    if (rc == CURLE_OK && transfer.contentLength >= 0 && transfer.size != (size_t)transfer.contentLength)
        rc = CURLE_PARTIAL_FILE;
finished:
#undef MP_SET
    if (rc == CURLE_OK) {
        *body = transfer.data;
        *length = transfer.size;
        mp_checkin(easy, host, address);
    } else {
        free(transfer.data);
        curl_easy_cleanup(easy);
    }
    curl_slist_free_all(resolve);
    curl_slist_free_all(headers);
    return (int)rc;
}
