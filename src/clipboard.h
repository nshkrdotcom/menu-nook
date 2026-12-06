#pragma once

#include "app.h"
#include <stdint.h>

enum {
    CLIP_FORMAT_TEXT = 1,
    CLIP_FORMAT_FILES = 2,
    CLIP_FORMAT_IMAGE = 4,
    CLIP_FORMAT_OTHER = 8
};

enum {
    CLIP_METADATA,
    CLIP_CAPTURED,
    CLIP_TRUNCATED,
    CLIP_UNAVAILABLE,
    CLIP_SUPERSEDED
};

// Enough for 2 KiB of UTF-8 even when every byte needs a six-byte JSON escape.
enum { CLIP_FRAME_MAX = 12800 };

void clipboard_start(const WCHAR *ini);
void clipboard_stop(void);
void clipboard_queue(void);
void clipboard_reset(void);
BOOL clipboard_content_enabled(void);
size_t clipboard_snapshot_json(char *buffer, size_t capacity);
