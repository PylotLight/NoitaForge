#include <dlfcn.h>
#include <dirent.h>
#include <limits.h>
#include <os/lock.h>
#include <pthread.h>
#include <mach-o/dyld.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#include "heap.h"
#include "hle.h"
#include "host.h"
#include "steam_gen.h"

enum { NOITA_APP_ID = 881100, CALLBACK_FLAGS_REGISTERED = 1, STEAM_API_CALL_COMPLETED = 703, MAX_CALLBACKS = 256 };

static void workshop_scan(void);  // disk-backed workshop fallback; see the block before FindOrCreateUserInterface
static int NWITEMS;               // tentative here; the fallback block below owns the definition

typedef struct { int32_t user, id; uint8_t *param; int32_t size; } CallbackMsg;
static struct {
    bool (*Init)(void);
    void (*Shutdown)(void);
    int32_t (*GetHSteamUser)(void);
    int32_t (*GetHSteamPipe)(void);
    void *(*FindOrCreateUserInterface)(int32_t, const char *);
    void (*ManualDispatch_Init)(void);
    void (*ManualDispatch_RunFrame)(int32_t);
    bool (*ManualDispatch_GetNextCallback)(int32_t, CallbackMsg *);
    void (*ManualDispatch_FreeLastCallback)(int32_t);
} S;

static bool ONLINE;
static int32_t PIPE;
static uint32_t COUNTER;  // ContextInit re-runs a context's init function when its counter differs
static void *HOST_OBJ[STEAM_NIFACES];
static uint32_t PROXY[STEAM_NIFACES];
enum { USER, FRIENDS, UTILS, REMOTE_STORAGE, USER_STATS, UGC };  // STEAM_IFACES order
// Guest worker threads register and unregister callbacks while the main thread dispatches: the list is only
// touched under CB_LOCK, and dispatch calls the game outside it.
typedef struct { uint32_t cb; int32_t id; } Callback;
static Callback CBS[MAX_CALLBACKS];
static int NCBS;
static os_unfair_lock CB_LOCK = OS_UNFAIR_LOCK_INIT;
// ContextInit runs a context's init function (guest code, which calls FindOrCreateUserInterface) under this lock,
// as the SDK does. Recursive in case an init function reaches another context.
static pthread_mutex_t CTX_LOCK = PTHREAD_RECURSIVE_MUTEX_INITIALIZER;

static const char *load(void) {
    static char err[PATH_MAX + 64];
    char dir[PATH_MAX], exe[PATH_MAX], path[PATH_MAX];
    const char *env = getenv("NOITAFORGE_STEAM");
    if (env && !strcmp(env, "off")) return "disabled (NOITAFORGE_STEAM=off)";
    if (env) snprintf(dir, sizeof dir, "%s", env);
    else {
        uint32_t n = sizeof exe;
        if (_NSGetExecutablePath(exe, &n) || !realpath(exe, path)) return "can't find the launcher's directory";
        *strrchr(path, '/') = 0;
        snprintf(dir, sizeof dir, "%s/steam_api", path);
    }
    snprintf(path, sizeof path, "%s/libsteam_api.dylib", dir);
    void *lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!lib) return snprintf(err, sizeof err, "%s", dlerror()), err;
#define SYM(field, name)                                                                                     \
    if (!(*(void **)&S.field = dlsym(lib, name))) return snprintf(err, sizeof err, "%s has no %s", path, name), err;
    if (!(*(void **)&S.Init = dlsym(lib, "SteamAPI_Init"))) {
        if (!(*(void **)&S.Init = dlsym(lib, "SteamAPI_InitSafe")))
            return snprintf(err, sizeof err, "%s has no SteamAPI_Init (or InitSafe)", path), err;
    }
    SYM(Shutdown, "SteamAPI_Shutdown")
    SYM(GetHSteamUser, "SteamAPI_GetHSteamUser")
    SYM(GetHSteamPipe, "SteamAPI_GetHSteamPipe")
    SYM(FindOrCreateUserInterface, "SteamInternal_FindOrCreateUserInterface")
    SYM(ManualDispatch_Init, "SteamAPI_ManualDispatch_Init")
    SYM(ManualDispatch_RunFrame, "SteamAPI_ManualDispatch_RunFrame")
    SYM(ManualDispatch_GetNextCallback, "SteamAPI_ManualDispatch_GetNextCallback")
    SYM(ManualDispatch_FreeLastCallback, "SteamAPI_ManualDispatch_FreeLastCallback")
