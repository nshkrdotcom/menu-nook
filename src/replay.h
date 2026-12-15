#pragma once
#include "app.h"
#include <stdint.h>

/* Only typed mouse and window observations can enter this module. */
BOOL replay_start(const WCHAR *path, const char *profile_id, const char *boot);
void replay_stop(void);
BOOL replay_forget_range(const WCHAR *path, const char *profile_id, uint64_t from, uint64_t to);
void replay_unavailable(void);
BOOL replay_known_window(HWND hwnd);
void replay_authority(uint64_t epoch);
uint64_t replay_epoch(void);
void replay_mouse(const RAWMOUSE *mouse, HANDLE device, DWORD message_time);
void replay_window(DWORD event, HWND window, DWORD event_time);
void replay_baseline(void);
void replay_display_changed(DWORD event_time);
void replay_clock(void);
void replay_hooks(BOOL healthy);
void replay_health(char hex[113]);
