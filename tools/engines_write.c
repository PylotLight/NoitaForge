/* engines_write.c - single-writer helper for the NoitaForge settings
 * file (Pass 56 B3). Called by the in-game Mod Settings surface via
 * the noitaforge_request_engine Lua binding; never by Lua directly.
 *
 * usage: engines_write <audio|graphics> <native|fmod|gl|metal|default> [settings_path]
 *        key=audio    value=native|fmod|default(remove)
 *        key=graphics value=gl|metal|default(remove)
 * This helper is the ONE locked read-modify-write path for the two
 * backend keys (PR review MEDIUM 1): Setup and the in-game surface
 * both exec it, so the flock on <settings>.lock serializes them and
 * neither rewrites the other's key from a stale snapshot. Unrelated
 * lines preserved verbatim, only the one allowlisted key is
 * replaced/removed (last-valid-wins on re-read), atomic replace via
 * exclusive tmp+rename in the same directory. Only ENOENT means an
 * empty file; any other read error aborts before replacing.
 * Settings path defaults to
 * $HOME/Library/Application Support/noitaforge/settings.
 * Exit: 0 ok (prints "OK key=value"), 2 usage/validation, 3 io. */
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

static const char *key_name(const char *key) {
    return !strcmp(key, "audio") ? "NOITAFORGE_AUDIO" : !strcmp(key, "graphics") ? "NOITAFORGE_GL" : NULL;
}

