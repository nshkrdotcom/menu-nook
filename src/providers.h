#pragma once

#include "app.h"

enum { PROVIDER_COMMAND = 1000, PROVIDER_REFRESH = 999, PROVIDER_HOTKEY = 1,
       PROVIDER_RESULT = WM_APP + 2 };

void providers_start(HWND window, const WCHAR *ini);
void providers_stop(HWND window);
void providers_add_menu(HMENU menu);
BOOL providers_command(HWND window, UINT command);
void providers_prepare_menu(void);
