#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "crash.h"
#include "rt.h"

// crash.c's extern (msvcr120.c owns the real one; this test does not link it).
uint32_t crt_ue_filter;

// rt.c's tables (host_test.c provides real ones; rotation never calls guest code).
const FnEntry FN_TABLE[] = {{0, NULL}};
const int FN_COUNT = 0;

static int fails;
#define CHECK(name, got, want)                                                                  \
    do {                                                                                        \
        long long g_ = (long long)(got), w_ = (long long)(want);                                \
        printf("%-28s %s got %lld want %lld\n", name, g_ == w_ ? "ok  " : "FAIL", g_, w_);       \
        fails += g_ != w_;                                                                      \
    } while (0)

static char DIR_PATH[256];

static void mkfile(const char *name, int size, int64_t mtime) {
    char path[512];
    snprintf(path, sizeof path, "%s/%s", DIR_PATH, name);
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) { perror(path); exit(2); }
    if (ftruncate(fd, size)) { perror("ftruncate"); exit(2); }
    struct timespec ts[2] = {{mtime, 0}, {mtime, 0}};
    if (futimens(fd, ts)) { perror("futimens"); exit(2); }
    close(fd);
}

static int exists(const char *name) {
    char path[512];
    snprintf(path, sizeof path, "%s/%s", DIR_PATH, name);
    return access(path, F_OK) == 0;
}

static void clear_dir(void) {
    static const char *names[] = {"crash-1-100.txt", "crash-1-200.txt", "crash-1-300.txt",
                                  "crash-1-400.txt", "crash-1-500.txt", "crash-1-600.txt",
                                  "crash-2-100.txt", "keepme.txt", "crash-notes.md", "crash-9-999.txt"};
    for (size_t i = 0; i < sizeof names / sizeof *names; i++) {
        char path[512];
        snprintf(path, sizeof path, "%s/%s", DIR_PATH, names[i]);
        unlink(path);
    }
    char sub[512];
    snprintf(sub, sizeof sub, "%s/crash-9-999.txt", DIR_PATH);
    rmdir(sub);
}

// Adversarial rotation cases (added in the sanitizer round): hostile names,
// symlinks, unwritable dirs, and byte-cap exactness. Temp dir only.
static void adversarial(void) {
    char p1[512], p2[512], p3[512];
    // Long report names (past any small fixed buffer): two files differing only
    // after character 70, plus a third newer one. Keep-newest-1 must evict by
    // the real names, not by truncations of them.
    char ln1[128], ln2[128], ln3[128];
    memset(ln1, 'a', sizeof ln1), memset(ln2, 'a', sizeof ln2), memset(ln3, 'a', sizeof ln3);
    memcpy(ln1, "crash-", 6), memcpy(ln2, "crash-", 6), memcpy(ln3, "crash-", 6);
    ln1[90] = 0, ln2[90] = 0, ln3[90] = 0;
    memcpy(ln1 + 86, ".txt", 5), memcpy(ln2 + 86, ".txt", 5), memcpy(ln3 + 86, ".txt", 5);
    ln1[70] = '1', ln2[70] = '2', ln3[70] = '3';  // differ at 70, beyond a 64-byte buffer
    mkfile(ln1, 10, 100), mkfile(ln2, 10, 200), mkfile(ln3, 10, 300);
    crash_rotate_dir(DIR_PATH, 1, 1 << 20);
    CHECK("long names: newest kept", exists(ln3), 1);
    CHECK("long names: older evicted", !exists(ln1) && !exists(ln2), 1);

    // Borderline names: only crash-<pid>-<epoch>.txt shapes count as reports.
    mkfile("crash-.txt", 10, 100);
    mkfile("crash-1234567.txt", 10, 100);
    mkfile("acrash-1234567.txt", 10, 100);
    crash_rotate_dir(DIR_PATH, 0, 0);
    CHECK("borderline: short/prefixed survive", exists("crash-.txt") && exists("acrash-1234567.txt"), 1);
    CHECK("borderline: report shape evicted", !exists("crash-1234567.txt"), 1);

    // Unicode (UTF-8 bytes) in names: matched by byte shape, others survive.
    mkfile("crash-\xc3\xa9\xc3\xa9-123456789.txt", 10, 100);
    mkfile("caf\xc3\xa9.txt", 10, 100);
    crash_rotate_dir(DIR_PATH, 0, 0);
    CHECK("utf8 report evicted", !exists("crash-\xc3\xa9\xc3\xa9-123456789.txt"), 1);
    CHECK("utf8 non-report survives", exists("caf\xc3\xa9.txt"), 1);

    // Symlink to a victim file: rotation unlinks the link, never the target.
    snprintf(p1, sizeof p1, "%s/victim.txt", DIR_PATH);
    snprintf(p2, sizeof p2, "%s/crash-9-111.txt", DIR_PATH);
    mkfile("victim.txt", 10, 50);
    if (symlink("victim.txt", p2)) { perror("symlink"); exit(2); }
    crash_rotate_dir(DIR_PATH, 0, 0);
    CHECK("symlink to file unlinked, victim intact", !exists("crash-9-111.txt") && exists("victim.txt"), 1);

    // Symlink to a directory with a report-like name: neither link target nor
    // contents are touched, and rotation must not follow it.
    snprintf(p3, sizeof p3, "%s/crash-dirlink.txt", DIR_PATH);
    if (symlink(".", p3)) { perror("symlink"); exit(2); }
    crash_rotate_dir(DIR_PATH, 0, 0);
    struct stat st;
    CHECK("symlink to dir: target survives", stat(p3, &st) == 0, 1);
    unlink(p3);

    // Byte-cap exactness: total == cap keeps everything; one byte over evicts
    // exactly the oldest. Clear earlier sections' reports first so the byte
    // accounting below is exact.
    crash_rotate_dir(DIR_PATH, 0, 0);
    mkfile("crash-1-100.txt", 100, 100), mkfile("crash-1-200.txt", 100, 200), mkfile("crash-1-300.txt", 50, 300);
    crash_rotate_dir(DIR_PATH, 100, 250);
    CHECK("byte cap exact: all kept", exists("crash-1-100.txt") && exists("crash-1-200.txt") &&
                                          exists("crash-1-300.txt"),
          1);
    mkfile("crash-1-300.txt", 51, 300);
    crash_rotate_dir(DIR_PATH, 100, 250);
    CHECK("byte cap +1: oldest evicted only", !exists("crash-1-100.txt") && exists("crash-1-200.txt") &&
                                                  exists("crash-1-300.txt"),
          1);

    // Unwritable directory mid-rotation: unlink fails, rotation shrugs and
    // leaves the guest (and the test) alive with files in place.
    if (chmod(DIR_PATH, 0500)) { perror("chmod"); exit(2); }
    crash_rotate_dir(DIR_PATH, 0, 0);
    CHECK("unwritable dir: files remain, no crash", exists("crash-1-200.txt"), 1);
    if (chmod(DIR_PATH, 0700)) { perror("chmod"); exit(2); }

    // Clean up names clear_dir does not know (best effort; rmdir reports the rest).
    static const char *stragglers[] = {"crash-.txt", "acrash-1234567.txt", "caf\xc3\xa9.txt", "victim.txt",
                                       "crash-1-100.txt", "crash-1-200.txt", "crash-1-300.txt"};
    for (size_t i = 0; i < sizeof stragglers / sizeof *stragglers; i++) {
        char path[512];
        snprintf(path, sizeof path, "%s/%s", DIR_PATH, stragglers[i]);
        unlink(path);
    }
    snprintf(p1, sizeof p1, "%s/%s", DIR_PATH, ln3);
    unlink(p1);
}

