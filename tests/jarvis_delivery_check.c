#ifdef _WIN32
#define _CRT_SECURE_NO_WARNINGS
#endif
#include "../src/jarvis_delivery.h"
#include <assert.h>
#include <inttypes.h>
#include <string.h>
#include <time.h>

enum { REPORT = 48, BATCH = 4096 };
static unsigned char batch[BATCH * REPORT], actual[DELIVERY_PAGE_LIMIT];
static unsigned char stream[16] = {0x41};
static const uint64_t quota = 128u * 1024u * 1024u;

static void fill(uint64_t first, uint32_t count)
{
    for (uint32_t i = 0; i < count; ++i) {
        uint64_t n = first + i;
        for (unsigned j = 0; j < REPORT; ++j)
            batch[i * REPORT + j] = (unsigned char)((n >> (8u * (j % 8u))) ^ (j * 31u + n * 7u));
    }
}

static void exercise(uint32_t total)
{
    FILE *f = tmpfile();
    JarvisDelivery d;
    assert(f && delivery_open(&d, f, stream, quota));
    for (uint32_t done = 0; done < total;) {
        uint32_t count = total - done < BATCH ? total - done : BATCH;
        fill(done + 1, count);
        assert(delivery_save(&d, done + 1, count, batch, count * REPORT));
        done += count;
    }
    assert(!delivery_save(&d, 1, 1, batch, REPORT));
    assert(delivery_open(&d, f, stream, quota));
    JarvisPage p;
    assert(!delivery_read(&d, &p, actual, 1));
    assert(delivery_read(&d, &p, actual, sizeof(actual)));
    JarvisPage stale = p;
    stale.checksum ^= 1;
    assert(!delivery_ack(&d, &stale));
    /* Simulate a committed consumer losing the ACK before producer restart. */
    assert(delivery_open(&d, f, stream, quota));
    clock_t start = clock();
    uint64_t expected = 1;
    while (delivery_read(&d, &p, actual, sizeof(actual))) {
        assert(p.first == expected && p.length == p.count * REPORT && p.count <= BATCH);
        fill(expected, p.count);
        assert(!memcmp(actual, batch, p.length));
        expected += p.count;
        assert(delivery_ack(&d, &p));
        assert(!delivery_ack(&d, &p));
        if (p.first == 1) assert(delivery_open(&d, f, stream, quota));
    }
    assert(expected == total + 1 && !d.fault && !d.pages);
    printf("%u reports, %" PRIu64 " bytes, %.3f drain CPU seconds\n",
           total, d.end, (double)(clock() - start) / CLOCKS_PER_SEC);
    assert(delivery_open(&d, f, stream, quota) && !d.pages && d.pending == expected);
    unsigned char wrong[16] = {0x42};
    assert(!delivery_open(&d, f, wrong, quota));
    assert(fseek(f, 0, SEEK_END) == 0 && fputc('J', f) != EOF);
    assert(!delivery_open(&d, f, stream, quota) && d.fault);
    fclose(f);
}

static void repack(void)
{
    FILE *old = tmpfile(), *fresh = tmpfile(), *empty = tmpfile();
    JarvisDelivery d, reopened;
    JarvisPage p, before;
    assert(old && fresh && empty && delivery_open(&d, old, stream, 2048));
    fill(1, 4);
    assert(delivery_save(&d, 1, 4, batch, 4 * REPORT));
    fill(5, 3);
    assert(delivery_save(&d, 5, 3, batch, 3 * REPORT));
    assert(delivery_read(&d, &p, actual, sizeof(actual)) && delivery_ack(&d, &p));
    assert(delivery_read(&d, &before, actual, sizeof(actual)) && before.first == 5);
    uint64_t occupied = d.end;
    assert(!delivery_repack(&d, old));
    assert(delivery_repack(&d, fresh));
    assert(!delivery_repack(&d, fresh));
    assert(d.end == occupied && d.pending == 5 && d.next == 8);
    assert(delivery_open(&reopened, fresh, stream, 2048));
    assert(reopened.end < occupied && reopened.pending == 5 && reopened.next == 8);
    assert(delivery_read(&reopened, &p, actual, sizeof(actual)));
    fill(5, 3);
    assert(p.first == before.first && p.count == before.count && p.checksum == before.checksum);
    assert(!memcmp(actual, batch, 3 * REPORT) && delivery_ack(&reopened, &p));
    assert(delivery_repack(&reopened, empty));
    assert(delivery_open(&d, empty, stream, 2048) && !d.pages && d.pending == 8 && d.next == 8);
    fill(8, 1);
    assert(!delivery_save(&d, 1, 1, batch, REPORT));
    assert(delivery_save(&d, 8, 1, batch, REPORT));
    assert(delivery_open(&d, empty, stream, 2048));
    assert(delivery_read(&d, &p, actual, sizeof(actual)) && p.first == 8);
    fclose(old); fclose(fresh); fclose(empty);
}

int main(void)
{
    FILE *vector = tmpfile();
    JarvisDelivery log;
    JarvisPage page;
    assert(vector && delivery_open(&log, vector, stream, quota));
    assert(delivery_save(&log, 1, 1, (const unsigned char *)"123456789", 9));
    assert(delivery_read(&log, &page, actual, sizeof(actual)));
    assert(page.checksum == 0xcbf43926u);
    fclose(vector);
    repack();
    exercise(480000);
    exercise(1048576 + 17);
    FILE *f = tmpfile();
    JarvisDelivery d;
    assert(f && delivery_open(&d, f, stream, DELIVERY_PAGE_LIMIT + 132));
    assert(delivery_save(&d, 1, 1, actual, DELIVERY_PAGE_LIMIT));
    assert(!delivery_save(&d, 2, 1, actual, REPORT));
    JarvisPage p;
    assert(delivery_read(&d, &p, actual, sizeof(actual)));
    assert(delivery_ack(&d, &p));
    assert(fseek(f, 94, SEEK_SET) == 0);
    int old = fgetc(f);
    assert(old != EOF && fseek(f, 94, SEEK_SET) == 0 && fputc(old ^ 1, f) != EOF);
    assert(!delivery_open(&d, f, stream, quota));
    fclose(f);
    puts("delivery checks passed");
    return 0;
}
