#include "app.h"
#include "control.h"
#include "capture.h"
#include "capture_pipe.h"
#include "clipboard.h"
#include "providers.h"
#include "jarvis_native.h"
#include "../res/resource.h"
#include <shellapi.h>
#include <strsafe.h>
#include <wchar.h>
#include <wtsapi32.h>

enum { TRAY_CALLBACK = WM_APP + 1, TRAY_ID = 1, MENU_OPEN = 100, MENU_EXIT, MENU_JARVIS_OPEN,
    JARVIS_TIMER = 40, JARVIS_WATCHDOG = 42 };

static Settings settings;
static UINT taskbar_created;
static NOTIFYICONDATAW icon;
static BOOL icon_added;
static HICON base_icon, pending_icon, ready_icon;
static unsigned long change_count;
static BOOL watcher_ok;
static HANDLE dashboard_start;
static ULONGLONG next_start;
static BOOL open_when_ready;

/* Only the tray thread changes these fields. Launch uses the same serialized
   lifecycle as Control and never blocks the Windows message loop. */
static void ensure_jarvis(HWND window)
{
    if (dashboard_start && WaitForSingleObject(dashboard_start, 0) == WAIT_OBJECT_0) {
        DWORD result = 1;
        BOOL dashboard_ready = GetExitCodeThread(dashboard_start, &result) && result == 0;
        CloseHandle(dashboard_start);
        dashboard_start = NULL;
        if (open_when_ready) {
            open_when_ready = FALSE;
            if (dashboard_ready || jarvis_native_connected())
                jarvis_native_open(window);
            else
                MessageBoxW(window, L"Jarvis could not open its dashboard. Check Menu Nook Control and the current installation.",
                    L"Jarvis", MB_OK | MB_ICONWARNING);
        }
    }
    if (jarvis_native_connected()) {
        next_start = 0;
        if (open_when_ready) {
            open_when_ready = FALSE;
            jarvis_native_open(window);
        }
    } else if (!dashboard_start && GetTickCount64() >= next_start) {
        next_start = GetTickCount64() + 10000;
        dashboard_start = CreateThread(NULL, 0, control_ensure_dashboard, NULL, 0, NULL);
    }
}

static void open_jarvis(HWND window)
{
    open_when_ready = TRUE;
    next_start = 0;
    ensure_jarvis(window);
}

static void update_tooltip(BOOL watching)
{
    watcher_ok = watching;
    UINT live = 0, total = 0;
    providers_counts(&live, &total);
    if (total > 0)
        StringCchPrintfW(icon.szTip, ARRAYSIZE(icon.szTip),
            L"Menu Nook - %u/%u providers live | folder: %lu", live, total, change_count);
    else if (watching)
        StringCchPrintfW(icon.szTip, ARRAYSIZE(icon.szTip),
            L"Menu Nook - folder notifications: %lu", change_count);
    else
        StringCchCopyW(icon.szTip, ARRAYSIZE(icon.szTip), L"Menu Nook - watcher unavailable");

    HICON desired = base_icon;
    if (jarvis_native_enabled()) {
        WCHAR status[128] = {0};
        jarvis_native_status(status, ARRAYSIZE(status));
        StringCchCopyW(icon.szTip, ARRAYSIZE(icon.szTip), status);
        if (wcsstr(status, L"Jarvis: Review pending") == status && pending_icon) desired = pending_icon;
        if (wcsstr(status, L"Jarvis: Review ready") == status && ready_icon) desired = ready_icon;
    } else if (providers_activity_armed())
        StringCchCatW(icon.szTip, ARRAYSIZE(icon.szTip), L" | Jarvis activity ON");

    BOOL changed = icon.hIcon != desired;
    icon.hIcon = desired;
    if (icon_added) {
        icon.uFlags = NIF_TIP | NIF_SHOWTIP | (changed ? NIF_ICON : 0);
        Shell_NotifyIconW(NIM_MODIFY, &icon);
    }
}

static void add_icon(void)
{
    icon.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP;
    icon_added = Shell_NotifyIconW(NIM_ADD, &icon);
    if (icon_added) {
        icon.uVersion = NOTIFYICON_VERSION_4;
        Shell_NotifyIconW(NIM_SETVERSION, &icon);
    }
}

static void provider_result(BOOL success)
{
    if (!icon_added)
        return;
    icon.uFlags = NIF_INFO;
    icon.dwInfoFlags = success ? NIIF_INFO : NIIF_WARNING;
    StringCchCopyW(icon.szInfoTitle, ARRAYSIZE(icon.szInfoTitle), L"Menu Nook");
    StringCchCopyW(icon.szInfo, ARRAYSIZE(icon.szInfo), success ?
        L"Provider action completed. Reopen the menu to see its latest state." :
        L"No confirmation from the provider. The action was not retried.");
    Shell_NotifyIconW(NIM_MODIFY, &icon);
}

