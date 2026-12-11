#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "bench_store.h"

// Offline unit tests for the bench-run store + diff logic (runtime/bench_store.c).
// Build: clang -I runtime runtime/benchrun_test.c runtime/bench_store.c -o build/benchrun_test -lm

static int fails;
#define CHECK(name, got, want)                                                                  \
    do {                                                                                        \
        long long g_ = (long long)(got), w_ = (long long)(want);                                \
        printf("%-40s %s got %lld want %lld\n", name, g_ == w_ ? "ok  " : "FAIL", g_, w_);       \
        fails += g_ != w_;                                                                      \
    } while (0)
#define CHECKD(name, got, want)                                                                 \
    do {                                                                                        \
        double g_ = (got), w_ = (want);                                                         \
        int ok_ = fabs(g_ - w_) < 1e-6;                                                         \
        printf("%-40s %s got %g want %g\n", name, ok_ ? "ok  " : "FAIL", g_, w_);                \
        fails += !ok_;                                                                          \
    } while (0)
#define CHECKS(name, got, want)                                                                 \
    do {                                                                                        \
        int ok_ = !strcmp((got), (want));                                                       \
        printf("%-40s %s got \"%s\" want \"%s\"\n", name, ok_ ? "ok  " : "FAIL", (got), (want)); \
        fails += !ok_;                                                                          \
    } while (0)

static const char *PERFBENCH_TXT =
    "PERFBENCH init file scene jungle\n"
    "PERFBENCH player 1.00,2.00 frame 10\n"
    "PERFBENCH frames 1799 seconds 30.012 fps 59.94\n"
    "PERFBENCH frame_ms median 16.70 p90 17.20 p99 18.90 max 42.10\n"
    "PERFBENCH fps_per_300_frames 60.1 59.8\n"
    "PERFBENCH work_ms median 12.340 p95 15.010 frames 1800\n"
    "PERFBENCH cpu_ms median 9.870 p95 12.200 frames 1800\n"
    "PERFBENCH swap_ms median 0.120 p95 0.450 frames 1800\n"
    "PERFBENCH done\n";

static const char *PERFBENCH_STDOUT =  // same run after perfbench.sh strips the prefix
    "init file scene jungle\n"
    "frames 100 seconds 2.000 fps 50.00\n"
    "work_ms median 20.000 p95 25.000 frames 100\n"
    "done\n";

static BenchRun parse_str(const char *text) {
    FILE *f = tmpfile();
    fputs(text, f);
    rewind(f);
    BenchRun r;
    bench_parse_perfbench(f, &r);  // struct is NAN-initialised even on the no-metrics path
    fclose(f);
    return r;
}

static void test_parse(void) {
    BenchRun r = parse_str(PERFBENCH_TXT);
    CHECKS("scene from init line", r.scene, "jungle");
    CHECKS("done -> complete", r.status, "complete");
    CHECK("frames count", r.frames, 1799);
    CHECKD("fps", r.fps, 59.94);
    CHECKD("frame_ms median", r.frame_ms_median, 16.70);
    CHECKD("frame_ms p90", r.frame_ms_p90, 17.20);
    CHECKD("frame_ms p99", r.frame_ms_p99, 18.90);
    CHECKD("frame_ms max", r.frame_ms_max, 42.10);
    CHECKD("work_ms median", r.work_ms_median, 12.34);
    CHECKD("work_ms p95", r.work_ms_p95, 15.01);
    CHECKD("cpu_ms median", r.cpu_ms_median, 9.87);
    CHECKD("swap_ms median", r.swap_ms_median, 0.12);

    BenchRun s = parse_str(PERFBENCH_STDOUT);
    CHECKD("stripped stdout: fps", s.fps, 50.0);
    CHECK("stripped stdout: absent cpu is NAN", isnan(s.cpu_ms_median) != 0, 1);

    BenchRun bad = parse_str("PERFBENCH init file scene flood\nPERFBENCH fail open spot\nPERFBENCH done\n");
    CHECKS("fail then done stays failed", bad.status, "failed");
    BenchRun inc = parse_str("PERFBENCH frames 10 seconds 1.0 fps 10.0\n");
    CHECKS("no terminator -> incomplete", inc.status, "incomplete");
    BenchRun none = parse_str("nothing metric here\n");
    CHECK("no metrics -> parse reports none", isnan(none.fps) != 0, 1);
}

