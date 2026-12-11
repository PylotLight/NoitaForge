// tsangate: build and run the runtime test suites under AddressSanitizer and
// ThreadSanitizer, print a pass/fail matrix, exit nonzero on any finding.
//
//   build/tsangate [--suite heap|env|crash|host] [--san asan|tsan|all]
//
// Run from the repo root. Builds and logs land in build/tsangate-runs/ (gitignored).
// envtest needs build/engine (for runtime-list), build/gen_all/gl_gen.c,
// build/noita/image.bin and the game's msvcp120.dll ($NOITAFORGE_GAME_DIR or
// the default install); missing inputs SKIP envtest with the reason printed,
// never a false pass. TSan runs set NOITAFORGE_GUEST_BASE (see cpu.h);
// ASan runs unset it. Intended later wiring in tools/check.sh is one step:
// `build/tsangate` between the host tests and the launcher step (not wired
// this round). Standalone build:
//   clang -O2 -I runtime runtime/tsangate.c -o build/tsangate

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

enum { SUITE_HEAP, SUITE_ENV, SUITE_CRASH, SUITE_HOST, NSUITES };
enum { SAN_ASAN, SAN_TSAN, NSANS };
enum { R_PASS, R_FAIL, R_SKIP };

static const char *SUITE_NAMES[NSUITES] = {"heap", "env", "crash", "host"};
static const char *SAN_NAMES[NSANS] = {"asan", "tsan"};

static int only_suite = -1, only_san = -1;  // -1 = all
static int results[NSUITES][NSANS];
static char skip_reason[NSUITES][160];

static int file_exists(const char *p) { struct stat st; return stat(p, &st) == 0; }

static int run_cmd(const char *cmd) {
    int rc = system(cmd);
    if (rc == -1) return 1;
    if (WIFEXITED(rc)) return WEXITSTATUS(rc);
    return 128;
}

static int log_has_sanitizer_report(const char *path, const char *san) {
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    const char *mark = !strcmp(san, "asan") ? "AddressSanitizer" : "ThreadSanitizer";
    char buf[8192];
    size_t n;
    int found = 0;
    // Reports are multi-line; scan a sliding window over the whole log.
    char tail[64] = "";
    size_t tlen = 0;
    while ((n = fread(buf, 1, sizeof buf - 64, f)) > 0) {
        memcpy(tail + tlen, buf, n), tlen += n, tail[tlen] = 0;
        if (strstr(tail, mark)) { found = 1; break; }
        if (tlen > 32) { memmove(tail, tail + tlen - 32, 32); tlen = 32; tail[tlen] = 0; }
    }
    fclose(f);
    return found;
}

// HLE source list for envtest from `./build/engine runtime-list`, as
// "runtime/<file>.c ..." (main.c excluded, mirroring tools/check.sh).
static int hle_list(char *out, size_t n) {
    FILE *p = popen("./build/engine runtime-list 2>/dev/null", "r");
    if (!p) return -1;
    size_t used = 0;
    char line[256];
    while (fgets(line, sizeof line, p)) {
        line[strcspn(line, "\r\n")] = 0;
        if (!*line || !strcmp(line, "main.c")) continue;
        int w = snprintf(out + used, n - used, "runtime/%s ", line);
        if (w < 0 || (size_t)w >= n - used) { pclose(p); return -1; }
        used += (size_t)w;
    }
    return pclose(p) == 0 && used ? 0 : -1;
}

static void game_dll(char *out, size_t n) {
    const char *g = getenv("NOITAFORGE_GAME_DIR");
    if (g && *g) snprintf(out, n, "%s/msvcp120.dll", g);
    else {
        const char *home = getenv("HOME");
        snprintf(out, n, "%s/Library/Application Support/noitaforge/game/msvcp120.dll", home ? home : "");
    }
}

static int suite_inputs(int suite) {
    if (suite != SUITE_ENV) return 1;
    if (!file_exists("build/engine")) { snprintf(skip_reason[suite], sizeof skip_reason[suite], "no build/engine (run tools/build_engine.sh)"); return 0; }
    if (!file_exists("build/gen_all/gl_gen.c")) { snprintf(skip_reason[suite], sizeof skip_reason[suite], "no build/gen_all/gl_gen.c (run ./build/engine build)"); return 0; }
    if (!file_exists("build/noita/image.bin")) { snprintf(skip_reason[suite], sizeof skip_reason[suite], "no build/noita/image.bin (run a difftest sample first)"); return 0; }
    char dll[1024];
    game_dll(dll, sizeof dll);
    if (!file_exists(dll)) { snprintf(skip_reason[suite], sizeof skip_reason[suite], "no game msvcp120.dll at %s", dll); return 0; }
    return 1;
}