#undef SYM
    return NULL;
}

// main calls this before any guest thread starts (setenv isn't thread-safe): the native SteamAPI_Init reads
// these. Overwritten: Steam sets them to a shortcut's own id when it launches the app as a non-Steam game.
void steam_env_init(void) {
    char id[16];
    snprintf(id, sizeof id, "%d", NOITA_APP_ID);
    setenv("SteamAppId", id, 1);
    setenv("SteamGameId", id, 1);
}

// envtest only: act as if SteamAPI_Init succeeded, with fake native interface objects (indexed like
// STEAM_IFACES) and a fake callback queue, so the proxies, ContextInit, Shutdown and callback dispatch can
// be tested without Steam.
static void fake_void(void) {}
static void fake_pipe(int32_t p) { (void)p; }
void steam_test_online(void *const objs[], bool (*next)(int32_t, void *), void (*free_last)(int32_t)) {
    memcpy(HOST_OBJ, objs, sizeof HOST_OBJ);
    S.Shutdown = fake_void;
    S.ManualDispatch_RunFrame = fake_pipe;
    S.ManualDispatch_GetNextCallback = (bool (*)(int32_t, CallbackMsg *))next;
    S.ManualDispatch_FreeLastCallback = free_last;
    ONLINE = true;
    __atomic_add_fetch(&COUNTER, 1, __ATOMIC_RELEASE);
}

HOST_CDECL(steam_api, SteamAPI_RestartAppIfNecessary) { ret_i32(c, 0); }  // never relaunch the Windows game

HOST_CDECL(steam_api, SteamAPI_Init) {
    if (!ONLINE) {
        static const char *err;
        static bool tried;
        if (!tried) tried = true, err = load();
        if (err) fprintf(stderr, "[steam] offline: %s\n", err);
        else {
            if (!S.Init()) fprintf(stderr, "[steam] offline: SteamAPI_Init failed (is Steam running and logged in?)\n");
            else {
                S.ManualDispatch_Init();
                PIPE = S.GetHSteamPipe();
                ONLINE = true;
                __atomic_add_fetch(&COUNTER, 1, __ATOMIC_RELEASE);
                fprintf(stderr, "[steam] online (app %d)\n", NOITA_APP_ID);
            }
        }
        // The client is down but subscribed workshop content is on disk: report
        // success so the game still creates the UGC interface and loads its mods
        // from disk. Other interfaces stay null and degrade as they do offline.
        if (!ONLINE) workshop_scan();
    }
    ret_i32(c, ONLINE || NWITEMS);
}

HOST_CDECL(steam_api, SteamAPI_Shutdown) {
    if (!ONLINE) return;
    ONLINE = false;
    // Proxies stay valid: a late call (StoreStats in a destructor at quit) finds no native object and returns 0.
    memset(HOST_OBJ, 0, sizeof HOST_OBJ);
    __atomic_add_fetch(&COUNTER, 1, __ATOMIC_RELEASE);
    S.Shutdown();
}

HOST_CDECL(steam_api, SteamAPI_GetHSteamUser) { ret_i32(c, ONLINE ? S.GetHSteamUser() : 0); }

HOST_CDECL(steam_api, SteamInternal_ContextInit) {
    uint32_t ctx = ARG(0);
    // As in the SDK, the init runs under the lock and the counter is written after it, so another thread
    // never sees the new counter before the pointer is set. Offline, the counter is 0, so the pointer stays NULL.
    uint32_t now = __atomic_load_n(&COUNTER, __ATOMIC_ACQUIRE);
    if (__atomic_load_n((uint32_t *)P(ctx + 4), __ATOMIC_ACQUIRE) != now) {
        pthread_mutex_lock(&CTX_LOCK);
        if (rd32(ctx + 4) != now) {
            if (ONLINE) call_guest(c, rd32(ctx), 1, (uint32_t[]){ctx + 8});
            else wr32(ctx + 8, 0);
            __atomic_store_n((uint32_t *)P(ctx + 4), now, __ATOMIC_RELEASE);
        }
        pthread_mutex_unlock(&CTX_LOCK);
    }
    ret_i32(c, ctx + 8);
}