static void test_stamps(void) {
    char buf[32];
    bench_format_date(0, buf, sizeof buf);
    CHECKS("epoch 0 date", buf, "1970-01-01T00:00:00Z");
    bench_format_date(1700000000, buf, sizeof buf);
    CHECKS("1700000000 date", buf, "2023-11-14T22:13:20Z");

    BenchRun a, b;
    memset(&a, 0, sizeof a), memset(&b, 0, sizeof b);
    bench_stamp_time(&a, 1700000000), bench_stamp_time(&b, 1700000000);
    CHECK("ids unique back-to-back", strcmp(a.id, b.id) != 0, 1);
    CHECK("id prefix is the stamp", !strncmp(a.id, "20231114-221320-", 15), 1);
    CHECKS("id carries the date", a.date, "2023-11-14T22:13:20Z");

    bench_stamp_machine(&a);
    char mid1[32];
    snprintf(mid1, sizeof mid1, "%s", a.machine_id);
    bench_stamp_machine(&b);
    CHECK("machine_id stable across calls", !strcmp(mid1, b.machine_id), 1);
    CHECK("machine_id is 12 hex", strlen(b.machine_id) == 12 && b.machine_id[0] != 0, 1);
    CHECK("machine_id is not the hostname", strcmp(b.machine_id, b.machine) != 0, 1);
    CHECK("machine present", b.machine[0] != 0, 1);
}

static void test_dirs(void) {
    CHECK("inside: child of cwd", bench_dir_inside("/repo/runs", "/repo"), 1);
    CHECK("inside: cwd itself", bench_dir_inside("/repo", "/repo"), 1);
    CHECK("inside: trailing slashes", bench_dir_inside("/repo/runs/", "/repo/"), 1);
    CHECK("inside: sibling prefix is outside", bench_dir_inside("/repo2/runs", "/repo"), 0);
    CHECK("inside: root child outside repo", bench_dir_inside("/tmp/runs", "/repo"), 0);
    CHECK("inside: parent of cwd outside", bench_dir_inside("/repo", "/repo/sub"), 0);

    unsetenv("NOITAFORGE_BENCH_DIR");
    setenv("HOME", "/tmp/fakehome-benchrun-test", 1);
    char dir[1024];
    CHECK("store dir resolves", bench_store_dir(dir, sizeof dir), 0);
    CHECKS("default store dir under HOME AppSupport", dir,
           "/tmp/fakehome-benchrun-test/Library/Application Support/noitaforge/bench-runs");
    CHECK("default store dir outside a repo cwd", bench_dir_inside(dir, "/some/repo"), 0);
    setenv("NOITAFORGE_BENCH_DIR", "/tmp/custom-bench-dir", 1);
    bench_store_dir(dir, sizeof dir);
    CHECKS("env override wins", dir, "/tmp/custom-bench-dir");
    unsetenv("NOITAFORGE_BENCH_DIR");
}

static BenchRun sample_run(const char *id, double fps, double work, double cpu) {
    BenchRun r;
    memset(&r, 0, sizeof r);
    snprintf(r.id, sizeof r.id, "%s", id);
    snprintf(r.date, sizeof r.date, "2026-12-12T00:00:00Z");
    snprintf(r.version, sizeof r.version, "test-%s", id);
    snprintf(r.scene, sizeof r.scene, "jungle");
    snprintf(r.machine_id, sizeof r.machine_id, "abc123abc123");
    snprintf(r.status, sizeof r.status, "complete");
    r.frames = 1800;
    r.fps = fps, r.work_ms_median = work, r.cpu_ms_median = cpu;
    r.frame_ms_median = r.work_ms_p95 = r.cpu_ms_p95 = r.swap_ms_median = r.swap_ms_p95 = NAN;
    r.frame_ms_p90 = r.frame_ms_p99 = r.frame_ms_max = NAN;
    return r;
}

