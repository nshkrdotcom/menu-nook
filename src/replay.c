#include "replay.h"
#include <winsqlite/winsqlite3.h>
#include <bcrypt.h>
#include <strsafe.h>
#include <stdlib.h>
#include <string.h>

/* One writer, one bounded staging ring. Native objects are never serialized.
   Page format 1: 88 little-endian bytes per mouse report (see protocol/replay.md).
   Queue loss is a reserved range, not another allocation in the full queue. */
#define STAGING (16u * 1024u * 1024u)
#define BATCH 256u
#define PACKED 88u
#define BUDGET (128ULL * 1024 * 1024 * 1024)
#define FLOOR (16ULL * 1024 * 1024 * 1024)
#define DAYS_US (7ULL * 24 * 60 * 60 * 1000000)
#define BASE_BEGIN 0x10000u
#define BASE_WINDOW 0x10001u
#define BASE_END 0x10002u
#define CLOCK_CHANGE 0x10003u
#define DISPLAY_CHANGE 0x10004u
#define MOUSE 0u
#define GAP 0x10005u
#define BASE_PARTIAL 0x10006u
#define BASE_FOCUS 0x10007u
#define STATE_WAITING 0u
#define STATE_RECORDING 1u
#define STATE_LOCKED 2u
#define STATE_QUEUE 3u
#define STATE_STORAGE 4u
#define STATE_SPACE 5u
#define STATE_HOOK 6u
#define STATE_SCHEMA 7u
#define STATE_STOPPED 8u

typedef struct {
    uint64_t seq, epoch, qpc, mono, utc, last, last_utc, last_mono, gap_count;
    uint64_t generation, fg_generation, pointer_generation;
    DWORD kind, event_time, pid, fg_pid, pointer_pid;
    HWND window, fg, pointer;
    HANDLE device;
    LONG dx, dy, x, y;
    DWORD raw_buttons, extra;
    USHORT flags, buttons, wheel, valid;
} Report;
#define QUEUE_CAP (STAGING / sizeof(Report))
static Report *queue;
static size_t head, used;
static Report lost, draining_loss;
static uint64_t clock_epoch, clock_mono, clock_utc;
static uint64_t next_seq;
static SRWLOCK queue_lock = SRWLOCK_INIT;
static HANDLE wake, stop, thread;
static WCHAR database[MAX_PATH];
static char profile_id[65], tray_boot[33];
static uint64_t frequency;
static volatile LONG64 authority, received_mouse, received_window, excluded, committed, lost_total, heartbeat;
static volatile LONG writer_state, hooks_ok;
static uint64_t baseline_epoch, baseline_tick;
static volatile LONG force_baseline;
#define LIFE_CAP 8192u
/* Callback-owned lifetime tokens, not persisted HWNDs. A collision evicts
   attribution rather than identifying a later window as an earlier one. */
typedef struct { HWND hwnd; DWORD pid; uint64_t generation; } Lifetime;
static Lifetime lifetimes[LIFE_CAP];
static uint64_t next_generation;
static SRWLOCK life_lock = SRWLOCK_INIT;
static size_t life_slot(HWND hwnd) { return ((uintptr_t)hwnd >> 2) % LIFE_CAP; }
static uint64_t life(HWND hwnd, DWORD pid, BOOL create, BOOL destroy)
{
    if (!hwnd) return 0;
    AcquireSRWLockExclusive(&life_lock);
    Lifetime *l = &lifetimes[life_slot(hwnd)];
    uint64_t value = 0;
    if (destroy) {
        if (l->hwnd == hwnd) { value=l->generation; ZeroMemory(l,sizeof(*l)); }
    } else if (pid) {
        if (create || l->hwnd != hwnd || l->pid != pid) *l=(Lifetime){hwnd,pid,++next_generation};
        value=l->generation;
    }
    ReleaseSRWLockExclusive(&life_lock);
    return value;
}
static BOOL current_life(HWND hwnd,DWORD pid,uint64_t gen)
{
    if (!hwnd || !gen) return FALSE;
    AcquireSRWLockShared(&life_lock);
    Lifetime l=lifetimes[life_slot(hwnd)];
    ReleaseSRWLockShared(&life_lock);
    return l.hwnd==hwnd && l.pid==pid && l.generation==gen;
}
BOOL replay_known_window(HWND hwnd)
{
    AcquireSRWLockShared(&life_lock);
    BOOL found=hwnd && lifetimes[life_slot(hwnd)].hwnd==hwnd;
    ReleaseSRWLockShared(&life_lock);
    return found;
}


static uint64_t utc_now(void)
{
    FILETIME ft;
    GetSystemTimePreciseAsFileTime(&ft);
    ULARGE_INTEGER t = {.LowPart = ft.dwLowDateTime, .HighPart = ft.dwHighDateTime};
    return (t.QuadPart - 116444736000000000ULL) / 10;
}
static uint64_t mono_us(uint64_t counter)
{
    return frequency ? counter / frequency * 1000000ULL + counter % frequency * 1000000ULL / frequency : 0;
}
static void stamp(Report *r)
{
    LARGE_INTEGER q;
    QueryPerformanceCounter(&q);
    r->qpc = (uint64_t)q.QuadPart;
    r->mono = mono_us(r->qpc);
    r->utc = utc_now();
}
uint64_t replay_epoch(void) { return (uint64_t)InterlockedCompareExchange64(&authority, 0, 0); }
void replay_authority(uint64_t epoch)
{
    if ((uint64_t)InterlockedExchange64(&authority, (LONG64)epoch) != epoch) {
        InterlockedExchange(&force_baseline, 1);
        AcquireSRWLockShared(&queue_lock);
        if (wake) SetEvent(wake);
        ReleaseSRWLockShared(&queue_lock);
    }
}
void replay_hooks(BOOL healthy) { InterlockedExchange(&hooks_ok, healthy ? 1 : -1); }

static BOOL real_report(const Report *r) { return r->kind < BASE_BEGIN || r->kind == DISPLAY_CHANGE; }
static void scrub(Report *r)
{
    r->window=r->fg=r->pointer=NULL; r->device=NULL;
    r->pid=r->fg_pid=r->pointer_pid=0; r->generation=r->fg_generation=r->pointer_generation=0;
    r->dx=r->dy=r->x=r->y=0; r->raw_buttons=r->extra=0; r->flags=r->buttons=r->wheel=0;
}
/* queue_lock held. The reserved gap is ordered ahead of every later queued
   report. Once handed to the writer, a separate immutable in-flight gap
   survives rollback; callbacks can fill the now-empty ordinary ring. */
