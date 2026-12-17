#include "capture.h"
#include "jarvis_workstation.h"
#include "replay.h"
#include "clipboard.h"
#include <stdint.h>
#include <wtsapi32.h>
#include <strsafe.h>

#define CAPTURE_RING_CAP 4096
#define CAPTURE_CTX_CAP 256
#define CAPTURE_MOVE_COALESCE_MS 50
#define CAPTURE_LOC_COALESCE_MS 100

enum {
    EV_KEY = 1,
    EV_MOUSE_BTN = 2,
    EV_MOUSE_WHEEL = 3,
    EV_MOUSE_MOVE = 4,
    EV_FOCUS = 5,
    EV_WIN_TITLE = 6,
    EV_WIN_GEOM = 7,
    EV_SESSION = 8,
    EV_POWER = 9,
    EV_DISPLAY = 10,
    EV_CLIPBOARD = 11
};

enum {
    INSPECT_TIMER_ID = 1,
    INSPECT_BTN_REFRESH = 1001,
    INSPECT_BTN_CLEAR = 1002,
    INSPECT_BTN_TOGGLE = 1003,
    INSPECT_EDIT_LOG = 1004,
    INSPECT_STATIC_STATS = 1005
};

typedef struct {
    uint64_t id;
    HWND hwnd;
    DWORD pid;
    RECT window;
    RECT monitor;
    WCHAR exe[MAX_PATH];
    WCHAR title[128];
} CaptureContext;

typedef struct {
    uint64_t seq;
    uint64_t ts_ms;
    uint64_t utc_ms;
    uint16_t type;
    uint16_t flags;
    uint64_t ctx_id;
    int32_t a;
    int32_t b;
    int32_t c;
    int32_t d;
} CaptureEvent;

static HINSTANCE g_instance;
static HWND g_owner_window;
static SRWLOCK g_lock = SRWLOCK_INIT;

static CaptureEvent g_ring[CAPTURE_RING_CAP];
static uint64_t g_total_events;
static uint64_t g_cleared_seq;
static uint32_t g_ring_head;
static uint32_t g_ring_count;

static CaptureContext g_ctxs[CAPTURE_CTX_CAP];
static uint64_t g_ctx_next_id = 1;
static uint32_t g_ctx_count;
static uint64_t g_current_ctx_id;
static HANDLE g_capture_wakes[CAPTURE_MAX_CLIENTS];

static HANDLE g_thread;
static DWORD g_thread_id;
static HWND g_cap_hwnd;
static volatile LONG g_running;

static HWND g_inspect_hwnd;
static HWND g_inspect_stats;
static HWND g_inspect_edit;
static HWND g_inspect_toggle;
static HFONT g_mono_font;
static HFONT g_ui_font;

static ULONGLONG g_last_move_ms;
static ULONGLONG g_last_loc_ms;
static HWND g_last_fg_hwnd;

enum { KEY_MOD_SHIFT = 1, KEY_MOD_CTRL = 2, KEY_MOD_ALT = 4, KEY_MOD_WIN = 8 };

static const UINT modifier_keys[] = {
    VK_LSHIFT, VK_RSHIFT, VK_LCONTROL, VK_RCONTROL, VK_LMENU, VK_RMENU, VK_LWIN, VK_RWIN
};
static const int32_t modifier_masks[] = {KEY_MOD_SHIFT, KEY_MOD_CTRL, KEY_MOD_ALT, KEY_MOD_WIN};
static BOOL modifier_down[ARRAYSIZE(modifier_keys)];

static void sample_modifiers(void)
{
    for (UINT i = 0; i < ARRAYSIZE(modifier_keys); ++i)
        modifier_down[i] = (GetAsyncKeyState((int)modifier_keys[i]) & 0x8000) != 0;
}

static int32_t capture_modifiers(const RAWKEYBOARD *key)
{
    UINT vk = key->VKey;
    BOOL extended = (key->Flags & RI_KEY_E0) != 0;
    switch (vk) {
    case VK_SHIFT: vk = key->MakeCode == 0x36 ? VK_RSHIFT : VK_LSHIFT; break;
    case VK_CONTROL: vk = extended ? VK_RCONTROL : VK_LCONTROL; break;
    case VK_MENU: vk = extended ? VK_RMENU : VK_LMENU; break;
    }

    int32_t mask = 0;
    for (UINT i = 0; i < ARRAYSIZE(modifier_keys); ++i) {
        if (vk == modifier_keys[i])
            modifier_down[i] = (key->Flags & RI_KEY_BREAK) == 0;
        if (modifier_down[i])
            mask |= modifier_masks[i / 2];
    }
    return mask;
}

static const CaptureContext *find_context_locked(uint64_t id)
{
    const CaptureContext *ctx = &g_ctxs[id % CAPTURE_CTX_CAP];
    return id && ctx->id == id ? ctx : NULL;
}

