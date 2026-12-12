#include "../src/control.c"
#include <stdio.h>

// The synthetic launcher returns before the second probe. No tray or HTTP
// endpoint is needed to check script selection, failure and readiness.
static UINT probes;
BOOL providers_desktop_probe(USHORT port, const WCHAR *token, USHORT *dashboard_port,
    WCHAR *runtime, size_t runtime_cap)
{
    (void)token;
    (void)runtime;
    (void)runtime_cap;
    *dashboard_port = port;
    return ++probes == 2;
}

int wmain(int argc, WCHAR **argv)
{
    Enrollment fixture = {.port = 1};
    WCHAR path[MAX_PATH], runtime[128];
    USHORT dashboard = 0;
    if (argc != 3 || FAILED(StringCchCopyW(fixture.directory, MAX_PATH, argv[1])) ||
        FAILED(StringCchCopyW(fixture.release, MAX_PATH, argv[2])))
        return 1;
    if (dashboard_script(L"C:\\unrelated\\desktop-provider", path, MAX_PATH) ||
        dashboard_script(L"C:\\out\\pair-abcd\\other", path, MAX_PATH) ||
        dashboard_script(fixture.release, path, 4))
        return 2;
    const WCHAR *error = start_dashboard(&fixture, &dashboard, runtime, ARRAYSIZE(runtime));
    return (error || probes != 2 || dashboard != 1) ? 3 : 0;
}
