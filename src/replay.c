#include "replay.h"
#include <winsqlite/winsqlite3.h>
#include <bcrypt.h>
#include <strsafe.h>
#include <dwmapi.h>
#include <shellscalingapi.h>
#pragma comment(lib, "dwmapi.lib")
#pragma comment(lib, "shcore.lib")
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
#define WRITE_HEADROOM (16ULL * 1024 * 1024)
#define MAINTENANCE_HEADROOM (64ULL * 1024 * 1024)
#define LOSS_EPOCH 4u
#define LOSS_STORAGE 8u
#define LOSS_QUEUE 16u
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
#define DISPLAY_BEGIN 0x10008u
#define DISPLAY_MONITOR 0x10009u
#define DISPLAY_END 0x1000au
#define DISPLAY_CAP 32u
#define STATE_WAITING 0u
#define STATE_RECORDING 1u
#define STATE_LOCKED 2u
#define STATE_QUEUE 3u
#define STATE_STORAGE 4u
#define STATE_SPACE 5u
#define STATE_HOOK 6u
#define STATE_SCHEMA 7u
#define STATE_STOPPED 8u

typedef struct { RECT screen, work; UINT dpi; BOOL primary; } DisplayMonitor;

typedef struct {
    uint64_t seq, epoch, qpc, mono, utc, last, last_utc, last_mono, gap_count;
    uint64_t generation, fg_generation, pointer_generation;
    DWORD kind, event_time, pid, fg_pid, pointer_pid;
    HWND window, fg, pointer;
    HANDLE device;
    LONG dx, dy, x, y;
    DWORD raw_buttons, extra;
    USHORT flags, buttons, wheel, valid;
    DisplayMonitor display;
} Report;
#define QUEUE_CAP (STAGING / sizeof(Report))
static Report *queue;
static size_t head, used;
static Report lost, draining_loss;
/* Protected by queue_lock. A paused writer must not accumulate private input. */
static BOOL storage_paused;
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
void replay_hooks(BOOL healthy) { InterlockedExchange(&hooks_ok, healthy ? 1 : -1); }

static BOOL real_report(const Report *r) { return r->kind < BASE_BEGIN || r->kind == DISPLAY_CHANGE; }
static void scrub(Report *r)
{
    r->window=r->fg=r->pointer=NULL; r->device=NULL;
    r->pid=r->fg_pid=r->pointer_pid=0; r->generation=r->fg_generation=r->pointer_generation=0;
    r->dx=r->dy=r->x=r->y=0; r->raw_buttons=r->extra=r->event_time=0; r->flags=r->buttons=r->wheel=0;
    ZeroMemory(&r->display,sizeof(r->display));
}
/* Retain only receipt identity, kind and clocks at revocation. The writer
   may already own an in-flight copy; its existing authority check rolls back
   such a transaction, and the copy is scrubbed on either disposition. */
void replay_authority(uint64_t epoch)
{
    AcquireSRWLockExclusive(&queue_lock);
    if ((uint64_t)InterlockedExchange64(&authority, (LONG64)epoch) != epoch) {
        for (size_t i=0;i<used;++i) {
            Report *r=&queue[(head+i)%QUEUE_CAP];
            if (r->epoch!=epoch) { scrub(r); r->valid|=2u; }
        }
        InterlockedExchange(&force_baseline,1);
        if (wake) SetEvent(wake);
    }
    ReleaseSRWLockExclusive(&queue_lock);
}
/* Only the writer changes storage pause, between transactions. Pending rows
   keep their exact sequence positions but no longer retain observation data.
   Later arrivals extend the bounded reserved gap, not the private ring. */
static void set_storage_paused(BOOL paused)
{
    AcquireSRWLockExclusive(&queue_lock);
    if (storage_paused!=paused) {
        storage_paused=paused;
        if (paused) for (size_t i=0;i<used;++i) {
            Report *r=&queue[(head+i)%QUEUE_CAP];
            scrub(r); r->valid|=LOSS_STORAGE;
        }
        InterlockedExchange(&force_baseline,1);
    }
    ReleaseSRWLockExclusive(&queue_lock);
}
/* queue_lock held. The reserved gap is ordered ahead of every later queued
   report. Once handed to the writer, a separate immutable in-flight gap
   survives rollback; callbacks can fill the now-empty ordinary ring. */
