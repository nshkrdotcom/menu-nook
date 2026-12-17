#include "jarvis_content.h"
/* TODO(sprint): run targeted UIA on its existing COM apartment. WGC/D3D11/WIC
   and optional WASAPI use bounded independent acquisition workers. Check
   protected/unknown targets before reading, then recheck the exact epoch.
   Publish through the retained delivery spool, not generic replay or trace. */
JarvisContentStatus jarvis_capture_uia(const JarvisContentBinding *, JarvisContentPermit, JarvisContentCommit) {
    return JCONTENT_UNAVAILABLE;
}
JarvisContentStatus jarvis_capture_wgc(const JarvisContentBinding *, JarvisContentPermit, JarvisContentCommit) {
    return JCONTENT_UNAVAILABLE;
}
JarvisContentStatus jarvis_capture_audio(const JarvisContentBinding *, JarvisContentPermit, JarvisContentCommit) {
    return JCONTENT_UNAVAILABLE;
}
void jarvis_content_revoke(uint64_t) {
    /* TODO(sprint): cancel workers; zero uncommitted staging; close handles. */
}
