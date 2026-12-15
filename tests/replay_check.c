/* Synthetic native writer qualification on a new, non-input desktop.
   Uses explicit typed reports, not the owner's input or capture hooks. */
#include "../src/replay.c"
#include <stdio.h>
#include <wchar.h>

static void check(BOOL ok, const char *stage)
{
    if (!ok) {
        fprintf(stderr, "Replay fixture failed: %s (Win32 %lu, state %ld, committed %llu, lost %llu)\n",
            stage, GetLastError(), InterlockedCompareExchange(&writer_state,0,0),
            (unsigned long long)read_total(&committed), (unsigned long long)read_total(&lost_total));
        fflush(stderr);
        ExitProcess(1);
    }
}

static uint64_t count_rows(sqlite3 *db, const char *query)
{
    sqlite3_stmt *s=prepare(db,query);
    check(s != NULL, "prepare count");
    check(sqlite3_step(s)==SQLITE_ROW,"read count");
    uint64_t n=(uint64_t)sqlite3_column_int64(s,0);
    sqlite3_finalize(s);
    return n;
}

static void drain(void)
{
    ULONGLONG deadline=GetTickCount64()+60000;
    for (;;) {
        AcquireSRWLockShared(&queue_lock);
        BOOL empty=!used && !lost.seq && !draining_loss.seq;
        ReleaseSRWLockShared(&queue_lock);
        if (empty) return;
        check(GetTickCount64()<deadline,"drain deadline");
        Sleep(10);
    }
}

static void submit(Report r, BOOL expect)
{
    stamp(&r);
    BOOL accepted=enqueue(&r);
    if (expect) check(accepted,"unexpected queue loss");
}

static void mouse_reports(Report r, uint64_t n, BOOL paced, BOOL expect)
{
    ULONGLONG start=GetTickCount64();
    for (uint64_t i=0;i<n;++i) {
        if (paced && i%80==0) {
            ULONGLONG due=start+i/8;
            while (GetTickCount64()<due) Sleep(1);
        }
        r.dx=(LONG)(i%19)-9;
        r.dy=(LONG)(i%11)-5;
        r.x=123; r.y=456;
        r.buttons=(i%32==0)?RI_MOUSE_WHEEL|RI_MOUSE_LEFT_BUTTON_DOWN:0;
        r.wheel=(r.buttons?120:0);
        InterlockedIncrement64(&received_mouse);
        submit(r,expect);
    }
    if (paced) while (GetTickCount64()<start+n/8) Sleep(1);
    printf("Generated %llu synthetic reports in %llu ms\n",
        (unsigned long long)n,(unsigned long long)(GetTickCount64()-start));
    fflush(stdout);
}

static void stalled_reader(sqlite3 *reader, Report r, uint64_t n)
{
    check(sql(reader,"BEGIN"),"reader snapshot begin");
    uint64_t before=count_rows(reader,"SELECT COALESCE(SUM(mouse_count),0) FROM page");
    mouse_reports(r,n,TRUE,TRUE);
    drain();
    check(count_rows(reader,"SELECT COALESCE(SUM(mouse_count),0) FROM page")==before,"snapshot isolation");
    check(sql(reader,"ROLLBACK"),"reader snapshot release");
    check(count_rows(reader,"SELECT COALESCE(SUM(mouse_count),0) FROM page")==before+n,"reader catch-up");
    check(read_total(&lost_total)==0,"lossless stalled reader");
    printf("Reader caught up to %llu reports; no known loss.\n",(unsigned long long)(before+n));
    fflush(stdout);
}

static int fixture_window(const WCHAR *name)
{
    HWND hwnd=CreateWindowExW(0,L"STATIC",name,WS_OVERLAPPEDWINDOW,0,0,300,150,
        NULL,NULL,GetModuleHandleW(NULL),NULL);
    if (!hwnd) return 2;
    ShowWindow(hwnd,SW_SHOWNOACTIVATE);
    MSG msg;
    while (GetMessageW(&msg,NULL,0,0)>0) DispatchMessageW(&msg);
    return 0;
}

