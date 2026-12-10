// Guest threads (HLE): msvcr120 _beginthreadex/_endthreadex and the KERNEL32 functions on thread handles.
// Each guest thread is a host pthread with its own guest stack and TEB (proc.h). A thread handle names
// the thread by id (kernel32.h HK_THREAD); thread slots are never reused, so an id stays valid. Threads
// the launcher set up itself (the main thread) never exit as far as the guest can tell.
#include <pthread.h>
#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <time.h>

#include "hle.h"
#include "host.h"
#include "joblog.h"
#include "kernel32.h"
#include "proc.h"
#include "sched.h"

enum { CREATE_SUSPENDED = 0x4, STILL_ACTIVE = 259, WAIT_OBJECT_0 = 0, WAIT_TIMEOUT = 0x102, WAIT_FAILED = 0xffffffffu };
enum { HOST_STACK = 64 << 20 };  // recompiled code keeps its C frames on the host stack

typedef struct {
    pthread_mutex_t m;
    pthread_cond_t cv;
    int started, done;
    uint32_t suspend, exit_code, start, arg;
} Thread;
static Thread THREADS[MAX_THREADS];
static __thread jmp_buf *EXIT_JMP;  // _endthreadex unwinds to the thread's entry

__attribute__((constructor)) static void threads_init(void) {
    for (int n = 0; n < MAX_THREADS; n++) pthread_mutex_init(&THREADS[n].m, NULL), pthread_cond_init(&THREADS[n].cv, NULL);
}

// A thread created by _beginthreadex, or one whose TEB is set up (the main thread).
static Thread *thread_of(uint32_t tid) {
    int n = THREAD_SLOT(tid);
    if (n < 0 || n >= MAX_THREADS) return NULL;
    int ok = __atomic_load_n(&THREADS[n].started, __ATOMIC_ACQUIRE) || rd32(TEBS_LO + TEB_SLOT * n + TEB_TID) == tid;
    return ok ? &THREADS[n] : NULL;
}

// The Thread for handle h (or the pseudo-handle for the current thread); NULL if it isn't one.
static Thread *thread_handle(CPU *c, uint32_t h) {
    uint64_t tid;
    if (h == H_CURRENT_THREAD) return thread_of(rd32(c->fs_base + TEB_TID));
    return handle_get(h, HK_THREAD, &tid) ? thread_of((uint32_t)tid) : NULL;
}

static void *thread_main(void *p) {
    int n = (int)(intptr_t)p;
    Thread *t = &THREADS[n];
    CPU c = {.fpu_cw = 0x27f};
    rt_thread_setup(&c, n);
    sched_thread_start();
    char name[32];  // shows in sample/Instruments, so profiles can tell guest threads apart (tools/perfprof.sh)
    snprintf(name, sizeof name, "guest %d %08x", n, t->start);
    pthread_setname_np(name);
    pthread_mutex_lock(&t->m);
    while (t->suspend) pthread_cond_wait(&t->cv, &t->m);
    pthread_mutex_unlock(&t->m);
    jmp_buf jb;
    EXIT_JMP = &jb;
    uint32_t code;
    if (!setjmp(jb)) code = call_guest(&c, t->start, 1, &t->arg);  // unsigned __stdcall start(void *)
    else code = t->exit_code;
    pthread_mutex_lock(&t->m);
    t->exit_code = code;
    t->done = 1;
    pthread_cond_broadcast(&t->cv);
    pthread_mutex_unlock(&t->m);
    return NULL;
}

// _beginthreadex(security, stack size, start, arg, flags, &thread id): returns a thread handle. The guest
// stack is always STACK_SIZE (proc.h), whatever size is asked for.
HOST_CDECL(msvcr120, _beginthreadex) {
    int n = rt_thread_reserve();
    Thread *t = &THREADS[n];
    t->start = ARG(2), t->arg = ARG(3), t->suspend = ARG(4) & CREATE_SUSPENDED ? 1 : 0;
    __atomic_store_n(&t->started, 1, __ATOMIC_RELEASE);
    uint32_t h = handle_new(HK_THREAD, THREAD_TID(n));
    pthread_attr_t a;
    pthread_attr_init(&a);
    pthread_attr_setstacksize(&a, HOST_STACK);
    pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
    pthread_t pt;
    if (!h || pthread_create(&pt, &a, thread_main, (void *)(intptr_t)n)) {
        fprintf(stderr, "_beginthreadex: can't create a host thread\n");
        exit(6);
    }
    pthread_attr_destroy(&a);
    if (joblog_on) joblog_thread(n, t->start);
    if (ARG(5)) wr32(ARG(5), THREAD_TID(n));
    ret_i32(c, h);
}

