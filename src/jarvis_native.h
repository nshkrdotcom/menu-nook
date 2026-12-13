#pragma once
#include "app.h"

/* Independent minimized profile, not a capture subscriber. */
BOOL jarvis_native_start(HWND window);
void jarvis_native_stop(HWND window);
void jarvis_native_sample(UINT session_event);
BOOL jarvis_native_enabled(void);
void jarvis_native_open(HWND window);
void jarvis_native_revoke(void);
void jarvis_native_status(WCHAR *out, size_t cap);
BOOL jarvis_native_connected(void);
int jarvis_native_helper(int argc, WCHAR **argv);
