#include <winsock2.h>
#include <iphlpapi.h>
#include <commctrl.h>
#include <shellapi.h>
#include <strsafe.h>
#include <stdlib.h>
#include <wchar.h>
#include "control.h"
#include "providers.h"
#include "../res/resource.h"

enum {
    STATUS_READY = WM_APP + 10,
    TRAY_STATUS = 100, DASH_STATUS, DASH_LINK, CONTROL_ERROR,
    START_TRAY, STOP_TRAY, START_DASH, STOP_DASH, OPEN_DASH, START_BOTH, REFRESH,
    CONTROL_END
};

static const WCHAR control_class[] = L"MenuNookControlWindow";

typedef struct {
    WCHAR exe[MAX_PATH];
    WCHAR directory[MAX_PATH];
    WCHAR release[MAX_PATH];
    WCHAR token[65];
    USHORT port;
} Enrollment;

typedef struct {
    HWND window;
    UINT action;
    BOOL tray_running;
    BOOL tray_managed;
    BOOL enrolled;
    BOOL provider_running;
    BOOL provider_managed;
    USHORT dashboard_port;
    WCHAR runtime[128];
    WCHAR error[192];
} Work;

typedef struct {
    Work *work;
    HANDLE thread;
    HFONT font;
    HICON small_icon;
    HICON large_icon;
    BOOL closing;
} Control;

static BOOL load_enrollment(Enrollment *config)
{
    DWORD length = GetModuleFileNameW(NULL, config->exe, ARRAYSIZE(config->exe));
    if (!length || length >= ARRAYSIZE(config->exe))
        return FALSE;
    StringCchCopyW(config->directory, ARRAYSIZE(config->directory), config->exe);
    WCHAR *tail = wcsrchr(config->directory, L'\\');
    if (!tail)
        return FALSE;
    *tail = L'\0';

    WCHAR ini[MAX_PATH];
    if (FAILED(StringCchPrintfW(ini, ARRAYSIZE(ini), L"%s\\tray.ini", config->directory)))
        return FALSE;
    for (UINT i = 1; i <= 8; ++i) {
        WCHAR section[16], name[64], port[8];
        StringCchPrintfW(section, ARRAYSIZE(section), L"provider%u", i);
        GetPrivateProfileStringW(section, L"instance", L"", name, ARRAYSIZE(name), ini);
        if (_wcsicmp(name, L"desktop-example"))
            continue;
        GetPrivateProfileStringW(section, L"port", L"", port, ARRAYSIZE(port), ini);
        DWORD token_len = GetPrivateProfileStringW(section, L"token", L"", config->token,
            ARRAYSIZE(config->token), ini);
        DWORD release_len = GetPrivateProfileStringW(section, L"release_root", L"", config->release,
            ARRAYSIZE(config->release), ini);
        unsigned long number = wcstoul(port, NULL, 10);
        if (number == 0 || number > 65535 || wcsspn(port, L"0123456789") != wcslen(port) ||
            token_len < 32 || token_len > 63 ||
            wcsspn(config->token, L"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.") != token_len ||
            !release_len || release_len >= ARRAYSIZE(config->release) - 1 ||
            wcslen(config->release) < 3 || config->release[1] != L':' || config->release[2] != L'\\' ||
            wcschr(config->release, L'"'))
            return FALSE;
        WCHAR resolved[MAX_PATH];
        DWORD size = GetFullPathNameW(config->release, ARRAYSIZE(resolved), resolved, NULL);
        if (!size || size >= ARRAYSIZE(resolved))
            return FALSE;
        StringCchCopyW(config->release, ARRAYSIZE(config->release), resolved);
        config->port = (USHORT)number;
        return TRUE;
    }
    return FALSE;
}

static HWND tray_window(void)
{
    return FindWindowW(L"MenuNookWindow", L"Menu Nook");
}

static BOOL process_path(HANDLE process, WCHAR *path)
{
    DWORD capacity = MAX_PATH;
    return QueryFullProcessImageNameW(process, 0, path, &capacity);
}

static HANDLE open_tray(HWND window, const Enrollment *config)
{
    DWORD pid = 0;
    GetWindowThreadProcessId(window, &pid);
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, FALSE, pid);
    WCHAR path[MAX_PATH];
    if (process && process_path(process, path) && !_wcsicmp(path, config->exe))
        return process;
    if (process)
        CloseHandle(process);
    return NULL;
}