HOST_CDECL(msvcr120, _endthreadex) {
    Thread *t = thread_of(rd32(c->fs_base + TEB_TID));
    if (!t || !EXIT_JMP) { fprintf(stderr, "_endthreadex on the main thread\n"); exit(ARG(0)); }
    t->exit_code = ARG(0);
    longjmp(*EXIT_JMP, 1);
}

HOST_STDCALL(kernel32, ResumeThread, 4) {  // returns the previous suspend count
    Thread *t = thread_handle(c, ARG(0));
    if (!t) return ret_i32(c, 0xffffffff);
    pthread_mutex_lock(&t->m);
    uint32_t prev = t->suspend;
    if (prev && !--t->suspend) pthread_cond_broadcast(&t->cv);
    pthread_mutex_unlock(&t->m);
    ret_i32(c, prev);
}

HOST_STDCALL(kernel32, GetExitCodeThread, 8) {  // (handle, &code)
    Thread *t = thread_handle(c, ARG(0));
    if (!t) return ret_i32(c, 0);
    pthread_mutex_lock(&t->m);
    wr32(ARG(1), t->done ? t->exit_code : STILL_ACTIVE);
    pthread_mutex_unlock(&t->m);
    ret_i32(c, 1);
}

// ---------------------------------------------------------------------------
// Waitable events and directory-change handles: CreateEvent/Set/Reset/Pulse,
// WaitForSingleObject and WaitForMultipleObjects over event, change-notification and
// thread handles. The game's mod watcher waits on all three kinds. One host mutex +
// system-clock cond guards every waitable's state, and waits re-poll on a short slice, so
// completions that do not broadcast (a thread exiting, a directory changing) are still
// seen promptly. Host objects are never freed: a blocked waiter may hold a pointer
// across a CloseHandle on another thread -- the same documented race real Windows has;
// the table slot is recycled, the storage is leaked by design.
// ---------------------------------------------------------------------------
typedef struct { int signalled, manual; } GuestEvent;
typedef struct {
    char path[4096];  // host path of the watched directory
    long long seen;   // last directory mtime (ns) consumed by a watcher
    int pending;      // a change happened since FindNext last consumed it
} DirWatch;

static pthread_mutex_t GEV_LOCK = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t GEV_COND;
// macOS has no pthread_condattr_setclock: the cond runs on the system clock (the same
// basis the thread waits in thread.c use), so deadlines below are CLOCK_REALTIME.
__attribute__((constructor)) static void gev_init(void) { pthread_cond_init(&GEV_COND, NULL); }

enum { GEV_ERR_PATH_NOT_FOUND = 3, GEV_ERR_INVALID_HANDLE = 6, GEV_ERR_NOT_ENOUGH_MEMORY = 8 };
static void set_err(CPU *c, uint32_t e) { wr32(c->fs_base + TEB_LAST_ERROR, e); }

// Guest wide-string path argument to a host path (the helper kernel32_file.c uses too).
static int path_w(uint32_t ws, char *host, size_t n) {
    char win[4096];
    return ws && utf16_to_utf8(ws, win, sizeof win) && host_path(win, host, n);
}

static struct timespec gev_deadline(uint32_t ms) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_sec += ms / 1000, ts.tv_nsec += (long)(ms % 1000) * 1000000;
    if (ts.tv_nsec >= 1000000000) ts.tv_sec++, ts.tv_nsec -= 1000000000;
    return ts;
}

static void gev_slice(void) {  // caller holds GEV_LOCK: wake at most every 20 ms
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_nsec += 20000000;
    if (ts.tv_nsec >= 1000000000) ts.tv_sec++, ts.tv_nsec -= 1000000000;
    pthread_cond_timedwait(&GEV_COND, &GEV_LOCK, &ts);
}

static int gev_notify_changed(DirWatch *w) {  // caller holds GEV_LOCK: refresh pending from the fs
    struct stat st;
    if (!stat(w->path, &st)) {
        long long m = (long long)st.st_mtimespec.tv_sec * 1000000000LL + st.st_mtimespec.tv_nsec;
        if (m != w->seen) w->seen = m, w->pending = 1;
    }
    return w->pending;
}

