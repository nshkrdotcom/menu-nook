#pragma once
#include <windows.h>
#include <stdint.h>
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Only the native consent owner resolves this binding. No model/UI supplies HWNDs. */
typedef enum { JCONTENT_UIA, JCONTENT_WGC, JCONTENT_AUDIO } JarvisContentKind;
typedef struct {
    HWND window;
    DWORD process;
    uint64_t epoch;
    uint64_t occurrence;
    JarvisContentKind kind;
} JarvisContentBinding;
typedef enum { JCONTENT_UNAVAILABLE, JCONTENT_WITHHELD, JCONTENT_READY } JarvisContentStatus;
typedef struct {
    const unsigned char *bytes;
    size_t length;
    unsigned width, height;
    uint64_t captured_us;
} JarvisContentOriginal;
/* Reserve before reading; recheck authority before publishing. Original bytes
   belong to the bounded reservation and must be zeroed on withdrawal. */
typedef BOOL (*JarvisContentPermit)(const JarvisContentBinding *, size_t);
typedef BOOL (*JarvisContentCommit)(const JarvisContentBinding *, const JarvisContentOriginal *);
JarvisContentStatus jarvis_capture_uia(const JarvisContentBinding *, JarvisContentPermit, JarvisContentCommit);
JarvisContentStatus jarvis_capture_wgc(const JarvisContentBinding *, JarvisContentPermit, JarvisContentCommit);
JarvisContentStatus jarvis_capture_audio(const JarvisContentBinding *, JarvisContentPermit, JarvisContentCommit);
void jarvis_content_revoke(uint64_t epoch);
#ifdef __cplusplus
}
#endif