static void set_context_locked(CaptureContext *ctx)
{
    const CaptureContext *current = find_context_locked(g_current_ctx_id);
    if (current && current->hwnd == ctx->hwnd && current->pid == ctx->pid &&
        EqualRect(&current->window, &ctx->window) && EqualRect(&current->monitor, &ctx->monitor) &&
        !wcscmp(current->title, ctx->title) && !wcscmp(current->exe, ctx->exe))
        return;

    ctx->id = g_ctx_next_id++;
    g_ctxs[ctx->id % CAPTURE_CTX_CAP] = *ctx;
    g_current_ctx_id = ctx->id;
    if (g_ctx_count < CAPTURE_CTX_CAP)
        g_ctx_count++;
}

static uint64_t capture_utc_ms(void)
{
    FILETIME time;
    GetSystemTimePreciseAsFileTime(&time);
    ULARGE_INTEGER ticks = {.LowPart = time.dwLowDateTime, .HighPart = time.dwHighDateTime};
    return (ticks.QuadPart - 116444736000000000ULL) / 10000ULL;
}

static void push_event_locked_at(uint16_t type, uint16_t flags,
    int32_t a, int32_t b, int32_t c, int32_t d, uint64_t tick, uint64_t utc)
{
    CaptureEvent *ev = &g_ring[g_ring_head];
    ev->seq = ++g_total_events;
    ev->ts_ms = tick;
    ev->utc_ms = utc;
    ev->type = type;
    ev->flags = flags;
    ev->ctx_id = type == EV_CLIPBOARD ? 0 : g_current_ctx_id;
    ev->a = a;
    ev->b = b;
    ev->c = c;
    ev->d = d;
    g_ring_head = (g_ring_head + 1) % CAPTURE_RING_CAP;
    if (g_ring_count < CAPTURE_RING_CAP)
        g_ring_count++;
    for (UINT i = 0; i < ARRAYSIZE(g_capture_wakes); ++i)
        if (g_capture_wakes[i])
            SetEvent(g_capture_wakes[i]);
}

static void push_event_locked(uint16_t type, uint16_t flags,
    int32_t a, int32_t b, int32_t c, int32_t d)
{
    push_event_locked_at(type, flags, a, b, c, d, GetTickCount64(), capture_utc_ms());
}

void capture_record_clipboard(DWORD sequence, uint16_t status, int32_t formats, int32_t count,
    uint64_t tick, uint64_t utc)
{
    AcquireSRWLockExclusive(&g_lock);
    push_event_locked_at(EV_CLIPBOARD, status, (int32_t)sequence, formats, count, 0, tick, utc);
    ReleaseSRWLockExclusive(&g_lock);
}

static void push_event(uint16_t type, uint16_t flags,
    int32_t a, int32_t b, int32_t c, int32_t d)
{
    AcquireSRWLockExclusive(&g_lock);
    push_event_locked(type, flags, a, b, c, d);
    ReleaseSRWLockExclusive(&g_lock);
}

static void record_foreground(HWND hwnd, uint16_t ev_type)
{
    if (!hwnd)
        hwnd = GetForegroundWindow();
    g_last_fg_hwnd = hwnd;

    CaptureContext ctx = {.hwnd = hwnd};
    if (hwnd && IsWindow(hwnd)) {
        GetWindowThreadProcessId(hwnd, &ctx.pid);
        GetWindowRect(hwnd, &ctx.window);
        GetWindowTextW(hwnd, ctx.title, ARRAYSIZE(ctx.title));
        MONITORINFO monitor = {.cbSize = sizeof(monitor)};
        HMONITOR display = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
        if (display && GetMonitorInfoW(display, &monitor))
            ctx.monitor = monitor.rcMonitor;
        if (ctx.pid) {
            HANDLE proc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, ctx.pid);
            if (proc) {
                DWORD len = ARRAYSIZE(ctx.exe);
                if (!QueryFullProcessImageNameW(proc, 0, ctx.exe, &len))
                    ctx.exe[0] = L'\0';
                CloseHandle(proc);
            }
        }
    }

    AcquireSRWLockExclusive(&g_lock);
    set_context_locked(&ctx);
    push_event_locked(ev_type, 0, ctx.window.left, ctx.window.top,
        ctx.window.right - ctx.window.left, ctx.window.bottom - ctx.window.top);
    ReleaseSRWLockExclusive(&g_lock);
}