static BOOL listener_pid(USHORT port, DWORD *pid)
{
    *pid = 0;
    DWORD size = 0;
    if (GetExtendedTcpTable(NULL, &size, FALSE, AF_INET, TCP_TABLE_OWNER_PID_LISTENER, 0) != ERROR_INSUFFICIENT_BUFFER)
        return FALSE;

    for (UINT attempt = 0; attempt < 3; ++attempt) {
        MIB_TCPTABLE_OWNER_PID *table = malloc(size);
        if (!table)
            return FALSE;
        DWORD error = GetExtendedTcpTable(table, &size, FALSE, AF_INET, TCP_TABLE_OWNER_PID_LISTENER, 0);
        if (error == NO_ERROR) {
            BOOL unique = TRUE;
            for (DWORD i = 0; i < table->dwNumEntries; ++i) {
                const MIB_TCPROW_OWNER_PID *row = &table->table[i];
                if ((USHORT)row->dwLocalPort != (USHORT)((port << 8) | (port >> 8)))
                    continue;
                if (*pid && *pid != row->dwOwningPid)
                    unique = FALSE;
                if (row->dwLocalAddr != 0x0100007fUL)
                    unique = FALSE;
                *pid = row->dwOwningPid;
            }
            free(table);
            return unique;
        }
        free(table);
        if (error != ERROR_INSUFFICIENT_BUFFER)
            break;
    }
    return FALSE;
}

static BOOL is_packaged_process(HANDLE process, const Enrollment *config)
{
    WCHAR path[MAX_PATH];
    size_t length = wcslen(config->release);
    if (!process || !process_path(process, path) || _wcsnicmp(path, config->release, length) ||
        _wcsnicmp(path + length, L"\\erts-", 6))
        return FALSE;
    const WCHAR *bin = wcschr(path + length + 6, L'\\');
    return bin && !_wcsicmp(bin, L"\\bin\\erl.exe");
}

static void refresh(Work *work, const Enrollment *config)
{
    HWND tray = tray_window();
    work->tray_running = tray != NULL;
    HANDLE process = tray ? open_tray(tray, config) : NULL;
    work->tray_managed = process != NULL;
    if (process)
        CloseHandle(process);

    work->provider_running = work->enrolled &&
        providers_desktop_probe(config->port, config->token, &work->dashboard_port,
            work->runtime, ARRAYSIZE(work->runtime));
    DWORD pid = 0;
    if (work->provider_running && listener_pid(config->port, &pid) && pid) {
        process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
        work->provider_managed = is_packaged_process(process, config);
        if (process)
            CloseHandle(process);
    }
}

static BOOL launch(const WCHAR *exe, WCHAR *command, const WCHAR *directory, DWORD flags, HANDLE *handle)
{
    STARTUPINFOW startup = {.cb = sizeof(startup)};
    PROCESS_INFORMATION process = {0};
    if (!CreateProcessW(exe, command, NULL, NULL, FALSE, flags, NULL, directory, &startup, &process))
        return FALSE;
    CloseHandle(process.hThread);
    if (handle)
        *handle = process.hProcess;
    else
        CloseHandle(process.hProcess);
    return TRUE;
}

static const WCHAR *start_tray(const Enrollment *config)
{
    if (!tray_window() && !launch(config->exe, NULL, config->directory, DETACHED_PROCESS, NULL))
        return L"Windows could not start the Menu Nook tray.";
    for (UINT i = 0; i < 30; ++i) {
        if (tray_window())
            return NULL;
        Sleep(50);
    }
    return L"The tray window did not appear.";
}

static const WCHAR *stop_tray(const Enrollment *config)
{
    HWND tray = tray_window();
    if (!tray)
        return NULL;
    HANDLE process = open_tray(tray, config);
    if (!process)
        return L"The tray belongs to another Menu Nook installation.";
    BOOL stopped = PostMessageW(tray, WM_CLOSE, 0, 0) && WaitForSingleObject(process, 5000) == WAIT_OBJECT_0;
    CloseHandle(process);
    return stopped ? NULL : L"The installed tray did not close.";
}

