#pragma once

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

enum {
    CAPTURE_MENU_BASE = 200,
    CAPTURE_MENU_TOGGLE = 200,
    CAPTURE_MENU_INSPECT = 201,
    CAPTURE_MENU_CLEAR = 202,
    CAPTURE_MENU_END = 209
};

#include <stdint.h>

enum {
    CAPTURE_MASK_KEYS    = 1 << 0,
    CAPTURE_MASK_MOUSE   = 1 << 1,
    CAPTURE_MASK_WINDOWS = 1 << 2,
    CAPTURE_MASK_SYSTEM  = 1 << 3
};

void capture_start(HINSTANCE instance, HWND owner);
void capture_stop(void);
void capture_add_menu(HMENU menu);
BOOL capture_command(HWND owner, UINT command);
uint64_t capture_current_seq(void);
void capture_record_clipboard(DWORD sequence, uint16_t status, int32_t formats, int32_t count,
    uint64_t tick, uint64_t utc);
enum { CAPTURE_MAX_CLIENTS = 4 };
void capture_set_wake_event(UINT slot, HANDLE event);
size_t capture_read_batch_json(uint64_t *cursor, uint32_t mask, const char *source,
    char *json_out, size_t cap, UINT max_events);