static void CALLBACK win_event_proc(HWINEVENTHOOK hook, DWORD event, HWND hwnd,
    LONG id_object, LONG id_child, DWORD event_thread, DWORD event_time)
{
    (void)hook;
    (void)event_thread;

    if (hwnd && (event == EVENT_SYSTEM_FOREGROUND || event == EVENT_SYSTEM_MINIMIZESTART ||
        event == EVENT_SYSTEM_MINIMIZEEND || (id_object == OBJID_WINDOW && id_child == 0 &&
        (event == EVENT_OBJECT_CREATE || event == EVENT_OBJECT_DESTROY || event == EVENT_OBJECT_SHOW ||
         event == EVENT_OBJECT_HIDE || event == EVENT_OBJECT_NAMECHANGE || event == EVENT_OBJECT_LOCATIONCHANGE ||
         event == EVENT_OBJECT_CLOAKED || event == EVENT_OBJECT_UNCLOAKED) &&
        ((event == EVENT_OBJECT_DESTROY && replay_known_window(hwnd)) || GetAncestor(hwnd, GA_ROOT) == hwnd)))) {
        replay_window(event, hwnd, event_time);
    }
    if (event == EVENT_SYSTEM_FOREGROUND) {
        record_foreground(hwnd, EV_FOCUS);
        return;
    }

    if (id_object != OBJID_WINDOW || !hwnd || hwnd != g_last_fg_hwnd)
        return;

    if (event == EVENT_OBJECT_NAMECHANGE) {
        record_foreground(hwnd, EV_WIN_TITLE);
    } else if (event == EVENT_OBJECT_LOCATIONCHANGE) {
        ULONGLONG now = GetTickCount64();
        if (now - g_last_loc_ms >= CAPTURE_LOC_COALESCE_MS) {
            g_last_loc_ms = now;
            record_foreground(hwnd, EV_WIN_GEOM);
        }
    }
}

static void handle_raw_input(LPARAM lparam)
{
    UINT size = 0;
    if (GetRawInputData((HRAWINPUT)lparam, RID_INPUT, NULL, &size, sizeof(RAWINPUTHEADER)) != 0 ||
        size == 0 || size > 256)
        return;

    BYTE buf[256];
    if (GetRawInputData((HRAWINPUT)lparam, RID_INPUT, buf, &size, sizeof(RAWINPUTHEADER)) != size)
        return;

    const RAWINPUT *ri = (const RAWINPUT *)buf;
    if (ri->header.dwType == RIM_TYPEKEYBOARD) {
        const RAWKEYBOARD *kb = &ri->data.keyboard;
        int32_t modifiers = capture_modifiers(kb);
        uint16_t flags = (uint16_t)(kb->Flags & RI_KEY_BREAK);
        WsiKeyClass key_class = jarvis_workstation_key_class(kb->VKey,
            (modifiers & (KEY_MOD_CTRL | KEY_MOD_ALT | KEY_MOD_WIN)) != 0);
        /* Raw VK/make codes and exact modifier chords never enter the ring. */
        push_event(EV_KEY, flags, (int32_t)key_class, 0, 0, 0);
    } else if (ri->header.dwType == RIM_TYPEMOUSE) {
        const RAWMOUSE *m = &ri->data.mouse;
        replay_mouse(m, ri->header.hDevice, (DWORD)GetMessageTime());
        POINT pt = {0, 0};
        GetCursorPos(&pt);

        if (m->usButtonFlags & (RI_MOUSE_LEFT_BUTTON_DOWN | RI_MOUSE_LEFT_BUTTON_UP |
            RI_MOUSE_RIGHT_BUTTON_DOWN | RI_MOUSE_RIGHT_BUTTON_UP |
            RI_MOUSE_MIDDLE_BUTTON_DOWN | RI_MOUSE_MIDDLE_BUTTON_UP |
            RI_MOUSE_BUTTON_4_DOWN | RI_MOUSE_BUTTON_4_UP |
            RI_MOUSE_BUTTON_5_DOWN | RI_MOUSE_BUTTON_5_UP)) {
            push_event(EV_MOUSE_BTN, m->usButtonFlags, pt.x, pt.y, 0, 0);
        }
        if (m->usButtonFlags & (RI_MOUSE_WHEEL | RI_MOUSE_HWHEEL)) {
            SHORT delta = (SHORT)m->usButtonData;
            push_event(EV_MOUSE_WHEEL, m->usButtonFlags, pt.x, pt.y, (int32_t)delta, 0);
        }
        if (m->lLastX != 0 || m->lLastY != 0) {
            ULONGLONG now = GetTickCount64();
            if (now - g_last_move_ms >= CAPTURE_MOVE_COALESCE_MS) {
                g_last_move_ms = now;
                push_event(EV_MOUSE_MOVE, m->usFlags, pt.x, pt.y, m->lLastX, m->lLastY);
            }
        }
    }
}

static LRESULT CALLBACK capture_wnd_proc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam)
{
    switch (msg) {
    case WM_INPUT:
        handle_raw_input(lparam);
        return 0;
    case WM_CLIPBOARDUPDATE:
        clipboard_queue();
        return 0;
    case WM_TIMER:
        replay_baseline();
        return 0;
    case WM_WTSSESSION_CHANGE:
        if (wparam == WTS_SESSION_LOCK || wparam == WTS_SESSION_LOGOFF || wparam == WTS_CONSOLE_DISCONNECT || wparam == WTS_REMOTE_DISCONNECT) replay_authority(0);
        if (wparam == WTS_SESSION_UNLOCK)
            sample_modifiers();
        push_event(EV_SESSION, (uint16_t)wparam, (int32_t)lparam, 0, 0, 0);
        return 0;
    case WM_POWERBROADCAST:
        if (wparam == PBT_APMRESUMEAUTOMATIC) {
            replay_clock();
            sample_modifiers();
        }
        push_event(EV_POWER, (uint16_t)wparam, 0, 0, 0, 0);
        return TRUE;
    case WM_DISPLAYCHANGE:
        replay_display_changed((DWORD)GetMessageTime());
        push_event(EV_DISPLAY, (uint16_t)wparam, LOWORD(lparam), HIWORD(lparam), 0, 0);
        return 0;
    case WM_DESTROY:
        PostQuitMessage(0);
        return 0;
    default:
        return DefWindowProcW(hwnd, msg, wparam, lparam);
    }
}