static BOOL append_locked(Report *r)
{
    r->seq=++next_seq; r->last=r->seq; r->last_utc=r->utc; r->last_mono=r->mono;
    r->gap_count=real_report(r)?1:0;
    if (used==QUEUE_CAP || lost.seq) {
        if (!lost.seq) { lost=*r; scrub(&lost); lost.kind=GAP; lost.valid=0; lost.gap_count=0; }
        if (lost.epoch!=r->epoch) lost.valid=4;
        lost.last=r->seq; lost.last_utc=r->utc; lost.last_mono=r->mono;
        lost.gap_count+=r->gap_count;
        if (real_report(r)) InterlockedIncrement64(&lost_total);
        InterlockedExchange(&writer_state,STATE_QUEUE);
        InterlockedExchange(&force_baseline,1);
        return FALSE;
    }
    if (r->valid & 2u) scrub(r);
    queue[(head+used)%QUEUE_CAP]=*r; ++used;
    return TRUE;
}
static BOOL enqueue(Report *r)
{
    BOOL accepted=FALSE;
    AcquireSRWLockExclusive(&queue_lock);
    if (queue && r->epoch && r->epoch==replay_epoch()) {
        if (clock_epoch==r->epoch && r->kind!=CLOCK_CHANGE &&
            llabs((int64_t)(r->utc-clock_utc)-(int64_t)(r->mono-clock_mono))>2000000) {
            Report marker=*r; scrub(&marker); marker.kind=CLOCK_CHANGE; marker.valid=0;
            (void)append_locked(&marker); InterlockedExchange(&force_baseline,1);
        }
        clock_epoch=r->epoch; clock_utc=r->utc; clock_mono=r->mono;
        accepted=append_locked(r);
        if (wake) SetEvent(wake);
    } else if (real_report(r)) InterlockedIncrement64(&excluded);
    ReleaseSRWLockExclusive(&queue_lock);
    return accepted;
}

static BOOL eligible(HWND hwnd, DWORD *pid)
{
    DWORD affinity = 0;
    return hwnd && GetWindowThreadProcessId(hwnd, pid) && *pid != GetCurrentProcessId() &&
        GetWindowDisplayAffinity(hwnd, &affinity) && affinity == WDA_NONE;
}
static void sample_foreground(Report *r)
{
    r->fg = GetForegroundWindow();
    if (!eligible(r->fg, &r->fg_pid)) r->valid |= 2u;
    else r->fg_generation=life(r->fg,r->fg_pid,FALSE,FALSE);
}
void replay_mouse(const RAWMOUSE *m, HANDLE device, DWORD message_time)
{
    InterlockedIncrement64(&received_mouse);
    Report r = {.epoch = replay_epoch(), .kind = MOUSE};
    if (!r.epoch || !frequency) { InterlockedIncrement64(&excluded); return; }
    stamp(&r);
    r.event_time = message_time;
    sample_foreground(&r);
    POINT pt;
    if (GetCursorPos(&pt)) {
        r.x = pt.x; r.y = pt.y; r.valid |= 1u;
        r.pointer = GetAncestor(WindowFromPoint(pt), GA_ROOT);
        if (r.pointer && !eligible(r.pointer, &r.pointer_pid)) r.valid |= 2u;
        else if (r.pointer) r.pointer_generation=life(r.pointer,r.pointer_pid,FALSE,FALSE);
    }
    r.device = device;
    r.dx = m->lLastX; r.dy = m->lLastY;
    r.flags = m->usFlags; r.buttons = m->usButtonFlags; r.wheel = m->usButtonData;
    r.raw_buttons = m->ulRawButtons; r.extra = m->ulExtraInformation;
    (void)enqueue(&r);
}
void replay_window(DWORD event, HWND window, DWORD event_time)
{
    if (event < BASE_BEGIN || event == DISPLAY_CHANGE) InterlockedIncrement64(&received_window);
    Report r = {.kind = event, .epoch = replay_epoch(), .window = window, .event_time = event_time};
    if (!r.epoch || !frequency) {
        if (event < BASE_BEGIN || event == DISPLAY_CHANGE) InterlockedIncrement64(&excluded);
        return;
    }
    stamp(&r);
    /* Lifecycle transitions are recorded before resolving foreground refs. */
    if (window && event==EVENT_OBJECT_DESTROY) r.generation=life(window,0,FALSE,TRUE);
    else if (window && eligible(window,&r.pid)) r.generation=life(window,r.pid,event==EVENT_OBJECT_CREATE,FALSE);
    else if (window) r.valid |= 2u;
    if (event!=BASE_BEGIN && event!=BASE_END && event!=BASE_PARTIAL && event!=CLOCK_CHANGE && event!=DISPLAY_CHANGE) {
        /* Metadata for a background window is not authorized when the current
           foreground is protected. Baseline markers themselves carry no data. */
        sample_foreground(&r);
    }
    /* Destruction may already have invalidated the HWND. Only the writer may
       resolve the previous incarnation; never read a replacement's title. */
    if (window && !r.generation) r.valid |= 2u;
    (void)enqueue(&r);
    if (event == EVENT_SYSTEM_FOREGROUND || event == DISPLAY_CHANGE)
        InterlockedExchange(&force_baseline, 1);
}
typedef struct { unsigned count; uint64_t epoch; } Seed;
static BOOL CALLBACK seed_window(HWND hwnd, LPARAM context)
{
    Seed *seed=(Seed *)context;
    if (replay_epoch()!=seed->epoch || ++seed->count>4096) return FALSE;
    replay_window(BASE_WINDOW,hwnd,0);
    return TRUE;
}
void replay_baseline(void)
{
    uint64_t epoch=replay_epoch(), tick=GetTickCount64();
    if (!epoch) { baseline_epoch=0; return; }
    LONG force=InterlockedExchange(&force_baseline,0);
    if (epoch!=baseline_epoch || tick-baseline_tick>=60000 || force) {
        baseline_epoch=epoch; baseline_tick=tick;
        Seed seed={0,epoch};
        replay_window(BASE_BEGIN,NULL,0);
        BOOL complete=EnumWindows(seed_window,(LPARAM)&seed);
        if (replay_epoch()==epoch) {
            replay_window(BASE_FOCUS,GetForegroundWindow(),0);
            replay_window(complete?BASE_END:BASE_PARTIAL,NULL,0);
        }
    }
}
void replay_clock(void) { replay_window(CLOCK_CHANGE, NULL, 0); InterlockedExchange(&force_baseline, 1); }