static BOOL launch_provider(const Enrollment *config, HANDLE *process)
{
    WCHAR system[MAX_PATH], cmd[MAX_PATH], release[MAX_PATH], port[8];
    UINT size = GetSystemDirectoryW(system, ARRAYSIZE(system));
    if (!size || size >= ARRAYSIZE(system) ||
        FAILED(StringCchPrintfW(cmd, ARRAYSIZE(cmd), L"%s\\cmd.exe", system)) ||
        FAILED(StringCchPrintfW(release, ARRAYSIZE(release), L"%s\\bin\\nook_desktop.bat", config->release)) ||
        GetFileAttributesW(release) == INVALID_FILE_ATTRIBUTES)
        return FALSE;
    StringCchPrintfW(port, ARRAYSIZE(port), L"%u", (unsigned)config->port);

    // Only this controller's action worker launches processes, and the overrides are restored before it returns.
    const WCHAR *names[] = {L"NOOK_CONTROL_RELEASE", L"NOOK_CONTROL_ROOT", L"NOOK_EXAMPLE_TOKEN",
        L"NOOK_EXAMPLE_PORT", L"NOOK_EXAMPLE_INSTANCE", L"RELEASE_DISTRIBUTION", L"ERL_AFLAGS"};
    const WCHAR *values[] = {release, config->release, config->token, port, L"desktop-example",
        L"none", L"+S 2:2 +SDcpu 1 +SDio 1"};
    WCHAR *previous[ARRAYSIZE(names)] = {0};
    UINT changed = 0;
    for (; changed < ARRAYSIZE(names); ++changed) {
        size_t length;
        if (_wdupenv_s(&previous[changed], &length, names[changed]) ||
            !SetEnvironmentVariableW(names[changed], values[changed]))
            break;
    }
    WCHAR command[] = L"cmd.exe /d /s /v:off /c \"\"%NOOK_CONTROL_RELEASE%\" start "
        L"1>\"%NOOK_CONTROL_ROOT%\\..\\desktop-provider.log\" 2>\"%NOOK_CONTROL_ROOT%\\..\\desktop-provider-errors.log\"\"";
    BOOL ok = changed == ARRAYSIZE(names) && launch(cmd, command, config->release, CREATE_NO_WINDOW, process);
    for (UINT i = 0; i < changed; ++i)
        SetEnvironmentVariableW(names[i], previous[i]);
    for (UINT i = 0; i < ARRAYSIZE(previous); ++i)
        free(previous[i]);
    return ok;
}

static const WCHAR *start_dashboard(const Enrollment *config, USHORT *dashboard, WCHAR *runtime, size_t cap)
{
    if (!config->port)
        return L"Desktop Lab is not enrolled. Install with -Demo first.";
    if (providers_desktop_probe(config->port, config->token, dashboard, runtime, cap))
        return NULL;
    DWORD pid;
    if (!listener_pid(config->port, &pid) || pid)
        return L"The provider port is already in use.";
    HANDLE child;
    if (!launch_provider(config, &child))
        return L"Could not launch the packaged Desktop Lab release.";
    BOOL ready = FALSE;
    for (UINT i = 0; i < 30; ++i) {
        if (providers_desktop_probe(config->port, config->token, dashboard, runtime, cap)) {
            ready = TRUE;
            break;
        }
        if (WaitForSingleObject(child, 100) != WAIT_TIMEOUT)
            break;
    }
    CloseHandle(child);
    return ready ? NULL : L"Desktop Lab did not start. Check desktop-provider-errors.log.";
}

static const WCHAR *stop_dashboard(const Enrollment *config)
{
    DWORD pid = 0, verified = 0;
    if (!config->port || !listener_pid(config->port, &pid))
        return L"Could not identify the owner of the provider port.";
    if (!pid)
        return NULL;
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_TERMINATE | SYNCHRONIZE,
        FALSE, pid);
    USHORT dashboard;
    WCHAR runtime[128];
    BOOL owned = is_packaged_process(process, config) &&
        providers_desktop_probe(config->port, config->token, &dashboard, runtime, ARRAYSIZE(runtime)) &&
        listener_pid(config->port, &verified) && verified == pid;
    BOOL stopped = owned && TerminateProcess(process, 0) &&
        WaitForSingleObject(process, 5000) == WAIT_OBJECT_0;
    if (process)
        CloseHandle(process);
    if (!owned)
        return L"The provider was started elsewhere and was left running.";
    return stopped ? NULL : L"The packaged provider did not stop.";
}

