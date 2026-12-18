/* Run only on a new non-input desktop. No observation of a user's windows. */
#include "../src/jarvis_native.c"

BOOL fixture_attach(HWND window, const WCHAR *kind);
static const WCHAR *command_kind;
void fixture_invoke(HWND window);
void fixture_status(HWND window, BOOL retry);
static BOOL defer_queue;
static volatile LONG received_count;

static LRESULT CALLBACK fixture_proc(HWND window, UINT message, WPARAM w, LPARAM l)
{
    if (message == WM_COMMAND && l && HIWORD(w) == BN_CLICKED) {
        BOOL retry = received_count >= 2;
        fixture_invoke((HWND)l);
        if (!retry || !defer_queue) fixture_status((HWND)l, retry);
        return 0;
    }
    return DefWindowProcW(window, message, w, l);
}

static HWND test_window(void)
{
    HWND w = CreateWindowExW(0, L"JarvisActivityFixture", L"Synthetic work", WS_OVERLAPPEDWINDOW,
        0, 0, 400, 300, NULL, NULL, GetModuleHandleW(NULL), NULL);
    if (w) {
        // A test runner can supply STARTF_USESHOWWINDOW for the first show.
        ShowWindow(w, SW_SHOW);
        if (!IsWindowVisible(w)) ShowWindow(w, SW_SHOW);
        SetActiveWindow(w);
    }
    return w;
}

static ActivityWindow watch;
static HANDLE received;
static HDESK desktop;
static SRWLOCK fixture_lock = SRWLOCK_INIT;
static JarvisObserve fixture;
static char fixture_key[65];
static Invocation actions[4];
static BOOL journal_mode, host_mode, editor_only;
static HWND original, existing, alternate;
static BOOL fixture_window(ActivityWindow *window);
static JarvisDelivery delivery;
static ULONGLONG observed_epoch;
static BOOL gap_saved;

/* This thread owns the private desktop. Its active window is independent
   of the foreground on the owner's input desktop. */
static BOOL activate_fixture(HWND window)
{
    if (!window) return FALSE;
    SetActiveWindow(window);
    HWND active = GetActiveWindow();
    if (active != window) return FALSE;
    EnterCriticalSection(&guard);
    watch.window = active;
    ULONGLONG epoch = watch.epoch;
    LeaveCriticalSection(&guard);
    record_foreground(active, epoch);
    return TRUE;
}

/* The pair test drives the actual J5 handler over a packet port. All binding
   material and windows belong to this disposable fixture. */
static BOOL reply(void)
{
    char request[JARVIS_OBSERVE_REQUEST], response[JARVIS_OBSERVE_REPLY];
    JarvisObserve frame;
    DWORD length, size = 0;
    if (fread(&length, sizeof(length), 1, stdin) != 1) return FALSE;
    length = _byteswap_ulong(length);
    if (!length || length >= sizeof(request) || fread(request, 1, length, stdin) != length) return FALSE;
    request[length] = 0;
    if (host_mode) {
        if (!strcmp(request, "armed") || !strcmp(request, "split") || !strcmp(request, "disarmed") || !strcmp(request, "editor")) {
            editor_only = !strcmp(request, "editor") || !strcmp(request, "disarmed");
            defer_queue = !strcmp(request, "split");
        } else if (!strcmp(request, "acknowledge") && defer_queue && received_count == 3) {
            defer_queue = FALSE;
        } else if (!strcmp(request, "switch")) {
            if (!activate_fixture(existing)) return FALSE;
            alternate = test_window();
            if (!activate_fixture(alternate) || !activate_fixture(original)) return FALSE;
        } else if (!strcmp(request, "protected")) {
            if (!SetWindowDisplayAffinity(alternate, WDA_EXCLUDEFROMCAPTURE) ||
                !activate_fixture(alternate)) return FALSE;
        } else if (!strcmp(request, "lock")) {
            jarvis_native_sample(WTS_SESSION_LOCK);
            EnterCriticalSection(&guard);
            BOOL cleared = desktop_state == DESKTOP_LOCKED && paused && !invocations.count && !retained.count;
            LeaveCriticalSection(&guard);
            if (!cleared) return FALSE;
        } else if (!strcmp(request, "unlock")) {
            EnterCriticalSection(&guard);
            desktop_state = DESKTOP_UNLOCKED;
            LeaveCriticalSection(&guard);
        } else return FALSE;
        if (!size) { response[0] = '+'; size = 1; }
    } else if (!observation_answer(&delivery, request, length, response, &size, &frame, last_key))
        return FALSE;
    length = _byteswap_ulong(size);
    return fwrite(&length, 1, sizeof(length), stdout) == sizeof(length) &&
        fwrite(response, 1, size, stdout) == size && !fflush(stdout);
}

