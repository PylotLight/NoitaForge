// steam_sync.c: app-managed Steam Cloud sync for Noita saves (ROADMAP item 5).
//
// A standalone process (the game is never involved): dlopens the user's libsteam_api.dylib from
// $NOITAFORGE_STEAM (the same variable the game bridge uses), SteamAPI_Init for appid 881100 via
// the SteamAppId/SteamGameId env vars, and mirrors the save directory through ISteamRemoteStorage.
// Remote names are "nf-<percent-encoded save-relative path>", so they can never collide with the
// files Noita's own Windows-tagged AutoCloud config writes; the manifest ("nm-files") and every
// point query stay inside that namespace.
//
//   steam-sync test             connection proof + remote round-trip on a temporary file
//   steam-sync sync             pull-first merge: download cloud-only/newer files, upload local
//                               new/changed ones; never deletes either side
//   steam-sync pull             download the cloud files over the local ones (restore)
//   steam-sync list             what the cloud holds for this app
//   steam-sync probe [names]    read-only point probes (how to find what AutoCloud left up there)
//   steam-sync prune --yes      delete cloud files whose local save is gone
//   steam-sync achievements     the game's achievements + achieved states (read-only)
//
// Env: NOITAFORGE_SAVE (the save directory), NOITAFORGE_STEAM (directory holding
// libsteam_api.dylib). The tools/steam-sync.sh wrapper resolves both and enforces the
// game-closed rule; run the binary directly only for diagnosis.
//
// Verified 2026-12-10 against the live client (2026-12-10 Steam client + a user-supplied SDK
// dylib): SteamAPI_Init, FileWrite/FileRead/GetFileSize/FileExists/FileDelete, GetFileCount,
// GetFileTimestamp and SetSyncPlatforms all work standalone. FileWriteStreamOpen is flaky — it
// intermittently returns garbage handles, worse right after init while the client reconciles the
// app's cloud state — so uploads prefer the stable FileWrite path and the stream path retries
// and backs it up (see upload()). Two methods are broken with this dylib/client pair and are
// not used: GetQuota (vtable slot 20) segfaults inside the client's implementation (GetQuota64
// is not exported by this dylib either), so quota exhaustion is handled by failing writes being
// reported, not pre-checked; and GetFileNameAndSize never returns a name pointer, so the cloud
// cannot be enumerated by name — hence the nm-files manifest above. Noita's own AutoCloud
// uploads (names like "Nolla_Games_Noita/save00/...") are a separate matter: they exist
// server-side (798 root=12 entries in the owner's remotecache.vdf, 2026-12-16) but are
// platform-gated to Windows — the client logs "Skipping download ... to our platform".
// Proven dead end 2026-12-16: ISteamRemoteStorage_SetSyncPlatforms(name, 7) returns
// false and FileExists/FileRead stay 0 through this API with the current client/dylib
// pair, so those files cannot be read via RemoteStorage at all. The Swift wrapper's
// import-cloud verb retrieves them instead via the Steam client's CEF debug port
// (CDP page scrape + CDN links — same mechanism class as SteamCloudFileManager).
// sync/pull above only ever touch our own nf- namespace.
#include <dlfcn.h>
#include <errno.h>
#include <fts.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define NOITA_APP_ID "881100"
#define REMOTE_PREFIX "nf-"
#define TEST_FILE "noitaforge_synctest.tmp"
#define SYNC_PLATFORMS 7  // k_ESteamPlatform_Windows | _osx | _linux: saves follow the user everywhere
#define CHUNK (256 * 1024)

typedef int32_t (*fn_stream_open)(void *, const char *);  // the handle; < 0 is failure
typedef bool (*fn_write)(void *, const char *, const void *, int32_t);
typedef bool (*fn_chunk)(void *, int32_t, const void *, uint32_t);
typedef bool (*fn_close)(void *, int32_t, bool);
typedef bool (*fn_cancel)(void *, int32_t);
typedef int32_t (*fn_read)(void *, const char *, void *, int32_t);
typedef int32_t (*fn_size)(void *, const char *);
typedef bool (*fn_exists)(void *, const char *);
typedef bool (*fn_delete)(void *, const char *);
typedef bool (*fn_platforms)(void *, const char *, int32_t);
typedef int32_t (*fn_count)(void *);
typedef uint32_t (*fn_timestamp)(void *, const char *);

static struct {
    void *rs;
    bool (*is_running)(void);
    bool (*init_safe)(void);
    void (*shutdown)(void);
    void *(*rs_v016)(void);
    fn_stream_open stream_open;
    fn_write file_write;
    fn_chunk chunk;
    fn_close stream_close;
    fn_cancel stream_cancel;
    fn_read file_read;
    fn_size file_size;
    fn_exists file_exists;
    fn_delete file_delete;
    fn_platforms set_platforms;
    fn_count file_count;
    fn_timestamp timestamp;
    // userstats surface — the achievements verb (P1.5). Resolved with OPTSYM
    // below: optional, because a dylib without them still serves every other verb.
    void *(*stats_v013)(void);
    int (*num_achievements)(void *);
    const char *(*get_name)(void *, int);
    bool (*get_ach)(void *, const char *, bool *);
} S = {0};

static char ERR[512];
static int DEBUG;  // STEAM_SYNC_DEBUG=1: flushed trace of every cloud call, for diagnosis
#define DBG(...)                                                                                \
    do {                                                                                         \
        if (DEBUG) printf(__VA_ARGS__), fflush(stdout);                                          \
    } while (0)

#define SYM(field, name)                                                                              \
    do {                                                                                              \
        S.field = (typeof(S.field))dlsym(lib, name);                                                  \
        if (!S.field) return snprintf(ERR, sizeof ERR, "%s has no %s", path, name), ERR;               \
    } while (0)

// Non-fatal sibling of SYM: stores the symbol or leaves it NULL; the verb that
// needs it reports the absence itself.
#define OPTSYM(field, name) S.field = (typeof(S.field))dlsym(lib, name)

