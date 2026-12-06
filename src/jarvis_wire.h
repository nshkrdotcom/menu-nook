#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    char challenge[33];
    char state[16];
    char brief[16];
    char job[64];
    char commentary[2049];
} JarvisFrame;

/* Expect exactly one poll or acknowledgement, as selected by awaiting_ack. */
bool jarvis_wire_decode(const char *json, size_t len, uint64_t sequence,
    bool awaiting_ack, JarvisFrame *frame);
int jarvis_wire_sample(char *out, size_t cap, uint64_t sequence,
    const char *challenge, uint32_t epoch, const char *state);
