#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#define _FILE_OFFSET_BITS 64
#endif
#include "jarvis_delivery.h"
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <io.h>
#define seek_file _fseeki64
#define tell_file _ftelli64
#define sync_file(f) _commit(_fileno(f))
#else
#include <unistd.h>
#define seek_file fseeko
#define tell_file ftello
#define sync_file(f) fsync(fileno(f))
#endif

/* Little-endian, no compiler padding. Header includes a CRC over all fields
   except the CRC itself, plus payload. An ACK stores the original page CRC. */
enum { HEADER = 44, DATA = 0, ACK = 1, ANCHOR = 2 };
static void put(unsigned char *p, uint64_t n, unsigned bytes)
{
    for (unsigned i = 0; i < bytes; ++i) p[i] = (unsigned char)(n >> (8u * i));
}

static uint64_t get(const unsigned char *p, unsigned bytes)
{
    uint64_t v = 0;
    while (bytes) v = (v << 8) | p[--bytes];
    return v;
}

static uint32_t crc(uint32_t v, const unsigned char *p, uint32_t n)
{
    /* IEEE CRC-32, including the initial/final complement used by
       :erlang.crc32/1. Accept the previous finalized CRC for chaining. */
    v = ~v;
    while (n--) {
        v ^= *p++;
        for (unsigned i = 0; i < 8; ++i) v = (v >> 1) ^ ((v & 1) ? 0xedb88320u : 0);
    }
    return ~v;
}

static bool fail(JarvisDelivery *d)
{
    d->fault = true;
    return false;
}

static bool decode(JarvisDelivery *d, uint64_t at, JarvisPage *page, unsigned char *body,
                   uint32_t capacity, unsigned char *kind)
{
    unsigned char h[HEADER];
    if (at > d->end || d->end - at < HEADER || seek_file(d->file, (int64_t)at, SEEK_SET) ||
        fread(h, 1, HEADER, d->file) != HEADER || memcmp(h, "JD4", 3) ||
        h[3] > ANCHOR || memcmp(h + 4, d->stream, 16)) return fail(d);
    *kind = h[3];
    page->first = get(h + 20, 8);
    page->count = (uint32_t)get(h + 28, 4);
    page->length = (uint32_t)get(h + 32, 4);
    page->checksum = (uint32_t)get(h + 36, 4);
    if (!page->first || page->first > INT64_MAX) return fail(d);
    if (*kind == ANCHOR) {
        if (at || page->count || page->length || page->checksum) return fail(d);
    } else if (!page->count || page->first > (uint64_t)INT64_MAX - page->count ||
               !page->length || page->length > DELIVERY_PAGE_LIMIT) return fail(d);
    uint32_t n = *kind == DATA ? page->length : 0;
    if (n > capacity) return false;
    if (n > d->end - at - HEADER || (n && fread(body, 1, n, d->file) != n) ||
        (n && crc(0, body, n) != page->checksum) ||
        crc(crc(0, h, 40), body, n) != get(h + 40, 4)) return fail(d);
    return true;
}

static bool append(JarvisDelivery *d, unsigned char kind, const JarvisPage *page, const unsigned char *body)
{
    unsigned char h[HEADER] = {'J', 'D', '4', 0};
    uint32_t n = kind == DATA ? page->length : 0;
    h[3] = kind;
    memcpy(h + 4, d->stream, 16);
    put(h + 20, page->first, 8);
    put(h + 28, page->count, 4);
    put(h + 32, page->length, 4);
    put(h + 36, page->checksum, 4);
    put(h + 40, crc(crc(0, h, 40), body, n), 4);
    if (d->limit - d->end < HEADER + n || seek_file(d->file, (int64_t)d->end, SEEK_SET) ||
        fwrite(h, 1, HEADER, d->file) != HEADER || (n && fwrite(body, 1, n, d->file) != n) ||
        fflush(d->file) || sync_file(d->file)) return fail(d);
    d->end += HEADER + n;
    return true;
}

static bool current(JarvisDelivery *d, JarvisPage *page, unsigned char *body, uint32_t capacity)
{
    while (d->head < d->end && d->pages) {
        unsigned char kind;
        if (!decode(d, d->head, page, body, capacity, &kind)) return false;
        if (kind == DATA) return page->first == d->pending || fail(d);
        if (kind != ACK) return fail(d);
        d->head += HEADER;
    }
    return false;
}

static bool consume(JarvisDelivery *d, const JarvisPage *p, bool replay, unsigned char *buf)
{
    JarvisPage first;
    if (!current(d, &first, buf, DELIVERY_PAGE_LIMIT) || p->first != first.first ||
        p->count != first.count || p->length != first.length || p->checksum != first.checksum) return false;
    if (!replay && !append(d, ACK, p, NULL)) return false;
    d->head += HEADER + p->length;
    d->pending += p->count;
    --d->pages;
    return true;
}

