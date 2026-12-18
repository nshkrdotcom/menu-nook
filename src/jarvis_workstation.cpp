#include "jarvis_workstation.h"
#include "jarvis_content.h"
#include <strsafe.h>
#include <appmodel.h>

WsiKeyClass jarvis_workstation_key_class(UINT vk, BOOL shortcut) {
    if (shortcut) return WSI_KEY_SHORTCUT;
    switch (vk) {
    case VK_BACK: case VK_DELETE: case VK_INSERT: return WSI_KEY_EDIT;
    case VK_LEFT: case VK_RIGHT: case VK_UP: case VK_DOWN:
    case VK_HOME: case VK_END: case VK_PRIOR: case VK_NEXT: case VK_TAB:
        return WSI_KEY_NAVIGATION;
    default: return WSI_KEY_OTHER;
    }
}
namespace {
bool writeBytes(const void *data, DWORD length) {
    DWORD written = 0;
    return WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), data, length, &written, nullptr) && written == length;
}
bool verifiedImage(DWORD pid, ULONGLONG *created) {
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!h) return false;
    WCHAR path[MAX_PATH], sys[MAX_PATH], expected[MAX_PATH], family[256];
    DWORD length = MAX_PATH;
    UINT32 count = ARRAYSIZE(family);
    FILETIME start, end, kernel, user;
    bool ok = GetProcessTimes(h,&start,&end,&kernel,&user) &&
        QueryFullProcessImageNameW(h,0,path,&length) && GetWindowsDirectoryW(sys,MAX_PATH) &&
        SUCCEEDED(StringCchPrintfW(expected, MAX_PATH, L"%s\\System32\\notepad.exe", sys));
    if (ok) {
        *created = (ULONGLONG(start.dwHighDateTime)<<32) | start.dwLowDateTime;
        ok = !_wcsicmp(path,expected) || (
            GetPackageFamilyName(h,&count,family)==ERROR_SUCCESS &&
            !_wcsicmp(family,L"Microsoft.WindowsNotepad_8wekyb3d8bbwe") &&
            wcsrchr(path,L'\\') && !_wcsicmp(wcsrchr(path,L'\\'),L"\\Notepad.exe"));
    }
    CloseHandle(h);
    return ok;
}
bool foreground(HWND window, DWORD pid) {
    DWORD actual = 0, affinity = 0;
    return GetForegroundWindow()==window && GetWindowThreadProcessId(window,&actual) &&
        actual==pid && GetWindowDisplayAffinity(window,&affinity) && affinity==WDA_NONE;
}
BOOL permitText(const JarvisContentBinding *b, size_t) {
    GUITHREADINFO info = {sizeof(info)};
    return foreground(GetAncestor(b->window,GA_ROOT),b->process) &&
        GetGUIThreadInfo(0,&info) && info.hwndFocus==b->window;
}
BOOL emitText(const JarvisContentBinding *b, const JarvisContentOriginal *o) {
    return permitText(b,o->length) && writeBytes(o->bytes,static_cast<DWORD>(o->length));
}
}

int jarvis_selected_window(const WCHAR *app, const WCHAR *occurrence) {
    if (!app || wcscmp(app,L"notepad")) return 1;
    HWND window=GetForegroundWindow();
    DWORD pid=0;
    ULONGLONG start=0;
    GetWindowThreadProcessId(window,&pid);
    if (!pid || !verifiedImage(pid,&start) || !foreground(window,pid)) return 1;
    GUITHREADINFO info={sizeof(info)};
    WCHAR cls[80];
    if (!GetGUIThreadInfo(0,&info) || !info.hwndFocus || !IsChild(window,info.hwndFocus) ||
        !GetClassNameW(info.hwndFocus,cls,80) ||
        (_wcsicmp(cls,L"RichEditD2DPT") && _wcsicmp(cls,L"Edit"))) return 1;
    HWND control=info.hwndFocus;
    WCHAR binding[96];
    if (FAILED(StringCchPrintfW(binding,96,L"%08lx-%016llx-%p-%p",pid,start,window,control))) return 1;
    if (!occurrence) {
        char id[96];
        int n=WideCharToMultiByte(CP_UTF8,0,binding,-1,id,sizeof(id),nullptr,nullptr);
        return n>1 && writeBytes(id,n-1) ? 0 : 1;
    }
    if (wcscmp(occurrence,binding)) return 1;
    JarvisContentBinding b={control,pid,1,start,JCONTENT_UIA};
    return jarvis_capture_uia(&b,permitText,emitText)==JCONTENT_READY ? 0 : 1;
}