static const char *steam_init(void) {
    static char path[PATH_MAX];
    const char *dir = getenv("NOITAFORGE_STEAM");
    if (!dir || !*dir || !strcmp(dir, "off"))
        return "NOITAFORGE_STEAM does not point at a libsteam_api.dylib directory (the app vendors one — run the wizard's Steam step, or 'noitaforge.swift steam <dylib>' to place a copy)";
    snprintf(path, sizeof path, "%s/libsteam_api.dylib", dir);
    void *lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!lib) return snprintf(ERR, sizeof ERR, "dlopen %s: %s", path, dlerror()), ERR;
    // The proven way a non-Steam-launched process carries the appid (steam_appid.txt beside the
    // binary works too; the env vars need no file beside a binary the user never runs directly).
    setenv("SteamAppId", NOITA_APP_ID, 1);
    setenv("SteamGameId", NOITA_APP_ID, 1);
    SYM(is_running, "SteamAPI_IsSteamRunning");
    SYM(init_safe, "SteamAPI_InitSafe");
    SYM(shutdown, "SteamAPI_Shutdown");
    SYM(rs_v016, "SteamAPI_SteamRemoteStorage_v016");
    SYM(stream_open, "SteamAPI_ISteamRemoteStorage_FileWriteStreamOpen");
    SYM(file_write, "SteamAPI_ISteamRemoteStorage_FileWrite");
    SYM(chunk, "SteamAPI_ISteamRemoteStorage_FileWriteStreamWriteChunk");
    SYM(stream_close, "SteamAPI_ISteamRemoteStorage_FileWriteStreamClose");
    SYM(stream_cancel, "SteamAPI_ISteamRemoteStorage_FileWriteStreamCancel");
    SYM(file_read, "SteamAPI_ISteamRemoteStorage_FileRead");
    SYM(file_size, "SteamAPI_ISteamRemoteStorage_GetFileSize");
    SYM(file_exists, "SteamAPI_ISteamRemoteStorage_FileExists");
    SYM(file_delete, "SteamAPI_ISteamRemoteStorage_FileDelete");
    SYM(set_platforms, "SteamAPI_ISteamRemoteStorage_SetSyncPlatforms");
    SYM(file_count, "SteamAPI_ISteamRemoteStorage_GetFileCount");
    SYM(timestamp, "SteamAPI_ISteamRemoteStorage_GetFileTimestamp");
    OPTSYM(stats_v013, "SteamAPI_SteamUserStats_v013");
    OPTSYM(num_achievements, "SteamAPI_ISteamUserStats_GetNumAchievements");
    OPTSYM(get_name, "SteamAPI_ISteamUserStats_GetAchievementName");
    OPTSYM(get_ach, "SteamAPI_ISteamUserStats_GetAchievement");
    if (S.is_running && !S.is_running()) return "Steam does not appear to be running — start it, log in, and re-run";
    if (!S.init_safe())
        return "SteamAPI_Init failed for appid " NOITA_APP_ID " — is Steam running, logged in, and does the account own Noita?";
    S.rs = S.rs_v016();
    if (!S.rs) return "SteamAPI_SteamRemoteStorage_v016 returned null";
    return NULL;
}

static void steam_done(void) {
    if (S.shutdown) S.shutdown();
}

// "save00/world/world.xml" <-> "nf-save00%2Fworld%2Fworld.xml". Only %25 and %2F are encoded, so
// decode is unambiguous and a malformed or escaping name is refused rather than guessed at.
static int encode_remote(const char *rel, char *out, size_t n) {
    size_t o = 0;
    for (const char *p = REMOTE_PREFIX; *p; p++) out[o++] = *p;
    for (; *rel; rel++) {
        if (o + 3 >= n) return -1;
        if (*rel == '%') out[o++] = '%', out[o++] = '2', out[o++] = '5';
        else if (*rel == '/') out[o++] = '%', out[o++] = '2', out[o++] = 'F';
        else out[o++] = *rel;
    }
    out[o] = 0;
    return 0;
}

// A save-relative path is valid when it is relative, has no empty or parent components. The
// manifest is read back from the cloud, so its rel values get this check before they ever touch
// the filesystem: a corrupt or hostile manifest must not be able to write outside the save dir.
static int rel_valid(const char *rel) {
    if (!rel || !*rel || rel[0] == '/') return 0;
    for (const char *q = rel, *e; q && *q;) {
        e = strchr(q, '/');
        size_t len = e ? (size_t)(e - q) : strlen(q);
        if (!len || (len == 2 && q[0] == '.' && q[1] == '.')) return 0;
        q = e ? e + 1 : NULL;
    }
    return 1;
}

static void human_bytes(double b, char *out, size_t n) {
    static const char *const U[] = {"B", "KB", "MB", "GB", "TB"};
    int u = 0;
    while (b >= 1024 && u < 4) b /= 1024, u++;
    snprintf(out, n, u ? "%.1f %s" : "%.0f %s", b, U[u]);
}

typedef struct {
    char rel[512], abs[PATH_MAX], remote[1600];
    off_t size;
    time_t mtime;
} Entry;

typedef struct {
    Entry *v;
    size_t n, cap;
} Entries;

static void entries_add(Entries *e, const Entry *one) {
    if (e->n == e->cap) {
        size_t cap = e->cap ? e->cap * 2 : 16;
        void *nv = realloc(e->v, cap * sizeof *e->v);
        if (!nv) abort();
        e->v = nv, e->cap = cap;
    }
    e->v[e->n++] = *one;
}

// Every regular file below root, as save-relative paths. Symlinks and unreadable entries are
// skipped with a warning: the save dir is real files, and a link must never become a cloud copy
// of whatever it points at. The lstat guard is not redundant: macOS's compat fts reports a
// symlink-to-file as FTS_F even under FTS_LOGICAL (verified 2026-12-10), so the info code alone
// would let a link through.
static bool walk(const char *root, Entries *out) {
    char *paths[] = {(char *)root, NULL};
    FTS *fts = fts_open(paths, FTS_LOGICAL | FTS_NOCHDIR, NULL);
    if (!fts) { snprintf(ERR, sizeof ERR, "fts_open %s: %s", root, strerror(errno)); return false; }
    size_t rlen = strlen(root);
    bool ok = true;
    FTSENT *ent;
    while ((ent = fts_read(fts))) {
        switch (ent->fts_info) {
        case FTS_F: break;
        case FTS_SL: case FTS_NS: case FTS_DNR: case FTS_ERR:
            fprintf(stderr, "steam-sync: skipping %s\n", ent->fts_path);
            ok = false;
            continue;
        default: continue;  // directories and friends
        }
        struct stat lst;
        if (!lstat(ent->fts_path, &lst) && S_ISLNK(lst.st_mode)) {
            fprintf(stderr, "steam-sync: skipping symlink %s\n", ent->fts_path);
            ok = false;
            continue;
        }
        if (strlen(ent->fts_path) - rlen - 1 >= sizeof(((Entry *)0)->rel)) {
            fprintf(stderr, "steam-sync: %s: relative path too long, not synced\n", ent->fts_path);
            ok = false;
            continue;
        }
        Entry e = {0};
        snprintf(e.rel, sizeof e.rel, "%s", ent->fts_path + rlen + 1);
        snprintf(e.abs, sizeof e.abs, "%s", ent->fts_path);
        e.size = ent->fts_statp->st_size;
        e.mtime = ent->fts_statp->st_mtime;
        if (encode_remote(e.rel, e.remote, sizeof e.remote)) {
            fprintf(stderr, "steam-sync: %s: encoded name too long, not synced\n", e.rel);
            ok = false;
            continue;
        }
        entries_add(out, &e);
    }
    fts_close(fts);
    return ok;
}

