// benchrun: store perfbench runs as structured records and diff them.
//
//   benchrun record <perfbench.txt|-> [--scene S] [--label L] [--version V]
//                   [--binary PATH] [--meta k=v ...]
//   benchrun list [--limit N]
//   benchrun show <id|path|baseline>
//   benchrun diff <A> <B> [--threshold PCT] [--strict]
//   benchrun baseline <id|path>
//
// Records land in the store directory ($NOITAFORGE_BENCH_DIR, else
// ~/Library/Application Support/noitaforge/bench-runs/) and nowhere in the
// repo tree. See docs/BENCH-RUNNER.md. The scene runner itself
// (tools/perfbench.sh) is unchanged; this tool ingests its output.

#include <dirent.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "bench_store.h"

static int usage(void) {
    fprintf(stderr,
            "usage:\n"
            "  benchrun record <perfbench.txt|-> [--scene S] [--label L] [--version V]\n"
            "                    [--binary PATH] [--meta k=v ...]\n"
            "  benchrun list [--limit N]\n"
            "  benchrun show <id|path|baseline>\n"
            "  benchrun diff <A> <B> [--threshold PCT] [--strict]\n"
            "  benchrun baseline <id|path>\n");
    return 2;
}

static int get_store_dir(char *out, size_t n) {
    if (bench_store_dir(out, n)) {
        fprintf(stderr, "benchrun: cannot resolve the store directory (HOME unset and "
                        "NOITAFORGE_BENCH_DIR unset)\n");
        return -1;
    }
    return 0;
}

// Resolve an id, a path, or the word "baseline" to a record file path.
static int resolve_ref(const char *dir, const char *ref, char *out, size_t n) {
    if (!strcmp(ref, "baseline")) {
        char bf[4400];
        snprintf(bf, sizeof bf, "%s/baseline", dir);
        FILE *f = fopen(bf, "r");
        if (!f) { fprintf(stderr, "benchrun: no baseline recorded in %s\n", dir); return -1; }
        char id[64];
        int ok = fscanf(f, "%63s", id) == 1;
        fclose(f);
        if (!ok) { fprintf(stderr, "benchrun: %s is empty\n", bf); return -1; }
        return snprintf(out, n, "%s/%s.txt", dir, id) >= (int)n ? -1 : 0;
    }
    if (strchr(ref, '/')) return snprintf(out, n, "%s", ref) >= (int)n ? -1 : 0;
    return snprintf(out, n, "%s/%s.txt", dir, ref) >= (int)n ? -1 : 0;
}

static int load_ref(const char *dir, const char *ref, BenchRun *r, char *path, size_t n) {
    if (resolve_ref(dir, ref, path, n)) return -1;
    if (bench_run_read(path, r)) {
        fprintf(stderr, "benchrun: %s: missing or corrupt record\n", path);
        return -1;
    }
    return 0;
}

static void fmt_metric(const BenchRun *r, int i, char *buf, size_t n) {
    double v = bench_metric_of(r, i);
    if (isnan(v)) snprintf(buf, n, "-");
    else snprintf(buf, n, "%.2f", v);
}