static void provider_notify(void)
{
    WCHAR title[64], body[256];
    BOOL warn = FALSE;
    if (!icon_added || !providers_pop_notification(title, ARRAYSIZE(title), body, ARRAYSIZE(body), &warn))
        return;
    icon.uFlags = NIF_INFO;
    icon.dwInfoFlags = warn ? NIIF_WARNING : NIIF_INFO;
    StringCchCopyW(icon.szInfoTitle, ARRAYSIZE(icon.szInfoTitle), title);
    StringCchCopyW(icon.szInfo, ARRAYSIZE(icon.szInfo), body);
    Shell_NotifyIconW(NIM_MODIFY, &icon);
}

static void show_menu(HWND window)
{
    static BOOL tracking;
    if (tracking)
        return;
    POINT point;
    if (!GetCursorPos(&point))
        return;

    HMENU menu = CreatePopupMenu();
    if (!menu)
        return;

    if (AppendMenuW(menu, MF_STRING, MENU_OPEN, L"Launch")) {
        capture_add_menu(menu);
        providers_add_menu(menu);
        if (jarvis_native_enabled()) {
            AppendMenuW(menu, MF_SEPARATOR, 0, NULL);
            AppendMenuW(menu, MF_STRING, MENU_JARVIS_OPEN, L"Open Jarvis");
        }
    }
    if (AppendMenuW(menu, MF_SEPARATOR, 0, NULL) &&
        AppendMenuW(menu, MF_STRING, MENU_EXIT, L"Exit")) {
        providers_prepare_menu();
        tracking = TRUE;
        SetForegroundWindow(window);
        UINT command = (UINT)TrackPopupMenuEx(menu,
            TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON, point.x, point.y, window, NULL);
        tracking = FALSE;
        PostMessageW(window, WM_NULL, 0, 0);
        if (command == MENU_OPEN && !launch_target(window, &settings))
            MessageBoxW(window, L"Could not open the target configured in tray.ini.",
                L"Menu Nook", MB_OK | MB_ICONERROR);
        else if (command == MENU_EXIT)
            PostMessageW(window, WM_CLOSE, 0, 0);
        else if (command == MENU_JARVIS_OPEN) {
            open_jarvis(window);
        }
        else if (command && command != MENU_OPEN && !capture_command(window, command))
            providers_command(window, command);
    }
    DestroyMenu(menu);
}

static LRESULT CALLBACK window_proc(HWND window, UINT message, WPARAM wparam, LPARAM lparam)
{
    if (taskbar_created && message == taskbar_created) {
        add_icon();
        return 0;
    }
    switch (message) {
    case TRAY_CALLBACK:
        if (LOWORD(lparam) == WM_CONTEXTMENU || LOWORD(lparam) == WM_RBUTTONUP)
            show_menu(window);
        else if ((LOWORD(lparam) == NIN_SELECT || LOWORD(lparam) == NIN_KEYSELECT) && jarvis_native_enabled()) {
            open_jarvis(window);
        }
        return 0;

    case WM_HOTKEY:
        if (wparam == PROVIDER_HOTKEY)
            providers_command(window, PROVIDER_HOTKEY);
        return 0;
    case PROVIDER_RESULT:
        provider_result((BOOL)wparam);
        return 0;
    case PROVIDER_NOTIFY:
        provider_notify();
        return 0;
    case PROVIDER_TOOLTIP:
        update_tooltip(watcher_ok);
        return 0;
    case WM_TIMER:
        if (wparam == JARVIS_WATCHDOG) providers_activity_watchdog();
        if (wparam == JARVIS_TIMER) {
            jarvis_native_sample(0);
            ensure_jarvis(window);
            update_tooltip(watcher_ok);
        }
        return 0;
    case WM_WTSSESSION_CHANGE:
        jarvis_native_sample((UINT)wparam);
        if (wparam == WTS_SESSION_LOCK || wparam == WTS_SESSION_LOGOFF ||
            wparam == WTS_CONSOLE_DISCONNECT || wparam == WTS_REMOTE_DISCONNECT)
            providers_pause_activity();
        return 0;
    case WM_POWERBROADCAST:
        if (wparam == PBT_APMSUSPEND) {
            providers_pause_activity();
            jarvis_native_revoke();
        }
        return TRUE;
    case WM_DESTROY:
        providers_pause_activity();
        KillTimer(window, JARVIS_WATCHDOG);
        KillTimer(window, JARVIS_TIMER);
        if (dashboard_start) CloseHandle(dashboard_start);
        jarvis_native_stop(window);
        WTSUnRegisterSessionNotification(window);
        capture_pipe_stop();
        capture_stop();
        clipboard_stop();
        providers_stop(window);
        if (icon_added)
            Shell_NotifyIconW(NIM_DELETE, &icon);
        PostQuitMessage(0);
        return 0;
    default:
        return DefWindowProcW(window, message, wparam, lparam);
    }
}

