#pragma once

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

typedef struct {
    WCHAR target[4096];
    WCHAR folder[MAX_PATH];
    WCHAR ini[MAX_PATH];
} Settings;

BOOL load_settings(Settings *settings);
BOOL launch_target(HWND owner, const Settings *settings);
