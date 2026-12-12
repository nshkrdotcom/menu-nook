#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define JARVIS_OBSERVE_REQUEST 512u
#define JARVIS_OBSERVE_BODY 65536u
#define JARVIS_OBSERVE_REPLY (JARVIS_OBSERVE_BODY + 512u)
typedef enum { ACT_GAP, ACT_FOCUS, ACT_INVOKE, ACT_BLOCKER, ACT_QUEUED } ActivityRole;
typedef enum { OBS_READ, OBS_COLLECT, OBS_ACK, OBS_LIVE } ObserveVerb;
typedef struct {
    char host[33], boot[33];
    uint64_t epoch, sequence, first;
    uint32_t count, length, checksum;
    ObserveVerb verb;
} JarvisObserve;

/* Decode an authenticated request body, without its proof or newline. */
bool observe_decode(const char *body, size_t size, JarvisObserve *out);
/* Volatile, host-ticketed observation. A null window denotes a coverage gap. */
size_t observe_live(char *body, size_t capacity, const JarvisObserve *request,
                     const char *window, ActivityRole role, const char *target, uint64_t utc_us);
size_t observe_action(char *body, size_t capacity, const char boot[33], uint64_t first,
                      const char *window, ActivityRole role, const char *target, uint64_t utc_us);
/* Lifecycle/gap only. This never samples keyboard, window text or pixels. */
size_t observe_lifecycle(char *body, size_t capacity, const char boot[33],
                         uint64_t epoch, uint64_t first, uint64_t utc_us, bool gap);