static int run_loop(HANDLE watcher)
{
    int result = 0;
    for (;;) {
        const DWORD count = watcher == INVALID_HANDLE_VALUE ? 0 : 1;
        DWORD ready = MsgWaitForMultipleObjectsEx(count, count ? &watcher : NULL,
            INFINITE, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
        if (ready == WAIT_FAILED) {
            result = 1;
            break;
        }
        if (count && ready == WAIT_OBJECT_0) {
            if (FindNextChangeNotification(watcher)) {
                ++change_count;
                update_tooltip(TRUE);
            } else {
                FindCloseChangeNotification(watcher);
                watcher = INVALID_HANDLE_VALUE;
                update_tooltip(FALSE);
            }
        }

        MSG message;
        while (PeekMessageW(&message, NULL, 0, 0, PM_REMOVE)) {
            if (message.message == WM_QUIT)
                goto done;
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }
    }

done:
    if (watcher != INVALID_HANDLE_VALUE)
        FindCloseChangeNotification(watcher);
    return result;
}

static int run_tray(HINSTANCE instance)
{
    if (!load_settings(&settings)) {
        MessageBoxW(NULL, L"Could not load launcher settings.", L"Menu Nook", MB_OK | MB_ICONERROR);
        return 1;
    }

    taskbar_created = RegisterWindowMessageW(L"TaskbarCreated");
    WNDCLASSW type = {0};
    type.lpfnWndProc = window_proc;
    type.hInstance = instance;
    type.lpszClassName = L"MenuNookWindow";
    if (!taskbar_created || !RegisterClassW(&type))
        return 1;

    HWND window = CreateWindowExW(0, type.lpszClassName, L"Menu Nook", WS_OVERLAPPED,
        0, 0, 0, 0, NULL, NULL, instance, NULL);
    if (!window)
        return 1;

    HANDLE watcher = FindFirstChangeNotificationW(settings.folder, FALSE,
        FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_DIR_NAME | FILE_NOTIFY_CHANGE_LAST_WRITE);
    icon.cbSize = sizeof(icon);
    icon.hWnd = window;
    icon.uID = TRAY_ID;
    icon.uCallbackMessage = TRAY_CALLBACK;
    base_icon = (HICON)LoadImageW(instance, MAKEINTRESOURCEW(IDI_MENU_NOOK), IMAGE_ICON,
        GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON), LR_SHARED);
    pending_icon = (HICON)LoadImageW(instance, MAKEINTRESOURCEW(IDI_JARVIS_PENDING), IMAGE_ICON,
        GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON), LR_SHARED);
    ready_icon = (HICON)LoadImageW(instance, MAKEINTRESOURCEW(IDI_JARVIS_READY), IMAGE_ICON,
        GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON), LR_SHARED);
    update_tooltip(watcher != INVALID_HANDLE_VALUE);
    add_icon();

    clipboard_start(settings.ini);
    capture_start(instance, window);
    capture_pipe_start();
    BOOL session_events = WTSRegisterSessionNotification(window, NOTIFY_FOR_THIS_SESSION);
    BOOL watchdog = SetTimer(window, JARVIS_WATCHDOG, 1000, NULL) != 0;
    providers_start(window, settings.ini, session_events && watchdog);
    if (session_events && watchdog && jarvis_native_start(window)) {
        if (!SetTimer(window, JARVIS_TIMER, 500, NULL)) jarvis_native_stop(window);
        update_tooltip(watcher_ok);
    }
    int result = run_loop(watcher);
    if (IsWindow(window))
        DestroyWindow(window);
    return result;
}

int WINAPI wWinMain(HINSTANCE instance, HINSTANCE previous, PWSTR command, int show)
{
    (void)previous;
    (void)show;

    if (*command) {
        int count = 0;
        WCHAR **args = CommandLineToArgvW(GetCommandLineW(), &count);
        if (!args)
            return 1;
        if (count >= 2 && !wcsncmp(args[1], L"--jarvis-", 9)) {
            int result = jarvis_native_helper(count, args);
            LocalFree(args);
            return result;
        }
        if (count >= 2 && !wcscmp(args[1], L"--control")) {
            int result = count <= 3 ? control_run(instance) : 1;
            LocalFree(args);
            return result;
        }
        LocalFree(args);
    }

    HANDLE mutex = CreateMutexW(NULL, FALSE, L"Local\\MenuNook.36d5ac08-a0ce-4fe7-9fe3-8e489e38afa3");
    DWORD status = GetLastError();
    if (!mutex)
        return 1;
    int result = status == ERROR_ALREADY_EXISTS ? 0 : run_tray(instance);
    CloseHandle(mutex);
    return result;
}