static int cmd_record(int argc, char **argv) {
    const char *input = NULL, *scene = NULL, *label = NULL, *version = NULL, *binary = NULL;
    char metas[BENCH_MAX_META][160];
    int nmeta = 0;
    for (int i = 0; i < argc; i++) {
        if (!strcmp(argv[i], "--scene") && i + 1 < argc) scene = argv[++i];
        else if (!strcmp(argv[i], "--label") && i + 1 < argc) label = argv[++i];
        else if (!strcmp(argv[i], "--version") && i + 1 < argc) version = argv[++i];
        else if (!strcmp(argv[i], "--binary") && i + 1 < argc) binary = argv[++i];
        else if (!strcmp(argv[i], "--meta") && i + 1 < argc) {
            if (!strchr(argv[i + 1], '=')) {
                fprintf(stderr, "benchrun: --meta needs k=v, got %s\n", argv[i + 1]);
                return 2;
            }
            if (nmeta < BENCH_MAX_META) snprintf(metas[nmeta++], sizeof metas[0], "%s", argv[i + 1]);
            i++;
        } else if (!input && (argv[i][0] != '-' || !strcmp(argv[i], "-"))) input = argv[i];
        else return usage();
    }
    if (!input) return usage();

    char dir[4400];
    if (get_store_dir(dir, sizeof dir)) return 1;
    char cwd[4096];
    if (!getcwd(cwd, sizeof cwd)) { perror("getcwd"); return 1; }
    if (bench_dir_inside(dir, cwd) && !getenv("NOITAFORGE_BENCH_ALLOW_REPO")) {
        fprintf(stderr, "benchrun: refusing to store records inside the repo tree (%s)\n"
                        "benchrun: set NOITAFORGE_BENCH_DIR outside the tree, or "
                        "NOITAFORGE_BENCH_ALLOW_REPO=1 to override\n",
                dir);
        return 1;
    }

    FILE *f = !strcmp(input, "-") ? stdin : fopen(input, "r");
    if (!f) { perror(input); return 1; }
    BenchRun r;
    int prc = bench_parse_perfbench(f, &r);
    if (f != stdin) fclose(f);
    if (prc) {
        fprintf(stderr, "benchrun: %s: no perfbench metrics found\n", input);
        return 1;
    }
    bench_stamp_time(&r, (int64_t)time(NULL));
    bench_stamp_machine(&r);
    if (scene) snprintf(r.scene, sizeof r.scene, "%s", scene);
    if (label) snprintf(r.label, sizeof r.label, "%s", label);
    if (binary) snprintf(r.binary, sizeof r.binary, "%s", binary);
    const char *v = version && *version ? version : getenv("NOITAFORGE_VERSION");
    snprintf(r.version, sizeof r.version, "%s", v && *v ? v : "unknown");
    snprintf(r.source, sizeof r.source, "%s", input);
    for (int i = 0; i < nmeta; i++) snprintf(r.meta[r.nmeta++], sizeof r.meta[0], "%s", metas[i]);
    if (bench_run_write(&r, dir)) {
        fprintf(stderr, "benchrun: cannot write the record in %s\n", dir);
        return 1;
    }
    char ab[64], aw[64], ac[64];
    fmt_metric(&r, 0, ab, sizeof ab), fmt_metric(&r, 5, aw, sizeof aw), fmt_metric(&r, 7, ac, sizeof ac);
    printf("recorded %s/%s.txt\n  id %s  %s  scene %s  version %s  status %s  fps %s  work_ms %s  cpu_ms %s\n",
           dir, r.id, r.id, r.date, r.scene[0] ? r.scene : "?", r.version, r.status, ab, aw, ac);
    return 0;
}

static int cmp_str_desc(const void *a, const void *b) { return strcmp((const char *)b, (const char *)a); }

static int cmd_list(int argc, char **argv) {
    int limit = 20;
    for (int i = 0; i < argc; i++) {
        if (!strcmp(argv[i], "--limit") && i + 1 < argc) limit = atoi(argv[++i]);
        else return usage();
    }
    char dir[4400];
    if (get_store_dir(dir, sizeof dir)) return 1;
    DIR *d = opendir(dir);
    if (!d) {
        printf("no records yet (%s does not exist)\n", dir);
        return 0;
    }
    enum { MAXE = 4096 };
    static char names[MAXE][64];
    int n = 0;
    for (struct dirent *e; (e = readdir(d)) && n < MAXE;) {
        size_t len = strlen(e->d_name);
        if (len > 4 && !strcmp(e->d_name + len - 4, ".txt")) snprintf(names[n++], sizeof names[0], "%s", e->d_name);
    }
    closedir(d);
    qsort(names, n, sizeof names[0], cmp_str_desc);  // ids start with the UTC stamp: newest first
    int shown = 0, corrupt = 0;
    printf("%-28s %-12s %-10s %-24s %8s %9s %9s  %s\n", "id", "date", "scene", "version", "fps", "work_ms", "cpu_ms",
           "status");
    for (int i = 0; i < n && shown < limit; i++) {
        char path[4400];
        snprintf(path, sizeof path, "%s/%s", dir, names[i]);
        BenchRun r;
        if (bench_run_read(path, &r)) { corrupt++; continue; }
        char ab[64], aw[64], ac[64];
        fmt_metric(&r, 0, ab, sizeof ab), fmt_metric(&r, 5, aw, sizeof aw), fmt_metric(&r, 7, ac, sizeof ac);
        printf("%-28s %-12s %-10s %-24.24s %8s %9s %9s  %s\n", r.id, r.date, r.scene[0] ? r.scene : "?",
               r.version, ab, aw, ac, r.status);
        shown++;
    }
    if (corrupt) fprintf(stderr, "benchrun: skipped %d corrupt/missing record(s) in %s\n", corrupt, dir);
    if (!shown) printf("no readable records in %s\n", dir);
    return 0;
}