static int run_suite(int suite, int san) {
    const char *sanname = SAN_NAMES[san];
    const char *sanflag = san == SAN_ASAN ? "-fsanitize=address" : "-fsanitize=thread";
    char bin[128], log[160], cmd[16384];
    snprintf(bin, sizeof bin, "build/tsangate-runs/%s-%s", SUITE_NAMES[suite], sanname);
    snprintf(log, sizeof log, "build/tsangate-runs/%s-%s.log", SUITE_NAMES[suite], sanname);
    const char *envpfx = san == SAN_TSAN ? "NOITAFORGE_GUEST_BASE=0x7000000000 " : "env -u NOITAFORGE_GUEST_BASE ";
    switch (suite) {
    case SUITE_HEAP:
        snprintf(cmd, sizeof cmd,
                 "clang -O1 -g -ffp-contract=off -fno-strict-aliasing -Wall -Wextra -Werror %s -pthread "
                 "-I runtime runtime/heap_test.c runtime/rt.c runtime/heap.c runtime/proc.c -o %s -lm",
                 sanflag, bin);
        break;
    case SUITE_CRASH:
        snprintf(cmd, sizeof cmd,
                 "clang -O1 -g -ffp-contract=off -fno-strict-aliasing -Wall -Wextra -Werror %s "
                 "-I runtime runtime/crash_test.c runtime/crash.c runtime/rt.c runtime/proc.c runtime/heap.c -o %s -lm",
                 sanflag, bin);
        break;
    case SUITE_HOST:
        snprintf(cmd, sizeof cmd,
                 "clang -O1 -g -ffp-contract=off -fno-strict-aliasing -Wall -Wextra -Werror %s "
                 "-I runtime runtime/host_test.c runtime/rt.c -o %s -lm",
                 sanflag, bin);
        break;
    default: {  // env
        static char hle[8192];
        if (hle_list(hle, sizeof hle)) {
            snprintf(skip_reason[suite], sizeof skip_reason[suite], "build/engine runtime-list failed");
            return R_SKIP;
        }
        char dll[1024];
        game_dll(dll, sizeof dll);
        snprintf(cmd, sizeof cmd,
                 "clang -O1 -g -ffp-contract=off -fno-strict-aliasing -Wall -Wextra -Werror %s "
                 "-I runtime runtime/env_test.c runtime/rt.c -framework OpenGL %s build/gen_all/gl_gen.c -o %s -lm",
                 sanflag, hle, bin);
        if (run_cmd(cmd)) { fprintf(stderr, "tsangate: build failed for env/%s (see above)\n", sanname); return R_FAIL; }
        snprintf(cmd, sizeof cmd, "%stimeout 900 %s build/noita/image.bin \"%s\" > %s 2>&1", envpfx, bin, dll, log);
        int rc = run_cmd(cmd);
        if (rc || log_has_sanitizer_report(log, sanname)) {
            fprintf(stderr, "tsangate: env/%s FAILED (rc=%d, log %s)\n", sanname, rc, log);
            return R_FAIL;
        }
        return R_PASS;
    }
    }
    if (run_cmd(cmd)) { fprintf(stderr, "tsangate: build failed for %s/%s (see above)\n", SUITE_NAMES[suite], sanname); return R_FAIL; }
    snprintf(cmd, sizeof cmd, "%stimeout 900 %s > %s 2>&1", envpfx, bin, log);
    int rc = run_cmd(cmd);
    if (rc || log_has_sanitizer_report(log, sanname)) {
        fprintf(stderr, "tsangate: %s/%s FAILED (rc=%d, log %s)\n", SUITE_NAMES[suite], sanname, rc, log);
        return R_FAIL;
    }
    return R_PASS;
}

static int usage(void) {
    fprintf(stderr, "usage: tsangate [--suite heap|env|crash|host] [--san asan|tsan|all]\n");
    return 2;
}

int main(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--suite") && i + 1 < argc) {
            const char *s = argv[++i];
            only_suite = -1;
            for (int k = 0; k < NSUITES; k++)
                if (!strcmp(s, SUITE_NAMES[k])) only_suite = k;
            if (only_suite < 0) return usage();
        } else if (!strcmp(argv[i], "--san") && i + 1 < argc) {
            const char *s = argv[++i];
            if (!strcmp(s, "asan")) only_san = SAN_ASAN;
            else if (!strcmp(s, "tsan")) only_san = SAN_TSAN;
            else if (!strcmp(s, "all")) only_san = -1;
            else return usage();
        } else return usage();
    }
    mkdir("build", 0755);
    mkdir("build/tsangate-runs", 0755);
    int fails = 0;
    for (int su = 0; su < NSUITES; su++) {
        if (only_suite >= 0 && su != only_suite) continue;
        if (!suite_inputs(su)) {
            for (int sa = 0; sa < NSANS; sa++) results[su][sa] = R_SKIP;
            printf("%-6s SKIP (%s)\n", SUITE_NAMES[su], skip_reason[su]);
            continue;
        }
        for (int sa = 0; sa < NSANS; sa++) {
            if (only_san >= 0 && sa != only_san) { results[su][sa] = R_SKIP; continue; }
            results[su][sa] = run_suite(su, sa);
            if (results[su][sa] == R_FAIL) fails++;
            printf("%-6s %-5s %s\n", SUITE_NAMES[su], SAN_NAMES[sa],
                   results[su][sa] == R_PASS ? "pass" : results[su][sa] == R_SKIP ? "skip" : "FAIL");
            fflush(stdout);
        }
    }
    printf("\n%-8s %-8s %-8s\n", "suite", "asan", "tsan");
    for (int su = 0; su < NSUITES; su++) {
        if (only_suite >= 0 && su != only_suite) continue;
        printf("%-8s %-8s %-8s\n", SUITE_NAMES[su],
               only_san == SAN_TSAN ? "-" : results[su][SAN_ASAN] == R_PASS ? "pass"
               : results[su][SAN_ASAN] == R_SKIP ? "skip" : "FAIL",
               only_san == SAN_ASAN ? "-" : results[su][SAN_TSAN] == R_PASS ? "pass"
               : results[su][SAN_TSAN] == R_SKIP ? "skip" : "FAIL");
    }
    printf("tsangate: %s (%d failure(s))\n", fails ? "FAIL" : "ok", fails);
    return fails ? 1 : 0;
}
