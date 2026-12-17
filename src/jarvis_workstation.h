#pragma once
#include <windows.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Reuse the one native capture owner. Only aggregate keyboard activity can
   cross this seam; no key identities, scan codes, characters or chords. */
typedef enum { WSI_KEY_OTHER, WSI_KEY_EDIT, WSI_KEY_NAVIGATION, WSI_KEY_SHORTCUT } WsiKeyClass;
WsiKeyClass jarvis_workstation_key_class(UINT vk, BOOL shortcut);
int jarvis_selected_window(const WCHAR *app, const WCHAR *occurrence);
#ifdef __cplusplus
}
#endif
