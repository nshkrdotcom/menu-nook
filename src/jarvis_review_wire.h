#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

#define JARVIS_REVIEW_TEXT 3400u
#define JARVIS_REVIEW_LABEL 128u
#define JARVIS_REVIEW_FRAME 8192u

typedef struct {
    char session[33], boot[33], revision[65], project[65], review_revision[65];
    char state[10], label[JARVIS_REVIEW_LABEL + 1], text[JARVIS_REVIEW_TEXT + 1];
    uint64_t sequence, epoch;
    char challenge[33];
} JarvisReviewFrame;

/* Parse an already authenticated J4 request body, excluding its MAC and LF.
   Mutates the supplied body. Authentication, boot, and replay checks belong to
   the caller. A successful parse is never approval to perform an effect. */
bool jarvis_review_decode(char *body, size_t length, JarvisReviewFrame *out);

typedef enum { J4_HELLO, J4_POLL, J4_CONFIRM, J4_DISARM } JarvisVerb;
typedef struct {
    char session[33], boot[33], challenge[33];
    uint64_t sequence, epoch;
    JarvisVerb verb;
} JarvisControl;
bool jarvis_control_decode(char *body, size_t length, JarvisControl *out);