static DWORD WINAPI capture_thread_proc(LPVOID param)
{
    (void)param;

    WNDCLASSW wc;
    ZeroMemory(&wc, sizeof(wc));
    wc.lpfnWndProc = capture_wnd_proc;
    wc.hInstance = g_instance;
    wc.lpszClassName = L"MenuNookCaptureWindow";
    RegisterClassW(&wc);

    HWND hwnd = CreateWindowExW(0, wc.lpszClassName, L"MenuNookCapture",
        WS_OVERLAPPED, 0, 0, 0, 0, NULL, NULL, g_instance, NULL);
    if (!hwnd) {
        InterlockedExchange(&g_running, 0);
        return 1;
    }
    g_cap_hwnd = hwnd;

    RAWINPUTDEVICE rids[2];
    rids[0].usUsagePage = 0x01; // Generic Desktop Controls
    rids[0].usUsage = 0x06;     // Keyboard
    rids[0].dwFlags = RIDEV_INPUTSINK;
    rids[0].hwndTarget = hwnd;

    rids[1].usUsagePage = 0x01; // Generic Desktop Controls
    rids[1].usUsage = 0x02;     // Mouse
    rids[1].dwFlags = RIDEV_INPUTSINK;
    rids[1].hwndTarget = hwnd;
    sample_modifiers();
    BOOL raw_ok = RegisterRawInputDevices(rids, 2, sizeof(RAWINPUTDEVICE));

    WTSRegisterSessionNotification(hwnd, NOTIFY_FOR_THIS_SESSION);
    AddClipboardFormatListener(hwnd);

    HWINEVENTHOOK h_fg = SetWinEventHook(EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_FOREGROUND,
        NULL, win_event_proc, 0, 0, WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS);
    HWINEVENTHOOK h_obj = SetWinEventHook(EVENT_OBJECT_CREATE, EVENT_OBJECT_NAMECHANGE,
        NULL, win_event_proc, 0, 0, WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS);
    HWINEVENTHOOK h_min = SetWinEventHook(EVENT_SYSTEM_MINIMIZESTART, EVENT_SYSTEM_MINIMIZEEND,
        NULL, win_event_proc, 0, 0, WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS);
    HWINEVENTHOOK h_cloak = SetWinEventHook(EVENT_OBJECT_CLOAKED, EVENT_OBJECT_UNCLOAKED,
        NULL, win_event_proc, 0, 0, WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS);
    UINT_PTR baseline_timer = SetTimer(hwnd, 10, 250, NULL);
    replay_hooks(raw_ok && h_fg && h_obj && h_min && h_cloak && baseline_timer);

    record_foreground(GetForegroundWindow(), EV_FOCUS);

    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    if (h_fg) UnhookWinEvent(h_fg);
    if (h_obj) UnhookWinEvent(h_obj);
    if (h_min) UnhookWinEvent(h_min);
    if (h_cloak) UnhookWinEvent(h_cloak);
    if (baseline_timer) KillTimer(hwnd, baseline_timer);
    replay_hooks(FALSE);
    WTSUnRegisterSessionNotification(hwnd);
    RemoveClipboardFormatListener(hwnd);
    clipboard_reset();

    rids[0].dwFlags = RIDEV_REMOVE;
    rids[0].hwndTarget = NULL;
    rids[1].dwFlags = RIDEV_REMOVE;
    rids[1].hwndTarget = NULL;
    RegisterRawInputDevices(rids, 2, sizeof(RAWINPUTDEVICE));

    g_cap_hwnd = NULL;
    InterlockedExchange(&g_running, 0);
    return 0;
}

static const WCHAR *exe_basename(const WCHAR *path)
{
    if (!path || !path[0])
        return L"?";
    const WCHAR *last = path;
    for (const WCHAR *p = path; *p; ++p) {
        if (*p == L'\\' || *p == L'/')
            last = p + 1;
    }
    return last;
}

