#pragma once

#include "app.h"

enum { PROVIDER_COMMAND = 1000, PROVIDER_REFRESH = 999, PROVIDER_HOTKEY = 1,
       PROVIDER_RESULT = WM_APP + 2, PROVIDER_NOTIFY = WM_APP + 3,
       PROVIDER_TOOLTIP = WM_APP + 4 };

void providers_start(HWND window, const WCHAR *ini, BOOL activity_controls_ready);
void providers_stop(HWND window);
void providers_add_menu(HMENU menu);
BOOL providers_command(HWND window, UINT command);
void providers_prepare_menu(void);
void providers_counts(UINT *live_out, UINT *total_out);
BOOL providers_desktop_probe(USHORT port, const WCHAR *token, USHORT *dashboard_port,
    WCHAR *runtime, size_t runtime_cap);
BOOL providers_pop_notification(WCHAR *title, size_t title_cap, WCHAR *body, size_t body_cap, BOOL *warn);

BOOL providers_activity_armed(void);
void providers_pause_activity(void);

void providers_activity_watchdog(void);
