#pragma once
#include <windows.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Reuse the one native capture owner. Only aggregate keyboard activity can
   cross this seam; no key identities, scan codes, characters or chords. */
typedef enum { WSI_KEY_OTHER, WSI_KEY_EDIT, WSI_KEY_NAVIGATION, WSI_KEY_SHORTCUT } WsiKeyClass;
WsiKeyClass jarvis_workstation_key_class(UINT vk, BOOL shortcut);
/* Explorer capability probe for one explicitly selected existing window.
   Does not acquire file paths or enumerate user content into the journal. */
int jarvis_selected_window(const WCHAR *app, const WCHAR *occurrence);
BOOL jarvis_explorer_probe(HWND selected, DWORD process, unsigned *matching_views);
#ifdef __cplusplus
}
#endif