// ---- Steam-off workshop fallback ---------------------------------------------
// The client owns discovery while it runs, but the content on disk is what the game
// actually loads. When the client is offline we answer the UGC queries from
// ~/Library/Application Support/Steam/steamapps/workshop so subscribed mods keep
// working with Steam closed: Steam is opened once to download, then the files on
// disk speak for themselves. State 0x5 = installed | subscribed, the value the live
// client reports for a fully-downloaded item (observed under NOITAFORGE_UGCLOG).
#define WS_MAX 64
typedef struct { uint64_t id; long long bytes; } WorkshopItem;
static WorkshopItem WITEMS[WS_MAX];
static int NWITEMS;
static bool WS_TRIED;
static char WS_CONTENT[PATH_MAX];

static long long ws_dir_bytes(const char *dir, int depth) {
    long long total = 0;
    DIR *d = opendir(dir);
    if (!d || depth > 8) return 0;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        char p[PATH_MAX];
        snprintf(p, sizeof p, "%s/%s", dir, e->d_name);
        struct stat st;
        if (lstat(p, &st)) continue;
        total += S_ISDIR(st.st_mode) ? ws_dir_bytes(p, depth + 1) : (long long)st.st_size;
    }
    closedir(d);
    return total;
}

static int ws_find(uint64_t id) {
    for (int i = 0; i < NWITEMS; i++)
        if (WITEMS[i].id == id) return i;
    return -1;
}

static void workshop_scan(void) {
    if (WS_TRIED) return;
    WS_TRIED = true;
    const char *home = getenv("HOME");
    if (!home || !*home) return;
    snprintf(WS_CONTENT, sizeof WS_CONTENT,
             "%s/Library/Application Support/Steam/steamapps/workshop/content/%d", home, NOITA_APP_ID);
    DIR *d = opendir(WS_CONTENT);
    if (!d) return;
    struct dirent *e;
    while (NWITEMS < WS_MAX && (e = readdir(d))) {
        if (e->d_name[0] < '0' || e->d_name[0] > '9') continue;
        bool digits = true;
        for (const char *p = e->d_name; *p; p++)
            if (*p < '0' || *p > '9') { digits = false; break; }
        if (!digits) continue;
        char p[PATH_MAX];
        snprintf(p, sizeof p, "%s/%s", WS_CONTENT, e->d_name);
        struct stat st;
        if (lstat(p, &st) || !S_ISDIR(st.st_mode)) continue;
        WITEMS[NWITEMS].id = strtoull(e->d_name, NULL, 10);
        WITEMS[NWITEMS].bytes = ws_dir_bytes(p, 0);
        NWITEMS++;
    }
    closedir(d);
    for (int i = 1; i < NWITEMS; i++)  // stable ids for GetSubscribedItems
        for (int j = i; j > 0 && WITEMS[j - 1].id > WITEMS[j].id; j--) {
            WorkshopItem t = WITEMS[j]; WITEMS[j] = WITEMS[j - 1]; WITEMS[j - 1] = t;
        }
    if (NWITEMS) fprintf(stderr, "[steam] workshop fallback: %d item(s) on disk while the client is offline\n", NWITEMS);
}
HOST_CDECL(steam_api, SteamInternal_FindOrCreateUserInterface) {
    int32_t user = (int32_t)ARG(0);
    const char *ver = ARG_STR(1);
    int i = 0;
    while (i < STEAM_NIFACES && strcmp(STEAM_IFACES[i].version, ver)) i++;
    if (i == STEAM_NIFACES) { ret_i32(c, 0); return; }
    if (!ONLINE) {
        // Offline: with workshop content on disk, hand out proxies for every
        // interface so the game's unguarded calls land on the LIVE-gated methods
        // (which answer 0/false) instead of dereferencing a null interface. With
        // nothing on disk there is nothing to say, and the game degrades as it
        // does without Steam.
        workshop_scan();
        if (!NWITEMS) { ret_i32(c, 0); return; }
    } else if (!HOST_OBJ[i] && !(HOST_OBJ[i] = S.FindOrCreateUserInterface(user, ver))) {
        fprintf(stderr, "[steam] Steam has no interface %s\n", ver);
        ret_i32(c, 0);
        return;
    }
    if (!PROXY[i]) {
        const SteamIface *f = &STEAM_IFACES[i];
        uint32_t vt = heap_alloc(4 * f->n), obj = heap_calloc(1, 16);
        for (int k = 0; k < f->n; k++) {
            char name[128];
            snprintf(name, sizeof name, "%s::%s", f->cls, f->m[k].name);
            wr32(vt + 4 * k, rt_thunk("steam_api.dll", name));
        }
        wr32(obj, vt);
        PROXY[i] = obj;
    }
    ret_i32(c, PROXY[i]);
}