static DWORD WINAPI worker(void *parameter)
{
    Work *work = parameter;
    Enrollment config = {0};
    work->enrolled = load_enrollment(&config);
    const WCHAR *error = NULL;
    USHORT dashboard = 0;
    WCHAR runtime[128];
    if (work->action == START_TRAY)
        error = start_tray(&config);
    else if (work->action == STOP_TRAY)
        error = stop_tray(&config);
    else if (work->action != REFRESH) {
        HANDLE mutex = CreateMutexW(NULL, FALSE, L"Local\\MenuNookDesktopLabLifecycle");
        DWORD wait = mutex ? WaitForSingleObject(mutex, 5000) : WAIT_FAILED;
        if (wait == WAIT_OBJECT_0 || wait == WAIT_ABANDONED) {
            if (work->action == STOP_DASH)
                error = stop_dashboard(&config);
            else
                error = start_dashboard(&config, &dashboard, runtime, ARRAYSIZE(runtime));
            ReleaseMutex(mutex);
        } else {
            error = L"Desktop Lab is busy. Try again in a moment.";
        }
        if (mutex)
            CloseHandle(mutex);
        if (!error && work->action == START_BOTH)
            error = start_tray(&config);
        if (!error && work->action == OPEN_DASH) {
            WCHAR url[48];
            StringCchPrintfW(url, ARRAYSIZE(url), L"http://127.0.0.1:%u/", (unsigned)dashboard);
            if (!dashboard)
                error = L"The provider is running, but the dashboard page is unavailable.";
            else if ((INT_PTR)ShellExecuteW(NULL, L"open", url, NULL, NULL, SW_SHOWNORMAL) <= 32)
                error = L"Windows could not open the dashboard in your browser.";
        }
    }
    if (error)
        StringCchCopyW(work->error, ARRAYSIZE(work->error), error);
    refresh(work, &config);
    SecureZeroMemory(config.token, sizeof(config.token));
    PostMessageW(work->window, STATUS_READY, 0, 0);
    return 0;
}

static void begin_work(HWND window, Control *state, UINT action)
{
    if (state->thread)
        return;
    Work *work = calloc(1, sizeof(*work));
    if (!work)
        return;
    work->window = window;
    work->action = action;
    state->work = work;
    state->thread = CreateThread(NULL, 0, worker, work, 0, NULL);
    if (!state->thread) {
        state->work = NULL;
        free(work);
        SetDlgItemTextW(window, CONTROL_ERROR, L"Could not start the status check.");
        return;
    }
    for (int id = START_TRAY; id < CONTROL_END; ++id)
        EnableWindow(GetDlgItem(window, id), FALSE);
    EnableWindow(GetDlgItem(window, DASH_LINK), FALSE);
    SetDlgItemTextW(window, CONTROL_ERROR, action == REFRESH ? L"" : L"Working...");
}