/* SQLite schema is private and versioned. AUTOINCREMENT ensures expiry cannot
   reuse a page ID. A baseline is a begin/window/end sequence, not current UI. */
static const char settings[] =
    "PRAGMA foreign_keys=ON;PRAGMA journal_mode=WAL;PRAGMA synchronous=FULL;PRAGMA busy_timeout=250;PRAGMA wal_autocheckpoint=0;";
static const char schema[] =
    "PRAGMA auto_vacuum=INCREMENTAL;"
    "CREATE TABLE IF NOT EXISTS identity(profile TEXT PRIMARY KEY,format INTEGER NOT NULL);"
    "CREATE TABLE IF NOT EXISTS recording(id TEXT PRIMARY KEY,profile TEXT NOT NULL,boot TEXT NOT NULL,epoch INTEGER NOT NULL,"
    "utc_anchor INTEGER NOT NULL,qpc_anchor INTEGER NOT NULL,frequency INTEGER NOT NULL,ended_us INTEGER,end_reason TEXT);"
    "CREATE TABLE IF NOT EXISTS page(id INTEGER PRIMARY KEY AUTOINCREMENT,recording TEXT NOT NULL REFERENCES recording(id),"
    "first_seq INTEGER NOT NULL,last_seq INTEGER NOT NULL,first_mono INTEGER NOT NULL,last_mono INTEGER NOT NULL,"
    "utc_us INTEGER NOT NULL,format INTEGER NOT NULL,mouse_count INTEGER NOT NULL,window_count INTEGER NOT NULL,bytes INTEGER NOT NULL,"
    "mouse BLOB NOT NULL,UNIQUE(recording,first_seq));"
    "CREATE TABLE IF NOT EXISTS window_event(page INTEGER NOT NULL REFERENCES page(id) ON DELETE CASCADE,seq INTEGER NOT NULL,"
    "kind INTEGER NOT NULL,mono_us INTEGER NOT NULL,utc_us INTEGER NOT NULL,event_time INTEGER NOT NULL,incarnation INTEGER,foreground INTEGER,"
    "title TEXT,app TEXT,x INTEGER,y INTEGER,w INTEGER,h INTEGER,mx INTEGER,my INTEGER,mw INTEGER,mh INTEGER,dpi INTEGER,"
    "status TEXT NOT NULL,observed_us INTEGER,PRIMARY KEY(page,seq));"
    "CREATE TABLE IF NOT EXISTS gap(page INTEGER PRIMARY KEY REFERENCES page(id) ON DELETE CASCADE,first_seq INTEGER NOT NULL,"
    "last_seq INTEGER,first_us INTEGER NOT NULL,last_us INTEGER,known_count INTEGER,reason TEXT NOT NULL);"
    "CREATE TABLE IF NOT EXISTS progress(recording TEXT PRIMARY KEY REFERENCES recording(id) ON DELETE CASCADE,"
    "page INTEGER NOT NULL,seq INTEGER NOT NULL,committed INTEGER NOT NULL,excluded INTEGER NOT NULL,lost INTEGER NOT NULL,"
    "queue_bytes INTEGER NOT NULL,sample_us INTEGER NOT NULL,commit_us INTEGER NOT NULL,db_bytes INTEGER NOT NULL,"
    "free_bytes INTEGER NOT NULL,wal_frames INTEGER NOT NULL,checkpointed INTEGER NOT NULL,sqlite_version TEXT NOT NULL,"
    "freelist_bytes INTEGER NOT NULL,commit_lt10 INTEGER NOT NULL,commit_lt50 INTEGER NOT NULL,commit_lt100 INTEGER NOT NULL,commit_ge100 INTEGER NOT NULL,sqlite_code INTEGER NOT NULL);"
    "CREATE INDEX IF NOT EXISTS page_time ON page(recording,utc_us,id);"
    "CREATE INDEX IF NOT EXISTS page_utc ON page(utc_us,id);"
    "CREATE INDEX IF NOT EXISTS window_incarnation ON window_event(incarnation,seq);"
    "CREATE INDEX IF NOT EXISTS window_kind ON window_event(kind,page,seq);";

static BOOL sql(sqlite3 *db, const char *text) { return sqlite3_exec(db, text, NULL, NULL, NULL) == SQLITE_OK; }
static sqlite3_stmt *prepare(sqlite3 *db, const char *text)
{
    sqlite3_stmt *s = NULL;
    if (sqlite3_prepare_v2(db, text, -1, &s, NULL) != SQLITE_OK) return NULL;
    return s;
}
static void integer(sqlite3_stmt *s, int i, uint64_t n) { sqlite3_bind_int64(s, i, (sqlite3_int64)n); }
static void text(sqlite3_stmt *s, int i, const char *v) { if (v) sqlite3_bind_text(s, i, v, -1, SQLITE_TRANSIENT); else sqlite3_bind_null(s, i); }
static BOOL done(sqlite3_stmt *s)
{
    BOOL ok = s && sqlite3_step(s) == SQLITE_DONE;
    sqlite3_finalize(s);
    return ok;
}
static uint64_t read_total(volatile LONG64 *v) { return (uint64_t)InterlockedCompareExchange64(v, 0, 0); }
static BOOL random_id(char id[33])
{
    BYTE raw[16];
    static const char digits[] = "0123456789abcdef";
    if (BCryptGenRandom(NULL, raw, sizeof(raw), BCRYPT_USE_SYSTEM_PREFERRED_RNG) < 0) return FALSE;
    for (unsigned i = 0; i < sizeof(raw); ++i) { id[i*2] = digits[raw[i] >> 4]; id[i*2+1] = digits[raw[i] & 15]; }
    id[32] = 0;
    return TRUE;
}
static BOOL open_db(sqlite3 **db)
{
    char path[MAX_PATH * 4];
    WIN32_FILE_ATTRIBUTE_DATA info;
    BOOL fresh=!GetFileAttributesExW(database,GetFileExInfoStandard,&info) || (!info.nFileSizeHigh && !info.nFileSizeLow);
    if (!WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, database, -1, path, sizeof(path), NULL, NULL) ||
        sqlite3_open_v2(path, db, SQLITE_OPEN_READWRITE | (fresh?SQLITE_OPEN_CREATE:0), NULL) != SQLITE_OK) return FALSE;
    /* Check existing identity before any DDL or recovery metadata write. */
    if (fresh) {
        if (!sql(*db,"PRAGMA auto_vacuum=INCREMENTAL") || !sql(*db,settings) || !sql(*db,"BEGIN IMMEDIATE") || !sql(*db,schema)) return FALSE;
        sqlite3_stmt *insert=prepare(*db,"INSERT INTO identity VALUES(?,1)");
        if (!insert) return FALSE;
        text(insert,1,profile_id);
        if (!done(insert) || !sql(*db,"COMMIT")) return FALSE;
    }
    sqlite3_stmt *s=prepare(*db,"SELECT profile,format FROM identity");
    if (!s) return FALSE;
    BOOL ok=FALSE;
    if (sqlite3_step(s)==SQLITE_ROW) {
        const unsigned char *identity=sqlite3_column_text(s,0);
        ok=identity && !strcmp((const char *)identity,profile_id) && sqlite3_column_int(s,1)==1 && sqlite3_step(s)==SQLITE_DONE;
    }
    sqlite3_finalize(s);
    if (!ok || !sql(*db,settings)) return FALSE;
    return sql(*db,"UPDATE recording SET end_reason='unknown_crash_tail',ended_us=COALESCE((SELECT MAX(utc_us) FROM page WHERE recording=recording.id),utc_anchor) WHERE ended_us IS NULL");
}

