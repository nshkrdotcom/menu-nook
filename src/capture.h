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

void capture_start(HINSTANCE instance, HWND owner);
void capture_stop(void);
void capture_add_menu(HMENU menu);
BOOL capture_command(HWND owner, UINT command);