int main(void) {
    rt_init();
    char tmpl[] = "/tmp/noitaforge-crashtest-XXXXXX";
    if (!mkdtemp(tmpl)) { perror("mkdtemp"); return 2; }
    snprintf(DIR_PATH, sizeof DIR_PATH, "%s", tmpl);

    // Count cap: keep the 3 newest of 6 reports; non-reports and a report-named
    // directory survive untouched.
    for (int i = 0; i < 6; i++) {
        char name[32];
        snprintf(name, sizeof name, "crash-1-%d.txt", (i + 1) * 100);
        mkfile(name, 100, (i + 1) * 100);
    }
    mkfile("keepme.txt", 100, 50);
    mkfile("crash-notes.md", 100, 60);
    char sub[512];
    snprintf(sub, sizeof sub, "%s/crash-9-999.txt", DIR_PATH);
    if (mkdir(sub, 0755)) { perror("mkdir"); return 2; }
    crash_rotate_dir(DIR_PATH, 3, 1 << 20);
    CHECK("count cap evicts oldest", !exists("crash-1-100.txt") + !exists("crash-1-200.txt") +
                                        !exists("crash-1-300.txt"),
          3);
    CHECK("count cap keeps newest", exists("crash-1-400.txt") + exists("crash-1-500.txt") +
                                       exists("crash-1-600.txt"),
          3);
    CHECK("other files survive", exists("keepme.txt") + exists("crash-notes.md"), 2);
    struct stat st;
    CHECK("report-named dir survives", stat(sub, &st) == 0 && S_ISDIR(st.st_mode), 1);

    // Byte cap: 3 x 100 bytes kept so far (600/500/400); cap 250 keeps the newest 2.
    crash_rotate_dir(DIR_PATH, 100, 250);
    CHECK("byte cap evicts oldest", !exists("crash-1-400.txt"), 1);
    CHECK("byte cap keeps under cap", exists("crash-1-500.txt") + exists("crash-1-600.txt"), 2);

    // mtime tie: strcmp on the name breaks it, so the lexical oldest goes first.
    clear_dir();
    mkfile("crash-1-100.txt", 10, 1000);
    mkfile("crash-2-100.txt", 10, 1000);
    crash_rotate_dir(DIR_PATH, 1, 1 << 20);
    CHECK("mtime tie keeps lexical newest", !exists("crash-1-100.txt") && exists("crash-2-100.txt"), 1);

    // Zero caps delete every report; a missing directory is a no-op.
    crash_rotate_dir(DIR_PATH, 0, 0);
    CHECK("zero caps clear reports", !exists("crash-2-100.txt"), 1);
    crash_rotate_dir("/tmp/noitaforge-crashtest-does-not-exist", 3, 100);
    CHECK("missing dir no-op", 1, 1);
    clear_dir();

    adversarial();

    clear_dir();
    rmdir(DIR_PATH);
    printf("crashtest: %s (%d failed)\n", fails ? "FAIL" : "ok", fails);
    return fails != 0;
}