// mkdir -p. With last, the path itself is created too (download wants the file's directory;
// pull wants the save root).
static int mkpath(const char *path, bool last) {
    char buf[PATH_MAX];
    snprintf(buf, sizeof buf, "%s", path);
    size_t len = strlen(buf);
    if (last && len && buf[len - 1] == '/') buf[--len] = 0;
    for (char *p = buf + 1; *p; p++) {
        if (*p != '/') continue;
        *p = 0;
        if (mkdir(buf, 0755) && errno != EEXIST) return -1;
        *p = '/';
    }
    if (last && len && mkdir(buf, 0755) && errno != EEXIST) return -1;
    return 0;
}

// Two upload paths, chosen by size. FileWrite is one call and was observed rock-solid in every
// test window; FileWriteStreamOpen intermittently returns garbage handles even with the client
// idle (worse right after init, while it reconciles the app's cloud state), so the stream path
// retries and the simple path backs it up. FileWrite has a documented size cap, so files above
// it go through the stream only.
#define FILE_WRITE_MAX (64 * 1024 * 1024)

static int upload_stream(const char *abs, const char *remote, off_t *bytes_up) {
    FILE *f = fopen(abs, "rb");
    if (!f) { snprintf(ERR, sizeof ERR, "%s: %s", abs, strerror(errno)); return -1; }
    void *buf = NULL;
    if (posix_memalign(&buf, 16, CHUNK)) { fclose(f); snprintf(ERR, sizeof ERR, "out of memory"); return -1; }
    int32_t h = -1;
    for (int attempt = 0; attempt < 8; attempt++) {
        h = S.stream_open(S.rs, remote);
        if (h >= 0) break;
        DBG("upload: stream_open(%s) attempt %d -> %d\n", remote, attempt, h);
        usleep(300 * 1000);
    }
    if (h < 0) {
        snprintf(ERR, sizeof ERR, "%s: FileWriteStreamOpen failed (is Steam busy syncing this app's cloud?)", remote);
        free(buf), fclose(f);
        return -1;
    }
    for (;;) {
        size_t got = fread(buf, 1, CHUNK, f);
        if (got == 0) break;
        if (!S.chunk(S.rs, h, buf, (uint32_t)got)) {
            snprintf(ERR, sizeof ERR, "%s: upload failed (cloud quota exceeded? Steam error?)", remote);
            S.stream_cancel(S.rs, h);
            free(buf), fclose(f);
            return -1;
        }
        *bytes_up += (off_t)got;
    }
    free(buf);
    fclose(f);
    if (!S.stream_close(S.rs, h, true)) {
        snprintf(ERR, sizeof ERR, "%s: FileWriteStreamClose failed (cloud quota exceeded? Steam error?)", remote);
        return -1;
    }
    return 0;
}

static int upload_simple(const char *abs, const char *remote, off_t *bytes_up) {
    FILE *f = fopen(abs, "rb");
    if (!f) { snprintf(ERR, sizeof ERR, "%s: %s", abs, strerror(errno)); return -1; }
    fseek(f, 0, SEEK_END);
    long size = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (size < 0 || (off_t)size > FILE_WRITE_MAX) {
        snprintf(ERR, sizeof ERR, "%s: %ld bytes — too large for FileWrite, use the stream path", abs, size);
        fclose(f);
        return -1;
    }
    void *buf = malloc((size_t)size ? (size_t)size : 1);
    if (!buf) { fclose(f); snprintf(ERR, sizeof ERR, "out of memory"); return -1; }
    size_t got = size ? fread(buf, 1, (size_t)size, f) : 0;
    fclose(f);
    if (got != (size_t)size) { free(buf); snprintf(ERR, sizeof ERR, "%s: short read", abs); return -1; }
    if (!S.file_write(S.rs, remote, buf, (int32_t)size)) {
        free(buf);
        snprintf(ERR, sizeof ERR, "%s: FileWrite failed (cloud quota exceeded? Steam error?)", remote);
        return -1;
    }
    free(buf);
    *bytes_up += (off_t)size;
    return 0;
}

static int upload(const char *abs, const char *remote, off_t *bytes_up) {
    struct stat st;
    off_t size = (!stat(abs, &st)) ? (off_t)st.st_size : -1;
    int rc = -1;
    if (size >= 0 && size <= FILE_WRITE_MAX) {
        rc = upload_simple(abs, remote, bytes_up);
        if (rc) DBG("upload: simple path failed for %s, trying the stream\n", remote);
        else goto platforms;
    }
    if (upload_stream(abs, remote, bytes_up)) return -1;
    rc = 0;
platforms:
    if (S.set_platforms && !S.set_platforms(S.rs, remote, SYNC_PLATFORMS))
        fprintf(stderr, "steam-sync: warning: SetSyncPlatforms(%s) failed; the file still syncs on the client's default platforms\n",
                remote);
    return 0;
}

static int download(const char *remote, const char *dest_abs, off_t *bytes_down) {
    int32_t size = S.file_size(S.rs, remote);
    if (size < 0) { snprintf(ERR, sizeof ERR, "%s: GetFileSize failed", remote); return -1; }
    void *buf = malloc((size_t)size + 1);
    if (!buf) { snprintf(ERR, sizeof ERR, "%s: out of memory for a %d-byte file", remote, size); return -1; }
    int32_t done = 0;
    while (done < size) {
        int32_t got = S.file_read(S.rs, remote, (char *)buf + done, size - done);
        if (got <= 0) break;
        done += got;
    }
    if (done != size) {
        snprintf(ERR, sizeof ERR, "%s: FileRead stopped after %d of %d bytes", remote, done, size);
        free(buf);
        return -1;
    }
    if (mkpath(dest_abs, false)) {
        snprintf(ERR, sizeof ERR, "%s: cannot create parent directories", dest_abs);
        free(buf);
        return -1;
    }
    FILE *f = fopen(dest_abs, "wb");
    if (!f) { snprintf(ERR, sizeof ERR, "%s: %s", dest_abs, strerror(errno)); free(buf); return -1; }
    size_t wrote = fwrite(buf, 1, (size_t)size, f);
    free(buf);
    if (fclose(f) || wrote != (size_t)size) { snprintf(ERR, sizeof ERR, "%s: write failed", dest_abs); return -1; }
    *bytes_down += size;
    return 0;
}