static void update_inspector_view(void)
{
    if (!g_inspect_hwnd || !IsWindow(g_inspect_hwnd))
        return;

    BOOL running = InterlockedCompareExchange(&g_running, 0, 0) != 0;
    SetWindowTextW(g_inspect_toggle, running ? L"Pause Capture" : L"Resume Capture");

    static WCHAR text_buf[65536];
    text_buf[0] = L'\0';
    size_t pos = 0;

    WCHAR stats[256];
    AcquireSRWLockShared(&g_lock);
    uint64_t total = g_total_events - g_cleared_seq;
    uint32_t count = g_ring_count;
    uint32_t ctx_count = g_ctx_count;
    size_t mem_kb = (sizeof(g_ring) + sizeof(g_ctxs)) / 1024;

    StringCchPrintfW(stats, ARRAYSIZE(stats),
        L"Status: %s  |  Total events: %llu  |  Ring: %u/%u  |  Contexts: %u/%u  |  Buffer RAM: ~%zu KB",
        running ? L"CAPTURING" : L"PAUSED",
        (unsigned long long)total, count, CAPTURE_RING_CAP, ctx_count, CAPTURE_CTX_CAP, mem_kb);

    uint32_t show = count > 80 ? 80 : count;
    for (uint32_t i = 0; i < show; ++i) {
        uint32_t idx = (g_ring_head + CAPTURE_RING_CAP - 1 - i) % CAPTURE_RING_CAP;
        const CaptureEvent *ev = &g_ring[idx];
        const CaptureContext *ctx = find_context_locked(ev->ctx_id);
        const WCHAR *app = ctx ? exe_basename(ctx->exe) : L"?";

        WCHAR line[320];
        if (ev->type == EV_KEY) {
            const WCHAR *names[] = {L"activity", L"edit", L"navigation", L"shortcut"};
            const WCHAR *name = ev->a >= 0 && ev->a < (int32_t)ARRAYSIZE(names) ? names[ev->a] : names[0];
            const WCHAR *dir = (ev->flags & RI_KEY_BREAK) ? L"UP" : L"DOWN";
            StringCchPrintfW(line, ARRAYSIZE(line), L"#%-6llu KEY %s %s [%s]\r\n",
                (unsigned long long)ev->seq, dir, name, app);
        } else if (ev->type == EV_MOUSE_BTN) {
            StringCchPrintfW(line, ARRAYSIZE(line), L"#%-6llu CLICK flags=0x%04X at (%d,%d)  [%s]\r\n",
                (unsigned long long)ev->seq, ev->flags, ev->a, ev->b, app);
        } else if (ev->type == EV_MOUSE_WHEEL) {
            StringCchPrintfW(line, ARRAYSIZE(line), L"#%-6llu WHEEL delta=%d at (%d,%d)  [%s]\r\n",
                (unsigned long long)ev->seq, ev->c, ev->a, ev->b, app);
        } else if (ev->type == EV_MOUSE_MOVE) {
            StringCchPrintfW(line, ARRAYSIZE(line), L"#%-6llu MOVE  (%d,%d) d=(%d,%d)  [%s]\r\n",
                (unsigned long long)ev->seq, ev->a, ev->b, ev->c, ev->d, app);
        } else if (ev->type == EV_FOCUS) {
            StringCchPrintfW(line, ARRAYSIZE(line), L"#%-6llu FOCUS [%s] \"%s\" (%dx%d @ %d,%d)\r\n",
                (unsigned long long)ev->seq, app, ctx ? ctx->title : L"", ev->c, ev->d, ev->a, ev->b);
        } else if (ev->type == EV_WIN_TITLE) {
            StringCchPrintfW(line, ARRAYSIZE(line), L"#%-6llu TITLE [%s] \"%s\"\r\n",
                (unsigned long long)ev->seq, app, ctx ? ctx->title : L"");
        } else if (ev->type == EV_WIN_GEOM) {
            StringCchPrintfW(line, ARRAYSIZE(line), L"#%-6llu GEOM  [%s] %dx%d @ (%d,%d)\r\n",
                (unsigned long long)ev->seq, app, ev->c, ev->d, ev->a, ev->b);
        } else if (ev->type == EV_SESSION) {
            StringCchPrintfW(line, ARRAYSIZE(line), L"#%-6llu SESS  event=%u session=%d\r\n",
                (unsigned long long)ev->seq, ev->flags, ev->a);
        } else if (ev->type == EV_POWER) {
            StringCchPrintfW(line, ARRAYSIZE(line), L"#%-6llu POWER event=%u\r\n",
                (unsigned long long)ev->seq, ev->flags);
        } else if (ev->type == EV_DISPLAY) {
            StringCchPrintfW(line, ARRAYSIZE(line), L"#%-6llu DISP  %dx%d bpp=%u\r\n",
                (unsigned long long)ev->seq, ev->a, ev->b, ev->flags);
        } else {
            line[0] = L'\0';
        }

        size_t len = lstrlenW(line);
        if (pos + len + 1 < ARRAYSIZE(text_buf)) {
            CopyMemory(text_buf + pos, line, (len + 1) * sizeof(WCHAR));
            pos += len;
        } else {
            break;
        }
    }
    ReleaseSRWLockShared(&g_lock);

    SetWindowTextW(g_inspect_stats, stats);
    SetWindowTextW(g_inspect_edit, text_buf);
}

static void start_capture_thread(void)
{
    if (InterlockedCompareExchange(&g_running, 1, 0) != 0)
        return;
    g_thread = CreateThread(NULL, 0, capture_thread_proc, NULL, 0, &g_thread_id);
    if (!g_thread) {
        InterlockedExchange(&g_running, 0);
    }
}

