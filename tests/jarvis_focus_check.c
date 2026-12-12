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
    f.verb = OBS_FOCUS;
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
    if (!observe_focus(page, sizeof(page), &f, a, observation_time()) ||
        strstr(page, "Synthetic") || !strstr(page, a)) return 9;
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
    DeleteCriticalSection(&guard);
    int result = check_windows();
    SetThreadDesktop(old);
    CloseDesktop(test);
    if (!result) puts("Private desktop window identity and arm isolation passed");
    return result;
}