HOST_CDECL(steam_api, SteamAPI_RegisterCallback) {
    uint32_t cb = ARG(0);
    int32_t id = (int32_t)ARG(1);
    os_unfair_lock_lock(&CB_LOCK);
    wr8(cb + 4, rd8(cb + 4) | CALLBACK_FLAGS_REGISTERED);
    wr32(cb + 8, id);
    int i = 0;
    while (i < NCBS && CBS[i].cb != cb) i++;
    if (i == MAX_CALLBACKS) { fprintf(stderr, "[steam] too many callbacks\n"); exit(2); }
    if (i == NCBS) NCBS++;
    CBS[i] = (Callback){cb, id};
    os_unfair_lock_unlock(&CB_LOCK);
}

HOST_CDECL(steam_api, SteamAPI_UnregisterCallback) {
    uint32_t cb = ARG(0);
    os_unfair_lock_lock(&CB_LOCK);
    wr8(cb + 4, rd8(cb + 4) & ~CALLBACK_FLAGS_REGISTERED);
    for (int i = 0; i < NCBS; i++)
        if (CBS[i].cb == cb) { CBS[i] = CBS[--NCBS]; break; }
    os_unfair_lock_unlock(&CB_LOCK);
}

static bool registered(uint32_t cb, int32_t id) {
    os_unfair_lock_lock(&CB_LOCK);
    bool r = false;
    for (int i = 0; i < NCBS && !r; i++) r = CBS[i].cb == cb && CBS[i].id == id;
    os_unfair_lock_unlock(&CB_LOCK);
    return r;
}

static const SteamCallback *callback_layout(int32_t id) {
    for (int i = 0; i < STEAM_NCALLBACKS; i++)
        if (STEAM_CALLBACKS[i].id == id) return &STEAM_CALLBACKS[i];
    return NULL;
}

static void dispatch(CPU *c, const CallbackMsg *m) {
    // The matching callbacks, copied under the lock; each is called outside it, if still registered by then.
    uint32_t run[MAX_CALLBACKS];
    int n = 0;
    os_unfair_lock_lock(&CB_LOCK);
    for (int i = 0; i < NCBS; i++)
        if (CBS[i].id == m->id) run[n++] = CBS[i].cb;
    os_unfair_lock_unlock(&CB_LOCK);
    if (!n) return;
    const SteamCallback *d = callback_layout(m->id);
    if (!d || d->n < 0 || m->size < d->mac_size) {
        static int32_t warned[64];
        for (int i = 0; i < 64; i++) {
            if (warned[i] == m->id) return;
            if (!warned[i]) { warned[i] = m->id; break; }
        }
        fprintf(stderr, "[steam] callback %d (%s, %d bytes): can't convert it, not delivered\n", m->id,
                d ? d->name : "unknown", m->size);
        return;
    }
    uint32_t g = heap_calloc(1, d->win_size);
    for (int k = 0; k < d->n; k++) memcpy(P(g + d->f[k].win), m->param + d->f[k].mac, d->f[k].size);
    for (int i = 0; i < n; i++) {
        uint32_t cb = run[i];
        if (!registered(cb, m->id)) continue;  // an earlier callback unregistered it
        uint32_t size_fn = rd32(rd32(cb) + 8);
        if (rd8(size_fn) == 0xb8 && rd8(size_fn + 5) == 0xc3 && rd32(size_fn + 1) != (uint32_t)d->win_size) {
            fprintf(stderr, "[steam] callback %d (%s): the game expects %u bytes, the layout has %d; not delivered\n",
                    m->id, d->name, rd32(size_fn + 1), d->win_size);
            continue;
        }
        c->ecx = cb;  // __thiscall Run(param): vtable slot 1
        call_guest(c, rd32(rd32(cb) + 4), 1, (uint32_t[]){g});
    }
    heap_free(g);
}

