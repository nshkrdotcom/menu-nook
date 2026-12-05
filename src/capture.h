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

void capture_start(HINSTANCE instance, HWND owner);
void capture_stop(void);
void capture_add_menu(HMENU menu);
BOOL capture_command(HWND owner, UINT command);
uint64_t capture_current_seq(void);
UINT capture_read_batch_json(uint64_t *cursor, char *json_out, size_t cap, UINT max_events);