static bool initialize(JarvisDelivery *d, FILE *file, const unsigned char stream[16], uint64_t limit)
{
    if (!d || !file || !stream || limit > INT64_MAX || limit < HEADER) return false;
    memset(d, 0, sizeof(*d));
    d->limit = limit;
    d->file = file;
    memcpy(d->stream, stream, 16);
    return true;
}

static bool anchor(JarvisDelivery *d, uint64_t first)
{
    JarvisPage page = {first, 0, 0, 0};
    if (!append(d, ANCHOR, &page, NULL)) return false;
    d->head = d->end;
    d->next = d->pending = first;
    return true;
}

bool delivery_open(JarvisDelivery *d, FILE *file, const unsigned char stream[16], uint64_t limit)
{
    if (!initialize(d, file, stream, limit)) return false;
    if (seek_file(file, 0, SEEK_END)) return fail(d);
    int64_t size = tell_file(file);
    if (size < 0 || (uint64_t)size > limit) return fail(d);
    if (!size) return anchor(d, 1);

    unsigned char *buf = malloc(DELIVERY_PAGE_LIMIT);
    if (!buf) return fail(d);
    d->end = (uint64_t)size;
    JarvisPage initial;
    unsigned char kind;
    if (!decode(d, 0, &initial, buf, DELIVERY_PAGE_LIMIT, &kind) || kind != ANCHOR) {
        fail(d);
    } else {
        d->head = d->end = HEADER;
        d->next = d->pending = initial.first;
    }
    while (!d->fault && d->end < (uint64_t)size) {
        uint64_t at = d->end;
        d->end = (uint64_t)size;
        JarvisPage page;
        if (!decode(d, at, &page, buf, DELIVERY_PAGE_LIMIT, &kind)) break;
        d->end = at + HEADER + (kind == DATA ? page.length : 0);
        if (kind == ACK) {
            if (!consume(d, &page, true, buf)) { fail(d); break; }
        } else if (kind == DATA) {
            if (page.first != d->next) { fail(d); break; }
            d->next += page.count;
            ++d->pages;
        } else { fail(d); break; }
    }
    memset(buf, 0, DELIVERY_PAGE_LIMIT);
    free(buf);
    return !d->fault;
}

bool delivery_save(JarvisDelivery *d, uint64_t first, uint32_t count,
                   const unsigned char *body, uint32_t length)
{
    if (!d || d->fault || !body || !length || length > DELIVERY_PAGE_LIMIT ||
        !count || first != d->next || first > (uint64_t)INT64_MAX - count) return false;
    uint64_t bytes = d->limit - d->end;
    if (bytes < HEADER + length || (bytes - HEADER - length) / HEADER <= d->pages) return false;
    JarvisPage page = {first, count, length, crc(0, body, length)};
    if (!append(d, DATA, &page, body)) return false;
    ++d->pages;
    d->next += count;
    return true;
}

bool delivery_read(JarvisDelivery *d, JarvisPage *page, unsigned char *body, uint32_t capacity)
{
    return d && !d->fault && page && body && current(d, page, body, capacity);
}

bool delivery_ack(JarvisDelivery *d, const JarvisPage *committed)
{
    if (!d || d->fault || !committed || !d->pages) return false;
    unsigned char *buf = malloc(DELIVERY_PAGE_LIMIT);
    if (!buf) return fail(d);
    bool ok = consume(d, committed, false, buf);
    memset(buf, 0, DELIVERY_PAGE_LIMIT);
    free(buf);
    return ok;
}

bool delivery_repack(JarvisDelivery *d, FILE *replacement)
{
    if (!d || d->fault || !replacement || replacement == d->file ||
        seek_file(replacement, 0, SEEK_END) || tell_file(replacement) != 0) return false;
    JarvisDelivery next;
    if (!initialize(&next, replacement, d->stream, d->limit) || !anchor(&next, d->pending)) return false;
    unsigned char *body = malloc(DELIVERY_PAGE_LIMIT);
    if (!body) return false;
    bool ok = true;
    uint64_t at = d->head;
    while (at < d->end && ok) {
        JarvisPage page;
        unsigned char kind;
        ok = decode(d, at, &page, body, DELIVERY_PAGE_LIMIT, &kind);
        if (!ok) break;
        if (kind == DATA) {
            ok = delivery_save(&next, page.first, page.count, body, page.length);
            at += HEADER + page.length;
        } else if (kind == ACK) {
            at += HEADER;
        } else { ok = false; }
    }
    memset(body, 0, DELIVERY_PAGE_LIMIT);
    free(body);
    return ok && next.next == d->next && next.pending == d->pending && next.pages == d->pages;
}