static int cmd_show(int argc, char **argv) {
    if (argc != 1) return usage();
    char dir[4400], path[4400];
    if (get_store_dir(dir, sizeof dir)) return 1;
    BenchRun r;
    if (load_ref(dir, argv[0], &r, path, sizeof path)) return 1;
    printf("path        %s\n", path);
    printf("id          %s\n", r.id);
    printf("date        %s\n", r.date);
    printf("version     %s\n", r.version);
    printf("scene       %s\n", r.scene);
    printf("label       %s\n", r.label);
    printf("binary      %s\n", r.binary);
    printf("machine     %s\n", r.machine);
    printf("machine_id  %s\n", r.machine_id);
    printf("status      %s\n", r.status);
    printf("source      %s\n", r.source);
    if (r.frames >= 0) printf("frames      %ld\n", r.frames);
    for (int i = 0; i < BENCH_NMETRICS; i++) {
        char buf[64];
        fmt_metric(&r, i, buf, sizeof buf);
        if (strcmp(buf, "-")) printf("%-12s%s\n", BENCH_METRICS[i], buf);
    }
    for (int i = 0; i < r.nmeta; i++) printf("meta.%s\n", r.meta[i]);
    return 0;
}

static int cmd_diff(int argc, char **argv) {
    const char *refs[2] = {NULL, NULL};
    int nref = 0, strict = 0;
    double threshold = 2.0;
    for (int i = 0; i < argc; i++) {
        if (!strcmp(argv[i], "--strict")) strict = 1;
        else if (!strcmp(argv[i], "--threshold") && i + 1 < argc) threshold = atof(argv[++i]);
        else if (argv[i][0] != '-' && nref < 2) refs[nref++] = argv[i];
        else return usage();
    }
    if (nref != 2) return usage();
    char dir[4400], pa[4400], pb[4400];
    if (get_store_dir(dir, sizeof dir)) return 1;
    BenchRun a, b;
    if (load_ref(dir, refs[0], &a, pa, sizeof pa) || load_ref(dir, refs[1], &b, pb, sizeof pb)) return 1;
    BenchDiff d;
    bench_diff(&a, &b, threshold, &d);
    printf("A %s (%s, %s, scene %s, machine %s)\n", a.id, a.date, a.version, a.scene, a.machine_id);
    printf("B %s (%s, %s, scene %s, machine %s)\n", b.id, b.date, b.version, b.scene, b.machine_id);
    if (d.scene_mismatch) printf("warning: scenes differ (%s vs %s); the diff crosses scenes\n", a.scene, b.scene);
    if (d.machine_mismatch) printf("warning: machines differ (%s vs %s); treat the deltas with care\n",
                                   a.machine_id, b.machine_id);
    printf("%-16s %10s %10s %9s  %s\n", "metric", "A", "B", "delta", "verdict");
    int reg = 0, imp = 0, same = 0;
    for (int i = 0; i < BENCH_NMETRICS; i++) {
        char ba[64], bb[64], dp[32];
        fmt_metric(&a, i, ba, sizeof ba), fmt_metric(&b, i, bb, sizeof bb);
        const char *verdict = d.verdict[i] == BV_REGRESSION ? "REGRESSION"
                              : d.verdict[i] == BV_IMPROVEMENT ? "improvement"
                                                                : "same";
        if (d.verdict[i] == BV_REGRESSION) reg++;
        else if (d.verdict[i] == BV_IMPROVEMENT) imp++;
        else same++;
        if (isnan(d.pct[i])) snprintf(dp, sizeof dp, "n/a");
        else snprintf(dp, sizeof dp, "%+.1f%%", d.pct[i]);
        printf("%-16s %10s %10s %9s  %s\n", BENCH_METRICS[i], ba, bb, dp, verdict);
    }
    printf("%d regression(s), %d improvement(s), %d same (threshold %.1f%%; single runs are noisy, "
           "prefer medians over repeats)\n",
           reg, imp, same, threshold);
    return strict && d.any_regression ? 1 : 0;
}

static int cmd_baseline(int argc, char **argv) {
    if (argc != 1) return usage();
    char dir[4400], path[4400];
    if (get_store_dir(dir, sizeof dir)) return 1;
    BenchRun r;
    if (load_ref(dir, argv[0], &r, path, sizeof path)) return 1;
    char bf[4400];
    snprintf(bf, sizeof bf, "%s/baseline", dir);
    FILE *f = fopen(bf, "w");
    if (!f) { perror(bf); return 1; }
    fprintf(f, "%s\n", r.id);
    fclose(f);
    printf("baseline = %s\n", r.id);
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 2) return usage();
    const char *verb = argv[1];
    if (!strcmp(verb, "record")) return cmd_record(argc - 2, argv + 2);
    if (!strcmp(verb, "list")) return cmd_list(argc - 2, argv + 2);
    if (!strcmp(verb, "show")) return cmd_show(argc - 2, argv + 2);
    if (!strcmp(verb, "diff")) return cmd_diff(argc - 2, argv + 2);
    if (!strcmp(verb, "baseline")) return cmd_baseline(argc - 2, argv + 2);
    return usage();
}