static BOOL start_journal(void)
{
    memcpy(boot, fixture.boot, sizeof(boot));
    if (host_mode) {
        ZeroMemory((void *)metrics, sizeof(metrics));
        enabled = paused = TRUE;
        desktop_state = DESKTOP_UNLOCKED;
        automation.current = fixture_window;
        stop_event = CreateEventW(NULL, TRUE, FALSE, NULL);
        server_thread = CreateThread(NULL, 0, server, NULL, 0, NULL);
        observation_thread = CreateThread(NULL, 0, observation_server, NULL, 0, NULL);
        if (!stop_event || !server_thread || !observation_thread) return FALSE;
        DWORD size = _byteswap_ulong(1);
        if (fwrite(&size, 1, 4, stdout) != 4 || fputc('+', stdout) == EOF ||
            fflush(stdout) || !reply()) return FALSE;
        if (editor_only) {
            while (reply()) {}
            return FALSE;
        }
        ULONGLONG deadline = GetTickCount64() + 8000;
        do {
            EnterCriticalSection(&guard);
            BOOL ready = last_observation_request && last_live_request;
            if (ready) {
                watch.epoch = fixture.epoch = revision;
                memcpy(fixture_key, last_key, sizeof(fixture_key));
            }
            LeaveCriticalSection(&guard);
            if (ready) return TRUE;
            Sleep(10);
        } while (GetTickCount64() < deadline);
        return FALSE;
    }
    WCHAR folder[MAX_PATH], path[MAX_PATH];
    if (!GetTempPathW(MAX_PATH, folder) ||
        FAILED(StringCchPrintfW(path, MAX_PATH, L"%s%hs.jd4", folder, fixture.boot))) return FALSE;
    HANDLE file = CreateFileW(path, GENERIC_READ | GENERIC_WRITE, 0, NULL, CREATE_NEW,
        FILE_ATTRIBUTE_TEMPORARY | FILE_FLAG_DELETE_ON_CLOSE, NULL);
    if (file == INVALID_HANDLE_VALUE) return FALSE;
    int fd = _open_osfhandle((intptr_t)file, _O_RDWR | _O_BINARY);
    if (fd < 0) { CloseHandle(file); return FALSE; }
    FILE *stream = _fdopen(fd, "r+b");
    if (!stream || !delivery_open(&delivery, stream, desktop_stream, DELIVERY_LIMIT)) return FALSE;
    memset(host_session, 'b', 32);
    memset(last_key, 'a', 64);
    revision = fixture.epoch;
    desktop_state = DESKTOP_UNLOCKED;
    paused = FALSE;
    observation_tick(&delivery, &observed_epoch, &gap_saved);
    DWORD length = _byteswap_ulong(32);
    return fwrite(&length, 1, 4, stdout) == 4 && fwrite(boot, 1, 32, stdout) == 32 &&
        !fflush(stdout) && reply();
}

static BOOL fixture_window(ActivityWindow *window)
{
    EnterCriticalSection(&guard);
    *window = watch;
    if (host_mode) window->epoch = revision;
    LeaveCriticalSection(&guard);
    return TRUE;
}

static void fixture_observed(const ActivityWindow *window, ActivityRole role, const int *ids, unsigned count)
{
    AcquireSRWLockExclusive(&fixture_lock);
    LONG index = received_count;
    if (index < 4 && identify_action(window, ids, count, &fixture, fixture_key, &actions[index])) {
        actions[index].role = role;
        if (host_mode) observed_action(window, role, ids, count);
        else if (journal_mode) {
            EnterCriticalSection(&guard);
            accept_action_locked(&actions[index], retaining);
            LeaveCriticalSection(&guard);
        }
        if (InterlockedIncrement(&received_count) == 4) SetEvent(received);
    }
    ReleaseSRWLockExclusive(&fixture_lock);
}

static DWORD WINAPI run_monitor(void *data)
{
    if (!SetThreadDesktop(desktop)) return 2;
    return jarvis_uia_monitor(data);
}

