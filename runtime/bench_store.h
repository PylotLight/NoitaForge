#pragma once
#include <stdint.h>
#include <stdio.h>

// Stored benchmark runs (queue item 5): one structured text record per
// perfbench run, kept OUTSIDE the repo (~/Library/Application Support/
// noitaforge/bench-runs/, override NOITAFORGE_BENCH_DIR) so regressions are
// diffable across sessions without polluting the tree. The record and diff
// logic lives here, linkable without guest code, so runtime/benchrun_test.c
// can exercise it offline; runtime/benchrun.c is the thin CLI over it.
//
// A run record is the perfbench.txt shape (tools/perfbench/init.lua +
// tools/perfbench.sh): optional PERFBENCH prefix, then key lines such as
// "frames N seconds S fps F", "frame_ms median .. p90 .. p99 .. max ..",
// "work_ms median .. p95 .. frames N" (likewise cpu_ms, swap_ms), an
// "init ... scene X" line, and a done/fail terminator. Missing metrics stay
// NAN and diff as n/a.

enum { BENCH_MAX_META = 16 };

typedef struct {
    char id[40];         // YYYYMMDD-HHMMSS-<6 hex>, also the file name stem
    char date[32];       // UTC ISO: 2026-12-12T04:30:00Z
    char version[128];   // caller-stamped (git describe / sha); "unknown" if none
    char scene[64];      // flood | heavy | jungle | menu-idle | ...
    char label[128];     // free-form run label (e.g. the binary under test)
    char binary[512];    // binary path as recorded ("" if none)
    char machine[128];   // hostname, sanitized
    char machine_id[32]; // 12 hex: FNV-1a of the hardware UUID (never the UUID itself)
    char status[16];     // complete | failed | incomplete
    char source[512];    // where the metrics came from (input path or "stdin")
    long frames;         // measured frames, -1 when absent
    double fps, frame_ms_median, frame_ms_p90, frame_ms_p99, frame_ms_max;
    double work_ms_median, work_ms_p95, cpu_ms_median, cpu_ms_p95;
    double swap_ms_median, swap_ms_p95;  // NAN when the run did not report them
    char meta[BENCH_MAX_META][160];      // extra "key=value" pairs, verbatim
    int nmeta;
} BenchRun;

// Parse perfbench output (file or stdin) into r (r is zeroed first; callers
// stamp id/date/version/machine afterwards). Returns 0 when at least one
// metric was found, -1 otherwise.
int bench_parse_perfbench(FILE *f, BenchRun *r);

// Store directory: $NOITAFORGE_BENCH_DIR, else
// $HOME/Library/Application Support/noitaforge/bench-runs.
int bench_store_dir(char *out, size_t n);

// 1 when dir is cwd or under it (records must not land in the repo tree),
// else 0. Paths are compared lexically after dropping trailing slashes.
int bench_dir_inside(const char *dir, const char *cwd);

// Stamp date (UTC ISO) and id for epoch seconds. The id suffix mixes in the
// pid and a process counter so back-to-back records never collide.
void bench_stamp_time(BenchRun *r, int64_t epoch);
void bench_format_date(int64_t epoch, char *out, size_t n);

// Hostname (sanitized) + stable machine id: 12 hex of FNV-1a over the
// hardware UUID from sysctl kern.uuid (falling back to model/cpu strings).
// The UUID itself is never stored.
void bench_stamp_machine(BenchRun *r);

// Write dir/<id>.txt (creating dir and parents). O_EXCL: on a name clash the
// id suffix is bumped and retried. Returns 0 on success.
int bench_run_write(const BenchRun *r, const char *dir);

// Read one record file. Returns 0 on success, -1 when missing or corrupt
// (no "noitaforge-bench-run 1" header, or no id/date).
int bench_run_read(const char *path, BenchRun *r);

// Diff b against a: pct = (b-a)/a*100 per metric; a metric is a regression
// when it moved against its good direction by more than threshold_pct.
// Missing metrics (NAN on either side, or an a-side zero) diff as n/a/SAME.
enum BenchVerdict { BV_SAME = 0, BV_REGRESSION = 1, BV_IMPROVEMENT = 2 };
enum { BENCH_NMETRICS = 11 };
typedef struct {
    double pct[BENCH_NMETRICS];  // NAN when not comparable
    int verdict[BENCH_NMETRICS];
    int any_regression, scene_mismatch, machine_mismatch;
} BenchDiff;

void bench_diff(const BenchRun *a, const BenchRun *b, double threshold_pct, BenchDiff *d);
// Metric names in BenchDiff order ("fps", "frame_ms_median", ...).
extern const char *const BENCH_METRICS[BENCH_NMETRICS];
// Metric value by BenchDiff index (NAN when absent).
double bench_metric_of(const BenchRun *r, int i);
