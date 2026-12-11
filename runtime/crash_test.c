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
    rmdir(DIR_PATH);
    printf("crashtest: %s (%d failed)\n", fails ? "FAIL" : "ok", fails);
    return fails != 0;
}