static void show_status(HWND window, Control *state)
{
    Work *work = state->work;
    if (!work)
        return;
    CloseHandle(state->thread);
    state->thread = NULL;
    state->work = NULL;
    if (state->closing) {
        free(work);
        DestroyWindow(window);
        return;
    }
    SetDlgItemTextW(window, TRAY_STATUS, !work->tray_running ? L"Menu Nook tray: stopped" :
        work->tray_managed ? L"Menu Nook tray: running" : L"Menu Nook tray: running elsewhere");
    WCHAR line[200];
    if (work->dashboard_port) {
        StringCchPrintfW(line, ARRAYSIZE(line), L"Dashboard: <a>http://127.0.0.1:%u/</a>%s",
            (unsigned)work->dashboard_port, work->provider_managed ? L"" : L" (started elsewhere)");
        SetDlgItemTextW(window, DASH_LINK, line);
    }
    StringCchPrintfW(line, ARRAYSIZE(line), L"Dashboard: %s",
        !work->enrolled ? L"Desktop Lab is not enrolled" : !work->provider_running ? L"stopped or unreachable" :
        work->dashboard_port ? work->runtime : L"provider running, page unavailable");
    SetDlgItemTextW(window, DASH_STATUS, line);
    ShowWindow(GetDlgItem(window, DASH_LINK), work->dashboard_port ? SW_SHOW : SW_HIDE);
    ShowWindow(GetDlgItem(window, DASH_STATUS), work->dashboard_port ? SW_HIDE : SW_SHOW);
    EnableWindow(GetDlgItem(window, DASH_LINK), work->dashboard_port != 0);
    EnableWindow(GetDlgItem(window, START_TRAY), !work->tray_running);
    EnableWindow(GetDlgItem(window, STOP_TRAY), work->tray_managed);
    EnableWindow(GetDlgItem(window, START_DASH), work->enrolled && !work->provider_running);
    EnableWindow(GetDlgItem(window, STOP_DASH), work->provider_managed);
    EnableWindow(GetDlgItem(window, OPEN_DASH), work->enrolled &&
        (!work->provider_running || work->dashboard_port));
    EnableWindow(GetDlgItem(window, START_BOTH), work->enrolled &&
        (!work->tray_running || !work->provider_running));
    EnableWindow(GetDlgItem(window, REFRESH), TRUE);
    SetDlgItemTextW(window, CONTROL_ERROR, work->error);
    free(work);
}

static void add_control(HWND window, int id, const WCHAR *class_name, const WCHAR *text, DWORD style)
{
    CreateWindowExW(0, class_name, text, WS_CHILD | style, 0, 0, 0, 0, window,
        (HMENU)(INT_PTR)id, GetModuleHandleW(NULL), NULL);
}

static void layout(HWND window, Control *state, UINT dpi)
{
    static const int positions[][4] = {
        {16, 14, 412, 22}, {16, 88, 412, 22}, {16, 88, 412, 22}, {16, 216, 412, 44},
        {16, 42, 128, 32}, {152, 42, 128, 32}, {16, 116, 128, 32}, {152, 116, 128, 32},
        {288, 116, 140, 32}, {16, 168, 128, 32}, {288, 168, 140, 32}
    };
    HFONT font = CreateFontW(-MulDiv(10, (int)dpi, 72), 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
        DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, DEFAULT_PITCH, L"Segoe UI");
    for (int id = TRAY_STATUS; id < CONTROL_END; ++id) {
        HWND child = GetDlgItem(window, id);
        const int *p = positions[id - TRAY_STATUS];
        MoveWindow(child, MulDiv(p[0], (int)dpi, 96), MulDiv(p[1], (int)dpi, 96),
            MulDiv(p[2], (int)dpi, 96), MulDiv(p[3], (int)dpi, 96), TRUE);
        SendMessageW(child, WM_SETFONT, (WPARAM)font, TRUE);
    }
    if (state->font)
        DeleteObject(state->font);
    state->font = font;
    HINSTANCE instance = GetModuleHandleW(NULL);
    state->small_icon = LoadImageW(instance, MAKEINTRESOURCEW(IDI_MENU_NOOK), IMAGE_ICON,
        GetSystemMetricsForDpi(SM_CXSMICON, dpi), GetSystemMetricsForDpi(SM_CYSMICON, dpi), LR_SHARED);
    state->large_icon = LoadImageW(instance, MAKEINTRESOURCEW(IDI_MENU_NOOK), IMAGE_ICON,
        GetSystemMetricsForDpi(SM_CXICON, dpi), GetSystemMetricsForDpi(SM_CYICON, dpi), LR_SHARED);
    SendMessageW(window, WM_SETICON, ICON_SMALL, (LPARAM)state->small_icon);
    SendMessageW(window, WM_SETICON, ICON_BIG, (LPARAM)state->large_icon);
}