HOST_CDECL(steam_api, SteamAPI_RunCallbacks) {
    if (!ONLINE) return;
    S.ManualDispatch_RunFrame(PIPE);
    CallbackMsg m;
    while (S.ManualDispatch_GetNextCallback(PIPE, &m)) {
        if (m.id != STEAM_API_CALL_COMPLETED) dispatch(c, &m);
        S.ManualDispatch_FreeLastCallback(PIPE);
    }
}

#define M(cls, meth, argbytes) HOST(steam_api, cls##_##meth, #cls "::" #meth, argbytes)
#define NATIVE(i, cls, meth, ret, ...) ((ret(*)(void *, ##__VA_ARGS__))(*(void ***)HOST_OBJ[i])[cls##_##meth])
#define B(n) ((ARG(n) & 0xff) != 0)  // a bool argument (one stack slot, low byte)
// First in every method: after SteamAPI_Shutdown, a late call returns 0/false and does nothing.
#define LIVE(i)                                                                                              \
    if (!HOST_OBJ[i]) {                                                                                      \
        ret_i32(c, 0);                                                                                       \
        return;                                                                                              \
    }

static uint32_t guest_string(uint32_t *cache, const char *s) {
    if (!s) return 0;
    if (!*cache || strcmp((char *)P(*cache), s)) *cache = guest_strdup(s);
    return *cache;
}

M(ISteamUser, GetHSteamUser, 0) {
    LIVE(USER);
    ret_i32(c, NATIVE(USER, ISteamUser, GetHSteamUser, int32_t)(HOST_OBJ[USER]));
}
M(ISteamUser, BLoggedOn, 0) {
    LIVE(USER);
    ret_i32(c, NATIVE(USER, ISteamUser, BLoggedOn, bool)(HOST_OBJ[USER]));
}
M(ISteamUser, GetSteamID, 4) {  // returns a class: MSVC passes a hidden result pointer (and returns it)
    if (!HOST_OBJ[USER]) {
        wr64(ARG(0), 0);
        ret_i32(c, ARG(0));
        return;
    }
    wr64(ARG(0), NATIVE(USER, ISteamUser, GetSteamID, uint64_t)(HOST_OBJ[USER]));
    ret_i32(c, ARG(0));
}
M(ISteamUser, GetPlayerSteamLevel, 0) {
    LIVE(USER);
    ret_i32(c, NATIVE(USER, ISteamUser, GetPlayerSteamLevel, int32_t)(HOST_OBJ[USER]));
}

M(ISteamFriends, GetPersonaName, 0) {
    LIVE(FRIENDS);
    static uint32_t s;
    ret_i32(c, guest_string(&s, NATIVE(FRIENDS, ISteamFriends, GetPersonaName, const char *)(HOST_OBJ[FRIENDS])));
}
M(ISteamFriends, ActivateGameOverlay, 4) {
    LIVE(FRIENDS);
    NATIVE(FRIENDS, ISteamFriends, ActivateGameOverlay, void, const char *)(HOST_OBJ[FRIENDS], ARG_STR(0));
}
M(ISteamFriends, ActivateGameOverlayToWebPage, 8) {
    LIVE(FRIENDS);
    NATIVE(FRIENDS, ISteamFriends, ActivateGameOverlayToWebPage, void, const char *, int32_t)(HOST_OBJ[FRIENDS],
                                                                                              ARG_STR(0), ARG(1));
}
M(ISteamFriends, ActivateGameOverlayToStore, 8) {
    LIVE(FRIENDS);
    NATIVE(FRIENDS, ISteamFriends, ActivateGameOverlayToStore, void, uint32_t, int32_t)(HOST_OBJ[FRIENDS], ARG(0),
                                                                                        ARG(1));
}
M(ISteamFriends, SetRichPresence, 8) {
    LIVE(FRIENDS);
    ret_i32(c, NATIVE(FRIENDS, ISteamFriends, SetRichPresence, bool, const char *, const char *)(
                    HOST_OBJ[FRIENDS], ARG_STR(0), ARG_STR(1)));
}
M(ISteamFriends, ClearRichPresence, 0) {
    LIVE(FRIENDS);
    NATIVE(FRIENDS, ISteamFriends, ClearRichPresence, void)(HOST_OBJ[FRIENDS]);
}

