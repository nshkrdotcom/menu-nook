/* Run only on a new non-input desktop. No observation of a user's windows. */
#include "../src/jarvis_native.c"

static HWND test_window(void)
{
    HWND w = CreateWindowExW(0, L"STATIC", L"Synthetic work", WS_OVERLAPPEDWINDOW,
        0, 0, 400, 300, NULL, NULL, GetModuleHandleW(NULL), NULL);
    if (w) ShowWindow(w, SW_SHOW);
    return w;
}

static int check_windows(void)
{
    JarvisObserve f = {0};
    char key[65], a[65], b[65], again[65], page[1024];
    f.epoch = f.first = 1;
    f.verb = OBS_LIVE;
    if (!random_hex(key, 32) || !random_hex(f.boot, 16)) return 2;
    HWND first = test_window();
    if (!first || GetActiveWindow() != first) return 3;
    if (!window_identity(first, &f, key, a)) return 4;
    HWND second = test_window();
    if (!second || GetActiveWindow() != second) return 5;
    if (!window_identity(second, &f, key, b) || !strcmp(a, b)) return 6;
    SetActiveWindow(first);
    if (GetActiveWindow() != first) return 7;
    if (!window_identity(first, &f, key, again) || strcmp(a, again)) return 8;
    if (!observe_live(page, sizeof(page), &f, a, NULL, observation_time()) ||
        strstr(page, "Synthetic") || !strstr(page, a)) return 9;
    HWND button = CreateWindowExW(0, L"BUTTON", L"Synthetic export", WS_CHILD | WS_VISIBLE,
        5, 5, 100, 25, first, NULL, GetModuleHandleW(NULL), NULL);
    Invocation action = {0}, other = {0}, delivered = {0};
    if (!button || !identify_invocation(first, button, OBJID_CLIENT, 0, &f, key, &action)) return 15;
    if (strcmp(action.window, a) || !*action.target || !strcmp(action.target, a)) return 16;
    if (identify_invocation(second, button, OBJID_CLIENT, 0, &f, key, &other)) return 17;
    if (!identify_invocation(first, button, OBJID_CLIENT, 0, &f, key, &other) ||
        strcmp(action.target, other.target)) return 18;
    if (!observe_live(page, sizeof(page), &f, a, action.target, action.utc) ||
        strstr(page, "Synthetic") || !strstr(page, "\"role\":\"invoke\"")) return 19;
    for (unsigned i = 1; i <= 33; ++i) {
        action.utc = i;
        enqueue_invocation(&action);
    }
    for (unsigned i = 1; i <= 33; ++i) {
        if (!next_invocation(i, &delivered) || delivered.utc != i ||
            !!*delivered.target != (i <= 32)) return 20;
        if (!next_invocation(i, &delivered) || delivered.utc != i) return 21;
    }
    if (next_invocation(34, &delivered)) return 22;
    enqueue_invocation(&action);
    EnterCriticalSection(&guard);
    revoke_locked();
    LeaveCriticalSection(&guard);
    if (next_invocation(1, &delivered)) return 23;
    ++f.epoch;
    if (!window_identity(first, &f, key, again) || !strcmp(a, again)) return 10;
    DestroyWindow(second);
    DestroyWindow(first);
    return 0;
}

int main(void)
{
    WCHAR name[64];
    if (FAILED(StringCchPrintfW(name, 64, L"NookFocus%lu", GetCurrentProcessId()))) return 1;
    HDESK old = GetThreadDesktop(GetCurrentThreadId());
    HDESK test = CreateDesktopW(name, NULL, NULL, 0, GENERIC_ALL, NULL);
    if (!test || !SetThreadDesktop(test)) return 1;
    /* Polling an unlocked session alone must never request consent. */
    InitializeCriticalSection(&guard);
    enabled = TRUE;
    paused = TRUE;
    revision = 1;
    jarvis_native_sample(0);
    if (!jarvis_native_paused() || arm_until) return 11;
    jarvis_native_toggle_pause();
    if (unlocked && (!arm_until || !paused)) return 12;
    jarvis_native_revoke();
    if (unlocked || !jarvis_native_paused() || arm_until) return 13;
    jarvis_native_sample(0);
    if (!jarvis_native_paused() || arm_until) return 14;
    enabled = FALSE;
    int result = check_windows();
    DeleteCriticalSection(&guard);
    SetThreadDesktop(old);
    CloseDesktop(test);
    if (!result) puts("Private desktop window identity and arm isolation passed");
    return result;
}