static void test_roundtrip_and_diff(void) {
    char tmpl[] = "/tmp/noitaforge-benchrun-test-XXXXXX";
    if (!mkdtemp(tmpl)) { perror("mkdtemp"); exit(2); }
    char dir[1024];
    snprintf(dir, sizeof dir, "%s/store", tmpl);  // nested: write must create parents

    BenchRun a = sample_run("20261212-000000-aaaa01", 100.0, 10.0, 10.0);
    snprintf(a.label, sizeof a.label, "base");
    snprintf(a.meta[a.nmeta++], sizeof a.meta[0], "binary=build/noitaforge");
    snprintf(a.meta[a.nmeta++], sizeof a.meta[0], "uncapped=1");
    CHECK("write A (creates parents)", bench_run_write(&a, dir), 0);

    char path[1200];
    snprintf(path, sizeof path, "%s/%s.txt", dir, a.id);
    BenchRun back;
    CHECK("read A back", bench_run_read(path, &back), 0);
    CHECKS("roundtrip id", back.id, a.id);
    CHECKS("roundtrip version", back.version, a.version);
    CHECKS("roundtrip label", back.label, "base");
    CHECKD("roundtrip fps", back.fps, 100.0);
    CHECKD("roundtrip work", back.work_ms_median, 10.0);
    CHECK("roundtrip frames", back.frames, 1800);
    CHECK("roundtrip meta count", back.nmeta, 2);
    CHECK("roundtrip meta[1]", !strcmp(back.meta[1], "uncapped=1"), 1);
    CHECK("roundtrip absent stays NAN", isnan(back.swap_ms_median) != 0, 1);

    BenchRun b = sample_run("20261212-010000-bbbb02", 90.0, 11.0, 9.0);  // fps -10%, work +10%, cpu -10%
    BenchDiff d;
    bench_diff(&back, &b, 2.0, &d);
    CHECK("diff flags fps regression", d.verdict[0] == BV_REGRESSION, 1);
    CHECKD("diff fps pct", d.pct[0], -10.0);
    CHECK("diff flags work regression", d.verdict[5] == BV_REGRESSION, 1);
    CHECK("diff flags cpu improvement", d.verdict[7] == BV_IMPROVEMENT, 1);
    CHECK("diff any_regression", d.any_regression, 1);
    CHECK("diff absent metric is same/n/a", d.verdict[9] == BV_SAME && isnan(d.pct[9]), 1);
    CHECK("diff same scene/machine", !d.scene_mismatch && !d.machine_mismatch, 1);

    BenchDiff rev;
    bench_diff(&b, &back, 2.0, &rev);
    CHECK("reverse diff: fps improvement", rev.verdict[0] == BV_IMPROVEMENT, 1);
    CHECK("reverse diff: no regression on fps axis", rev.verdict[0] != BV_REGRESSION, 1);

    BenchRun small = sample_run("20261212-020000-cccc03", 101.0, 10.1, 10.0);  // within 2%
    BenchDiff sd;
    bench_diff(&back, &small, 2.0, &sd);
    CHECK("within threshold is same", !sd.any_regression && sd.verdict[0] == BV_SAME && sd.verdict[5] == BV_SAME, 1);
    bench_diff(&back, &small, 0.5, &sd);
    CHECK("tighter threshold flags it", sd.verdict[0] == BV_IMPROVEMENT, 1);

    BenchRun other_scene = b;
    snprintf(other_scene.scene, sizeof other_scene.scene, "flood");
    snprintf(other_scene.machine_id, sizeof other_scene.machine_id, "def456def456");
    BenchDiff xd;
    bench_diff(&back, &other_scene, 2.0, &xd);
    CHECK("scene mismatch flagged", xd.scene_mismatch, 1);
    CHECK("machine mismatch flagged", xd.machine_mismatch, 1);

    // Corrupt and missing records read as errors, never as partial runs.
    char badpath[1200];
    snprintf(badpath, sizeof badpath, "%s/corrupt.txt", dir);
    FILE *f = fopen(badpath, "w");
    fputs("garbage\nid not-a-record\n", f);
    fclose(f);
    BenchRun junk;
    CHECK("corrupt record rejected", bench_run_read(badpath, &junk) != 0, 1);
    CHECK("missing record rejected", bench_run_read("/tmp/noitaforge-benchrun-nope.txt", &junk) != 0, 1);

    // A second write under the same id bumps the suffix instead of clobbering.
    CHECK("rewrite same id ok", bench_run_write(&a, dir), 0);
    BenchRun again;
    char path2[1200];
    snprintf(path2, sizeof path2, "%s/20261212-000000-aaaa02.txt", dir);
    CHECK("bumped sibling exists", bench_run_read(path2, &again) == 0 && !strcmp(again.id, "20261212-000000-aaaa02"), 1);

    unlink(badpath), unlink(path), unlink(path2);
    rmdir(dir), rmdir(tmpl);
}

int main(void) {
    test_parse();
    test_stamps();
    test_dirs();
    test_roundtrip_and_diff();
    printf("benchrun_test: %s (%d failed)\n", fails ? "FAIL" : "ok", fails);
    return fails != 0;
}