int main(int argc, char **argv) {
    if (argc < 3 || argc > 4) {
        fprintf(stderr, "usage: engines_write <audio|graphics> <value> [settings_path]\n");
        return 2;
    }
    const char *key = argv[1];
    const char *value = argv[2];
    const char *ename = key_name(key);
    if (!ename) { fprintf(stderr, "ERR bad key %s\n", key); return 2; }
    int is_audio = !strcmp(key, "audio");
    int valid = !strcmp(value, "default") ||
        (is_audio && (!strcmp(value, "native") || !strcmp(value, "fmod") || !strcmp(value, "lifted-fmod"))) ||  // cont81
        (!is_audio && (!strcmp(value, "gl") || !strcmp(value, "metal")));
    if (!valid) { fprintf(stderr, "ERR bad value %s for %s\n", value, key); return 2; }
    int remove_key = !strcmp(value, "default");

    static char pathbuf[4096];
    const char *path = argv[3];
    if (!path) {
        const char *home = getenv("HOME");
        if (!home || !*home) { fprintf(stderr, "ERR no HOME\n"); return 3; }
        if (snprintf(pathbuf, sizeof pathbuf, "%s/Library/Application Support/noitaforge/settings", home) >= (int)sizeof pathbuf) {
            fprintf(stderr, "ERR settings path truncated\n"); return 3;
        }
        path = pathbuf;
    }
    if (strlen(path) >= 4000) { fprintf(stderr, "ERR settings path truncated\n"); return 3; }
    /* ensure parent dir exists before the lock file (fresh profiles
     * have no noitaforge dir yet); mkdir -p walk, no shell */
    {
        char dbuf[4096];
        snprintf(dbuf, sizeof dbuf, "%s", path);
        char *slash = strrchr(dbuf, '/');
        if (slash) {
            *slash = 0;
            for (char *q = dbuf + 1; *q; q++) {
                if (*q == '/') {
                    *q = 0;
                    mkdir(dbuf, 0755);
                    *q = '/';
                }
            }
            if (*dbuf) mkdir(dbuf, 0755);
        }
    }
    /* serialize with Setup/other writers via lock file */
    char lockpath[4100];
    if (snprintf(lockpath, sizeof lockpath, "%s.lock", path) >= (int)sizeof lockpath) {
        fprintf(stderr, "ERR lock path truncated\n"); return 3;
    }
    int lfd = open(lockpath, O_CREAT | O_RDWR, 0644);
    if (lfd < 0) { fprintf(stderr, "ERR lock open: %s\n", strerror(errno)); return 3; }
    if (flock(lfd, LOCK_EX) != 0) { fprintf(stderr, "ERR lock: %s\n", strerror(errno)); return 3; }

    /* Read current lines holding the lock. Only ENOENT means empty:
     * any other open/read error aborts before the original is touched
     * (PR review MEDIUM 1). */
    char **lines = NULL;
    size_t nlines = 0, cap = 0;
    FILE *f = fopen(path, "r");
    if (!f && errno != ENOENT) {
        fprintf(stderr, "ERR settings open: %s\n", strerror(errno));
        return 3;
    }
    if (f) {
        char *line = NULL;
        size_t lc = 0;
        ssize_t n;
        while ((n = getline(&line, &lc, f)) >= 0) {
            while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r')) line[--n] = 0;
            if (nlines == cap) {
                cap = cap ? cap * 2 : 16;
                char **nl = realloc(lines, cap * sizeof *lines);
                if (!nl) { fprintf(stderr, "ERR out of memory\n"); free(line); fclose(f); return 3; }
                lines = nl;
            }
            lines[nlines] = strdup(line);
            if (!lines[nlines]) { fprintf(stderr, "ERR out of memory\n"); free(line); fclose(f); return 3; }
            nlines++;
        }
        int read_err = ferror(f);
        free(line);
        fclose(f);
        if (read_err) { fprintf(stderr, "ERR settings read failed\n"); return 3; }
    }
    /* filter out existing allowlisted key lines (exact key match before '=') */
    char **out = NULL;
    size_t nout = 0, ocap = 0;
    size_t klen = strlen(ename);
    for (size_t i = 0; i < nlines; i++) {
        char *ln = lines[i];
        /* trim leading spaces for the key comparison, mirroring NFSettings;
         * stay inside the line: short lines must not read past the NUL */
        char *p = ln;
        while (*p == ' ' || *p == '\t') p++;
        size_t plen = strlen(p);
        if (plen >= klen && !strncmp(p, ename, klen)) {
            size_t q = klen;
            while (q < plen && (p[q] == ' ' || p[q] == '\t')) q++;
            if (q < plen && p[q] == '=') continue; /* replaced/removed below */
        }
        if (nout == ocap) {
            ocap = ocap ? ocap * 2 : 16;
            char **no = realloc(out, ocap * sizeof *out);
            if (!no) { fprintf(stderr, "ERR out of memory\n"); return 3; }
            out = no;
        }
        out[nout++] = ln;
    }
    free(lines);
    if (!remove_key) {
        char buf[128];
        snprintf(buf, sizeof buf, "%s=%s", ename, value);
        if (nout == ocap) {
            ocap = ocap ? ocap * 2 : 16;
            char **no = realloc(out, ocap * sizeof *out);
            if (!no) { fprintf(stderr, "ERR out of memory\n"); return 3; }
            out = no;
        }
        out[nout] = strdup(buf);
        if (!out[nout]) { fprintf(stderr, "ERR out of memory\n"); return 3; }
        nout++;
    }
    /* exclusive temp in the same directory (never clobber another writer's) */
    char tmppath[4200];
    FILE *tf = NULL;
    for (int attempt = 0; attempt < 100 && !tf; attempt++) {
        if (snprintf(tmppath, sizeof tmppath, "%s.tmp.%ld.%d", path, (long)getpid(), attempt) >= (int)sizeof tmppath) {
            fprintf(stderr, "ERR tmp path truncated\n"); return 3;
        }
        int tfd = open(tmppath, O_WRONLY | O_CREAT | O_EXCL, 0644);
        if (tfd >= 0) tf = fdopen(tfd, "w");
        else if (errno != EEXIST) break;
    }
    if (!tf) { fprintf(stderr, "ERR tmp open: %s\n", strerror(errno)); return 3; }
    for (size_t i = 0; i < nout; i++) fprintf(tf, "%s\n", out[i]);
    if (fflush(tf) != 0 || fsync(fileno(tf)) != 0) { fprintf(stderr, "ERR tmp write: %s\n", strerror(errno)); fclose(tf); unlink(tmppath); return 3; }
    if (fclose(tf) != 0) { fprintf(stderr, "ERR tmp write: %s\n", strerror(errno)); unlink(tmppath); return 3; }
    if (rename(tmppath, path) != 0) { fprintf(stderr, "ERR rename: %s\n", strerror(errno)); unlink(tmppath); return 3; }
    for (size_t i = 0; i < nout; i++) free(out[i]);
    free(out);
    flock(lfd, LOCK_UN);
    close(lfd);
    printf("OK %s=%s\n", ename, remove_key ? "(removed)" : value);
    return 0;
}