// ---- Cloud manifest ----
// The cloud cannot be enumerated by name with this dylib/client pair: GetFileNameAndSize never
// returns a name pointer (verified 2026-12-10: constant 0x7 into the first out-param, garbage
// return, for every index), the same class of breakage as GetQuota. So every sync records the
// set of files it knows about under the reserved name "nm-files" — a name the nf- encoding can
// never produce, so it cannot collide with a save file. pull/list/prune read that manifest, and
// a fresh machine restores everything by reading the manifest first and point-querying each name
// (FileExists/GetFileSize/FileRead/FileWrite all work).
#define MANIFEST_REMOTE "nm-files"

typedef struct {
    char rel[512];
    off_t size;
    uint32_t ts;
} MEntry;

typedef struct {
    MEntry *v;
    size_t n, cap;
} MList;

static void mlist_add(MList *m, const char *rel, off_t size, uint32_t ts) {
    for (size_t i = 0; i < m->n; i++)
        if (!strcmp(m->v[i].rel, rel)) { m->v[i].size = size; m->v[i].ts = ts; return; }
    if (m->n == m->cap) {
        m->cap = m->cap ? m->cap * 2 : 32;
        MEntry *nv = realloc(m->v, m->cap * sizeof *m->v);
        if (!nv) abort();
        m->v = nv;
    }
    snprintf(m->v[m->n].rel, sizeof m->v[m->n].rel, "%s", rel);
    m->v[m->n].size = size;
    m->v[m->n].ts = ts;
    m->n++;
}

static int mlist_cmp(const void *a, const void *b) {
    return strcmp(((const MEntry *)a)->rel, ((const MEntry *)b)->rel);
}

static void manifest_path(char *out, size_t n) {
    const char *home = getenv("HOME");
    snprintf(out, n, "%s/Library/Application Support/noitaforge/steam-sync/files.txt",
             home && *home ? home : ".");
}

// "rel\tsize\tts" per line. A rel containing a tab or newline would corrupt the format; those are
// skipped by the writer (Noita saves never contain them) and unparseable lines are ignored here.
static void manifest_parse(const char *text, MList *out) {
    const char *p = text;
    while (*p) {
        const char *e = strchr(p, '\n');
        if (!e) e = p + strlen(p);
        char line[1024];
        size_t len = (size_t)(e - p);
        if (len >= sizeof line) len = sizeof line - 1;
        memcpy(line, p, len), line[len] = 0;
        char *tab1 = strchr(line, '\t'), *tab2 = tab1 ? strchr(tab1 + 1, '\t') : NULL;
        if (tab1 && tab2 && line[0] && !rel_valid(line)) {
            fprintf(stderr, "steam-sync: manifest: refusing invalid path \"%s\"\n", line);
            p = *e ? e + 1 : e;
            continue;
        }
        if (tab1 && tab2 && line[0]) {
            *tab1 = 0;
            mlist_add(out, line, (off_t)atol(tab1 + 1), (uint32_t)atol(tab2 + 1));
        }
        p = *e ? e + 1 : e;
    }
}

static int manifest_load(const char *path, MList *out) {
    FILE *f = fopen(path, "r");
    if (!f) return -1;
    static char buf[1 << 20];
    size_t got = fread(buf, 1, sizeof buf - 1, f);
    fclose(f);
    buf[got] = 0;
    manifest_parse(buf, out);
    return 0;
}

static int manifest_write(const char *path, MList *m) {
    if (mkpath(path, false)) return -1;
    FILE *f = fopen(path, "w");
    if (!f) return -1;
    for (size_t i = 0; i < m->n; i++)
        fprintf(f, "%s\t%lld\t%u\n", m->v[i].rel, (long long)m->v[i].size, (unsigned)m->v[i].ts);
    fclose(f);
    return 0;
}

// Read the cloud manifest; -1 when there is none (fresh account).
static int manifest_read_remote(MList *out) {
    if (!S.file_exists(S.rs, MANIFEST_REMOTE)) return -1;
    int32_t size = S.file_size(S.rs, MANIFEST_REMOTE);
    if (size <= 0) return -1;
    char *buf = malloc((size_t)size + 1);
    if (!buf) return -1;
    int32_t done = 0;
    while (done < size) {
        int32_t got = S.file_read(S.rs, MANIFEST_REMOTE, buf + done, size - done);
        if (got <= 0) break;
        done += got;
    }
    if (done != size) { free(buf); return -1; }
    buf[done] = 0;
    manifest_parse(buf, out);
    free(buf);
    return 0;
}

// Sort, cache locally, and upload as nm-files. Callers run this last, so a failed operation
// leaves the previously published manifest intact.
static int manifest_publish(MList *m) {
    qsort(m->v, m->n, sizeof *m->v, mlist_cmp);
    char path[PATH_MAX];
    manifest_path(path, sizeof path);
    if (manifest_write(path, m)) return -1;
    off_t ignored = 0;
    return upload(path, MANIFEST_REMOTE, &ignored);
}

static const char *SAVE;  // NOITAFORGE_SAVE, resolved in main

