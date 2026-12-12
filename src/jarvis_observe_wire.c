#include "jarvis_observe_wire.h"
#include <inttypes.h>
#include <stdio.h>
#include <string.h>

static bool hex32(const char *s)
{
    return strlen(s) == 32 && strspn(s, "0123456789abcdef") == 32 &&
        strcmp(s, "00000000000000000000000000000000") != 0;
}
static bool number(const char *s, uint64_t max, uint64_t *out)
{
    uint64_t n = 0;
    if (!*s || (*s == '0' && s[1])) return false;
    for (; *s; ++s) {
        if (*s < '0' || *s > '9') return false;
        unsigned d = (unsigned)(*s - '0');
        if (d > max || n > (max - d) / 10) return false;
        n = n * 10 + d;
    }
    *out = n;
    return true;
}
bool observe_decode(const char *body, size_t size, JarvisObserve *out)
{
    char copy[JARVIS_OBSERVE_REQUEST], *fields[11];
    if (!body || !out || !size || size >= sizeof(copy) || memchr(body, 0, size)) return false;
    memcpy(copy, body, size); copy[size] = 0;
    unsigned count = 1; fields[0] = copy;
    for (char *p = copy; *p; ++p) {
        if (*p == ' ') {
            if (!p[1] || p[1] == ' ' || count == 11) return false;
            *p = 0; fields[count++] = p + 1;
        }
    }
    uint64_t n, len, crc;
    JarvisObserve f = {0};
    if (count != 11 || strcmp(fields[0], "J5") || strcmp(fields[1], "H") ||
        !hex32(fields[2]) || !hex32(fields[3]) ||
        !number(fields[4], INT64_MAX, &f.epoch) || !f.epoch ||
        !number(fields[5], INT64_MAX, &f.sequence) || !f.sequence ||
        !number(fields[7], INT64_MAX, &f.first) ||
        !number(fields[8], UINT32_MAX, &n) ||
        !number(fields[9], JARVIS_OBSERVE_BODY, &len) ||
        !number(fields[10], UINT32_MAX, &crc)) return false;
    if (!strcmp(fields[6], "read") || !strcmp(fields[6], "collect")) {
        if (f.first || n || len || crc) return false;
        f.verb = !strcmp(fields[6], "collect") ? OBS_COLLECT : OBS_READ;
    } else if (!strcmp(fields[6], "live")) {
        if (!f.first || f.first >= INT64_MAX || n || len || crc) return false;
        f.verb = OBS_LIVE;
    } else if (!strcmp(fields[6], "ack")) {
        if (!f.first || !n || !len || f.first > (uint64_t)INT64_MAX - n) return false;
        f.verb = OBS_ACK;
    } else return false;
    memcpy(f.host, fields[2], 33); memcpy(f.boot, fields[3], 33);
    f.count = (uint32_t)n; f.length = (uint32_t)len; f.checksum = (uint32_t)crc;
    *out = f;
    return true;
}