M(ISteamUtils, GetAppID, 0) {
    LIVE(UTILS);
    ret_i32(c, NATIVE(UTILS, ISteamUtils, GetAppID, uint32_t)(HOST_OBJ[UTILS]));
}
M(ISteamUtils, IsOverlayEnabled, 0) {
    LIVE(UTILS);
    ret_i32(c, NATIVE(UTILS, ISteamUtils, IsOverlayEnabled, bool)(HOST_OBJ[UTILS]));
}
M(ISteamUtils, BOverlayNeedsPresent, 0) {
    LIVE(UTILS);
    ret_i32(c, NATIVE(UTILS, ISteamUtils, BOverlayNeedsPresent, bool)(HOST_OBJ[UTILS]));
}
M(ISteamUtils, GetSecondsSinceAppActive, 0) {
    LIVE(UTILS);
    ret_i32(c, NATIVE(UTILS, ISteamUtils, GetSecondsSinceAppActive, uint32_t)(HOST_OBJ[UTILS]));
}
M(ISteamUtils, GetServerRealTime, 0) {
    LIVE(UTILS);
    ret_i32(c, NATIVE(UTILS, ISteamUtils, GetServerRealTime, uint32_t)(HOST_OBJ[UTILS]));
}
M(ISteamUtils, GetConnectedUniverse, 0) {
    LIVE(UTILS);
    ret_i32(c, NATIVE(UTILS, ISteamUtils, GetConnectedUniverse, int32_t)(HOST_OBJ[UTILS]));
}
M(ISteamUtils, GetSteamUILanguage, 0) {
    LIVE(UTILS);
    static uint32_t s;
    ret_i32(c, guest_string(&s, NATIVE(UTILS, ISteamUtils, GetSteamUILanguage, const char *)(HOST_OBJ[UTILS])));
}
M(ISteamUtils, SetOverlayNotificationPosition, 4) {
    LIVE(UTILS);
    NATIVE(UTILS, ISteamUtils, SetOverlayNotificationPosition, void, int32_t)(HOST_OBJ[UTILS], ARG(0));
}

M(ISteamRemoteStorage, IsCloudEnabledForAccount, 0) {
    LIVE(REMOTE_STORAGE);
    ret_i32(c, NATIVE(REMOTE_STORAGE, ISteamRemoteStorage, IsCloudEnabledForAccount, bool)(HOST_OBJ[REMOTE_STORAGE]));
}
M(ISteamRemoteStorage, IsCloudEnabledForApp, 0) {
    LIVE(REMOTE_STORAGE);
    ret_i32(c, NATIVE(REMOTE_STORAGE, ISteamRemoteStorage, IsCloudEnabledForApp, bool)(HOST_OBJ[REMOTE_STORAGE]));
}
M(ISteamRemoteStorage, SetCloudEnabledForApp, 4) {
    LIVE(REMOTE_STORAGE);
    NATIVE(REMOTE_STORAGE, ISteamRemoteStorage, SetCloudEnabledForApp, void, bool)(HOST_OBJ[REMOTE_STORAGE], B(0));
}