static int cmd_test(void) {
    char marker[128];
    snprintf(marker, sizeof marker, "NoitaForge RemoteStorage test %ld", (long)time(NULL));
    const char *home = getenv("HOME");
    char scratch[PATH_MAX], scratch_file[PATH_MAX];
    snprintf(scratch, sizeof scratch, "%s/.steam-sync-test-%ld", home && *home ? home : "/tmp", (long)time(NULL));
    snprintf(scratch_file, sizeof scratch_file, "%s/payload", scratch);
    if (mkpath(scratch, true)) { fprintf(stderr, "steam-sync: cannot create %s: %s\n", scratch, strerror(errno)); return 1; }
    FILE *f = fopen(scratch_file, "wb");
    if (!f) { fprintf(stderr, "steam-sync: %s: %s\n", scratch_file, strerror(errno)); return 1; }
    fwrite(marker, 1, strlen(marker), f), fclose(f);

    int fails = 0;
    off_t up = 0;
#define CHECK(call, label)                                                             \
    do {                                                                                 \
        bool _ok = (call);                                                                \
        printf("%-34s %s\n", label, _ok ? "ok" : "FAIL");                                 \
        if (!_ok) fails++;                                                                 \
        fflush(stdout);                                                                    \
    } while (0)
    CHECK(upload_simple(scratch_file, TEST_FILE, &up) == 0, "FileWrite upload(temp file)");
    CHECK(S.file_size(S.rs, TEST_FILE) == (int32_t)strlen(marker), "GetFileSize == bytes written");
    char back[256];
    memset(back, 0, sizeof back);
    int32_t got = S.file_read(S.rs, TEST_FILE, back, sizeof back - 1);
    CHECK(got == (int32_t)strlen(marker) && !memcmp(back, marker, (size_t)got), "FileRead round-trip");
    CHECK(upload_stream(scratch_file, TEST_FILE, &up) == 0, "stream upload(temp file)");
    CHECK(S.file_size(S.rs, TEST_FILE) == (int32_t)strlen(marker), "stream GetFileSize == bytes");
    CHECK(S.file_exists(S.rs, TEST_FILE), "FileExists");
    CHECK(S.set_platforms(S.rs, TEST_FILE, SYNC_PLATFORMS), "SetSyncPlatforms");
    CHECK(S.file_delete(S.rs, TEST_FILE), "FileDelete(temp file)");
    CHECK(!S.file_exists(S.rs, TEST_FILE), "FileExists after delete");
#undef CHECK
    remove(scratch_file), rmdir(scratch);
    printf(fails ? "steam-sync: FAIL (%d check(s))\n" : "steam-sync: PASS — standalone RemoteStorage works\n", fails);
    return fails ? 1 : 0;
}

// Pull-first two-way merge over the nf-* namespace. The cloud cannot be enumerated by name with
// this dylib/client pair (GetFileNameAndSize is broken), so the known-file set comes from the
// nm-files manifest (local cache + cloud copy) plus the local walk; every name is then point-
// queried (FileExists/GetFileSize/GetFileTimestamp all work). Downloads run before uploads, and
// nothing is ever deleted (that is prune's job, explicitly). A file only the cloud has is
// downloaded — including one deleted locally on another machine: sync resurrects rather than
// loses, and prune is how a cloud copy goes away for good. When both sides exist the newer
// timestamp wins; ties (same second, different size — clock skew or a sub-second edit) resolve
// toward the cloud, the pull-first bias.
typedef struct {
    char rel[512], remote[1600], abs[PATH_MAX];
    off_t lsize;
    time_t lmtime;
    uint32_t rsize, rts;
    int has_local, has_remote;
    char action;  // 'U' upload, 'D' download, 0 in sync
    const char *why;
} Plan;

static Plan *plan_add(Plan **p, size_t *n, size_t *cap) {
    if (*n == *cap) {
        *cap = *cap ? *cap * 2 : 64;
        Plan *nv = realloc(*p, *cap * sizeof **p);
        if (!nv) abort();
        *p = nv;
    }
    memset(&(*p)[*n], 0, sizeof (*p)[*n]);
    return &(*p)[(*n)++];
}

static int cmd_sync(void) {
    // A missing save dir is an empty one: on a fresh machine sync is how the cloud comes down.
    Entries local = {0};
    if (!access(SAVE, F_OK)) walk(SAVE, &local);

    // Known files: the local walk plus the manifest (cached locally and in the cloud). The
    // manifest is the only source of cloud-only names; without it sync is local-driven only.
    char mpath[PATH_MAX];
    manifest_path(mpath, sizeof mpath);
    MList known = {0}, cached = {0}, cloudm = {0};
    manifest_load(mpath, &cached);
    manifest_read_remote(&cloudm);
    for (size_t i = 0; i < cached.n; i++) mlist_add(&known, cached.v[i].rel, cached.v[i].size, cached.v[i].ts);
    for (size_t i = 0; i < cloudm.n; i++) mlist_add(&known, cloudm.v[i].rel, cloudm.v[i].size, cloudm.v[i].ts);

    size_t cap = 0, np = 0;
    Plan *plan = NULL;
    for (size_t i = 0; i < local.n; i++) {
        Entry *e = &local.v[i];
        Plan *p = plan_add(&plan, &np, &cap);
        snprintf(p->rel, sizeof p->rel, "%s", e->rel);
        snprintf(p->abs, sizeof p->abs, "%s", e->abs);
        p->lsize = e->size, p->lmtime = e->mtime, p->has_local = 1;
    }
    for (size_t i = 0; i < known.n; i++) {
        bool has_local = false;
        for (size_t j = 0; j < local.n; j++)
            if (!strcmp(local.v[j].rel, known.v[i].rel)) { has_local = true; break; }
        if (has_local) continue;
        Plan *p = plan_add(&plan, &np, &cap);
        snprintf(p->rel, sizeof p->rel, "%s", known.v[i].rel);
    }

    // Point-query every name, then decide. A name on neither side is a stale manifest entry.
    size_t nd = 0, nu = 0, nsame = 0, nstale = 0;
    for (size_t i = 0; i < np; i++) {
        Plan *p = &plan[i];
        if (encode_remote(p->rel, p->remote, sizeof p->remote)) {
            fprintf(stderr, "steam-sync: %s: encoded name too long, not synced\n", p->rel);
            p->action = 'X';
            continue;
        }
        p->has_remote = S.file_exists(S.rs, p->remote);
        if (p->has_remote) {
            p->rsize = (uint32_t)S.file_size(S.rs, p->remote);
            p->rts = S.timestamp(S.rs, p->remote);
        }
        if (!p->has_local && !p->has_remote) { p->action = 'X'; nstale++; continue; }
        if (!p->has_local) { p->action = 'D'; p->why = "cloud only"; nd++; continue; }
        if (!p->has_remote) { p->action = 'U'; p->why = "new"; nu++; continue; }
        if (p->rsize == (uint32_t)p->lsize && p->rts >= (uint32_t)p->lmtime) { p->action = 0; p->why = "in sync"; nsame++; continue; }
        if ((uint32_t)p->lmtime > p->rts) { p->action = 'U'; p->why = "local newer"; nu++; continue; }
        p->action = 'D';
        p->why = p->rsize != (uint32_t)p->lsize ? "cloud differs" : "cloud newer";
        nd++;
    }
    printf("steam-sync: sync plan — %zu to download, %zu to upload, %zu in sync", nd, nu, nsame);
    if (nstale) printf(", %zu stale manifest entries", nstale);
    printf("\n");
    bool failed = false;
    off_t up = 0, down = 0;
    size_t uploaded = 0;
    if (!nd && !nu) {
        printf("steam-sync: nothing to sync\n");
        goto publish;  // still refresh the manifest (staleness, timestamps)
    }
    if (mkpath(SAVE, true)) { fprintf(stderr, "steam-sync: cannot create %s: %s\n", SAVE, strerror(errno)); return 1; }

    // Pull phase first, always.
    for (size_t i = 0; i < np; i++) {
        Plan *p = &plan[i];
        if (p->action != 'D') continue;
        char dest[PATH_MAX];
        snprintf(dest, sizeof dest, "%s/%s", SAVE, p->rel);
        char hsz[32];
        human_bytes((double)p->rsize, hsz, sizeof hsz);
        printf("  down %s (%s) [%s]\n", p->rel, hsz, p->why), fflush(stdout);
        if (download(p->remote, dest, &down)) { fprintf(stderr, "steam-sync: %s\n", ERR); failed = true; }
    }
    // Push phase: abort on the first failure — a quota or client error repeats for the rest,
    // and sync is resumable (the next run re-plans from scratch).
    for (size_t i = 0; i < np && !failed; i++) {
        Plan *p = &plan[i];
        if (p->action != 'U') continue;
        char hsz[32];
        human_bytes((double)p->lsize, hsz, sizeof hsz);
        printf("  up %s (%s) [%s]\n", p->rel, hsz, p->why), fflush(stdout);
        if (upload(p->abs, p->remote, &up)) { fprintf(stderr, "steam-sync: %s\n", ERR); failed = true; }
        else uploaded++;
    }

publish: {
    // Refresh the manifest from the cloud's actual state, then publish it last so a failed
    // operation above leaves the previously published manifest intact.
    MList fresh = {0};
    for (size_t i = 0; i < np; i++) {
        Plan *p = &plan[i];
        if (p->action == 'X' || !p->remote[0]) continue;
        if (!S.file_exists(S.rs, p->remote)) continue;  // gone from the cloud: drop the entry
        mlist_add(&fresh, p->rel, (off_t)S.file_size(S.rs, p->remote), S.timestamp(S.rs, p->remote));
    }
    if (manifest_publish(&fresh))
        fprintf(stderr, "steam-sync: warning: could not publish the %s manifest\n", MANIFEST_REMOTE);
    char hus[32], hds[32];
    human_bytes((double)up, hus, sizeof hus);
    human_bytes((double)down, hds, sizeof hds);
    printf("steam-sync: sync done — %zu uploaded (%s), %zu downloaded (%s), %zu in sync%s\n", uploaded, hus, nd, hds,
           nsame, failed ? ", FAILED (see above; re-run after fixing)" : "");
    free(plan), free(known.v), free(cached.v), free(cloudm.v), free(fresh.v), free(local.v);
    return failed ? 1 : 0;
}
}