static LRESULT CALLBACK control_proc(HWND window, UINT msg, WPARAM wparam, LPARAM lparam)
{
    Control *state = (Control *)GetWindowLongPtrW(window, GWLP_USERDATA);
    switch (msg) {
    case WM_CREATE: {
        const CREATESTRUCTW *creation = (const CREATESTRUCTW *)lparam;
        state = creation->lpCreateParams;
        SetWindowLongPtrW(window, GWLP_USERDATA, (LONG_PTR)state);
        add_control(window, TRAY_STATUS, L"STATIC", L"Menu Nook tray: Checking...", WS_VISIBLE);
        add_control(window, DASH_STATUS, L"STATIC", L"Dashboard: Checking...", WS_VISIBLE);
        add_control(window, DASH_LINK, WC_LINK, L"", WS_TABSTOP);
        add_control(window, CONTROL_ERROR, L"STATIC", L"", WS_VISIBLE);
        const WCHAR *labels[] = {L"Start tray", L"Stop tray", L"Start dashboard", L"Stop dashboard",
            L"Open dashboard", L"Start both", L"Refresh"};
        for (int id = START_TRAY; id < CONTROL_END; ++id)
            add_control(window, id, L"BUTTON", labels[id - START_TRAY], WS_VISIBLE | WS_TABSTOP | WS_DISABLED);
        layout(window, state, GetDpiForWindow(window));
        return 0;
    }
    case WM_DPICHANGED: {
        const RECT *rect = (const RECT *)lparam;
        SetWindowPos(window, NULL, rect->left, rect->top, rect->right - rect->left,
            rect->bottom - rect->top, SWP_NOACTIVATE | SWP_NOZORDER);
        layout(window, state, HIWORD(wparam));
        return 0;
    }
    case WM_COMMAND:
        if (LOWORD(wparam) >= START_TRAY && LOWORD(wparam) < CONTROL_END)
            begin_work(window, state, LOWORD(wparam));
        return 0;
    case WM_NOTIFY: {
        const NMHDR *notification = (const NMHDR *)lparam;
        if (notification->idFrom == DASH_LINK &&
            (notification->code == NM_CLICK || notification->code == NM_RETURN))
            begin_work(window, state, OPEN_DASH);
        return 0;
    }
    case STATUS_READY:
        show_status(window, state);
        return 0;
    case WM_CLOSE:
        if (state->thread) {
            state->closing = TRUE;
            ShowWindow(window, SW_HIDE);
            return 0;
        }
        break;
    case WM_DESTROY:
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(window, msg, wparam, lparam);
}

int control_run(HINSTANCE instance)
{
    HANDLE mutex = CreateMutexW(NULL, TRUE, L"Local\\MenuNookControlWindow");
    DWORD status = GetLastError();
    if (!mutex)
        return 1;
    if (status == ERROR_ALREADY_EXISTS) {
        HWND existing = FindWindowW(control_class, NULL);
        if (existing) {
            if (IsIconic(existing))
                ShowWindow(existing, SW_RESTORE);
            SetForegroundWindow(existing);
        }
        CloseHandle(mutex);
        return 0;
    }

    INITCOMMONCONTROLSEX common = {.dwSize = sizeof(common), .dwICC = ICC_LINK_CLASS};
    InitCommonControlsEx(&common);
    WNDCLASSW type = {.lpfnWndProc = control_proc, .hInstance = instance, .lpszClassName = control_class,
        .hCursor = LoadCursorW(NULL, IDC_ARROW), .hbrBackground = (HBRUSH)(COLOR_BTNFACE + 1)};
    Control state = {0};
    DWORD style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX;
    UINT dpi = GetDpiForSystem();
    RECT rect = {0, 0, MulDiv(444, (int)dpi, 96), MulDiv(260, (int)dpi, 96)};
    AdjustWindowRectExForDpi(&rect, style, FALSE, WS_EX_CONTROLPARENT, dpi);
    HWND window = RegisterClassW(&type) ? CreateWindowExW(WS_EX_CONTROLPARENT, control_class,
        L"Menu Nook Control", style, CW_USEDEFAULT, CW_USEDEFAULT, rect.right - rect.left,
        rect.bottom - rect.top, NULL, NULL, instance, &state) : NULL;
    if (!window) {
        CloseHandle(mutex);
        return 1;
    }
    ShowWindow(window, SW_SHOWNORMAL);
    UpdateWindow(window);
    begin_work(window, &state, REFRESH);
    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) {
        if (!IsDialogMessageW(window, &msg)) {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
    if (state.thread)
        CloseHandle(state.thread);
    if (state.font)
        DeleteObject(state.font);
    CloseHandle(mutex);
    return 0;
}
