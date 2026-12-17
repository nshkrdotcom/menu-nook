#include "jarvis_content.h"
#include <UIAutomation.h>
#include <wrl.h>
#include <atomic>
#include <vector>

using Microsoft::WRL::ComPtr;
namespace {
constexpr size_t max_bytes = 16384;
std::atomic<uint64_t> revoked{0};
bool eligible(const JarvisContentBinding *binding) {
    DWORD pid = 0;
    if (!binding || !binding->window || !binding->epoch || !binding->occurrence ||
        binding->epoch <= revoked.load() || binding->kind != JCONTENT_UIA ||
        !IsWindow(binding->window)) return false;
    GetWindowThreadProcessId(binding->window, &pid);
    return pid && pid == binding->process;
}
struct Apartment {
    HRESULT result = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    ~Apartment() { if (SUCCEEDED(result)) CoUninitialize(); }
};
struct Text {
    BSTR value = nullptr;
    ~Text() {
        if (value) { SecureZeroMemory(value, SysStringByteLen(value)); SysFreeString(value); }
    }
};
}

/* Call only on the selected document target, after the native consent owner
   has resolved and verified app, exact document occurrence, and protection.
   Do not enumerate unrelated windows, clipboard, or controls. No polling on
   the tray thread. This bounded probe is also the native fixture path. */
JarvisContentStatus jarvis_capture_uia(const JarvisContentBinding *binding,
    JarvisContentPermit permit, JarvisContentCommit commit) {
    if (!eligible(binding) || !permit || !commit || !permit(binding, max_bytes))
        return JCONTENT_WITHHELD;
    Apartment apartment;
    if (FAILED(apartment.result) && apartment.result != RPC_E_CHANGED_MODE)
        return JCONTENT_UNAVAILABLE;
    ComPtr<IUIAutomation> uia;
    ComPtr<IUIAutomationElement> element;
    ComPtr<IUIAutomationTextPattern> pattern;
    ComPtr<IUIAutomationTextRange> range;
    if (FAILED(CoCreateInstance(CLSID_CUIAutomation8, nullptr, CLSCTX_INPROC_SERVER,
        IID_PPV_ARGS(&uia))) || FAILED(uia->ElementFromHandle(binding->window, &element)) || !element)
        return JCONTENT_UNAVAILABLE;
    BOOL protected_control = TRUE;
    CONTROLTYPEID type = 0;
    int process = 0;
    if (FAILED(element->get_CurrentIsPassword(&protected_control)) || protected_control ||
        FAILED(element->get_CurrentProcessId(&process)) || (DWORD)process != binding->process ||
        FAILED(element->get_CurrentControlType(&type)) ||
        (type != UIA_EditControlTypeId && type != UIA_DocumentControlTypeId))
        return JCONTENT_WITHHELD;
    if (FAILED(element->GetCurrentPatternAs(UIA_TextPatternId, IID_PPV_ARGS(&pattern))) || !pattern ||
        FAILED(pattern->get_DocumentRange(&range)) || !range) return JCONTENT_UNAVAILABLE;
    Text text;
    if (!eligible(binding) || !permit(binding, max_bytes)) return JCONTENT_WITHHELD;
    if (FAILED(range->GetText((int)max_bytes + 1, &text.value)) || !text.value)
        return JCONTENT_UNAVAILABLE;
    UINT chars = SysStringLen(text.value);
    if (chars > max_bytes) return JCONTENT_UNAVAILABLE; // never silently truncate
    int n = chars ? WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text.value, (int)chars,
        nullptr, 0, nullptr, nullptr) : 0;
    if ((chars && n <= 0) || n > (int)max_bytes) return JCONTENT_UNAVAILABLE;
    std::vector<unsigned char> bytes(n ? (size_t)n : 1);
    if (n && WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text.value, (int)chars,
        reinterpret_cast<char *>(bytes.data()), n, nullptr, nullptr) != n)
        return JCONTENT_UNAVAILABLE;
    FILETIME ft;
    GetSystemTimePreciseAsFileTime(&ft);
    ULARGE_INTEGER ticks;
    ticks.LowPart = ft.dwLowDateTime; ticks.HighPart = ft.dwHighDateTime;
    JarvisContentOriginal original = {bytes.data(), (size_t)n, 0, 0,
        (ticks.QuadPart - 116444736000000000ULL) / 10ULL};
    bool allowed = eligible(binding) && permit(binding, max_bytes) &&
        SUCCEEDED(element->get_CurrentIsPassword(&protected_control)) && !protected_control;
    BOOL committed = allowed && commit(binding, &original);
    SecureZeroMemory(bytes.data(), bytes.size());
    if (!allowed) return JCONTENT_WITHHELD;
    return committed ? JCONTENT_READY : JCONTENT_UNAVAILABLE;
}
JarvisContentStatus jarvis_capture_wgc(const JarvisContentBinding *, JarvisContentPermit, JarvisContentCommit) {
    return JCONTENT_UNAVAILABLE;
}
JarvisContentStatus jarvis_capture_audio(const JarvisContentBinding *, JarvisContentPermit, JarvisContentCommit) {
    return JCONTENT_UNAVAILABLE;
}
void jarvis_content_revoke(uint64_t epoch) {
    uint64_t old = revoked.load();
    while (old < epoch && !revoked.compare_exchange_weak(old, epoch)) {}
    // TODO: native worker cancellation and queued content zeroing at disarm.
}