static HANDLE child_window(const WCHAR *desktop, const WCHAR *title, DWORD *pid)
{
    WCHAR exe[MAX_PATH], command[MAX_PATH*2];
    check(GetModuleFileNameW(NULL,exe,ARRAYSIZE(exe))>0,"fixture executable path");
    check(SUCCEEDED(StringCchPrintfW(command,ARRAYSIZE(command),L"\"%s\" --window %s",exe,title)),"fixture command");
    HANDLE job=CreateJobObjectW(NULL,NULL);
    check(job!=NULL,"fixture job");
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits={0};
    limits.BasicLimitInformation.LimitFlags=JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    check(SetInformationJobObject(job,JobObjectExtendedLimitInformation,&limits,sizeof(limits)),"fixture job limit");
    STARTUPINFOW si={.cb=sizeof(si),.lpDesktop=(WCHAR *)desktop};
    PROCESS_INFORMATION pi={0};
    check(CreateProcessW(exe,command,NULL,NULL,FALSE,CREATE_SUSPENDED,NULL,NULL,&si,&pi),"fixture child start");
    if (!AssignProcessToJobObject(job,pi.hProcess)) {
        DWORD error=GetLastError();
        TerminateProcess(pi.hProcess,1);
        SetLastError(error);
        check(FALSE,"fixture child containment");
    }
    check(ResumeThread(pi.hThread)!=(DWORD)-1,"fixture child resume");
    *pid=pi.dwProcessId;
    CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
    return job;
}