static int check_automation(HWND window)
{
    HWND button = CreateWindowExW(0, L"BUTTON", L"Synthetic export", WS_CHILD | WS_VISIBLE,
        5, 5, 100, 25, window, NULL, GetModuleHandleW(NULL), NULL);
    if (!button || !fixture_attach(button, command_kind)) return 25;
    watch = (ActivityWindow){window, GetCurrentProcessId(), 7};
    ActivityWindow invalid = watch;
    invalid.process = 0;
    if (!jarvis_uia_target_allowed(&watch) || jarvis_uia_target_allowed(&invalid) ||
        jarvis_selected_window(L"explorer", NULL) != 1) return 40;
    fixture.epoch = watch.epoch;
    fixture.verb = OBS_LIVE;
    if (!random_hex(fixture_key, 32) || !random_hex(fixture.boot, 16)) return 32;
    if (journal_mode && !start_journal()) return 36;
    desktop = GetThreadDesktop(GetCurrentThreadId());
    received = CreateEventW(NULL, TRUE, FALSE, NULL);
    ActivityMonitor input = {CreateEventW(NULL, TRUE, FALSE, NULL), fixture_window, fixture_observed};
    HANDLE worker = CreateThread(NULL, 0, run_monitor, &input, 0, NULL);
    if (!received || !input.stop || !worker) return 26;
    ULONGLONG deadline = GetTickCount64() + 8000, click = 0;
    int result = 0;
    while (WaitForSingleObject(worker, 0) == WAIT_TIMEOUT) {
        MSG msg;
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        ULONGLONG now = GetTickCount64();
        if (WaitForSingleObject(received, 0) == WAIT_OBJECT_0) SetEvent(input.stop);
        if (defer_queue && received_count == 3) {
            if (!reply() || defer_queue) ExitProcess(37);
            fixture_status(button, TRUE);
            now = GetTickCount64();
            deadline = now + 8000;
        }
        if (now >= deadline) {
            if (received_count != 4) result = 27;
            SetEvent(input.stop);
            if (now >= deadline + 3000) ExitProcess(28);
        }
        if ((received_count == 0 || received_count == 2) && now >= click && now < deadline) {
            SendMessageW(button, BM_CLICK, 0, 0);
            click = now + 300;
        }
        MsgWaitForMultipleObjects(1, &worker, FALSE, 20, QS_ALLINPUT);
    }
    DWORD code = 1;
    GetExitCodeThread(worker, &code);
    CloseHandle(worker);
    CloseHandle(received);
    CloseHandle(input.stop);
    if (code || received_count != 4) return result ? result : 29;
    const ActivityRole expected[] = {ACT_INVOKE, ACT_BLOCKER, ACT_INVOKE, ACT_QUEUED};
    for (unsigned i = 0; i < ARRAYSIZE(actions); ++i) {
        const Invocation *event = &actions[i];
        if (event->role != expected[i] || strcmp(event->target, actions[0].target) ||
            strcmp(event->window, actions[0].window)) return 33;
        fixture.first = i + 1;
        char body[1024];
        if (!observe_live(body, sizeof(body), &fixture, event->window, event->role,
            event->target, event->utc)) return 34;
        if (!journal_mode) puts(body);
        else if (!host_mode) observation_tick(&delivery, &observed_epoch, &gap_saved);
    }
    if (journal_mode) {
        if (!host_mode && delivery.pages != (retaining ? 5u : 1u)) return 37;
        while (reply()) {}
        if (!host_mode) fclose(delivery.file);
    } else puts("Private Windows UI Automation invocation, blocker, retry and queue events passed");
    return 0;
}