M(ISteamUserStats, RequestCurrentStats, 0) {
    LIVE(USER_STATS);
    ret_i32(c, NATIVE(USER_STATS, ISteamUserStats, RequestCurrentStats, bool)(HOST_OBJ[USER_STATS]));
}
M(ISteamUserStats, GetStat_0, 8) {
    LIVE(USER_STATS);
    ret_i32(c, NATIVE(USER_STATS, ISteamUserStats, GetStat_0, bool, const char *, int32_t *)(
                   HOST_OBJ[USER_STATS], ARG_STR(0), ARG_PTR(1)));
}
M(ISteamUserStats, GetStat_1, 8) {
    LIVE(USER_STATS);
    ret_i32(c, NATIVE(USER_STATS, ISteamUserStats, GetStat_1, bool, const char *, float *)(
                   HOST_OBJ[USER_STATS], ARG_STR(0), ARG_PTR(1)));
}
M(ISteamUserStats, SetStat_0, 8) {
    LIVE(USER_STATS);
    ret_i32(c, NATIVE(USER_STATS, ISteamUserStats, SetStat_0, bool, const char *, int32_t)(
                   HOST_OBJ[USER_STATS], ARG_STR(0), (int32_t)ARG(1)));
}
M(ISteamUserStats, SetStat_1, 8) {
    LIVE(USER_STATS);
    ret_i32(c, NATIVE(USER_STATS, ISteamUserStats, SetStat_1, bool, const char *, float)(
                   HOST_OBJ[USER_STATS], ARG_STR(0), ARG_F32(1)));
}
M(ISteamUserStats, GetAchievement, 8) {
    LIVE(USER_STATS);
    ret_i32(c, NATIVE(USER_STATS, ISteamUserStats, GetAchievement, bool, const char *, bool *)(
                   HOST_OBJ[USER_STATS], ARG_STR(0), ARG_PTR(1)));
}
M(ISteamUserStats, SetAchievement, 4) {
    LIVE(USER_STATS);
    const char *name = ARG_STR(0);
    bool ok = NATIVE(USER_STATS, ISteamUserStats, SetAchievement, bool, const char *)(HOST_OBJ[USER_STATS], name);
    fprintf(stderr, "[steam] SetAchievement(%s): %s\n", name, ok ? "ok" : "failed");
    ret_i32(c, ok);
}
M(ISteamUserStats, ClearAchievement, 4) {
    LIVE(USER_STATS);
    ret_i32(c, NATIVE(USER_STATS, ISteamUserStats, ClearAchievement, bool, const char *)(HOST_OBJ[USER_STATS],
                                                                                          ARG_STR(0)));
}
M(ISteamUserStats, StoreStats, 0) {
    LIVE(USER_STATS);
    ret_i32(c, NATIVE(USER_STATS, ISteamUserStats, StoreStats, bool)(HOST_OBJ[USER_STATS]));
}
M(ISteamUserStats, IndicateAchievementProgress, 12) {
    LIVE(USER_STATS);
    ret_i32(c, NATIVE(USER_STATS, ISteamUserStats, IndicateAchievementProgress, bool, const char *, uint32_t, uint32_t)(
                   HOST_OBJ[USER_STATS], ARG_STR(0), ARG(1), ARG(2)));
}
M(ISteamUserStats, GetNumAchievements, 0) {
    LIVE(USER_STATS);
    ret_i32(c, NATIVE(USER_STATS, ISteamUserStats, GetNumAchievements, uint32_t)(HOST_OBJ[USER_STATS]));
}

static bool ugclog_on(void) {  // NOITAFORGE_UGCLOG=1 traces the workshop discovery values
    static int t = -1;
    if (t < 0) t = getenv("NOITAFORGE_UGCLOG") != NULL;
    return t;
}