static BOOL append_locked(Report *r)
{
    r->seq=++next_seq; r->last=r->seq; r->last_utc=r->utc; r->last_mono=r->mono;
    r->gap_count=real_report(r)?1:0;
    if (storage_paused || used==QUEUE_CAP || lost.seq) {
        if (!lost.seq) {
            lost=*r; scrub(&lost); lost.kind=GAP; lost.valid=0; lost.gap_count=0;
            InterlockedExchange(&force_baseline,1);
        }
        if (lost.epoch!=r->epoch) lost.valid|=LOSS_EPOCH;
        lost.valid|=storage_paused?LOSS_STORAGE:LOSS_QUEUE;
        lost.last=r->seq; lost.last_utc=r->utc; lost.last_mono=r->mono;
        lost.gap_count+=r->gap_count;
        if (real_report(r)) InterlockedIncrement64(&lost_total);
        if (!storage_paused) InterlockedExchange(&writer_state,STATE_QUEUE);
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
/* Capture-thread display observations. The group uses ordinary ordered
   source rows; it is complete only at the end witness. Monitor handles
   are never persisted. Window DPI and monitor-reported DPI are distinct. */
typedef struct { Report rows[DISPLAY_CAP]; unsigned count, primary; Report start; } DisplaySample;
static DisplayMonitor previous_displays[DISPLAY_CAP];
static unsigned previous_display_count;
static uint64_t display_epoch, display_tick, display_poll_epoch;
static BOOL CALLBACK read_monitor(HMONITOR handle,HDC dc,LPRECT rect,LPARAM context)
{
    (void)dc; (void)rect;
    DisplaySample *sample=(DisplaySample *)context;
    if (sample->count>=DISPLAY_CAP || replay_epoch()!=sample->start.epoch) return FALSE;
    MONITORINFO info={.cbSize=sizeof(info)};
    if (!GetMonitorInfoW(handle,&info)) return FALSE;
    UINT dx=0,dy=0;
    if (FAILED(GetDpiForMonitor(handle,MDT_EFFECTIVE_DPI,&dx,&dy)) || dx!=dy) dx=0;
    Report *r=&sample->rows[sample->count++];
    *r=sample->start; r->kind=DISPLAY_MONITOR; stamp(r);
    r->display=(DisplayMonitor){info.rcMonitor,info.rcWork,dx,(info.dwFlags&MONITORINFOF_PRIMARY)!=0};
    if (r->display.primary) ++sample->primary;
    return TRUE;
}
static void display_sample(BOOL force)
{
    uint64_t epoch=replay_epoch(),tick=GetTickCount64();
    if (!epoch || !frequency) { display_epoch=0; previous_display_count=0; SecureZeroMemory(previous_displays,sizeof(previous_displays)); return; }
    if (!force && epoch==display_poll_epoch && tick-display_tick<2000) return;
    display_tick=tick; display_poll_epoch=epoch;
    DisplaySample sample={0};
    sample.start=(Report){.epoch=epoch,.kind=DISPLAY_BEGIN}; stamp(&sample.start);
    sample_foreground(&sample.start);
    if (sample.start.valid&2u) { display_epoch=0; previous_display_count=0; SecureZeroMemory(&sample,sizeof(sample)); return; }
    BOOL complete=EnumDisplayMonitors(NULL,NULL,read_monitor,(LPARAM)&sample) && sample.count && sample.primary==1;
    Report end={.epoch=epoch,.kind=DISPLAY_END}; stamp(&end); sample_foreground(&end);
    if (replay_epoch()!=epoch || (end.valid&2u) || end.fg!=sample.start.fg ||
        end.fg_pid!=sample.start.fg_pid || end.fg_generation!=sample.start.fg_generation) {
        display_epoch=0; previous_display_count=0; SecureZeroMemory(&sample,sizeof(sample)); return;
    }
    BOOL same=complete && epoch==display_epoch && sample.count==previous_display_count;
    for (unsigned i=0;same && i<sample.count;++i) {
        const DisplayMonitor *a=&sample.rows[i].display,*b=&previous_displays[i];
        same=EqualRect(&a->screen,&b->screen) && EqualRect(&a->work,&b->work) && a->dpi==b->dpi && a->primary==b->primary;
    }
    if (!force && same) { SecureZeroMemory(&sample,sizeof(sample)); return; }
    /* No callback can interleave on this capture thread. A clock, loss,
       protected context or authority change invalidates the reader group. */
    BOOL accepted=enqueue(&sample.start);
    for (unsigned i=0;i<sample.count;++i) if (!enqueue(&sample.rows[i])) accepted=FALSE;
    end.extra=sample.count; end.flags=(USHORT)(complete?1:0);
    if (!enqueue(&end)) accepted=FALSE;
    if (complete && accepted) {
        display_epoch=epoch; previous_display_count=sample.count;
        for (unsigned i=0;i<sample.count;++i) previous_displays[i]=sample.rows[i].display;
    } else { display_epoch=0; previous_display_count=0; }
    SecureZeroMemory(&sample,sizeof(sample));
}
void replay_display_changed(DWORD event_time)
{
    replay_window(DISPLAY_CHANGE,NULL,event_time);
    display_sample(TRUE);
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
    if (!epoch) { baseline_epoch=0; display_epoch=0; display_poll_epoch=0; previous_display_count=0; SecureZeroMemory(previous_displays,sizeof(previous_displays)); return; }
    AcquireSRWLockShared(&queue_lock);
    BOOL blocked=storage_paused || lost.seq || draining_loss.seq;
    ReleaseSRWLockShared(&queue_lock);
    if (blocked) return; /* wait for the ordered loss marker, not repeated seeds */
    LONG force=InterlockedExchange(&force_baseline,0);
    if (epoch!=baseline_epoch || tick-baseline_tick>=60000 || force) {
        baseline_epoch=epoch; baseline_tick=tick;
        Seed seed={0,epoch};
        replay_window(BASE_BEGIN,NULL,0);
        BOOL complete=EnumWindows(seed_window,(LPARAM)&seed);
        if (replay_epoch()==epoch) {
            replay_window(BASE_FOCUS,GetForegroundWindow(),0);
            display_sample(TRUE);
            replay_window(complete?BASE_END:BASE_PARTIAL,NULL,0);
        }
    } else display_sample(FALSE);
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
/* Stopped-pair owner operation. The caller holds the tray singleton and
   exclusive profile lock. Inspect actual recorded UTC values, not estimated
   page bounds: small wall-clock corrections can occur inside a page. A page
   containing any observation in [from,to) is replaced atomically by a gap.
   No journal, alternate writer, backup, or schema migration is involved. */
static uint64_t read_le64(const BYTE *p)
{
    uint64_t result=0;
    for (unsigned i=0;i<8;++i) result|=(uint64_t)p[i]<<(8*i);
    return result;
}
typedef struct { uint64_t first,last,count; BOOL selected; } ForgetSpan;
static void forget_observation(ForgetSpan *span,uint64_t utc,BOOL measured,uint64_t from,uint64_t to)
{
    if (utc<span->first) span->first=utc;
    if (utc>span->last) span->last=utc;
    if (measured) ++span->count;
    if (utc>=from && utc<to) span->selected=TRUE;
}
static BOOL forget_page(sqlite3_stmt *page,sqlite3_stmt *windows,ForgetSpan *span,uint64_t from,uint64_t to)
{
    sqlite3_int64 id=sqlite3_column_int64(page,0);
    uint64_t first=(uint64_t)sqlite3_column_int64(page,1),last=(uint64_t)sqlite3_column_int64(page,2);
    int mice=sqlite3_column_int(page,4),count=sqlite3_column_int(page,5),bytes=sqlite3_column_int(page,6);
    const BYTE *payload=sqlite3_column_blob(page,7);
    if (sqlite3_column_int(page,3)!=1 || mice<0 || count<0 || mice>(int)BATCH || count>(int)BATCH ||
        mice+count>(int)BATCH || !first || last<first || last-first+1!=(uint64_t)(mice+count) ||
        bytes!=mice*(int)PACKED || sqlite3_column_bytes(page,7)!=bytes || (bytes && !payload)) return FALSE;
    *span=(ForgetSpan){UINT64_MAX,0,0,FALSE};
    for (int i=0;i<mice;++i) forget_observation(span,read_le64(payload+(size_t)i*PACKED+16),TRUE,from,to);
    if (count) {
        if (sqlite3_reset(windows)!=SQLITE_OK || sqlite3_bind_int64(windows,1,id)!=SQLITE_OK) return FALSE;
        int step,seen=0;
        while ((step=sqlite3_step(windows))==SQLITE_ROW) {
            uint64_t utc=(uint64_t)sqlite3_column_int64(windows,0);
            int kind=sqlite3_column_int(windows,1);
            forget_observation(span,utc,kind<(int)BASE_BEGIN || kind==(int)DISPLAY_CHANGE,from,to);
            ++seen;
        }
        if (step!=SQLITE_DONE || seen!=count) return FALSE;
    }
    return span->first!=UINT64_MAX;
}
BOOL replay_forget_range(const WCHAR *path,const char *identity,uint64_t from,uint64_t to)
{
    sqlite3 *db=NULL; sqlite3_stmt *check=NULL,*pages=NULL,*windows=NULL,*mark=NULL;
    char name[MAX_PATH*4]; BOOL ok=FALSE;
    if (!from || from>=to || to>(uint64_t)INT64_MAX ||
        !WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,path,-1,name,sizeof(name),NULL,NULL) ||
        sqlite3_open_v2(name,&db,SQLITE_OPEN_READWRITE,NULL)!=SQLITE_OK) goto finish;
    check=prepare(db,"SELECT profile,format FROM identity");
    if (!check || sqlite3_step(check)!=SQLITE_ROW) goto finish;
    const unsigned char *stored=sqlite3_column_text(check,0);
    if (!stored || strcmp((const char *)stored,identity) || sqlite3_column_int(check,1)!=1 || sqlite3_step(check)!=SQLITE_DONE) goto finish;
    sqlite3_finalize(check); check=NULL;
    if (!sql(db,"PRAGMA foreign_keys=ON;PRAGMA busy_timeout=1000;PRAGMA secure_delete=ON;BEGIN IMMEDIATE;CREATE TEMP TABLE forgotten(page INTEGER PRIMARY KEY,first_us INTEGER,last_us INTEGER,known_count INTEGER)")) goto finish;
    pages=prepare(db,"SELECT p.id,p.first_seq,p.last_seq,p.format,p.mouse_count,p.window_count,p.bytes,p.mouse FROM page p WHERE NOT EXISTS(SELECT 1 FROM gap g WHERE g.page=p.id) ORDER BY p.id");
    windows=prepare(db,"SELECT utc_us,kind FROM window_event WHERE page=? ORDER BY seq");
    mark=prepare(db,"INSERT INTO forgotten VALUES(?,?,?,?)");
    if (!pages || !windows || !mark) goto finish;
    int step;
    while ((step=sqlite3_step(pages))==SQLITE_ROW) {
        ForgetSpan span;
        if (!forget_page(pages,windows,&span,from,to)) goto finish;
        if (span.selected) {
            if (sqlite3_reset(mark)!=SQLITE_OK || sqlite3_bind_int64(mark,1,sqlite3_column_int64(pages,0))!=SQLITE_OK ||
                sqlite3_bind_int64(mark,2,(sqlite3_int64)span.first)!=SQLITE_OK || sqlite3_bind_int64(mark,3,(sqlite3_int64)span.last)!=SQLITE_OK ||
                sqlite3_bind_int64(mark,4,(sqlite3_int64)span.count)!=SQLITE_OK || sqlite3_step(mark)!=SQLITE_DONE) goto finish;
        }
    }
    if (step!=SQLITE_DONE) goto finish;
    sqlite3_finalize(pages); pages=NULL;
    sqlite3_finalize(windows); windows=NULL;
    sqlite3_finalize(mark); mark=NULL;
    ok=sql(db,
        "INSERT INTO gap(page,first_seq,last_seq,first_us,last_us,known_count,reason) "
        "SELECT p.id,p.first_seq,p.last_seq,f.first_us,f.last_us,f.known_count,'owner_forgotten' FROM page p JOIN forgotten f ON f.page=p.id;"
        "DELETE FROM window_event WHERE page IN (SELECT page FROM forgotten);"
        "UPDATE page SET mouse_count=0,window_count=0,bytes=0,mouse=X'' WHERE id IN (SELECT page FROM forgotten);"
        "COMMIT");
    /* Logical deletion has committed. Require the stopped-store checkpoint
       too, so a blocked/truncated WAL is not silently reported as success.
       Repeating this operation after a blocked checkpoint is idempotent. */
    if (ok) ok=sqlite3_wal_checkpoint_v2(db,NULL,SQLITE_CHECKPOINT_TRUNCATE,NULL,NULL)==SQLITE_OK;
finish:
    sqlite3_finalize(check); sqlite3_finalize(pages); sqlite3_finalize(windows); sqlite3_finalize(mark);
    if (db && !ok) (void)sql(db,"ROLLBACK");
    sqlite3_close(db);
    return ok;
}

/* Close an interrupted recording at its last committed receipt, not the
   first receipt of a multi-report page or today's wall clock. The remainder
   is explicitly unknown. Never repair a malformed tail with invented time. */
static BOOL recover_unclosed(sqlite3 *db)
{
    if (!sql(db,"BEGIN IMMEDIATE")) return FALSE;
    BOOL ok=TRUE;
    while (ok) {
        sqlite3_stmt *s=prepare(db,"SELECT id,utc_anchor FROM recording WHERE ended_us IS NULL ORDER BY rowid LIMIT 1");
        if (!s) { ok=FALSE; break; }
        int step=sqlite3_step(s);
        if (step==SQLITE_DONE) { sqlite3_finalize(s); break; }
        char id[33]; uint64_t end=0;
        const unsigned char *value=step==SQLITE_ROW?sqlite3_column_text(s,0):NULL;
        ok=value && sqlite3_column_bytes(s,0)==32 && strlen((const char *)value)==32 && SUCCEEDED(StringCchCopyA(id,ARRAYSIZE(id),(const char *)value));
        if (ok) end=(uint64_t)sqlite3_column_int64(s,1);
        sqlite3_finalize(s);
        if (!ok) break;
        s=prepare(db,"SELECT p.last_seq,p.mouse_count,p.mouse,g.page,g.last_us,w.utc_us FROM page p LEFT JOIN gap g ON g.page=p.id LEFT JOIN window_event w ON w.page=p.id AND w.seq=p.last_seq WHERE p.recording=? ORDER BY p.first_seq DESC LIMIT 1");
        if (!s) { ok=FALSE; break; }
        text(s,1,id); step=sqlite3_step(s);
        if (step==SQLITE_ROW) {
            if (sqlite3_column_type(s,3)!=SQLITE_NULL) {
                ok=sqlite3_column_type(s,4)==SQLITE_INTEGER;
                if (ok) end=(uint64_t)sqlite3_column_int64(s,4);
            } else if (sqlite3_column_type(s,5)==SQLITE_INTEGER) end=(uint64_t)sqlite3_column_int64(s,5);
            else {
                int count=sqlite3_column_int(s,1);
                const BYTE *blob=sqlite3_column_blob(s,2);
                ok=count>0 && count<=(int)BATCH && blob && sqlite3_column_bytes(s,2)==count*(int)PACKED;
                if (ok) {
                    const BYTE *tail=blob+(size_t)(count-1)*PACKED;
                    ok=read_le64(tail)==(uint64_t)sqlite3_column_int64(s,0);
                    if (ok) end=read_le64(tail+16);
                }
            }
        } else ok=step==SQLITE_DONE;
        sqlite3_finalize(s);
        if (!ok || !end || end>(uint64_t)INT64_MAX) { ok=FALSE; break; }
        s=prepare(db,"UPDATE recording SET end_reason='unknown_crash_tail',ended_us=? WHERE id=? AND ended_us IS NULL");
        if (!s) { ok=FALSE; break; }
        integer(s,1,end); text(s,2,id); ok=done(s) && sqlite3_changes(db)==1;
    }
    if (ok) ok=sql(db,"COMMIT");
    if (!ok) (void)sql(db,"ROLLBACK");
    return ok;
}

static BOOL open_db(sqlite3 **db)
{
    char path[MAX_PATH * 4];
    WIN32_FILE_ATTRIBUTE_DATA info;
    BOOL fresh=!GetFileAttributesExW(database,GetFileExInfoStandard,&info) || (!info.nFileSizeHigh && !info.nFileSizeLow);
    if (!WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, database, -1, path, sizeof(path), NULL, NULL) ||
        sqlite3_open_v2(path, db, SQLITE_OPEN_READWRITE | (fresh?SQLITE_OPEN_CREATE:0), NULL) != SQLITE_OK) return FALSE;
    /* A rollback during first initialization can leave a valid, nonempty
       SQLite file with no schema. Finish initialization only if it is empty;
       a foreign or partially populated database is never replaced. */
    sqlite3_stmt *objects=prepare(*db,"SELECT count(*) FROM sqlite_master WHERE name NOT GLOB 'sqlite_*'");
    if (!objects) return FALSE;
    BOOL empty=sqlite3_step(objects)==SQLITE_ROW && sqlite3_column_int64(objects,0)==0;
    sqlite3_finalize(objects);
    /* Check existing identity before any DDL or recovery metadata write. */
    if (empty) {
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
    return recover_unclosed(*db);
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
    BOOL geometry_ok=FALSE, monitor_ok=FALSE, visible=FALSE;
    const char *placement="unknown";
    DWORD cloak=0; BOOL cloak_ok=FALSE;
    char state_status[128];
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
                if (!wide || !title) { status="metadata_unavailable"; free(title); title=NULL; }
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
                        if (got == cap-1 && chars && wide[chars-1]>=0xd800 && wide[chars-1]<=0xdbff) --chars;
                        int bytes = WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,wide,chars,NULL,0,NULL,NULL);
                        if (bytes > 65536 || n > 65536 || got == cap-1) status = "title_truncated";
                        if (bytes > 65536) {
                            int utf8_bytes=0,limit=0;
                            while (limit<chars) {
                                unsigned c=wide[limit];
                                int units=1,need=c<0x80?1:c<0x800?2:3;
                                if (c>=0xd800 && c<=0xdbff) { units=2; need=4; }
                                if (utf8_bytes+need>65536 || limit+units>chars) break;
                                utf8_bytes+=need; limit+=units;
                            }
                            chars=limit;
                        }
                        if (chars && (!bytes || (!WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,wide,chars,title,65536,NULL,NULL)))) {
                            status="title_inaccessible"; free(title); title=NULL;
                        }
                    }
                }
                if (wide) SecureZeroMemory(wide,(size_t)cap*sizeof(WCHAR));
                free(wide);
                (void)WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,exe,-1,app,sizeof(app),NULL,NULL);
                geometry_ok=GetWindowRect(r->window,&rect);
                monitor_ok=GetMonitorInfoW(MonitorFromWindow(r->window,MONITOR_DEFAULTTONEAREST),&monitor);
                if ((!geometry_ok || !monitor_ok) && !strcmp(status,"observed")) status="geometry_unavailable";
                dpi = GetDpiForWindow(r->window);
                /* Style visibility is not occlusion. These are observations at
                   metadata lookup time, never inferred from the WinEvent code. */
                visible=IsWindowVisible(r->window);
                WINDOWPLACEMENT wp={.length=sizeof(wp)};
                if (GetWindowPlacement(r->window,&wp))
                    placement=IsIconic(r->window)?"minimized":IsZoomed(r->window)?"maximized":"normal";
                cloak_ok=SUCCEEDED(DwmGetWindowAttribute(r->window,DWMWA_CLOAKED,&cloak,sizeof(cloak)));
                if (!still_eligible(r->window,r->pid,r->generation) || process_birth(r->pid,NULL,NULL) != born || (title && strstr(title,"Activity Lab"))) {
                    id = 0; status = "stale_lookup"; ZeroMemory(v,sizeof(*v));
                }
            }
        }
    }
    sqlite3_stmt *s = prepare(db,"INSERT INTO window_event VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)");
    if (!s) {
        if (title) SecureZeroMemory(title,65537);
        SecureZeroMemory(app,sizeof(app)); SecureZeroMemory(exe,sizeof(exe));
        free(title); return FALSE;
    }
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
        if (SUCCEEDED(StringCchPrintfA(state_status,ARRAYSIZE(state_status),"%s;visible=%u;placement=%s;cloak=%ld",
            status,visible?1u:0u,placement,(cloak_ok && cloak<=7u)?(LONG)cloak:-1L))) status=state_status;
    } else if (r->kind==DISPLAY_MONITOR) {
        const RECT *a=&r->display.screen,*b=&r->display.work;
        integer(s,11,(uint64_t)(int64_t)a->left); integer(s,12,(uint64_t)(int64_t)a->top);
        integer(s,13,(uint64_t)(int64_t)(a->right-a->left)); integer(s,14,(uint64_t)(int64_t)(a->bottom-a->top));
        integer(s,15,(uint64_t)(int64_t)b->left); integer(s,16,(uint64_t)(int64_t)b->top);
        integer(s,17,(uint64_t)(int64_t)(b->right-b->left)); integer(s,18,(uint64_t)(int64_t)(b->bottom-b->top));
        if (r->display.dpi) integer(s,19,r->display.dpi);
        status=r->display.primary?"primary":"secondary";
    } else if (r->kind==DISPLAY_END) {
        integer(s,11,r->extra); status=r->flags?"complete":"partial";
    }
    text(s,20,status); integer(s,21,(r->kind>=DISPLAY_BEGIN && r->kind<=DISPLAY_END)?r->utc:utc_now());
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
            else if (!window_row(db,w,page,&rows[i])) { SecureZeroMemory(payload,sizeof(payload)); return FALSE; }
            if (rows[i].kind < BASE_BEGIN || rows[i].kind == DISPLAY_CHANGE) ++*added;
        }
        if (mice) {
            s = prepare(db,"UPDATE page SET mouse=? WHERE id=?");
            if (!s) { SecureZeroMemory(payload,sizeof(payload)); return FALSE; }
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
static BOOL measure_storage(Writer *w)
{
    ULARGE_INTEGER free_bytes;
    WCHAR root[] = {database[0],L':',L'\\',0};
    if (!GetDiskFreeSpaceExW(root,&free_bytes,NULL,NULL)) return FALSE;
    w->free_bytes=free_bytes.QuadPart;
    w->bytes=file_size(L"")+file_size(L"-wal")+file_size(L"-shm");
    return TRUE;
}
static BOOL storage_write_room(Writer *w,uint64_t floor)
{
    /* A checkpoint can extend the DB before truncating WAL. At the floor,
       wait for external space recovery rather than assuming net reclamation. */
    return floor<=UINT64_MAX-MAINTENANCE_HEADROOM && measure_storage(w) &&
        w->free_bytes>=floor+WRITE_HEADROOM && file_size(L"-wal")<=w->free_bytes-floor-WRITE_HEADROOM;
}
static BOOL checkpoint(sqlite3 *db,Writer *w,BOOL pressure)
{
    w->wal=w->checkpointed=-1;
    int rc=sqlite3_wal_checkpoint_v2(db,NULL,SQLITE_CHECKPOINT_PASSIVE,&w->wal,&w->checkpointed);
    if (rc!=SQLITE_OK || w->wal<0 || w->wal!=w->checkpointed) return FALSE;
    if (pressure || file_size(L"-wal")>MAINTENANCE_HEADROOM) {
        int wal=-1,done_frames=-1;
        /* A reader can acquire a snapshot after PASSIVE. Do not wait on it
           for truncation under pressure, and never mistake BUSY for success. */
        if (!sql(db,"PRAGMA busy_timeout=0")) return FALSE;
        rc=sqlite3_wal_checkpoint_v2(db,NULL,SQLITE_CHECKPOINT_TRUNCATE,&wal,&done_frames);
        BOOL restored=sql(db,"PRAGMA busy_timeout=250");
        if (!restored || rc!=SQLITE_OK) return FALSE;
        w->wal=wal; w->checkpointed=done_frames;
    }
    return TRUE;
}
static BOOL maintain(sqlite3 *db, Writer *w, uint64_t budget, uint64_t floor)
{
    if (budget<=MAINTENANCE_HEADROOM || !storage_write_room(w,floor)) return FALSE;
    if (GetTickCount64()-w->last_maintenance>=1000) {
        w->last_maintenance=GetTickCount64();
        BOOL pressure=w->bytes>=budget-MAINTENANCE_HEADROOM || w->free_bytes<floor+MAINTENANCE_HEADROOM;
        /* Reclaim checkpointable WAL first. At the floor, or with a pinned
           WAL during pressure, do not generate more WAL by deleting rows. */
        BOOL checkpointed=checkpoint(db,w,pressure);
        if (!measure_storage(w)) return FALSE;
        pressure=w->bytes>=budget-MAINTENANCE_HEADROOM || w->free_bytes<floor+MAINTENANCE_HEADROOM;
        if (w->free_bytes<floor+WRITE_HEADROOM || (pressure && !checkpointed)) return FALSE;
        uint64_t cutoff=utc_now()-DAYS_US;
        /* Choose the retained baseline once per recording, not once per page.
           At age expiry keep the last complete baseline at/before the cutoff.
           Under pressure use the newest complete baseline. Whole old closed
           recordings can be discarded. All deletion is bounded by page count. */
        sqlite3_stmt *s = prepare(db,
            "WITH limits AS (SELECT r.id,CASE WHEN r.ended_us IS NOT NULL AND (?1 OR NOT EXISTS(SELECT 1 FROM page tail WHERE tail.recording=r.id AND tail.utc_us>=?2)) THEN 9223372036854775807 ELSE "
            "COALESCE((SELECT b.page FROM window_event b JOIN page bp ON bp.id=b.page "
            "WHERE bp.recording=r.id AND b.kind=65536 AND (?1 OR b.utc_us<=?2) "
            "AND EXISTS(SELECT 1 FROM window_event e JOIN page ep ON ep.id=e.page WHERE ep.recording=r.id AND e.kind=65538 AND e.page>=b.page AND e.seq>b.seq AND (?1 OR e.utc_us<=?2) "
            "AND NOT EXISTS(SELECT 1 FROM window_event x JOIN page xp ON xp.id=x.page WHERE xp.recording=r.id AND x.page BETWEEN b.page AND e.page AND x.seq>b.seq AND x.seq<e.seq AND x.kind IN (65536,65539,65542)) "
            "AND NOT EXISTS(SELECT 1 FROM gap g JOIN page gp ON gp.id=g.page WHERE gp.recording=r.id AND g.page BETWEEN b.page AND e.page AND g.last_seq>=b.seq AND g.first_seq<=e.seq AND g.reason<>'excluded_context')) "
            "ORDER BY b.page DESC,b.seq DESC LIMIT 1),0) END AS boundary FROM recording r "
            "WHERE ?1 OR EXISTS(SELECT 1 FROM page old WHERE old.recording=r.id AND old.utc_us<?2)) "
            "DELETE FROM page WHERE id IN (SELECT p.id FROM page p JOIN limits l ON l.id=p.recording WHERE p.id<l.boundary ORDER BY p.id LIMIT ?3)");
        BOOL changed=FALSE;
        if (s) {
            integer(s,1,pressure);
            integer(s,2,cutoff); integer(s,3,pressure?16:256);
            if (done(s)) changed=sqlite3_changes(db)>0;
            else w->sqlite_code=sqlite3_extended_errcode(db);
        } else w->sqlite_code=sqlite3_extended_errcode(db);
        if (changed) {
            if (!sql(db,"DELETE FROM recording WHERE ended_us IS NOT NULL AND NOT EXISTS(SELECT 1 FROM page WHERE recording=recording.id)"))
                w->sqlite_code=sqlite3_extended_errcode(db);
        }
        uint64_t freelist=pragma_integer(db,"PRAGMA freelist_count");
        if (freelist) {
            if (!sql(db,pressure?"PRAGMA incremental_vacuum(16)":"PRAGMA incremental_vacuum(256)"))
                w->sqlite_code=sqlite3_extended_errcode(db);
            changed=TRUE;
        }
        if (changed) (void)checkpoint(db,w,pressure);
        if (!measure_storage(w)) return FALSE;
        w->freelist_bytes=pragma_integer(db,"PRAGMA freelist_count")*pragma_integer(db,"PRAGMA page_size");
    }
    /* Use the post-maintenance physical sizes, including sidecars. Keep
       reserve for one bounded page transaction rather than relying on stale
       pre-cleanup measurements. A stalled reader can defer space recovery. */
    return w->free_bytes>=floor+WRITE_HEADROOM && w->bytes<budget-WRITE_HEADROOM;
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
            /* Opening a WAL database can recover committed pages and write
               interrupted-recording metadata. Respect the reserve first. */
            if (!storage_write_room(w,FLOOR)) {
                set_storage_paused(TRUE); InterlockedExchange(&writer_state,STATE_SPACE);
                if (WaitForSingleObject(stop,1000)==WAIT_OBJECT_0) break;
                continue;
            }
            if (!open_db(&db)) {
                sqlite3_close(db); db=NULL; set_storage_paused(TRUE); InterlockedExchange(&writer_state,STATE_SCHEMA);
                if (WaitForSingleObject(stop,1000)==WAIT_OBJECT_0) break;
                continue;
            }
        }
        if (!maintain(db,w,BUDGET,FLOOR)) {
            set_storage_paused(TRUE);
            InterlockedExchange(&writer_state,STATE_SPACE);
            if (WaitForSingleObject(stop,1000)==WAIT_OBJECT_0) break;
            continue;
        }
        if (storage_paused) set_storage_paused(FALSE);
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
            SecureZeroMemory(rows,sizeof(rows));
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
            if (loss_marker) {
                if (r->valid&LOSS_STORAGE)
                    reasons[i]=(r->valid&LOSS_EPOCH)?"storage_pressure_epoch_boundary":(r->valid&LOSS_QUEUE)?"storage_or_queue_pressure":"storage_pressure";
                else reasons[i]=(r->valid&LOSS_EPOCH)?"queue_pressure_epoch_boundary":"queue_pressure";
            } else if (r->epoch!=active) reasons[i]="authority_boundary";
            else if (r->valid&LOSS_STORAGE) reasons[i]="storage_pressure";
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
                    ++gap.gap_count; if (rows[j].epoch!=active || (rows[j].valid&LOSS_STORAGE)) ++dropped; else ++denied;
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
            SecureZeroMemory(rows,sizeof(rows));
            WaitForSingleObject(stop,250); continue;
        }
        w->commit_us=(GetTickCount64()-begin)*1000;
        ++w->histogram[w->commit_us<10000?0:w->commit_us<50000?1:w->commit_us<100000?2:3];
        w->sqlite_code=SQLITE_OK;
        InterlockedAdd64(&committed,(LONG64)added); InterlockedAdd64(&excluded,(LONG64)denied); InterlockedAdd64(&lost_total,(LONG64)dropped);
        AcquireSRWLockExclusive(&queue_lock);
        if (loss_marker) { SecureZeroMemory(&draining_loss,sizeof(draining_loss)); InterlockedExchange(&force_baseline,1); }
        else {
            for (size_t i=0;i<n;++i) SecureZeroMemory(&queue[(head+i)%QUEUE_CAP],sizeof(Report));
            head=(head+n)%QUEUE_CAP; used-=n;
        }
        BOOL pressure=lost.seq!=0 || draining_loss.seq!=0;
        ReleaseSRWLockExclusive(&queue_lock);
        SecureZeroMemory(rows,sizeof(rows));
        InterlockedExchange(&writer_state,pressure?STATE_QUEUE:InterlockedCompareExchange(&hooks_ok,0,0)<0?STATE_HOOK:STATE_RECORDING);
    }
exit:
    if (db && w && storage_write_room(w,FLOOR)) {
        AcquireSRWLockShared(&queue_lock);
        BOOL pending=used || lost.seq || draining_loss.seq;
        ReleaseSRWLockShared(&queue_lock);
        (void)close_recording(db,w,pending?"stopped_uncertain_tail":"clean_stop");
        (void)sqlite3_wal_checkpoint_v2(db,NULL,SQLITE_CHECKPOINT_PASSIVE,NULL,NULL);
    } /* If space was unavailable, the next open marks the unclosed tail unknown. */
    sqlite3_close(db);
    if (w) SecureZeroMemory(w,sizeof(*w));
    if (backup) SecureZeroMemory(backup,sizeof(*backup));
    free(w); free(backup); SecureZeroMemory(rows,sizeof(rows));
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
    head=used=0; storage_paused=FALSE; ZeroMemory(&lost,sizeof(lost)); ZeroMemory(&draining_loss,sizeof(draining_loss));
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