// The wait engine behind WaitForSingleObject/WaitForMultipleObjects (their return codes
// coincide for n=1). Invalid handles fail the call, as on Windows; auto-reset events are
// consumed by a successful wait, change handles are not (FindNextChangeNotificationW
// consumes them, as on Windows).
static uint32_t gev_wait(CPU *c, const uint32_t *hs, uint32_t n, int all, uint32_t ms) {
    uint32_t out = WAIT_TIMEOUT;
    int failed = 0, timed = ms != 0xffffffffu;
    struct timespec end = timed ? gev_deadline(ms) : (struct timespec){0, 0};
    pthread_mutex_lock(&GEV_LOCK);
    for (;;) {
        int hit = -1, complete = 1;
        for (uint32_t i = 0; i < n; i++) {
            uint32_t h = hs[i];
            uint64_t d;
            int s = 0;
            if (handle_get(h, HK_EVENT, &d)) s = ((GuestEvent *)(uintptr_t)d)->signalled;
            else if (handle_get(h, HK_NOTIFY, &d)) s = gev_notify_changed((DirWatch *)(uintptr_t)d);
            else if (thread_handle(c, h)) s = thread_handle(c, h)->done;
            else { failed = 1; break; }
            if (s && !all) { hit = (int)i; break; }
            if (!s) complete = 0;
        }
        if (failed) { out = WAIT_FAILED; break; }
        if ((all && complete) || (!all && hit >= 0)) {
            for (uint32_t i = 0; i < n; i++) {
                uint64_t d;
                if (handle_get(hs[i], HK_EVENT, &d)) {
                    GuestEvent *e = (GuestEvent *)(uintptr_t)d;
                    if (e->signalled && !e->manual) e->signalled = 0;
                }
            }
            out = all ? WAIT_OBJECT_0 : (uint32_t)(WAIT_OBJECT_0 + hit);
            break;
        }
        if (timed) {
            struct timespec now;
            clock_gettime(CLOCK_REALTIME, &now);
            if (now.tv_sec > end.tv_sec || (now.tv_sec == end.tv_sec && now.tv_nsec >= end.tv_nsec)) break;
        }
        gev_slice();
    }
    pthread_mutex_unlock(&GEV_LOCK);
    if (failed) set_err(c, GEV_ERR_INVALID_HANDLE);
    return out;
}

static uint32_t create_event(CPU *c, uint32_t manual, uint32_t initial) {
    GuestEvent *e = calloc(1, sizeof *e);
    uint32_t h = 0;
    if (e) {
        e->manual = manual != 0;
        e->signalled = initial != 0;
        h = handle_new(HK_EVENT, (uint64_t)(uintptr_t)e);
    }
    if (!h) { free(e); set_err(c, GEV_ERR_NOT_ENOUGH_MEMORY); }
    return h;
}

HOST_STDCALL(kernel32, CreateEventW, 16) {  // (security, manual_reset, initial_state, name): the name is
    return ret_i32(c, create_event(c, ARG(1), ARG(2)));  // ignored -- one process, nothing external to look up
}
HOST_STDCALL(kernel32, CreateEventA, 16) { return ret_i32(c, create_event(c, ARG(1), ARG(2))); }

HOST_STDCALL(kernel32, SetEvent, 4) {
    uint64_t d;
    if (!handle_get(ARG(0), HK_EVENT, &d)) return set_err(c, GEV_ERR_INVALID_HANDLE), ret_i32(c, 0);
    GuestEvent *e = (GuestEvent *)(uintptr_t)d;
    pthread_mutex_lock(&GEV_LOCK);
    e->signalled = 1;
    pthread_cond_broadcast(&GEV_COND);
    pthread_mutex_unlock(&GEV_LOCK);
    return ret_i32(c, 1);
}

HOST_STDCALL(kernel32, ResetEvent, 4) {
    uint64_t d;
    if (!handle_get(ARG(0), HK_EVENT, &d)) return set_err(c, GEV_ERR_INVALID_HANDLE), ret_i32(c, 0);
    GuestEvent *e = (GuestEvent *)(uintptr_t)d;
    pthread_mutex_lock(&GEV_LOCK);
    e->signalled = 0;
    pthread_mutex_unlock(&GEV_LOCK);
    return ret_i32(c, 1);
}

HOST_STDCALL(kernel32, PulseEvent, 4) {  // signal, wake current waiters, reset: a pulse in the act
    uint64_t d;
    if (!handle_get(ARG(0), HK_EVENT, &d)) return set_err(c, GEV_ERR_INVALID_HANDLE), ret_i32(c, 0);
    GuestEvent *e = (GuestEvent *)(uintptr_t)d;
    pthread_mutex_lock(&GEV_LOCK);
    e->signalled = 1;
    pthread_cond_broadcast(&GEV_COND);
    e->signalled = 0;
    pthread_mutex_unlock(&GEV_LOCK);
    return ret_i32(c, 1);
}