int wmain(int argc, WCHAR **argv)
{
    if (argc==3 && !wcscmp(argv[1],L"--window")) return fixture_window(argv[2]);
    BOOL stress=argc==2 && !wcscmp(argv[1],L"--stress");
    if (argc!=1 && !stress) return 2;
    WCHAR name[96],title[96],dir[MAX_PATH],path[MAX_PATH];
    check(SUCCEEDED(StringCchPrintfW(name,ARRAYSIZE(name),L"NookReplay-%lu-%llu",GetCurrentProcessId(),GetTickCount64())),"desktop name");
    check(SUCCEEDED(StringCchPrintfW(title,ARRAYSIZE(title),L"ReplayFixture-%lu",GetCurrentProcessId())),"window name");
    HDESK original=GetThreadDesktop(GetCurrentThreadId());
    HDESK desk=CreateDesktopW(name,NULL,NULL,0,GENERIC_ALL,NULL);
    check(desk && SetThreadDesktop(desk),"private desktop");
    DWORD pid=0, actual=0;
    HANDLE job=child_window(name,title,&pid);
    HWND hwnd=NULL;
    for (int i=0;i<200 && !hwnd;++i) { hwnd=FindWindowW(L"STATIC",title); if (!hwnd) Sleep(25); }
    check(hwnd && GetWindowThreadProcessId(hwnd,&actual) && actual==pid,"private synthetic window identity");
    check(eligible(hwnd,&actual) && actual==pid,"synthetic window eligibility");
    check(GetTempPathW(ARRAYSIZE(dir),dir) && GetTempFileNameW(dir,L"nrp",0,path),"disposable database path");
    check(replay_start(path,"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        "0123456789abcdef0123456789abcdef"),"writer start");
    replay_hooks(TRUE); replay_authority(1);
    uint64_t generation=life(hwnd,pid,TRUE,FALSE);
    submit((Report){.epoch=1,.kind=BASE_BEGIN},TRUE);
    submit((Report){.epoch=1,.kind=BASE_WINDOW,.window=hwnd,.pid=pid,.generation=generation},TRUE);
    submit((Report){.epoch=1,.kind=BASE_END},TRUE);
    drain();
    char utf8[MAX_PATH*4]; sqlite3 *reader=NULL;
    check(WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,path,-1,utf8,sizeof(utf8),NULL,NULL)>0,"database path encoding");
    check(sqlite3_open_v2(utf8,&reader,SQLITE_OPEN_READONLY,NULL)==SQLITE_OK,"read-only database open");
    check(sql(reader,"PRAGMA query_only=ON;PRAGMA busy_timeout=5000"),"reader settings");
    check(count_rows(reader,"SELECT COUNT(*) FROM window_event WHERE kind=65537 AND incarnation IS NOT NULL AND status LIKE 'observed;visible=%;placement=%;cloak=%'")==1,"baseline metadata");
    Report mouse={.epoch=1,.kind=MOUSE,.fg=hwnd,.fg_pid=pid,.fg_generation=generation,.pointer=hwnd,.pointer_pid=pid,.pointer_generation=generation,.valid=1};
    stalled_reader(reader,mouse,stress?480000:8000);
    if (stress) stalled_reader(reader,mouse,1048593);
    uint64_t before=read_total(&received_mouse);
    sqlite3 *blocker=NULL;
    check(sqlite3_open_v2(utf8,&blocker,SQLITE_OPEN_READWRITE,NULL)==SQLITE_OK,"disposable blocker open");
    check(sql(blocker,"PRAGMA busy_timeout=5000;BEGIN IMMEDIATE"),"writer pressure lock");
    mouse_reports(mouse,(uint64_t)QUEUE_CAP+1024,FALSE,FALSE);
    check(read_total(&lost_total)>=1024,"pressure loss counter");
    check(sql(blocker,"ROLLBACK"),"pressure release");
    sqlite3_close(blocker); drain();
    uint64_t committed_count=count_rows(reader,"SELECT COALESCE(SUM(mouse_count),0) FROM page");
    uint64_t gaps=count_rows(reader,"SELECT COALESCE(SUM(known_count),0) FROM gap");
    check(read_total(&received_mouse)==before+(uint64_t)QUEUE_CAP+1024,"pressure input total");
    check(committed_count+gaps==read_total(&received_mouse) && gaps==read_total(&lost_total),"committed/loss accounting");
    check(count_rows(reader,"SELECT COUNT(*) FROM page WHERE length(mouse)<>mouse_count*88 OR bytes<>length(mouse)")==0,"packed page length");
    check(count_rows(reader,"SELECT COUNT(*) FROM (SELECT first_seq,LAG(last_seq) OVER(PARTITION BY recording ORDER BY id) AS prev FROM page) WHERE prev IS NOT NULL AND first_seq<>prev+1")==0,"contiguous page ranges");
    printf("Pressure accounted: committed %llu, known loss %llu\n",(unsigned long long)committed_count,(unsigned long long)gaps);
    replay_stop();
    check(count_rows(reader,"SELECT COUNT(*) FROM recording WHERE ended_us IS NULL")==0,"clean recording close");
    sqlite3_close(reader);
    check(replay_start(path,"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        "fedcba9876543210fedcba9876543210"),"writer reopen");
    replay_authority(2);
    submit((Report){.epoch=2,.kind=BASE_BEGIN},TRUE);
    submit((Report){.epoch=2,.kind=BASE_END},TRUE);
    drain(); replay_stop();
    check(sqlite3_open_v2(utf8,&reader,SQLITE_OPEN_READONLY,NULL)==SQLITE_OK,"reopened read-only store");
    check(count_rows(reader,"SELECT COALESCE(SUM(mouse_count),0) FROM page")==committed_count,"reopen preserves committed pages");
    sqlite3_close(reader);
    CloseHandle(job);
    check(SetThreadDesktop(original),"restore original desktop");
    CloseDesktop(desk);
    WCHAR side[MAX_PATH];
    DeleteFileW(path);
    if (SUCCEEDED(StringCchPrintfW(side,ARRAYSIZE(side),L"%s-wal",path))) DeleteFileW(side);
    if (SUCCEEDED(StringCchPrintfW(side,ARRAYSIZE(side),L"%s-shm",path))) DeleteFileW(side);
    puts("Native replay writer fixture passed (synthetic reports; no physical input)." );
    return 0;
}