#define WINDOW_CAP 4096u
#define DEVICE_CAP 128u
typedef struct { HWND hwnd; DWORD pid; uint64_t born, generation, id; } Window;
typedef struct { HANDLE handle; uint64_t id; } Device;
typedef struct {
    char id[33]; uint64_t epoch, anchor_mono, anchor_utc, window_id, device_id;
    Window windows[WINDOW_CAP]; Device devices[DEVICE_CAP];
    int wal, checkpointed, sqlite_code; uint64_t bytes, free_bytes, commit_us, last_maintenance, freelist_bytes;
    uint64_t last_page,last_seq,histogram[4];
} Writer;
static uint64_t process_birth(DWORD pid, WCHAR *path, DWORD *length)
{
    FILETIME creation, exit, kernel, user;
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!h) return 0;
    uint64_t birth = 0;
    if (GetProcessTimes(h, &creation, &exit, &kernel, &user)) {
        ULARGE_INTEGER t = {.LowPart = creation.dwLowDateTime, .HighPart = creation.dwHighDateTime};
        birth = t.QuadPart;
        if (path && !QueryFullProcessImageNameW(h, 0, path, length)) path[0] = 0;
    }
    CloseHandle(h);
    return birth;
}
static Window *find_window(Writer *w, HWND hwnd)
{
    if (!hwnd) return NULL;
    Window *v=&w->windows[((uintptr_t)hwnd >> 2)%WINDOW_CAP];
    return v->hwnd==hwnd?v:NULL;
}
static uint64_t ref(Writer *w, HWND hwnd, DWORD pid,uint64_t generation)
{
    Window *v = find_window(w, hwnd);
    return v && v->pid == pid && v->generation==generation ? v->id : 0;
}
static Window *incarnation(Writer *w, HWND hwnd, DWORD pid, uint64_t born,uint64_t generation)
{
    Window *v=&w->windows[((uintptr_t)hwnd >> 2)%WINDOW_CAP];
    if (v->hwnd!=hwnd || v->pid!=pid || v->born!=born || v->generation!=generation)
        *v=(Window){hwnd,pid,born,generation,++w->window_id};
    return v;
}
static uint64_t device_ref(Writer *w, HANDLE h)
{
    if (!h) return 0;
    for (size_t i = 0; i < DEVICE_CAP; ++i) if (w->devices[i].handle == h) return w->devices[i].id;
    for (size_t i = 0; i < DEVICE_CAP; ++i) if (!w->devices[i].handle) {
        w->devices[i] = (Device){h, ++w->device_id}; return w->device_id;
    }
    return 0;
}
/* The evaluation surface is deliberately excluded. Read external caption
   metadata on the writer, never in the capture callback. */