static int check_windows(void)
{
    JarvisObserve f = {0};
    char key[65], a[65], b[65], again[65], page[1024];
    f.epoch = f.first = 1;
    f.verb = OBS_LIVE;
    if (!random_hex(key, 32) || !random_hex(f.boot, 16)) return 2;
    WNDCLASSW cls = {0};
    cls.lpfnWndProc = fixture_proc;
    cls.hInstance = GetModuleHandleW(NULL);
    cls.lpszClassName = L"JarvisActivityFixture";
    if (!RegisterClassW(&cls)) return 30;
    HWND first = test_window();
    if (!first || GetActiveWindow() != first) return 3;
    if (!window_identity(first, &f, key, a)) return 4;
    HWND second = test_window();
    if (!second || GetActiveWindow() != second) return 5;
    if (!window_identity(second, &f, key, b) || !strcmp(a, b)) return 6;
    SetActiveWindow(first);
    if (GetActiveWindow() != first) return 7;
    if (!window_identity(first, &f, key, again) || strcmp(a, again)) return 8;
    if (!observe_live(page, sizeof(page), &f, a, ACT_FOCUS, NULL, observation_time()) ||
        strstr(page, "Synthetic") || !strstr(page, a)) return 9;
    ActivityWindow binding = {first, GetCurrentProcessId(), f.epoch};
    int ids[] = {42, 7};
    Invocation action = {0}, other = {0}, delivered = {0};
    if (!identify_action(&binding, ids, 2, &f, key, &action)) return 15;
    if (strcmp(action.window, a) || !*action.target || !strcmp(action.target, a)) return 16;
    binding.window = second;
    if (!identify_action(&binding, ids, 2, &f, key, &other) || !strcmp(action.target, other.target)) return 17;
    binding.window = first;
    if (!identify_action(&binding, ids, 2, &f, key, &other) ||
        strcmp(action.target, other.target)) return 18;
    ActivityRole role;
    if (!jarvis_uia_status(L"Queued", 6, &role) || role != ACT_QUEUED ||
        !jarvis_uia_status(L"blocked", 7, &role) || role != ACT_BLOCKER ||
        jarvis_uia_status(L"Not queued", 10, &role) ||
        jarvis_uia_status(L"Queued\0x", 8, &role) || jarvis_uia_status(L"Completed", 9, &role)) return 24;
    if (!observe_live(page, sizeof(page), &f, a, ACT_INVOKE, action.target, action.utc) ||
        strstr(page, "Synthetic") || !strstr(page, "\"role\":\"invoke\"")) return 19;
    for (unsigned i = 1; i <= 33; ++i) {
        action.utc = i;
        accept_action_locked(&action, TRUE);
    }
    for (unsigned i = 1; i <= 33; ++i) {
        if (!next_invocation(i, &delivered) || delivered.utc != i ||
            !!*delivered.target != (i <= 32)) return 20;
        if (!next_invocation(i, &delivered) || delivered.utc != i) return 21;
    }
    if (next_invocation(34, &delivered) || retained.count || retained.lost_at) return 22;
    set_retention_locked(TRUE);
    accept_action_locked(&action, FALSE);
    if (retained.count) return 35;
    accept_action_locked(&action, TRUE);
    EnterCriticalSection(&guard);
    revoke_locked();
    LeaveCriticalSection(&guard);
    if (next_invocation(1, &delivered) || retaining || retained.count) return 23;
    ++f.epoch;
    if (!window_identity(first, &f, key, again) || !strcmp(a, again)) return 10;
    original = first;
    existing = second;
    int status = check_automation(first);
    if (status) return status;
    if (host_mode && stop_event) {
        SetEvent(stop_event);
        WaitForSingleObject(server_thread, INFINITE);
        WaitForSingleObject(observation_thread, INFINITE);
        CloseHandle(server_thread);
        CloseHandle(observation_thread);
        CloseHandle(stop_event);
    }
    if (alternate) DestroyWindow(alternate);
    DestroyWindow(second);
    DestroyWindow(first);
    return 0;
}

int wmain(int argc, WCHAR **argv)
{
    host_mode = argc == 3 && !wcscmp(argv[1], L"--host");
    if (host_mode && FAILED(StringCchCopyW(profile, MAX_PATH, argv[2]))) return 38;
    journal_mode = host_mode || (argc == 2 && !wcscmp(argv[1], L"--journal"));
    if (!journal_mode && argc == 2) command_kind = argv[1];
    if (journal_mode) {
        _setmode(_fileno(stdin), _O_BINARY);
        _setmode(_fileno(stdout), _O_BINARY);
    }
    WCHAR name[64];
    if (FAILED(StringCchPrintfW(name, 64, L"NookFocus%lu", GetCurrentProcessId()))) return 1;
    HDESK old = GetThreadDesktop(GetCurrentThreadId());
    HDESK test = CreateDesktopW(name, NULL, NULL, 0, GENERIC_ALL, NULL);
    if (!test || !SetThreadDesktop(test)) return 1;
    /* A desktop sample alone must not start observation without a host. */
    InitializeCriticalSection(&guard);
    enabled = TRUE;
    paused = TRUE;
    revision = 1;
    jarvis_native_sample(0);
    if (!paused || arm_until) return 11;
    jarvis_native_revoke();
    if (desktop_state != DESKTOP_UNKNOWN || !paused || arm_until) return 13;
    WTSINFOEXW info = {0};
    if (session_state(&info) != DESKTOP_UNKNOWN) return 39;
    info.Level = 1;
    info.Data.WTSInfoExLevel1.SessionState = WTSDisconnected;
    if (session_state(&info) != DESKTOP_INACTIVE) return 40;
    info.Data.WTSInfoExLevel1.SessionState = WTSActive;
    info.Data.WTSInfoExLevel1.SessionFlags = WTS_SESSIONSTATE_LOCK;
    if (session_state(&info) != DESKTOP_LOCKED) return 41;
    enabled = FALSE;
    if (FAILED(CoInitializeEx(NULL, COINIT_APARTMENTTHREADED))) return 31;
    int result = check_windows();
    CoUninitialize();
    DeleteCriticalSection(&guard);
    SetThreadDesktop(old);
    CloseDesktop(test);
    if (!result && !journal_mode) puts("Private desktop window identity and arm isolation passed");
    return result;
}
