#pragma once
#include "jarvis_observe_wire.h"
#include <windows.h>

#ifdef __cplusplus
extern "C" {
#endif
/* The order is the J4 counter layout. Only counts cross this boundary. */
typedef enum {
    STAT_FOCUS_CHANGES, STAT_HOOK_ERRORS, STAT_UIA_ERRORS, STAT_SUBSCRIBED,
    STAT_SUBSCRIPTION_ERRORS, STAT_STATUS_ERRORS, STAT_INVOCATIONS, STAT_STATUSES,
    STAT_UNRECOGNIZED_STATUS, STAT_WRONG_PROCESS, STAT_UNSUPPORTED_CONTROL, STAT_PROTECTED_CONTROL,
    STAT_INVALID_IDENTITY, STAT_STALE, STAT_ACTIONS, STAT_RETAINED,
    STAT_OVERFLOW, STAT_SAVED, STAT_SAVE_ERRORS, STAT_LIVE_DEPTH,
    STAT_RETAINED_DEPTH, STAT_COUNT
} ActivityMetric;
void jarvis_count(ActivityMetric metric);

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

BOOL jarvis_uia_target_allowed(const ActivityWindow *binding);
DWORD WINAPI jarvis_uia_monitor(void *param);
BOOL jarvis_uia_status(const WCHAR *text, UINT length, ActivityRole *role);
#ifdef __cplusplus
}
#endif