// Directory change notifications. The GOG noita.exe treats FindFirstChangeNotificationW
// failing as fatal (it prints the error and exits), while the Steam build tolerates it --
// so "not supported" killed the game for every GOG user whose mod watcher ran. A watcher
// then waits on the handle (WaitForMultipleObjects) and consumes it with
// FindNextChangeNotificationW; the directory's mtime is the change signal.
HOST_STDCALL(kernel32, FindFirstChangeNotificationW, 12) {  // (path, watchSubtree, filter)
    char path[4096];
    struct stat st;
    if (!path_w(ARG(0), path, sizeof path) || stat(path, &st) || !S_ISDIR(st.st_mode))
        return set_err(c, GEV_ERR_PATH_NOT_FOUND), ret_i32(c, 0xffffffffu);
    DirWatch *w = calloc(1, sizeof *w);
    if (!w) return set_err(c, GEV_ERR_NOT_ENOUGH_MEMORY), ret_i32(c, 0xffffffffu);
    snprintf(w->path, sizeof w->path, "%s", path);
    w->seen = (long long)st.st_mtimespec.tv_sec * 1000000000LL + st.st_mtimespec.tv_nsec;
    uint32_t h = handle_new(HK_NOTIFY, (uint64_t)(uintptr_t)w);
    if (!h) { free(w); return set_err(c, GEV_ERR_NOT_ENOUGH_MEMORY), ret_i32(c, 0xffffffffu); }
    return ret_i32(c, h);
}

HOST_STDCALL(kernel32, FindNextChangeNotificationW, 4) {  // blocks until the directory changed
    uint32_t h = ARG(0);
    uint64_t d;
    if (!handle_get(h, HK_NOTIFY, &d)) return set_err(c, GEV_ERR_INVALID_HANDLE), ret_i32(c, 0);
    DirWatch *w = (DirWatch *)(uintptr_t)d;
    for (;;) {
        pthread_mutex_lock(&GEV_LOCK);
        if (gev_notify_changed(w)) {  // WMO may have spotted it first; either way, consume it here
            w->pending = 0;
            pthread_mutex_unlock(&GEV_LOCK);
            return ret_i32(c, 1);
        }
        int live = handle_get(h, HK_NOTIFY, &d);  // closed while we waited, as a shutdown may do
        gev_slice();
        pthread_mutex_unlock(&GEV_LOCK);
        if (!live) return set_err(c, GEV_ERR_INVALID_HANDLE), ret_i32(c, 0);
    }
}

HOST_STDCALL(kernel32, FindCloseChangeNotificationW, 4) {
    uint64_t d;
    if (!handle_get(ARG(0), HK_NOTIFY, &d)) return set_err(c, GEV_ERR_INVALID_HANDLE), ret_i32(c, 0);
    handle_close(ARG(0));  // the DirWatch stays allocated for any waiter blocked on it
    return ret_i32(c, 1);
}

HOST_STDCALL(kernel32, WaitForMultipleObjects, 16) {  // (count, handles[], wait_all, ms)
    uint32_t n = ARG(0), arr = ARG(1), all = ARG(2), ms = ARG(3);
    if (!n || n > 4096 || !arr) return set_err(c, GEV_ERR_INVALID_HANDLE), ret_i32(c, WAIT_FAILED);
    uint32_t hs[4096];
    for (uint32_t i = 0; i < n; i++) hs[i] = rd32(arr + 4 * i);
    return ret_i32(c, gev_wait(c, hs, n, all != 0, ms));
}

// WaitForSingleObject(handle, ms): event, change-notification or thread handle; an
// invalid handle fails the call with WAIT_FAILED, as on Windows.
HOST_STDCALL(kernel32, WaitForSingleObject, 8) {
    uint32_t h = ARG(0);
    uint64_t d;
    if (handle_get(h, HK_EVENT, &d) || handle_get(h, HK_NOTIFY, &d) || thread_handle(c, h)) {
        uint32_t hs[1] = { h };
        return ret_i32(c, gev_wait(c, hs, 1, 0, ARG(1)));
    }
    set_err(c, GEV_ERR_INVALID_HANDLE);
    return ret_i32(c, WAIT_FAILED);
}