M(ISteamUGC, GetNumSubscribedItems, 0) {
    if (!HOST_OBJ[UGC]) { workshop_scan(); ret_i32(c, NWITEMS); return; }
    LIVE(UGC);
    int32_t v = NATIVE(UGC, ISteamUGC, GetNumSubscribedItems, uint32_t)(HOST_OBJ[UGC]);
    if (ugclog_on()) fprintf(stderr, "[ugc] GetNumSubscribedItems -> %d\n", v);
    ret_i32(c, v);
}
M(ISteamUGC, GetSubscribedItems, 8) {
    if (!HOST_OBJ[UGC]) {
        workshop_scan();
        uint32_t cap = ARG(1);
        uint64_t *b = (uint64_t *)ARG_PTR(0);
        int n = cap < (uint32_t)NWITEMS ? (int)cap : NWITEMS;
        for (int i = 0; i < n; i++) b[i] = WITEMS[i].id;
        ret_i32(c, n);
        return;
    }
    LIVE(UGC);
    int32_t v = NATIVE(UGC, ISteamUGC, GetSubscribedItems, uint32_t, uint64_t *, uint32_t)(HOST_OBJ[UGC], ARG_PTR(0),
                                                                                           ARG(1));
    if (ugclog_on()) {
        const uint64_t *b = (const uint64_t *)ARG_PTR(0);
        fprintf(stderr, "[ugc] GetSubscribedItems(cap %u) -> %d", ARG(1), v);
        for (int i = 0; i < v && i < 8; i++) fprintf(stderr, " id=%llu", (unsigned long long)b[i]);
        fprintf(stderr, "\n");
    }
    ret_i32(c, v);
}
M(ISteamUGC, GetItemState, 8) {
    if (!HOST_OBJ[UGC]) {
        workshop_scan();
        ret_i32(c, ws_find(ARG_I64(0)) >= 0 ? 0x5 : 0);  // installed | subscribed
        return;
    }
    LIVE(UGC);
    int32_t v = NATIVE(UGC, ISteamUGC, GetItemState, uint32_t, uint64_t)(HOST_OBJ[UGC], ARG_I64(0));
    if (ugclog_on()) fprintf(stderr, "[ugc] GetItemState(%llu) -> %#x\n", (unsigned long long)ARG_I64(0), (unsigned)v);
    ret_i32(c, v);
}
M(ISteamUGC, GetItemInstallInfo, 24) {  // (id, uint64 *size, char *folder, uint32 folder size, uint32 *time)
    if (!HOST_OBJ[UGC]) {
        workshop_scan();
        uint32_t folder = ARG(3), cap = ARG(4);
        int ix = ws_find(ARG_I64(0));
        bool ok = ix >= 0;
        if (ok) {
            char host[PATH_MAX];
            snprintf(host, sizeof host, "%s/%llu", WS_CONTENT, (unsigned long long)WITEMS[ix].id);
            if (folder && cap && !win_path(host, (char *)P(folder), cap)) {
                fprintf(stderr, "[steam] Workshop folder too long for the game's %u-byte buffer: %s\n", cap, host);
                ok = false;
            }
        }
        if (ok && ARG_PTR(2)) wr64(ARG(2), (uint64_t)WITEMS[ix].bytes);
        if (ARG_PTR(5)) wr32(ARG(5), 0);
        ret_i32(c, ok);
        return;
    }
    LIVE(UGC);
    char host[PATH_MAX];
    uint32_t folder = ARG(3), cap = ARG(4);
    bool ok = NATIVE(UGC, ISteamUGC, GetItemInstallInfo, bool, uint64_t, uint64_t *, char *, uint32_t, uint32_t *)(
        HOST_OBJ[UGC], ARG_I64(0), ARG_PTR(2), host, sizeof host, ARG_PTR(5));
    if (ok && folder && cap && !win_path(host, (char *)P(folder), cap)) {
        fprintf(stderr, "[steam] Workshop folder too long for the game's %u-byte buffer: %s\n", cap, host);
        ok = false;
    }
    if (ugclog_on()) fprintf(stderr, "[ugc] GetItemInstallInfo(%llu) -> %d folder=%s\n",
                             (unsigned long long)ARG_I64(0), ok, host);
    ret_i32(c, ok);
}
M(ISteamUGC, GetItemDownloadInfo, 16) {
    if (!HOST_OBJ[UGC]) {
        workshop_scan();
        int ix = ws_find(ARG_I64(0));
        if (ix >= 0) {
            if (ARG_PTR(2)) wr64(ARG(2), (uint64_t)WITEMS[ix].bytes);
            if (ARG_PTR(3)) wr64(ARG(3), (uint64_t)WITEMS[ix].bytes);
            ret_i32(c, 1);
            return;
        }
        ret_i32(c, 0);
        return;
    }
    LIVE(UGC);
    ret_i32(c, NATIVE(UGC, ISteamUGC, GetItemDownloadInfo, bool, uint64_t, uint64_t *, uint64_t *)(
                   HOST_OBJ[UGC], ARG_I64(0), ARG_PTR(2), ARG_PTR(3)));
}
M(ISteamUGC, DownloadItem, 12) {
    if (!HOST_OBJ[UGC]) { workshop_scan(); ret_i32(c, ws_find(ARG_I64(0)) >= 0); return; }
    LIVE(UGC);
    ret_i32(c, NATIVE(UGC, ISteamUGC, DownloadItem, bool, uint64_t, bool)(HOST_OBJ[UGC], ARG_I64(0), B(2)));
}

__attribute__((constructor)) static void check_order(void) {  // the enum above must follow STEAM_IFACES
    static const char *const CLS[] = {"ISteamUser", "ISteamFriends", "ISteamUtils", "ISteamRemoteStorage",
                                      "ISteamUserStats", "ISteamUGC"};
    for (int i = 0; i < STEAM_NIFACES; i++)
        if (strcmp(STEAM_IFACES[i].cls, CLS[i])) { fprintf(stderr, "steam.c: STEAM_IFACES order changed\n"); exit(2); }
}
