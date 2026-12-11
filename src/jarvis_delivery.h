#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

#define DELIVERY_PAGE_LIMIT 262144u
typedef struct {
    FILE *file;
    uint64_t head, end, next, pending, pages, limit;
    unsigned char stream[16];
    bool fault;
} JarvisDelivery;

typedef struct {
    uint64_t first;
    uint32_t count, length, checksum;
} JarvisPage;

/* One serialized worker. Caller owns the locked private file and authorizes
   every transfer. No file names, credentials or OS events enter this API. */
bool delivery_open(JarvisDelivery *d, FILE *file, const unsigned char stream[16], uint64_t limit);
bool delivery_save(JarvisDelivery *d, uint64_t first, uint32_t count,
                   const unsigned char *body, uint32_t length);
bool delivery_read(JarvisDelivery *d, JarvisPage *page, unsigned char *body, uint32_t capacity);
bool delivery_ack(JarvisDelivery *d, const JarvisPage *committed);
