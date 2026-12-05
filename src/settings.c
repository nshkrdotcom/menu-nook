#include "app.h"
#include <shellapi.h>
#include <wchar.h>

BOOL load_settings(Settings *settings)
{
    WCHAR *ini = settings->ini;
    DWORD length = GetModuleFileNameW(NULL, ini, ARRAYSIZE(settings->ini));
    if (!length || length >= ARRAYSIZE(settings->ini))
        return FALSE;

    WCHAR *name = wcsrchr(ini, L'\\');
    if (!name)
        return FALSE;

    size_t prefix = (size_t)(name + 1 - ini);
    if (wcscpy_s(settings->folder, ARRAYSIZE(settings->folder), ini))
        return FALSE;
    settings->folder[prefix] = L'\0';
    if (wcscpy_s(name + 1, ARRAYSIZE(settings->ini) - prefix, L"tray.ini"))
        return FALSE;

    DWORD copied = GetPrivateProfileStringW(L"launcher", L"target", L"notepad.exe",
        settings->target, ARRAYSIZE(settings->target), ini);
    if (!copied || copied >= ARRAYSIZE(settings->target) - 1)
        return FALSE;

    WCHAR folder[MAX_PATH];
    copied = GetPrivateProfileStringW(L"watcher", L"folder", settings->folder,
        folder, ARRAYSIZE(folder), ini);
    if (!copied || copied >= ARRAYSIZE(folder) - 1)
        return FALSE;

    if (wcscpy_s(settings->folder, ARRAYSIZE(settings->folder), folder))
        return FALSE;
    return TRUE;
}

BOOL launch_target(HWND owner, const Settings *settings)
{
    SHELLEXECUTEINFOW request = {0};
    request.cbSize = sizeof(request);
    request.fMask = SEE_MASK_FLAG_NO_UI;
    request.hwnd = owner;
    request.lpFile = settings->target;
    request.nShow = SW_SHOWNORMAL;
    return ShellExecuteExW(&request);
}