static BOOL evaluation(HWND hwnd)
{
    WCHAR title[512];
    int n = GetWindowTextW(hwnd, title, ARRAYSIZE(title));
    return n > 0 && wcsstr(title, L"Activity Lab") != NULL;
}
static BOOL still_eligible(HWND hwnd, DWORD expected,uint64_t generation)
{
    DWORD pid = 0;
    return eligible(hwnd, &pid) && expected == pid && current_life(hwnd,pid,generation) && !evaluation(hwnd);
}
static void le(BYTE **out, uint64_t value, unsigned count)
{
    for (unsigned i = 0; i < count; ++i) { *(*out)++ = (BYTE)value; value >>= 8; }
}
static void pack(Writer *w, const Report *r, BYTE *out)
{
    le(&out,r->seq,8); le(&out,r->mono,8); le(&out,r->utc,8);
    le(&out,device_ref(w,r->device),8); le(&out,ref(w,r->fg,r->fg_pid,r->fg_generation),8); le(&out,ref(w,r->pointer,r->pointer_pid,r->pointer_generation),8);
    le(&out,r->flags,2); le(&out,r->buttons,2); le(&out,r->wheel,2); le(&out,r->valid,2);
    le(&out,(uint32_t)r->dx,4); le(&out,(uint32_t)r->dy,4); le(&out,(uint32_t)r->x,4); le(&out,(uint32_t)r->y,4);
    le(&out,r->raw_buttons,4); le(&out,r->extra,4); le(&out,r->event_time,4); le(&out,0,4);
}
static BOOL close_recording(sqlite3 *db, Writer *w, const char *reason)
{
    if (!w->id[0]) return TRUE;
    sqlite3_stmt *s = prepare(db, "UPDATE recording SET ended_us=?,end_reason=? WHERE id=?");
    if (!s) return FALSE;
    integer(s,1,utc_now()); text(s,2,reason); text(s,3,w->id);
    if (!done(s)) return FALSE;
    w->id[0] = 0; return TRUE;
}
static BOOL start_recording(sqlite3 *db, Writer *w, const Report *r)
{
    if (!close_recording(db,w,"boundary") || !random_id(w->id)) return FALSE;
    w->epoch = r->epoch; w->anchor_mono = r->mono; w->anchor_utc = r->utc;
    ZeroMemory(w->windows,sizeof(w->windows)); ZeroMemory(w->devices,sizeof(w->devices));
    w->window_id = w->device_id = 0;
    sqlite3_stmt *s = prepare(db,"INSERT INTO recording VALUES(?,?,?,?,?,?,?,NULL,NULL)");
    if (!s) return FALSE;
    text(s,1,w->id); text(s,2,profile_id); text(s,3,tray_boot); integer(s,4,r->epoch);
    integer(s,5,r->utc); integer(s,6,r->qpc); integer(s,7,frequency);
    return done(s);
}
static BOOL window_row(sqlite3 *db, Writer *w, uint64_t page, const Report *r)
{
    char *title = NULL, app[MAX_PATH*4] = {0};
    WCHAR exe[MAX_PATH] = {0}; DWORD len = ARRAYSIZE(exe);
    RECT rect = {0}; MONITORINFO monitor = {.cbSize=sizeof(monitor)};
    UINT dpi = 0; uint64_t id = 0;
    BOOL geometry_ok=FALSE, monitor_ok=FALSE;
    const char *status = "observed";
    if (r->kind == EVENT_OBJECT_DESTROY) {
        Window *v = find_window(w,r->window);
        if (v && v->generation==r->generation) { id = v->id; ZeroMemory(v,sizeof(*v)); } else status = "unknown_incarnation";
    } else if (r->window) {
        uint64_t born = process_birth(r->pid,exe,&len);
        if (!born || !still_eligible(r->window,r->pid,r->generation)) status = "stale_lookup";
        else {
            Window *v = incarnation(w,r->window,r->pid,born,r->generation);
            if (!v) status = "incarnation_limit";
            else {
                id = v->id;
                /* External top-level captions are retrieved without sending
                   a synchronous WM_GETTEXT to another application. */
                SetLastError(0);
                int n = GetWindowTextLengthW(r->window);
                DWORD length_error=GetLastError();
                int cap = n > 65536 ? 65537 : n + 2;
                WCHAR *wide = calloc((size_t)cap,sizeof(WCHAR));
                title = calloc(65537,1);
                if (!wide || !title) status = "metadata_unavailable";
                else {
                    SetLastError(0);
                    int got = GetWindowTextW(r->window,wide,cap);
                    DWORD title_error=GetLastError();
                    if (!got && (title_error || length_error)) {
                        DWORD_PTR result=0; SetLastError(0);
                        if (!SendMessageTimeoutW(r->window,WM_GETTEXT,(WPARAM)cap,(LPARAM)wide,
                            SMTO_ABORTIFHUNG|SMTO_BLOCK,25,&result)) status=GetLastError()==ERROR_TIMEOUT?"title_timeout":"title_inaccessible";
                        else got=(int)result;
                    }
                    if (!strcmp(status,"title_timeout") || !strcmp(status,"title_inaccessible")) { free(title); title=NULL; }
                    else {
                        int chars = got;
                        int bytes = WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,wide,chars,NULL,0,NULL,NULL);
                        if (bytes > 65536 || n > 65536 || got == cap-1) status = "title_truncated";
                        while (bytes > 65536 && chars > 0) { chars /= 2; bytes = WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,wide,chars,NULL,0,NULL,NULL); }
                        if (chars && !WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,wide,chars,title,65536,NULL,NULL)) status = "title_inaccessible";
                    }
                }
                if (wide) SecureZeroMemory(wide,(size_t)cap*sizeof(WCHAR));
                free(wide);
                (void)WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,exe,-1,app,sizeof(app),NULL,NULL);
                geometry_ok=GetWindowRect(r->window,&rect);
                monitor_ok=GetMonitorInfoW(MonitorFromWindow(r->window,MONITOR_DEFAULTTONEAREST),&monitor);
                if ((!geometry_ok || !monitor_ok) && !strcmp(status,"observed")) status="geometry_unavailable";
                dpi = GetDpiForWindow(r->window);
                if (!still_eligible(r->window,r->pid,r->generation) || process_birth(r->pid,NULL,NULL) != born || (title && strstr(title,"Activity Lab"))) {
                    id = 0; status = "stale_lookup"; ZeroMemory(v,sizeof(*v));
                }
            }
        }
    }
    sqlite3_stmt *s = prepare(db,"INSERT INTO window_event VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)");
    if (!s) { free(title); return FALSE; }
    integer(s,1,page); integer(s,2,r->seq); integer(s,3,r->kind); integer(s,4,r->mono); integer(s,5,r->utc); integer(s,6,r->event_time);
    if (id) integer(s,7,id);
    uint64_t fg = ref(w,r->fg,r->fg_pid,r->fg_generation); if (fg && strcmp(status,"stale_lookup")) integer(s,8,fg);
    if (id && r->kind != EVENT_OBJECT_DESTROY) {
        text(s,9,title); text(s,10,app[0]?app:NULL);
        if (geometry_ok) { integer(s,11,(uint64_t)(int64_t)rect.left); integer(s,12,(uint64_t)(int64_t)rect.top);
            integer(s,13,(uint64_t)(int64_t)(rect.right-rect.left)); integer(s,14,(uint64_t)(int64_t)(rect.bottom-rect.top)); }
        if (monitor_ok) { integer(s,15,(uint64_t)(int64_t)monitor.rcMonitor.left); integer(s,16,(uint64_t)(int64_t)monitor.rcMonitor.top);
            integer(s,17,(uint64_t)(int64_t)(monitor.rcMonitor.right-monitor.rcMonitor.left)); integer(s,18,(uint64_t)(int64_t)(monitor.rcMonitor.bottom-monitor.rcMonitor.top)); }
        if (dpi) integer(s,19,dpi);
    }
    text(s,20,status); integer(s,21,utc_now());
    if (title) SecureZeroMemory(title,65537);
    SecureZeroMemory(app,sizeof(app)); SecureZeroMemory(exe,sizeof(exe));
    free(title); return done(s);
}
static BOOL gap_row(sqlite3 *db, uint64_t page, const Report *r, const char *reason)
{
    sqlite3_stmt *s = prepare(db,"INSERT INTO gap VALUES(?,?,?,?,?,?,?)");
    if (!s) return FALSE;
    integer(s,1,page); integer(s,2,r->seq); integer(s,3,r->last); integer(s,4,r->utc);
    integer(s,5,r->last_utc); integer(s,6,r->gap_count); text(s,7,reason); return done(s);
}
static BOOL insert_page(sqlite3 *db, Writer *w, const Report *rows, size_t n, const char *gap_reason, uint64_t *added)
{
    BYTE payload[BATCH*PACKED]; size_t mice = 0, windows = 0;
    if (!gap_reason) for (size_t i=0;i<n;++i) {
        if (rows[i].kind == MOUSE) { ++mice; }
        else ++windows;
    }
    sqlite3_stmt *s = prepare(db,"INSERT INTO page(recording,first_seq,last_seq,first_mono,last_mono,utc_us,format,mouse_count,window_count,bytes,mouse) VALUES(?,?,?,?,?,?,1,?,?,?,?)");
    if (!s) return FALSE;
    text(s,1,w->id); integer(s,2,rows[0].seq); integer(s,3,rows[n-1].last); integer(s,4,rows[0].mono); integer(s,5,rows[n-1].last_mono); integer(s,6,rows[0].utc);
    integer(s,7,mice); integer(s,8,windows); integer(s,9,mice*PACKED);
    sqlite3_bind_zeroblob(s,10,(int)(mice*PACKED));
    if (!done(s)) return FALSE;
    uint64_t page = (uint64_t)sqlite3_last_insert_rowid(db);
    if (gap_reason) { if (!gap_row(db,page,rows,gap_reason)) return FALSE; }
    else {
        size_t at = 0;
        for (size_t i=0;i<n;++i) {
            if (rows[i].kind == MOUSE) { pack(w,&rows[i],payload+at*PACKED); ++at; }
            else if (!window_row(db,w,page,&rows[i])) return FALSE;
            if (rows[i].kind < BASE_BEGIN || rows[i].kind == DISPLAY_CHANGE) ++*added;
        }
        if (mice) {
            s = prepare(db,"UPDATE page SET mouse=? WHERE id=?");
            if (!s) return FALSE;
            sqlite3_bind_blob(s,1,payload,(int)(mice*PACKED),SQLITE_TRANSIENT); SecureZeroMemory(payload,sizeof(payload)); integer(s,2,page);
            if (!done(s)) return FALSE;
        }
    }
    w->last_page=page; w->last_seq=rows[n-1].last;
    return TRUE;
}
static BOOL write_progress(sqlite3 *db,Writer *w,uint64_t added,uint64_t denied,uint64_t dropped)
{
    sqlite3_stmt *s=prepare(db,"INSERT OR REPLACE INTO progress VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)");
    if (!s) return FALSE;
    text(s,1,w->id); integer(s,2,w->last_page); integer(s,3,w->last_seq); integer(s,4,read_total(&committed)+added);
    integer(s,5,read_total(&excluded)+denied); integer(s,6,read_total(&lost_total)+dropped);
    AcquireSRWLockShared(&queue_lock); integer(s,7,used*sizeof(Report)); ReleaseSRWLockShared(&queue_lock);
    integer(s,8,utc_now()); integer(s,9,w->commit_us); integer(s,10,w->bytes); integer(s,11,w->free_bytes);
    integer(s,12,(uint64_t)(int64_t)w->wal); integer(s,13,(uint64_t)(int64_t)w->checkpointed); text(s,14,sqlite3_libversion());
    integer(s,15,w->freelist_bytes);
    for (int i=0;i<4;++i) integer(s,16+i,w->histogram[i]);
    integer(s,20,(uint64_t)(unsigned)w->sqlite_code);
    return done(s);
}
static uint64_t pragma_integer(sqlite3 *db,const char *query)
{
    sqlite3_stmt *s=prepare(db,query);
    uint64_t result=0;
    if (s && sqlite3_step(s)==SQLITE_ROW) result=(uint64_t)sqlite3_column_int64(s,0);
    sqlite3_finalize(s); return result;
}