// Restore: pull everything the cloud's nm-files manifest lists. Names the manifest knows but the
// cloud no longer has are reported; anything outside the manifest (Noita's own AutoCloud uploads,
// for one) is not reachable through this API on macOS and is never touched.
static int cmd_pull(void) {
    MList cloudm = {0};
    if (manifest_read_remote(&cloudm)) {
        fprintf(stderr,
                "steam-sync: no %s manifest in the cloud for appid " NOITA_APP_ID " — NoitaForge has never synced this account.\n"
                "Saves uploaded outside NoitaForge (Noita's own AutoCloud) are not reachable from macOS;\n"
                "use 'probe' to inspect names.\n",
                MANIFEST_REMOTE);
        free(cloudm.v);
        return 1;
    }
    if (!cloudm.n) {
        printf("steam-sync: the cloud manifest is empty — nothing to pull\n");
        free(cloudm.v);
        return 0;
    }
    if (mkpath(SAVE, true)) {
        fprintf(stderr, "steam-sync: cannot create save directory %s: %s\n", SAVE, strerror(errno));
        free(cloudm.v);
        return 1;
    }
    size_t written = 0, missing = 0;
    bool failed = false;
    off_t down = 0;
    for (size_t i = 0; i < cloudm.n; i++) {
        MEntry *m = &cloudm.v[i];
        char rname[1600], dest[PATH_MAX];
        if (encode_remote(m->rel, rname, sizeof rname)) {
            fprintf(stderr, "steam-sync: %s: encoded name too long, skipped\n", m->rel);
            continue;
        }
        if (!S.file_exists(S.rs, rname)) {
            printf("  missing %s (in the manifest, not in the cloud)\n", m->rel);
            missing++;
            continue;
        }
        snprintf(dest, sizeof dest, "%s/%s", SAVE, m->rel);
        char hsz[32];
        human_bytes((double)m->size, hsz, sizeof hsz);
        printf("  down %s (%s)\n", m->rel, hsz), fflush(stdout);
        if (download(rname, dest, &down)) { fprintf(stderr, "steam-sync: %s\n", ERR); failed = true; }
        else written++;
    }
    char hds[32];
    human_bytes((double)down, hds, sizeof hds);
    printf("steam-sync: pull done — %zu written (%s), %zu missing%s\n", written, hds, missing,
           failed ? ", FAILED (see above)" : "");
    // The cloud manifest is already correct; cache it locally for the next run.
    char mpath[PATH_MAX];
    manifest_path(mpath, sizeof mpath);
    manifest_write(mpath, &cloudm);
    free(cloudm.v);
    return failed ? 1 : 0;
}