static void stop_capture_thread(void)
{
    if (g_cap_hwnd && IsWindow(g_cap_hwnd))
        PostMessageW(g_cap_hwnd, WM_CLOSE, 0, 0);
    if (g_thread) {
        WaitForSingleObject(g_thread, 2000);
        CloseHandle(g_thread);
        g_thread = NULL;
        g_thread_id = 0;
    }
    InterlockedExchange(&g_running, 0);
}

static void clear_capture_buffer(void)
{
    clipboard_reset();
    AcquireSRWLockExclusive(&g_lock);
    g_ring_head = 0;
    g_ring_count = 0;
    g_cleared_seq = g_total_events;
    g_ctx_count = g_current_ctx_id ? 1 : 0;
    ReleaseSRWLockExclusive(&g_lock);
    update_inspector_view();
}

static void layout_inspector(HWND hwnd)
{
    RECT rc;
    GetClientRect(hwnd, &rc);
    int w = rc.right - rc.left;
    int h = rc.bottom - rc.top;
    if (w < 200) w = 200;
    if (h < 150) h = 150;

    MoveWindow(g_inspect_stats, 10, 10, w - 20, 22, TRUE);
    MoveWindow(g_inspect_toggle, 10, 38, 115, 26, TRUE);
    MoveWindow(GetDlgItem(hwnd, INSPECT_BTN_REFRESH), 132, 38, 85, 26, TRUE);
    MoveWindow(GetDlgItem(hwnd, INSPECT_BTN_CLEAR), 224, 38, 85, 26, TRUE);
    MoveWindow(g_inspect_edit, 10, 72, w - 20, h - 82, TRUE);
}

static LRESULT CALLBACK inspector_wnd_proc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam)
{
    switch (msg) {
    case WM_CREATE:
        g_ui_font = (HFONT)GetStockObject(DEFAULT_GUI_FONT);
        g_mono_font = CreateFontW(-13, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
            DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
            FIXED_PITCH | FF_MODERN, L"Consolas");

        g_inspect_stats = CreateWindowExW(0, L"STATIC", L"", WS_CHILD | WS_VISIBLE,
            10, 10, 760, 22, hwnd, (HMENU)(INT_PTR)INSPECT_STATIC_STATS, g_instance, NULL);
        g_inspect_toggle = CreateWindowExW(0, L"BUTTON", L"Pause Capture",
            WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON,
            10, 38, 115, 26, hwnd, (HMENU)(INT_PTR)INSPECT_BTN_TOGGLE, g_instance, NULL);
        HWND btn_ref = CreateWindowExW(0, L"BUTTON", L"Refresh",
            WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON,
            132, 38, 85, 26, hwnd, (HMENU)(INT_PTR)INSPECT_BTN_REFRESH, g_instance, NULL);
        HWND btn_clr = CreateWindowExW(0, L"BUTTON", L"Clear",
            WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON,
            224, 38, 85, 26, hwnd, (HMENU)(INT_PTR)INSPECT_BTN_CLEAR, g_instance, NULL);
        g_inspect_edit = CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", L"",
            WS_CHILD | WS_VISIBLE | WS_VSCROLL | WS_HSCROLL |
            ES_MULTILINE | ES_AUTOVSCROLL | ES_AUTOHSCROLL | ES_READONLY,
            10, 72, 760, 420, hwnd, (HMENU)(INT_PTR)INSPECT_EDIT_LOG, g_instance, NULL);

        SendMessageW(g_inspect_stats, WM_SETFONT, (WPARAM)g_ui_font, TRUE);
        SendMessageW(g_inspect_toggle, WM_SETFONT, (WPARAM)g_ui_font, TRUE);
        SendMessageW(btn_ref, WM_SETFONT, (WPARAM)g_ui_font, TRUE);
        SendMessageW(btn_clr, WM_SETFONT, (WPARAM)g_ui_font, TRUE);
        SendMessageW(g_inspect_edit, WM_SETFONT, (WPARAM)(g_mono_font ? g_mono_font : g_ui_font), TRUE);

        SetTimer(hwnd, INSPECT_TIMER_ID, 250, NULL);
        return 0;
    case WM_SIZE:
        layout_inspector(hwnd);
        return 0;
    case WM_TIMER:
        if (wparam == INSPECT_TIMER_ID)
            update_inspector_view();
        return 0;
    case WM_COMMAND:
        switch (LOWORD(wparam)) {
        case INSPECT_BTN_TOGGLE:
            if (InterlockedCompareExchange(&g_running, 0, 0) != 0)
                stop_capture_thread();
            else
                start_capture_thread();
            update_inspector_view();
            return 0;
        case INSPECT_BTN_REFRESH:
            update_inspector_view();
            return 0;
        case INSPECT_BTN_CLEAR:
            clear_capture_buffer();
            return 0;
        }
        return 0;
    case WM_CLOSE:
        DestroyWindow(hwnd);
        return 0;
    case WM_DESTROY:
        KillTimer(hwnd, INSPECT_TIMER_ID);
        if (g_mono_font) {
            DeleteObject(g_mono_font);
            g_mono_font = NULL;
        }
        g_inspect_hwnd = NULL;
        g_inspect_stats = NULL;
        g_inspect_edit = NULL;
        g_inspect_toggle = NULL;
        return 0;
    default:
        return DefWindowProcW(hwnd, msg, wparam, lparam);
    }
}