static bool checkpoint(char out[40], uint64_t sequence)
{
    static const char alphabet[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    char decimal[24];
    int n = snprintf(decimal, sizeof(decimal), "%" PRIu64, sequence);
    if (n <= 0 || (size_t)n >= sizeof(decimal)) return false;
    unsigned used = 0;
    for (int i = 0; i < n; i += 3) {
        unsigned a = (unsigned char)decimal[i];
        unsigned b = i + 1 < n ? (unsigned char)decimal[i + 1] : 0;
        unsigned c = i + 2 < n ? (unsigned char)decimal[i + 2] : 0;
        out[used++] = alphabet[a >> 2];
        out[used++] = alphabet[((a & 3) << 4) | (b >> 4)];
        out[used++] = i + 1 < n ? alphabet[((b & 15) << 2) | (c >> 6)] : '=';
        out[used++] = i + 2 < n ? alphabet[c & 63] : '=';
    }
    out[used] = 0;
    return true;
}

static const char *roles[] = {"gap", "focus", "invoke", "blocker", "queue_ack"};

size_t observe_live(char *body, size_t capacity, const JarvisObserve *f,
                     const char *window, ActivityRole role, const char *target, uint64_t utc_us)
{
    if (!body || !capacity || !f || f->verb != OBS_LIVE || !hex32(f->boot) ||
        !f->epoch || !f->first || f->first >= INT64_MAX || !utc_us || utc_us >= INT64_MAX ||
        (window && !hex32(window)) || (target && (!window || !hex32(target)))) return 0;
    if ((unsigned)role >= sizeof(roles) / sizeof(roles[0]) ||
        (role == ACT_GAP) != (window == NULL) || (role >= ACT_INVOKE) != (target != NULL)) return 0;
    const char *quote = target ? "\"" : "";
    int n = snprintf(body, capacity,
        "{\"boot\":\"%s\",\"epoch\":%" PRIu64 ",\"first_seq\":%" PRIu64 ","
        "\"window\":\"%s\",\"events\":[{\"ref\":\"f%" PRIu64 "\","
        "\"occurrence\":\"f%" PRIu64 "\",\"role\":\"%s\",\"target\":%s%s%s,"
        "\"observed_us\":%" PRIu64 "}]}",
        f->boot, f->epoch, f->first, window ? window : "unknown",
        f->first, f->first, roles[role],
        quote, target ? target : "null", quote, utc_us);
    return n > 0 && (size_t)n < capacity ? (size_t)n : 0;
}

static size_t retained_page(char *body, size_t capacity, uint64_t first, uint64_t last, const char *item)
{
    char previous[44] = "null", following[40], base[40];
    if (last >= INT64_MAX || !checkpoint(following, last)) return 0;
    if (first > 1) {
        if (!checkpoint(base, first - 1)) return 0;
        int p = snprintf(previous, sizeof(previous), "\"%s\"", base);
        if (p < 0 || (size_t)p >= sizeof(previous)) return 0;
    }
    int written = snprintf(body, capacity,
        "{\"version\":1,\"stream\":[\"desktop\",\"native\",\"measured\"],\"first\":%" PRIu64 ",\"last\":%" PRIu64 ","
        "\"previous\":%s,\"following\":\"%s\",\"items\":[%s]}", first, last, previous, following, item);
    return written > 0 && (size_t)written < capacity ? (size_t)written : 0;
}

size_t observe_action(char *body, size_t capacity, const char boot[33], uint64_t first,
                      const char *window, ActivityRole role, const char *target, uint64_t utc_us)
{
    if (!body || !capacity || !hex32(boot) || !first || first >= INT64_MAX ||
        !utc_us || utc_us >= INT64_MAX) return 0;
    char item[1024];
    int n;
    if (role == ACT_GAP && !window && !target) {
        n = snprintf(item, sizeof(item),
            "{\"gap\":\"overflow\",\"count\":null,\"start_us\":%" PRIu64 ",\"end_us\":null}", utc_us);
    } else {
        if (role < ACT_INVOKE || role > ACT_QUEUED || !window || !target ||
            !hex32(window) || !hex32(target)) return 0;
        n = snprintf(item, sizeof(item),
            "{\"kind\":\"desktop.accessibility\",\"key\":\"%s-%" PRIu64 "-action\",\"revision\":\"observed\","
            "\"resource\":\"desktop:%s\",\"representation\":\"desktop.measured\",\"occurred_us\":%" PRIu64 ","
            "\"time_basis\":\"observed_by_host\",\"uncertainty_us\":1000000,"
            "\"origins\":[[\"%s\",%" PRIu64 ",%" PRIu64 ",null,%" PRIu64 ",%" PRIu64 "]],"
            "\"fields\":{\"window\":\"%s\",\"control\":\"%s\",\"role\":\"%s\",\"target\":\"%s\","
            "\"protected\":false},\"parts\":[]}", boot, first, window, utc_us, boot, first, first,
            utc_us, utc_us + 1, window, target, roles[role], target);
    }
    if (n < 0 || (size_t)n >= sizeof(item)) return 0;
    return retained_page(body, capacity, first, first, item);
}

size_t observe_lifecycle(char *body, size_t capacity, const char boot[33],
                         uint64_t epoch, uint64_t first, uint64_t utc_us, bool gap)
{
    if (!body || !capacity || !hex32(boot) || !epoch || !first || first >= INT64_MAX || !utc_us || utc_us >= INT64_MAX) return 0;
    char item[1024];
    int m;
    if (gap) {
        m = snprintf(item, sizeof(item), "{\"gap\":\"source_restart\",\"count\":null,\"start_us\":null,\"end_us\":%" PRIu64 "}", utc_us);
    } else {
        m = snprintf(item, sizeof(item),
            "{\"kind\":\"desktop.lifecycle\",\"key\":\"%s-%" PRIu64 "\",\"revision\":\"armed\","
            "\"resource\":\"desktop\",\"representation\":\"desktop.measured\",\"occurred_us\":%" PRIu64 ","
            "\"time_basis\":\"observed_by_host\",\"uncertainty_us\":1000000,"
            "\"origins\":[[\"%s\",%" PRIu64 ",%" PRIu64 ",null,%" PRIu64 ",%" PRIu64 "]],"
            "\"fields\":{\"state\":\"armed\"},\"parts\":[]},"
            "{\"gap\":\"unavailable\",\"count\":null,\"start_us\":null,\"end_us\":null}", boot, epoch, utc_us,
            boot, first, first, utc_us, utc_us + 1);
    }
    if (m < 0 || (size_t)m >= sizeof(item)) return 0;
    return retained_page(body, capacity, first, first + (gap ? 0u : 1u), item);
}