static int cmd_list(void) {
    MList cloudm = {0}, cached = {0};
    char mpath[PATH_MAX];
    manifest_path(mpath, sizeof mpath);
    int from_cloud = !manifest_read_remote(&cloudm);
    MList *m = from_cloud ? &cloudm : &cached;
    if (!from_cloud) {
        manifest_load(mpath, &cached);
        printf("steam-sync: (the local manifest — the cloud has none yet)\n");
    }
    if (!m->n) printf("steam-sync: the cloud holds no NoitaForge files for appid " NOITA_APP_ID "\n");
    off_t total = 0;
    for (size_t i = 0; i < m->n; i++) {
        MEntry *e = &m->v[i];
        char hsz[32];
        human_bytes((double)e->size, hsz, sizeof hsz);
        char when[32];
        time_t ts = (time_t)e->ts;
        strftime(when, sizeof when, "%Y-%m-%d %H:%M", gmtime(&ts));
        char dest[PATH_MAX];
        snprintf(dest, sizeof dest, "%s/%s", SAVE, e->rel);
        const char *status = "NOT LOCAL";
        if (!access(dest, F_OK)) {
            struct stat st;
            status = (!stat(dest, &st) && st.st_size == e->size) ? "local" : "local (differs)";
        }
        total += e->size;
        printf("  %-48s %8s  %s  %s\n", e->rel, hsz, when, status);
    }
    if (m->n) {
        char hts[32];
        human_bytes((double)total, hts, sizeof hts);
        printf("steam-sync: %zu manifest file(s), %s total — the cloud cannot be enumerated by name\n"
               "with this dylib/client pair, so this list reflects the %s manifest (GetQuota is\n"
               "unusable with it too, so cloud usage is not shown)\n",
               m->n, hts, MANIFEST_REMOTE);
    }
    free(cloudm.v), free(cached.v);
    return 0;
}
// Read-only discovery: ISteamRemoteStorage has no enumerate-all-names call that shows AutoCloud
// files (GetFileCount lists only FileWrite-namespace files), so the way to find out what is
// actually up there is to point-probe candidate names. Each probe is FileExists + GetFileSize +
// GetFileTimestamp, and with --peek, a first-bytes FileRead — no writes of any kind.
static int cmd_probe(int argc, char **argv) {
    int peek = 0;
    const char *names[256];
    int nnames = 0;
    for (int i = 0; i < argc; i++) {
        if (!strcmp(argv[i], "--peek") && i + 1 < argc) peek = atoi(argv[++i]);
        else if (nnames < (int)(sizeof names / sizeof *names)) names[nnames++] = argv[i];
        else fprintf(stderr, "steam-sync: too many names, ignoring %s\n", argv[i]);
    }
    if (peek < 0) peek = 0;
    if (peek > 4096) peek = 4096;

    // GetFileNameAndSize is broken with this dylib/client pair, so the cloud cannot be enumerated
    // by name; report the count and what the manifest knows instead.
    int32_t n = S.file_count(S.rs);
    printf("steam-sync: GetFileCount sees %d file(s) (names are not enumerable with this dylib/client pair)\n", n);
    MList known = {0}, cached = {0}, cloudm = {0};
    char mpath[PATH_MAX];
    manifest_path(mpath, sizeof mpath);
    manifest_load(mpath, &cached);
    manifest_read_remote(&cloudm);
    for (size_t i = 0; i < cached.n; i++) mlist_add(&known, cached.v[i].rel, cached.v[i].size, cached.v[i].ts);
    for (size_t i = 0; i < cloudm.n; i++) mlist_add(&known, cloudm.v[i].rel, cloudm.v[i].size, cloudm.v[i].ts);
    printf("steam-sync: manifest knows %zu NoitaForge file(s)%s\n", known.n, known.n ? ":" : " (nothing yet)");
    for (size_t i = 0; i < known.n && i < 10; i++)
        printf("  [%zu] %s (%lld bytes)\n", i, known.v[i].rel, (long long)known.v[i].size);
    free(known.v), free(cached.v), free(cloudm.v);

    if (!nnames) {
        static const char *const CANDIDATES[] = {
            "save00/mod_config.xml", "Nolla_Games_Noita/save00/mod_config.xml",
            "Nolla_Games_Noita\\save00\\mod_config.xml",
            "save00/player.xml", "Nolla_Games_Noita/save00/player.xml",
            "save_shared/config.xml", "Nolla_Games_Noita/save_shared/config.xml",
            "Nolla_Games_Noita/save01/player.xml", "Nolla_Games_Noita/save02/player.xml",
            "Nolla_Games_Noita/save03/player.xml",
        };
        for (size_t i = 0; i < sizeof CANDIDATES / sizeof *CANDIDATES; i++) names[nnames++] = CANDIDATES[i];
        printf("steam-sync: no names given — probing canonical Noita save names\n");
    }
    int found = 0;
    for (int i = 0; i < nnames; i++) {
        const char *name = names[i];
        bool exists = S.file_exists(S.rs, name);
        int32_t size = exists ? S.file_size(S.rs, name) : -1;
        uint32_t ts = exists ? S.timestamp(S.rs, name) : 0;
        char when[32];
        if (ts) {
            time_t t = (time_t)ts;
            strftime(when, sizeof when, "%Y-%m-%d %H:%M", gmtime(&t));
        } else {
            snprintf(when, sizeof when, "-");
        }
        printf("  %-58s exists=%d size=%d ts=%s\n", name, (int)exists, size, when);
        // The definitive retrievability test: read bytes even when FileExists says no — the
        // AutoCloud namespace may gate existence queries but still serve (or not serve) reads.
        if (peek) {
            char buf[4097];
            int32_t got = S.file_read(S.rs, name, buf, peek);
            if (got > 0) {
                printf("    peek(%d): ", got);
                for (int32_t j = 0; j < got; j++) putchar((unsigned char)buf[j] >= 32 && (unsigned char)buf[j] < 127 ? buf[j] : '.');
                putchar('\n');
            } else if (got < 0 || !exists) {
                printf("    peek: FileRead returned %d (content not retrievable)\n", got);
            }
        }
        if (exists) found++;
    }
    printf("steam-sync: probe: %d of %d name(s) exist in the cloud\n", found, nnames);
    return 0;
}

