#include "../src/jarvis_content.h"
#include <assert.h>
#include <string.h>
/* Native integration target. Run on a disposable interactive Windows desktop.
   The production consent resolver must attach this authorized test target. */
static const char expected[] = "Export failed: destination read-only";
static BOOL seen = FALSE;
static BOOL permit(const JarvisContentBinding *binding, size_t size) {
    return binding && binding->epoch == 1 && size > 0 && size <= 16384;
}
static BOOL commit_text(const JarvisContentBinding *binding, const JarvisContentOriginal *original) {
    assert(binding && binding->epoch == 1);
    assert(original && original->bytes && original->length == sizeof(expected) - 1);
    assert(memcmp(original->bytes, expected, sizeof(expected) - 1) == 0);
    seen = TRUE;
    return TRUE;
}
static BOOL deny(const JarvisContentBinding *, size_t) { return FALSE; }
int main() {
    HWND window = CreateWindowExW(0, L"EDIT", L"Export failed: destination read-only",
        WS_OVERLAPPEDWINDOW | ES_MULTILINE, 50, 50, 500, 100, NULL, NULL, GetModuleHandleW(NULL), NULL);
    assert(window);
    ShowWindow(window, SW_SHOW);
    UpdateWindow(window);
    JarvisContentBinding binding = {window, GetCurrentProcessId(), 1, 1, JCONTENT_UIA};
    assert(jarvis_capture_uia(&binding, deny, commit_text) == JCONTENT_WITHHELD);
    assert(!seen);
    assert(jarvis_capture_uia(&binding, permit, commit_text) == JCONTENT_READY);
    assert(seen);
    jarvis_content_revoke(1);
    seen = FALSE;
    assert(jarvis_capture_uia(&binding, permit, commit_text) == JCONTENT_WITHHELD);
    assert(!seen);
    DestroyWindow(window);
    return 0;
}
