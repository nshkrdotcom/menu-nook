#include "jarvis_workstation.h"
#include <exdisp.h>
#include "jarvis_content.h"
#include <shldisp.h>
#include <strsafe.h>
#include <bcrypt.h>
#include <appmodel.h>
#include <wrl.h>
using Microsoft::WRL::ComPtr;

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
static BOOL explorer(HWND selected, DWORD process, unsigned *matching_views, IWebBrowser2 **view) {
    if (!selected || !matching_views || !process || !IsWindow(selected)) return FALSE;
    *matching_views = 0;
    DWORD actual = 0;
    GetWindowThreadProcessId(selected, &actual);
    if (actual != process) return FALSE;
    HRESULT init = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    if (FAILED(init) && init != RPC_E_CHANGED_MODE) return FALSE;
    BOOL ok = FALSE;
    {
        ComPtr<IShellWindows> windows;
        long count = 0;
        if (SUCCEEDED(CoCreateInstance(CLSID_ShellWindows, nullptr, CLSCTX_ALL,
            IID_PPV_ARGS(&windows))) && SUCCEEDED(windows->get_Count(&count)) && count >= 0 && count <= 256) {
            for (long i = 0; i < count; ++i) {
                VARIANT index; VariantInit(&index); index.vt = VT_I4; index.lVal = i;
                ComPtr<IDispatch> dispatch;
                ComPtr<IWebBrowser2> browser;
                SHANDLE_PTR hwnd = 0;
                if (SUCCEEDED(windows->Item(index, &dispatch)) && dispatch && SUCCEEDED(dispatch.As(&browser)) &&
                    SUCCEEDED(browser->get_HWND(&hwnd)) && reinterpret_cast<HWND>(hwnd) == selected)
                {
                    if (view && !*matching_views) *view = browser.Detach();
                    ++*matching_views;
                }
            }
            ok = TRUE;
        }
    }
    if (SUCCEEDED(init)) CoUninitialize();
    return ok;
}
BOOL jarvis_explorer_probe(HWND selected, DWORD process, unsigned *matching_views) {
    return explorer(selected, process, matching_views, nullptr);
}

namespace {
bool writeBytes(const void *data, DWORD length) {
    DWORD written = 0;
    return WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), data, length, &written, nullptr) && written == length;
}
bool verifiedImage(DWORD pid, bool note, ULONGLONG *created) {
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!h) return false;
    WCHAR path[MAX_PATH], sys[MAX_PATH], expected[MAX_PATH], family[256];
    DWORD length = MAX_PATH;
    UINT32 count = ARRAYSIZE(family);
    FILETIME start, end, kernel, user;
    bool ok = GetProcessTimes(h,&start,&end,&kernel,&user) &&
        QueryFullProcessImageNameW(h,0,path,&length) && GetWindowsDirectoryW(sys,MAX_PATH) &&
        SUCCEEDED(StringCchPrintfW(expected, MAX_PATH, L"%s\\%s", sys,
            note ? L"System32\\notepad.exe" : L"explorer.exe"));
    if (ok) {
        *created = (ULONGLONG(start.dwHighDateTime)<<32) | start.dwLowDateTime;
        ok = !_wcsicmp(path,expected) || (note &&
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
bool hashItem(BSTR value, char out[65]) {
    BYTE hash[32];
    if (!value || !SysStringByteLen(value) || BCryptHash(BCRYPT_SHA256_ALG_HANDLE,nullptr,0,
        reinterpret_cast<PUCHAR>(value),SysStringByteLen(value),hash,32)<0) return false;
    for (unsigned i=0;i<32;i++) StringCchPrintfA(out+2*i,3,"%02x",hash[i]);
    return true;
}
bool shellView(HWND window,DWORD pid) {
    ComPtr<IWebBrowser2> view;
    unsigned matches = 0;
    if (!explorer(window,pid,&matches,&view) || matches!=1 || !view || !foreground(window,pid))
        return false;
    ComPtr<IDispatch> doc;
    ComPtr<IShellFolderViewDual> folder;
    ComPtr<FolderItems> items;
    long count=0;
    if (FAILED(view->get_Document(&doc)) || !doc || FAILED(doc.As(&folder)) ||
        FAILED(folder->SelectedItems(&items)) || !items || FAILED(items->get_Count(&count)) ||
        count<0 || count>1) return false;
    BSTR location=nullptr;
    char result[130]={};
    bool ok=SUCCEEDED(view->get_LocationURL(&location)) && location &&
        !_wcsnicmp(location,L"file:///",8) && hashItem(location,result);
    SysFreeString(location);
    if (ok && count) {
        ComPtr<FolderItem> item;
        VARIANT index; VariantInit(&index); index.vt=VT_I4; index.lVal=0;
        BSTR path=nullptr;
        result[64]=':';
        ok=SUCCEEDED(items->Item(index,&item)) && item && SUCCEEDED(item->get_Path(&path)) &&
            hashItem(path,result+65);
        SysFreeString(path);
    }
    return ok && foreground(window,pid) && writeBytes(result,count ? 129 : 64);
}
}

int jarvis_selected_window(const WCHAR *app, const WCHAR *occurrence) {
    bool note = !wcscmp(app,L"notepad");
    if (!note && wcscmp(app,L"explorer")) return 1;
    HWND window=GetForegroundWindow();
    DWORD pid=0;
    ULONGLONG start=0;
    GetWindowThreadProcessId(window,&pid);
    if (!pid || !verifiedImage(pid,note,&start) || !foreground(window,pid)) return 1;
    GUITHREADINFO info={sizeof(info)};
    HWND control=window;
    if (note) {
        WCHAR cls[80];
        if (!GetGUIThreadInfo(0,&info) || !info.hwndFocus || !IsChild(window,info.hwndFocus) ||
            !GetClassNameW(info.hwndFocus,cls,80) ||
            (_wcsicmp(cls,L"RichEditD2DPT") && _wcsicmp(cls,L"Edit"))) return 1;
        control=info.hwndFocus;
    }
    WCHAR binding[96];
    if (FAILED(StringCchPrintfW(binding,96,L"%08lx-%016llx-%p-%p",pid,start,window,control))) return 1;
    if (!occurrence) {
        char id[96];
        int n=WideCharToMultiByte(CP_UTF8,0,binding,-1,id,sizeof(id),nullptr,nullptr);
        return n>1 && writeBytes(id,n-1) ? 0 : 1;
    }
    if (wcscmp(occurrence,binding)) return 1;
    if (note) {
        JarvisContentBinding b={control,pid,1,start,JCONTENT_UIA};
        return jarvis_capture_uia(&b,permitText,emitText)==JCONTENT_READY ? 0 : 1;
    }
    HRESULT init=CoInitializeEx(nullptr,COINIT_APARTMENTTHREADED);
    if (FAILED(init)) return 1;
    bool ok=shellView(window,pid);
    CoUninitialize();
    return ok ? 0 : 1;
}