static int cmd_prune(bool yes) {
    // Refuse to prune against a missing or empty save dir: on a fresh machine that is exactly
    // when every cloud file would look "stale", and pruning would delete the only copies.
    if (access(SAVE, F_OK)) {
        fprintf(stderr, "steam-sync: save directory %s does not exist — refusing to prune\n", SAVE);
        return 1;
    }
    Entries local = {0};
    walk(SAVE, &local);
    if (!local.n) {
        fprintf(stderr, "steam-sync: %s holds no files — refusing to prune (launch the game once first)\n", SAVE);
        return 1;
    }
    MList cloudm = {0};
    if (manifest_read_remote(&cloudm)) {
        printf("steam-sync: prune: no %s manifest in the cloud — nothing known to prune\n", MANIFEST_REMOTE);
        free(cloudm.v), free(local.v);
        return 0;
    }
    size_t stale = 0;
    for (size_t i = 0; i < cloudm.n; i++) {
        char rname[1600], dest[PATH_MAX];
        if (encode_remote(cloudm.v[i].rel, rname, sizeof rname)) continue;
        if (!S.file_exists(S.rs, rname)) continue;  // gone from the cloud already: just drop it
        snprintf(dest, sizeof dest, "%s/%s", SAVE, cloudm.v[i].rel);
        if (access(dest, F_OK)) stale++;
    }
    if (!stale) {
        printf("steam-sync: prune: nothing to delete — every manifest file has a local save\n");
    } else if (!yes) {
        printf("steam-sync: %zu cloud file(s) have no local save — re-run with --yes to delete them\n", stale);
    } else {
        MList kept = {0};
        size_t deleted = 0;
        for (size_t i = 0; i < cloudm.n; i++) {
            MEntry *e = &cloudm.v[i];
            char dest[PATH_MAX], rname[1600];
            if (encode_remote(e->rel, rname, sizeof rname)) continue;
            if (!S.file_exists(S.rs, rname)) continue;  // gone from the cloud: drop the entry
            snprintf(dest, sizeof dest, "%s/%s", SAVE, e->rel);
            if (!access(dest, F_OK)) { mlist_add(&kept, e->rel, e->size, e->ts); continue; }
            if (!S.file_delete(S.rs, rname)) {
                fprintf(stderr, "steam-sync: could not delete %s — keeping it\n", e->rel);
                mlist_add(&kept, e->rel, e->size, e->ts);
                continue;
            }
            printf("  deleted %s\n", e->rel);
            deleted++;
        }
        if (manifest_publish(&kept))
            fprintf(stderr, "steam-sync: warning: could not publish the %s manifest\n", MANIFEST_REMOTE);
        printf("steam-sync: prune done — %zu deleted, %zu kept\n", deleted, kept.n);
        free(kept.v);
    }
    free(cloudm.v), free(local.v);
    return 0;
}

// P1.5 — the shipped achievements proof (was a scratch probe against the
// vendored dylib). The probe quirks this keeps:
//   - RequestCurrentStats has no top-level export in this dylib (the export
//     list jumps over it); it is vtable slot 0 of ISteamUserStats
//     (runtime/steam_gen.h, generated from the SDK headers) and runtime/steam.c
//     calls it the same way, through the interface's vtable. Best-effort here:
//     the enumeration below reads the client's cached stats either way (the
//     probe proved that on a warm client), so a false return is not an error.
//   - GetAchievementName returns the name through its return value (the probe's
//     caller-buffer arguments are ignored by the API); NULL or empty ends it.
//   - The enumeration caps at ACH_CAP; the summary says so when the cap bites.
#define ACH_CAP 300

static int cmd_achievements(void) {
    if (!S.stats_v013 || !S.get_name || !S.get_ach) {
        printf("steam-sync: achievements: this libsteam_api.dylib exports no userstats surface (SteamAPI_SteamUserStats_v013 / GetAchievementName / GetAchievement)\n");
        return 3;
    }
    void *stats = S.stats_v013();
    if (!stats) {
        printf("steam-sync: achievements: SteamUserStats interface is null\n");
        return 3;
    }
    void **vtable = *(void ***)stats;  // the object's vptr — the access runtime/steam.c's NATIVE macro uses
    bool (*req)(void *) = (bool (*)(void *))vtable[0];  // slot 0 = RequestCurrentStats
    if (req) req(stats);
    int total = S.num_achievements ? S.num_achievements(stats) : -1;
    if (total > 0) printf("steam-sync: achievements: %d defined for app " NOITA_APP_ID "\n", total);
    int shown = 0, achieved = 0, capped = 0;
    for (int i = 0; total < 0 || i < total; i++) {
        if (shown >= ACH_CAP) { capped = 1; break; }
        const char *nm = S.get_name(stats, i);
        if (!nm || !nm[0]) break;
        bool a = false;
        S.get_ach(stats, nm, &a);
        printf("  %-48s %s\n", nm, a ? "achieved" : "not achieved");
        if (a) achieved++;
        shown++;
    }
    if (total <= 0) total = shown;  // no GetNumAchievements export: the enumeration is the count
    if (capped)
        printf("steam-sync: achievements: showing %d of %d (cap %d hit — the list may be longer); %d achieved\n", shown, total, ACH_CAP, achieved);
    else
        printf("steam-sync: achievements: %d of %d achieved\n", achieved, total);
    return 0;
}

static void usage(void) {
    fprintf(stderr,
            "usage: steam-sync <test|sync|pull|list|probe [names...]|prune [--yes]|achievements>\n"
            "  sync: pull-first merge of the save dir and the cloud (downloads run before uploads)\n"
            "  probe: read-only point probes of cloud names (--peek N reads first N bytes)\n"
            "  achievements: the game's achievements + achieved states (read-only)\n"
            "  Env: NOITAFORGE_SAVE (save dir), NOITAFORGE_STEAM (libsteam_api.dylib dir)\n");
    exit(2);
}

int main(int argc, char **argv) {
    const char *cmd = argc > 1 ? argv[1] : NULL;
    if (!cmd) usage();
    bool yes = false;
    if (!strcmp(cmd, "prune")) {  // only prune takes flags; probe parses its own (names, --peek)
        for (int i = 2; i < argc; i++) {
            if (!strcmp(argv[i], "--yes")) yes = true;
            else usage();
        }
    }
    DEBUG = getenv("STEAM_SYNC_DEBUG") && getenv("STEAM_SYNC_DEBUG")[0] && getenv("STEAM_SYNC_DEBUG")[0] != '0';
    const char *save = getenv("NOITAFORGE_SAVE");
    if (!save || !*save) { fprintf(stderr, "steam-sync: NOITAFORGE_SAVE is not set (run via tools/steam-sync.sh)\n"); return 2; }
    SAVE = save;
    const char *err = steam_init();
    if (err) { fprintf(stderr, "steam-sync: %s\n", err); return 3; }
    int rc = 2;
    if (!strcmp(cmd, "test")) rc = cmd_test();
    else if (!strcmp(cmd, "sync")) rc = cmd_sync();
    else if (!strcmp(cmd, "pull")) rc = cmd_pull();
    else if (!strcmp(cmd, "list")) rc = cmd_list();
    else if (!strcmp(cmd, "probe")) rc = cmd_probe(argc - 2, argv + 2);
    else if (!strcmp(cmd, "prune")) rc = cmd_prune(yes);
    else if (!strcmp(cmd, "achievements")) rc = cmd_achievements();
    else usage();
    steam_done();
    return rc;
}