static void show_inspector(void)
{
    if (g_inspect_hwnd && IsWindow(g_inspect_hwnd)) {
        ShowWindow(g_inspect_hwnd, SW_RESTORE);
        SetForegroundWindow(g_inspect_hwnd);
        update_inspector_view();
        return;
    }

    WNDCLASSW wc;
    ZeroMemory(&wc, sizeof(wc));
    wc.lpfnWndProc = inspector_wnd_proc;
    wc.hInstance = g_instance;
    wc.hbrBackground = (HBRUSH)(COLOR_WINDOW + 1);
    wc.hCursor = LoadCursorW(NULL, IDC_ARROW);
    wc.lpszClassName = L"MenuNookCaptureInspector";
    RegisterClassW(&wc);

    g_inspect_hwnd = CreateWindowExW(0, wc.lpszClassName, L"Menu Nook - Capture Inspector (In-Memory)",
        WS_OVERLAPPEDWINDOW, CW_USEDEFAULT, CW_USEDEFAULT, 820, 540,
        NULL, NULL, g_instance, NULL);
    if (g_inspect_hwnd) {
        layout_inspector(g_inspect_hwnd);
        ShowWindow(g_inspect_hwnd, SW_SHOW);
        UpdateWindow(g_inspect_hwnd);
        update_inspector_view();
    }
}

void capture_start(HINSTANCE instance, HWND owner)
{
    g_instance = instance;
    g_owner_window = owner;
    start_capture_thread();
}

void capture_stop(void)
{
    if (g_inspect_hwnd && IsWindow(g_inspect_hwnd))
        DestroyWindow(g_inspect_hwnd);
    stop_capture_thread();
}

void capture_add_menu(HMENU menu)
{
    HMENU sub = CreatePopupMenu();
    if (!sub)
        return;

    BOOL running = InterlockedCompareExchange(&g_running, 0, 0) != 0;
    AcquireSRWLockShared(&g_lock);
    uint64_t total = g_total_events - g_cleared_seq;
    uint32_t count = g_ring_count;
    ReleaseSRWLockShared(&g_lock);

    WCHAR status[96];
    StringCchPrintfW(status, ARRAYSIZE(status), L"%s (%u in RAM, %llu total)",
        running ? L"Active" : L"Paused", count, (unsigned long long)total);

    AppendMenuW(sub, MF_STRING | MF_GRAYED, 0, status);
    AppendMenuW(sub, MF_SEPARATOR, 0, NULL);
    AppendMenuW(sub, MF_STRING, CAPTURE_MENU_INSPECT, L"Inspect Memory Buffer...");
    AppendMenuW(sub, MF_STRING, CAPTURE_MENU_TOGGLE, running ? L"Pause Capture" : L"Resume Capture");
    AppendMenuW(sub, MF_STRING, CAPTURE_MENU_CLEAR, L"Clear Buffer");

    AppendMenuW(menu, MF_POPUP, (UINT_PTR)sub, L"Capture (Local RAM)");
}

BOOL capture_command(HWND owner, UINT command)
{
    (void)owner;
    switch (command) {
    case CAPTURE_MENU_TOGGLE:
        if (InterlockedCompareExchange(&g_running, 0, 0) != 0)
            stop_capture_thread();
        else
            start_capture_thread();
        update_inspector_view();
        return TRUE;
    case CAPTURE_MENU_INSPECT:
        show_inspector();
        return TRUE;
    case CAPTURE_MENU_CLEAR:
        clear_capture_buffer();
        return TRUE;
    default:
        return FALSE;
    }
}

static BOOL capture_filter_event(const CaptureEvent *ev, uint32_t mask)
{
    /* Security/redaction policy seam: all BEAM capture knobs default OFF (mask == 0). */
    if (!mask)
        return FALSE;
    switch (ev->type) {
    case EV_KEY:
        return (mask & CAPTURE_MASK_KEYS) != 0;
    case EV_MOUSE_BTN:
    case EV_MOUSE_WHEEL:
    case EV_MOUSE_MOVE:
        return (mask & CAPTURE_MASK_MOUSE) != 0;
    case EV_FOCUS:
    case EV_WIN_TITLE:
    case EV_WIN_GEOM:
        return (mask & CAPTURE_MASK_WINDOWS) != 0;
    case EV_SESSION:
    case EV_POWER:
    case EV_DISPLAY:
    case EV_CLIPBOARD:
        return (mask & CAPTURE_MASK_SYSTEM) != 0;
    default:
        return FALSE;
    }
}

static const char *event_type_name(uint16_t type)
{
    switch (type) {
    case EV_KEY: return "KEY";
    case EV_MOUSE_BTN: return "CLICK";
    case EV_MOUSE_WHEEL: return "WHEEL";
    case EV_MOUSE_MOVE: return "MOVE";
    case EV_FOCUS: return "FOCUS";
    case EV_WIN_TITLE: return "TITLE";
    case EV_WIN_GEOM: return "GEOM";
    case EV_SESSION: return "SESS";
    case EV_POWER: return "POWER";
    case EV_DISPLAY: return "DISP";
    case EV_CLIPBOARD: return "CLIP";
    default: return "UNK";
    }
}

