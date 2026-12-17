#include "jarvis_workstation.h"
#include <exdisp.h>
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
BOOL jarvis_explorer_probe(HWND selected, DWORD process, unsigned *matching_views) {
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
                    ++*matching_views;
            }
            ok = TRUE;
        }
    }
    if (SUCCEEDED(init)) CoUninitialize();
    return ok;
}
/* TODO(WSI-03): on the COM apartment, bind IShellView/IFolderView2 to the
   selected active tab; obtain approved item IDs and selection, compare UIA
   fallback. Do not claim a file operation completed until filesystem proof. */
