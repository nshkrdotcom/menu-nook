#pragma once
#include "jarvis_observe_wire.h"
#include <windows.h>

#ifdef __cplusplus
extern "C" {
#endif
/* The foreground owner supplies the epoch. Only normalized command events and
   bounded automation identities cross this boundary. */
typedef struct {
    HWND window;
    DWORD process;
    uint64_t epoch;
} ActivityWindow;

typedef BOOL (*ActivityCurrent)(ActivityWindow *binding);
typedef void (*ActivityObserved)(const ActivityWindow *binding, ActivityRole role, const int *ids, unsigned count);
typedef struct {
    HANDLE stop;
    ActivityCurrent current;
    ActivityObserved observed;
} ActivityMonitor;

DWORD WINAPI jarvis_uia_monitor(void *param);
BOOL jarvis_uia_status(const WCHAR *text, UINT length, ActivityRole *role);
#ifdef __cplusplus
}
#endif