static void json_escape_str(const char *src, char *dst, size_t cap)
{
    size_t o = 0;
    for (const unsigned char *p = (const unsigned char *)src; *p && o + 2 < cap; ++p) {
        if (*p == '"' || *p == '\\') {
            if (o + 3 >= cap) break;
            dst[o++] = '\\';
            dst[o++] = (char)*p;
        } else if (*p < 32) {
            dst[o++] = ' ';
        } else {
            dst[o++] = (char)*p;
        }
    }
    dst[o] = '\0';
}

uint64_t capture_current_seq(void)
{
    AcquireSRWLockShared(&g_lock);
    uint64_t seq = g_total_events;
    ReleaseSRWLockShared(&g_lock);
    return seq;
}

void capture_set_wake_event(UINT slot, HANDLE event)
{
    AcquireSRWLockExclusive(&g_lock);
    g_capture_wakes[slot] = event;
    ReleaseSRWLockExclusive(&g_lock);
}

size_t capture_read_batch_json(uint64_t *cursor, uint32_t mask, const char *source,
    char *json_out, size_t cap, UINT max_events)
{
    if (!cursor || !mask || !source || !json_out || !cap || !max_events)
        return 0;

    AcquireSRWLockShared(&g_lock);
    if (!g_ring_count || g_total_events <= *cursor) {
        ReleaseSRWLockShared(&g_lock);
        return 0;
    }

    uint32_t oldest_idx = (g_ring_head + CAPTURE_RING_CAP - g_ring_count) % CAPTURE_RING_CAP;
    size_t pos = 0;
    int n = _snprintf_s(json_out, cap, _TRUNCATE,
        "{\"type\":\"capture_batch\",\"source\":\"%s\",\"after_seq\":%llu,\"events\":[",
        source, (unsigned long long)*cursor);
    if (n <= 0) {
        ReleaseSRWLockShared(&g_lock);
        return 0;
    }
    pos = (size_t)n;

    UINT emitted = 0;
    uint64_t new_cursor = *cursor;
    uint64_t first_seq = g_total_events - g_ring_count + 1;
    uint32_t start = *cursor >= first_seq ? (uint32_t)(*cursor - first_seq + 1) : 0;
    for (uint32_t i = start; i < g_ring_count && emitted < max_events; ++i) {
        uint32_t idx = (oldest_idx + i) % CAPTURE_RING_CAP;
        const CaptureEvent *ev = &g_ring[idx];
        if (!capture_filter_event(ev, mask)) {
            new_cursor = ev->seq;
            continue;
        }

        const CaptureContext *ctx = find_context_locked(ev->ctx_id);
        char app_utf8[MAX_PATH * 3];
        char app_esc[MAX_PATH * 6] = "?";
        if (ctx && ctx->exe[0]) {
            const WCHAR *base = exe_basename(ctx->exe);
            if (WideCharToMultiByte(CP_UTF8, 0, base, -1, app_utf8, sizeof(app_utf8), NULL, NULL))
                json_escape_str(app_utf8, app_esc, sizeof(app_esc));
        }

        char title_utf8[ARRAYSIZE(g_ctxs[0].title) * 3];
        char title_esc[sizeof(title_utf8) * 2] = "";
        BOOL has_title = ctx && (ev->type == EV_FOCUS || ev->type == EV_WIN_TITLE || ev->type == EV_WIN_GEOM);
        if (has_title && WideCharToMultiByte(CP_UTF8, 0, ctx->title, -1, title_utf8, sizeof(title_utf8), NULL, NULL))
            json_escape_str(title_utf8, title_esc, sizeof(title_esc));

        char item[sizeof(app_esc) + sizeof(title_esc) + 256];
        int m = _snprintf_s(item, sizeof(item), _TRUNCATE,
            "%s{\"seq\":%llu,\"ts\":%llu,\"utc_ms\":%llu,\"t\":\"%s\",\"f\":%u,"
            "\"a\":%d,\"b\":%d,\"c\":%d,\"d\":%d,\"app\":\"%s\"%s%s%s}",
            emitted ? "," : "", (unsigned long long)ev->seq,
            (unsigned long long)ev->ts_ms, (unsigned long long)ev->utc_ms,
            event_type_name(ev->type), (unsigned)ev->flags,
            ev->a, ev->b, ev->c, ev->d, app_esc,
            has_title ? ",\"title\":\"" : "", title_esc, has_title ? "\"" : "");
        if (m <= 0 || pos + (size_t)m + 3 > cap)
            break;
        memcpy(json_out + pos, item, (size_t)m);
        pos += (size_t)m;
        emitted++;
        new_cursor = ev->seq;
    }
    ReleaseSRWLockShared(&g_lock);

    *cursor = new_cursor;
    if (!emitted)
        return 0;
    json_out[pos++] = ']';
    json_out[pos++] = '}';
    json_out[pos] = '\0';
    return pos;
}
