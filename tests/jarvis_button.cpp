// A synthetic Windows application command with an explicit UI Automation
// provider. Its click is the only source of invocation and status events.
#include <windows.h>
#include <UIAutomation.h>
#include <wrl.h>
#include <commctrl.h>
#include <cstdio>

using namespace Microsoft::WRL;
namespace {
class Button final : public RuntimeClass<RuntimeClassFlags<ClassicCom>, IRawElementProviderSimple> {
    HWND window_;
    CONTROLTYPEID type_;
public:
    Button(HWND window, CONTROLTYPEID type) : window_(window), type_(type) {}
    HRESULT STDMETHODCALLTYPE get_ProviderOptions(ProviderOptions *options) override
    {
        *options = ProviderOptions_ServerSideProvider;
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE GetPatternProvider(PATTERNID, IUnknown **valueOut) override
    {
        *valueOut = nullptr;
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE GetPropertyValue(PROPERTYID id, VARIANT *result) override
    {
        VariantInit(result);
        if (id == UIA_ControlTypePropertyId) {
            result->vt = VT_I4;
            result->lVal = type_;
        } else if (id == UIA_IsPasswordPropertyId) {
            result->vt = VT_BOOL;
            result->boolVal = VARIANT_FALSE;
        }
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE get_HostRawElementProvider(IRawElementProviderSimple **provider) override
    {
        return UiaHostProviderFromHwnd(window_, provider);
    }
};

LRESULT CALLBACK button_proc(HWND window, UINT message, WPARAM w, LPARAM l, UINT_PTR id, DWORD_PTR data)
{
    auto provider = reinterpret_cast<Button *>(data);
    if (message == WM_GETOBJECT && static_cast<LONG>(l) == UiaRootObjectId)
        return UiaReturnRawElementProvider(window, w, l, provider);
    if (message == WM_NCDESTROY) {
        RemoveWindowSubclass(window, button_proc, id);
        UiaReturnRawElementProvider(window, 0, 0, nullptr);
        provider->Release();
    }
    return DefSubclassProc(window, message, w, l);
}
}

extern "C" BOOL fixture_attach(HWND window, const WCHAR *kind)
{
    CONTROLTYPEID type = UIA_ButtonControlTypeId;
    if (kind) {
        if (!wcscmp(kind, L"--link")) type = UIA_HyperlinkControlTypeId;
        else if (!wcscmp(kind, L"--menu")) type = UIA_MenuItemControlTypeId;
        else if (!wcscmp(kind, L"--split")) type = UIA_SplitButtonControlTypeId;
        else return FALSE;
    }
    auto provider = Make<Button>(window, type);
    if (!provider || !SetWindowSubclass(window, button_proc, 1,
        reinterpret_cast<DWORD_PTR>(provider.Get()))) return FALSE;
    provider.Detach();
    return TRUE;
}

extern "C" void fixture_invoke(HWND window)
{
    DWORD_PTR data = 0;
    if (!GetWindowSubclass(window, button_proc, 1, &data)) return;
    auto provider = reinterpret_cast<Button *>(data);
    HRESULT hr = UiaRaiseAutomationEvent(provider, UIA_Invoke_InvokedEventId);
    if (FAILED(hr)) puts("Fixture invocation failed");
}

extern "C" void fixture_status(HWND window, BOOL retry)
{
    DWORD_PTR data = 0;
    if (!GetWindowSubclass(window, button_proc, 1, &data)) return;
    auto provider = reinterpret_cast<Button *>(data);
    VARIANT before, after;
    VariantInit(&before);
    VariantInit(&after);
    after.vt = VT_BSTR;
    after.bstrVal = SysAllocString(retry ? L"Queued" : L"Blocked");
    HRESULT hr = UiaRaiseAutomationPropertyChangedEvent(provider, UIA_ItemStatusPropertyId, before, after);
    VariantClear(&after);
    if (FAILED(hr)) puts("Fixture status failed");
}
