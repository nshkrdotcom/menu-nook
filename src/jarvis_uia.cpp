#include <windows.h>
#include <UIAutomation.h>
#include <wrl.h>
#include "jarvis_uia.h"

using Microsoft::WRL::ClassicCom;
using Microsoft::WRL::ComPtr;
using Microsoft::WRL::Make;
using Microsoft::WRL::RuntimeClass;
using Microsoft::WRL::RuntimeClassFlags;

// ItemStatus is provider-defined. Accept only explicit, complete status labels.
// Never turn a dialog, a repeated click, or an arbitrary string into a result.
BOOL jarvis_uia_status(const WCHAR *text, UINT length, ActivityRole *role)
{
    if (!text || !role || !length || length > 16) return FALSE;
    if (CompareStringOrdinal(text, (int)length, L"Queued", 6, TRUE) == CSTR_EQUAL)
        *role = ACT_QUEUED;
    else if (CompareStringOrdinal(text, (int)length, L"Blocked", 7, TRUE) == CSTR_EQUAL ||
             CompareStringOrdinal(text, (int)length, L"Failed", 6, TRUE) == CSTR_EQUAL)
        *role = ACT_BLOCKER;
    else return FALSE;
    return TRUE;
}

namespace {
bool actionable(CONTROLTYPEID type)
{
    return type == UIA_ButtonControlTypeId || type == UIA_SplitButtonControlTypeId ||
        type == UIA_MenuItemControlTypeId || type == UIA_HyperlinkControlTypeId;
}

class Listener final : public RuntimeClass<RuntimeClassFlags<ClassicCom>,
    IUIAutomationEventHandler, IUIAutomationPropertyChangedEventHandler> {
    SRWLOCK lock_ = SRWLOCK_INIT;
    ActivityObserved observed_;
    const ActivityWindow window_;

    void publish(IUIAutomationElement *sender, ActivityRole role)
    {
        BOOL password = TRUE;
        CONTROLTYPEID type = 0;
        int pid = 0;
        if (!sender || FAILED(sender->get_CachedProcessId(&pid)) || (DWORD)pid != window_.process ||
            FAILED(sender->get_CachedControlType(&type)) || !actionable(type) ||
            FAILED(sender->get_CachedIsPassword(&password)) || password) return;

        VARIANT id;
        VariantInit(&id);
        if (SUCCEEDED(sender->GetCachedPropertyValue(UIA_RuntimeIdPropertyId, &id)) &&
            id.vt == (VT_ARRAY | VT_I4) && id.parray && SafeArrayGetDim(id.parray) == 1) {
            ULONG count = id.parray->rgsabound[0].cElements;
            void *data = nullptr;
            if (count && count <= 32 && SUCCEEDED(SafeArrayAccessData(id.parray, &data))) {
                AcquireSRWLockShared(&lock_);
                if (observed_) observed_(&window_, role, static_cast<int *>(data), count);
                ReleaseSRWLockShared(&lock_);
                SafeArrayUnaccessData(id.parray);
            }
        }
        VariantClear(&id);
    }

public:
    Listener(ActivityWindow window, ActivityObserved observed) : observed_(observed), window_(window) {}
    void close()
    {
        // COM may deliver a late event after subscription removal.
        AcquireSRWLockExclusive(&lock_);
        observed_ = nullptr;
        ReleaseSRWLockExclusive(&lock_);
    }
    HRESULT STDMETHODCALLTYPE HandleAutomationEvent(IUIAutomationElement *sender, EVENTID event) override
    {
        if (event == UIA_Invoke_InvokedEventId) publish(sender, ACT_INVOKE);
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE HandlePropertyChangedEvent(IUIAutomationElement *sender,
        PROPERTYID property, VARIANT change) override
    {
        ActivityRole role;
        if (property == UIA_ItemStatusPropertyId && change.vt == VT_BSTR &&
            jarvis_uia_status(change.bstrVal, SysStringLen(change.bstrVal), &role)) publish(sender, role);
        return S_OK;
    }
};

bool same_window(const ActivityWindow& a, const ActivityWindow& b)
{
    return a.window == b.window && a.process == b.process && a.epoch == b.epoch;
}

DWORD monitor(const ActivityMonitor& input)
{
    ComPtr<IUIAutomation> uia;
    ComPtr<IUIAutomationCacheRequest> cache;
    if (FAILED(CoCreateInstance(CLSID_CUIAutomation8, nullptr, CLSCTX_INPROC_SERVER,
        IID_PPV_ARGS(&uia))) || FAILED(uia->CreateCacheRequest(&cache))) return 1;
    const PROPERTYID fields[] = {UIA_ProcessIdPropertyId, UIA_RuntimeIdPropertyId,
        UIA_ControlTypePropertyId, UIA_IsPasswordPropertyId};
    for (PROPERTYID field : fields) if (FAILED(cache->AddProperty(field))) return 1;

    while (WaitForSingleObject(input.stop, 100) == WAIT_TIMEOUT) {
        ActivityWindow window = {};
        if (!input.current(&window)) continue;
        ComPtr<IUIAutomationElement> root;
        if (FAILED(uia->ElementFromHandle(window.window, &root)) || !root) continue;
        auto listener = Make<Listener>(window, input.observed);
        if (!listener) return 1;
        if (FAILED(uia->AddAutomationEventHandler(UIA_Invoke_InvokedEventId, root.Get(),
            TreeScope_Subtree, cache.Get(), listener.Get()))) {
            listener->close();
            continue;
        }
        PROPERTYID status = UIA_ItemStatusPropertyId;
        bool subscribed = SUCCEEDED(uia->AddPropertyChangedEventHandlerNativeArray(root.Get(),
            TreeScope_Subtree, cache.Get(), listener.Get(), &status, 1));
        ActivityWindow now = {};
        while (WaitForSingleObject(input.stop, 100) == WAIT_TIMEOUT &&
               input.current(&now) && same_window(window, now)) {}
        listener->close();
        if (subscribed) uia->RemovePropertyChangedEventHandler(root.Get(), listener.Get());
        uia->RemoveAutomationEventHandler(UIA_Invoke_InvokedEventId, root.Get(), listener.Get());
    }
    return 0;
}
}

DWORD WINAPI jarvis_uia_monitor(void *param)
{
    if (FAILED(CoInitializeEx(nullptr, COINIT_MULTITHREADED))) return 1;
    DWORD result = monitor(*static_cast<ActivityMonitor *>(param));
    CoUninitialize();
    return result;
}