static uint64_t file_size(const WCHAR *suffix)
{
    WCHAR path[MAX_PATH]; WIN32_FILE_ATTRIBUTE_DATA a;
    if (FAILED(StringCchPrintfW(path,MAX_PATH,L"%s%s",database,suffix)) ||
        !GetFileAttributesExW(path,GetFileExInfoStandard,&a)) return 0;
    return ((uint64_t)a.nFileSizeHigh << 32) | a.nFileSizeLow;
}
static BOOL maintain(sqlite3 *db, Writer *w)
{
    ULARGE_INTEGER free_bytes;
    WCHAR root[] = {database[0],L':',L'\\',0};
    if (!GetDiskFreeSpaceExW(root,&free_bytes,NULL,NULL)) return FALSE;
    w->free_bytes = free_bytes.QuadPart;
    w->bytes = file_size(L"") + file_size(L"-wal") + file_size(L"-shm");
    if (GetTickCount64() - w->last_maintenance >= 1000) {
        w->last_maintenance = GetTickCount64();
        w->freelist_bytes=pragma_integer(db,"PRAGMA freelist_count")*pragma_integer(db,"PRAGMA page_size");
        uint64_t cutoff = utc_now() - DAYS_US;
        /* Only prune to a complete, uninterrupted baseline or a later
           recording. Never strand a dependent window delta at the prefix. */
        sqlite3_stmt *s = prepare(db,
            "DELETE FROM page WHERE id IN (SELECT p.id FROM page p WHERE "
            "(p.utc_us<? OR ?) AND (EXISTS(SELECT 1 FROM recording r WHERE r.id=p.recording AND r.ended_us IS NOT NULL AND NOT EXISTS(SELECT 1 FROM page tail WHERE tail.recording=r.id AND tail.utc_us>=?)) OR "
            "p.id < COALESCE((SELECT MAX(b.page) FROM window_event b JOIN page bp ON bp.id=b.page "
            "WHERE bp.recording=p.recording AND b.kind=65536 AND EXISTS(SELECT 1 FROM window_event e JOIN page ep ON ep.id=e.page "
            "WHERE ep.recording=bp.recording AND e.kind=65538 AND e.seq>b.seq AND NOT EXISTS(SELECT 1 FROM window_event x JOIN page xp ON xp.id=x.page WHERE xp.recording=bp.recording AND x.seq>b.seq AND x.seq<e.seq AND x.kind IN (65536,65542)) AND NOT EXISTS(SELECT 1 FROM gap g JOIN page gp ON gp.id=g.page "
            "WHERE gp.recording=bp.recording AND g.first_seq BETWEEN b.seq AND e.seq AND g.reason<>'excluded_context'))),0)) ORDER BY p.id LIMIT 256)");
        if (s) { integer(s,1,cutoff); integer(s,2,w->bytes>=BUDGET-16*1024*1024 || w->free_bytes<FLOOR+64*1024*1024); integer(s,3,cutoff); (void)done(s); }
        (void)sql(db,"DELETE FROM recording WHERE ended_us IS NOT NULL AND NOT EXISTS(SELECT 1 FROM page WHERE recording=recording.id);PRAGMA incremental_vacuum(256)");
        (void)sqlite3_wal_checkpoint_v2(db,NULL,SQLITE_CHECKPOINT_PASSIVE,&w->wal,&w->checkpointed);
        if (w->wal >= 0 && w->wal == w->checkpointed && file_size(L"-wal") > 64ULL*1024*1024)
            (void)sqlite3_wal_checkpoint_v2(db,NULL,SQLITE_CHECKPOINT_TRUNCATE,NULL,NULL);
    }
    return w->free_bytes >= FLOOR+16*1024*1024 && w->bytes < BUDGET-16*1024*1024;
}
static BOOL content_allowed(const Report *r)
{
    if (r->valid & 2u) return FALSE;
    if (r->kind == MOUSE) {
        return still_eligible(r->fg,r->fg_pid,r->fg_generation) && (!r->pointer || still_eligible(r->pointer,r->pointer_pid,r->pointer_generation));
    }
    return (!r->fg || still_eligible(r->fg,r->fg_pid,r->fg_generation)) &&
        (!r->window || r->kind == EVENT_OBJECT_DESTROY || still_eligible(r->window,r->pid,r->generation));
}
static DWORD WINAPI writer_main(LPVOID unused)
{
    (void)unused;
    sqlite3 *db = NULL;
    Writer *w = calloc(1,sizeof(*w)), *backup = calloc(1,sizeof(*backup));
    Report rows[BATCH];
    if (!w || !backup) goto exit;
    ULONGLONG stop_deadline=0;
    while (TRUE) {
        if (WaitForSingleObject(stop,0)==WAIT_OBJECT_0) {
            if (!stop_deadline) stop_deadline=GetTickCount64()+1500;
            if (GetTickCount64()>=stop_deadline) break;
        }
        InterlockedExchange64(&heartbeat,(LONG64)GetTickCount64());
        if (!db) {
            if (!open_db(&db)) {
                sqlite3_close(db); db=NULL; InterlockedExchange(&writer_state,STATE_SCHEMA);
                if (WaitForSingleObject(stop,1000)==WAIT_OBJECT_0) break;
                continue;
            }
        }
        if (!maintain(db,w)) {
            InterlockedExchange(&writer_state,STATE_SPACE);
            if (WaitForSingleObject(stop,1000)==WAIT_OBJECT_0) break;
            continue;
        }
        uint64_t active = replay_epoch();
        size_t n = 0; BOOL loss_marker = FALSE;
        AcquireSRWLockExclusive(&queue_lock);
        if (draining_loss.seq) { rows[0]=draining_loss; n=1; loss_marker=TRUE; }
        else if (used) {
            uint64_t epoch = queue[head].epoch;
            /* Window payloads can be large. Keep metadata pages to at most
               three window occurrences; mouse-only pages retain full batches. */
            unsigned windows = 0;
            while (n < used && n < BATCH) {
                Report r = queue[(head+n)%QUEUE_CAP];
                if (r.epoch != epoch || (n && (r.kind == CLOCK_CHANGE || r.kind == BASE_BEGIN))) break;
                if (r.kind != MOUSE && ++windows > 3) break;
                rows[n++] = r;
            }
        } else if (lost.seq) {
            draining_loss=lost; rows[0]=draining_loss; n=1; loss_marker=TRUE;
            ZeroMemory(&lost,sizeof(lost));
        }
        ReleaseSRWLockExclusive(&queue_lock);
        if (!n) {
            if (stop_deadline) break;
            if (w->id[0] && w->epoch != active) (void)close_recording(db,w,"authority_closed");
            InterlockedExchange(&writer_state,InterlockedCompareExchange(&hooks_ok,0,0)<0?STATE_HOOK:active?STATE_RECORDING:STATE_LOCKED);
            WaitForSingleObject(wake,100);
            continue;
        }
        /* Coalesce short arrivals; do not hold a SQLite snapshot or lock
           while waiting for the next report. */
        if (!loss_marker && n < BATCH && active == rows[0].epoch &&
            utc_now() < rows[0].utc + 100000 && rows[n-1].kind == MOUSE) {
            WaitForSingleObject(stop,10); continue;
        }
        *backup=*w;
        uint64_t added=0, denied=0, dropped=0;
        uint64_t begin=GetTickCount64();
        BOOL ok=sql(db,"BEGIN IMMEDIATE");
        if (ok && (!w->id[0] || w->epoch != rows[0].epoch || rows[0].kind == CLOCK_CHANGE ||
            llabs((int64_t)(rows[0].utc-w->anchor_utc)-(int64_t)(rows[0].mono-w->anchor_mono))>2000000)) {
            ok=start_recording(db,w,&rows[0]);
            if (rows[0].kind != BASE_BEGIN) InterlockedExchange(&force_baseline,1);
        }
        const char *reasons[BATCH]={0};
        for (size_t i=0;ok && i<n;++i) {
            Report *r=&rows[i], *prev=i?&rows[i-1]:NULL;
            if (loss_marker) reasons[i]=r->valid==4?"queue_pressure_epoch_boundary":"queue_pressure";
            else if (r->epoch!=active) reasons[i]="authority_boundary";
            else if (prev && r->kind==MOUSE && prev->kind==MOUSE && r->valid==prev->valid && r->fg==prev->fg && r->pointer==prev->pointer &&
                r->fg_pid==prev->fg_pid && r->pointer_pid==prev->pointer_pid && r->fg_generation==prev->fg_generation && r->pointer_generation==prev->pointer_generation)
                reasons[i]=reasons[i-1];
            else if (!content_allowed(r)) reasons[i]="excluded_context";
        }
        for (size_t i=0;ok && i<n;) {
            const char *reason=reasons[i];
            if (reason) {
                size_t end=i+1;
                /* Same classification only; no raw data is inserted for gaps. */
                if (!loss_marker) while (end<n && reasons[end] && !strcmp(reason,reasons[end])) ++end;
                Report gap=rows[i]; gap.last=rows[end-1].last; gap.last_utc=rows[end-1].last_utc; gap.last_mono=rows[end-1].last_mono;
                if (!loss_marker) gap.gap_count=0;
                if (!loss_marker) for (size_t j=i;j<end;++j) if (real_report(&rows[j])) {
                    ++gap.gap_count; if (rows[j].epoch != active) ++dropped; else ++denied;
                }
                ok=insert_page(db,w,&gap,1,reason,&added); i=end;
            } else {
                size_t end=i+1;
                while (end<n && !reasons[end]) ++end;
                ok=insert_page(db,w,rows+i,end-i,NULL,&added); i=end;
            }
        }
        /* If the authority changed while resolving metadata, roll back all
           private rows. Next pass records only the affected range as a gap. */
        if (ok) ok=write_progress(db,w,added,denied,dropped);
        if (ok && active != replay_epoch()) ok=FALSE;
        if (ok) ok=sql(db,"COMMIT");
        if (!ok) {
            int code=sqlite3_extended_errcode(db);
            (void)sql(db,"ROLLBACK"); *w=*backup; w->sqlite_code=code;
            InterlockedExchange(&writer_state,STATE_STORAGE);
            WaitForSingleObject(stop,250); continue;
        }
        w->commit_us=(GetTickCount64()-begin)*1000;
        ++w->histogram[w->commit_us<10000?0:w->commit_us<50000?1:w->commit_us<100000?2:3];
        w->sqlite_code=SQLITE_OK;
        InterlockedAdd64(&committed,(LONG64)added); InterlockedAdd64(&excluded,(LONG64)denied); InterlockedAdd64(&lost_total,(LONG64)dropped);
        AcquireSRWLockExclusive(&queue_lock);
        if (loss_marker) SecureZeroMemory(&draining_loss,sizeof(draining_loss));
        else {
            for (size_t i=0;i<n;++i) SecureZeroMemory(&queue[(head+i)%QUEUE_CAP],sizeof(Report));
            head=(head+n)%QUEUE_CAP; used-=n;
        }
        BOOL pressure=lost.seq!=0 || draining_loss.seq!=0;
        ReleaseSRWLockExclusive(&queue_lock);
        InterlockedExchange(&writer_state,pressure?STATE_QUEUE:InterlockedCompareExchange(&hooks_ok,0,0)<0?STATE_HOOK:STATE_RECORDING);
    }
exit:
    if (db && w) { AcquireSRWLockShared(&queue_lock); BOOL pending=used || lost.seq || draining_loss.seq; ReleaseSRWLockShared(&queue_lock); (void)close_recording(db,w,pending?"stopped_uncertain_tail":"clean_stop"); (void)sqlite3_wal_checkpoint_v2(db,NULL,SQLITE_CHECKPOINT_PASSIVE,NULL,NULL); }
    sqlite3_close(db); free(w); free(backup); SecureZeroMemory(rows,sizeof(rows));
    InterlockedExchange(&writer_state,STATE_STOPPED);
    return 0;
}
void replay_unavailable(void) { InterlockedExchange(&writer_state,STATE_STORAGE); }
BOOL replay_start(const WCHAR *path, const char *identity, const char *boot)
{
    LARGE_INTEGER f;
    if (thread) return TRUE;
    if (!QueryPerformanceFrequency(&f) || f.QuadPart<=0 ||
        FAILED(StringCchCopyW(database,ARRAYSIZE(database),path)) ||
        FAILED(StringCchCopyA(profile_id,ARRAYSIZE(profile_id),identity)) ||
        FAILED(StringCchCopyA(tray_boot,ARRAYSIZE(tray_boot),boot))) return FALSE;
    frequency=(uint64_t)f.QuadPart;
    wake=CreateEventW(NULL,FALSE,FALSE,NULL); stop=CreateEventW(NULL,TRUE,FALSE,NULL);
    AcquireSRWLockExclusive(&queue_lock);
    queue=calloc(QUEUE_CAP,sizeof(Report));
    ReleaseSRWLockExclusive(&queue_lock);
    if (!wake || !stop || !queue || !(thread=CreateThread(NULL,0,writer_main,NULL,0,NULL))) {
        replay_stop(); InterlockedExchange(&writer_state,STATE_STORAGE); return FALSE;
    }
    return TRUE;
}
void replay_stop(void)
{
    replay_authority(0);
    if (stop) SetEvent(stop);
    if (thread) { WaitForSingleObject(thread,INFINITE); CloseHandle(thread); thread=NULL; }
    AcquireSRWLockExclusive(&queue_lock);
    if (queue) { SecureZeroMemory(queue,STAGING/sizeof(Report)*sizeof(Report)); free(queue); queue=NULL; }
    head=used=0; ZeroMemory(&lost,sizeof(lost)); ZeroMemory(&draining_loss,sizeof(draining_loss));
    if (wake) { CloseHandle(wake); wake=NULL; }
    ReleaseSRWLockExclusive(&queue_lock);
    if (stop) { CloseHandle(stop); stop=NULL; }
    InterlockedExchange(&writer_state,STATE_STOPPED);
}
static char *hex_word(char *out,uint64_t value,unsigned bytes)
{
    static const char digits[]="0123456789abcdef";
    for (unsigned i=bytes*2;i>0;--i) *out++=digits[(value>>((i-1)*4))&15];
    return out;
}
void replay_health(char hex[113])
{
    uint64_t now=GetTickCount64(), beat=read_total(&heartbeat), oldest=0;
    AcquireSRWLockShared(&queue_lock);
    uint64_t bytes=used*sizeof(Report);
    if (used) { uint64_t wall=utc_now(); oldest=wall>queue[head].utc?(wall-queue[head].utc)/1000:0; }
    ReleaseSRWLockShared(&queue_lock);
    char *out=hex;
    out=hex_word(out,read_total(&received_mouse),8); out=hex_word(out,read_total(&received_window),8);
    out=hex_word(out,read_total(&excluded),8); out=hex_word(out,read_total(&committed),8); out=hex_word(out,read_total(&lost_total),8);
    out=hex_word(out,bytes,4); out=hex_word(out,oldest>UINT32_MAX?UINT32_MAX:oldest,4);
    uint64_t age=beat&&now>=beat?now-beat:UINT32_MAX;
    out=hex_word(out,age>UINT32_MAX?UINT32_MAX:age,4);
    out=hex_word(out,(uint32_t)InterlockedCompareExchange(&writer_state,0,0),4); *out=0;
}
