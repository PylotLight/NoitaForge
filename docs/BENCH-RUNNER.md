# Bench runner with stored evals

Queue item 5. `benchrun` stores every perfbench run as a structured record
outside the repo and diffs records against each other, so a perf change can be
reviewed against a baseline instead of against memory. The tool is built by
the engine build (`build/benchrun`, next to `build/bench`) and can also be
compiled on its own:

```
clang -O2 -I runtime runtime/benchrun.c runtime/bench_store.c -o build/benchrun
```

The logic lives in `runtime/bench_store.c` (record parsing, storage, diff)
with `runtime/benchrun.c` as a thin command line over it. Unit tests are in
`runtime/benchrun_test.c`:

```
clang -O2 -Wall -Wextra -Werror -I runtime runtime/benchrun_test.c \
    runtime/bench_store.c -o build/benchrun_test -lm && build/benchrun_test
```

## What a run looks like today

`tools/perfbench.sh` runs a scene (flood, heavy, jungle, ...) and leaves
`perfbench.txt` in the game directory. The mod writes `PERFBENCH` lines: an
init line naming the scene, frame and fps summaries, per-frame cpu stats
appended by the script (`work_ms`, `cpu_ms`, `swap_ms` medians and p95s), and
a `done` or `fail` terminator. `tools/perfab.sh` runs two binaries interleaved
and prints a median comparison table, but the numbers live only in that
session's stdout and in `build/perfab/<timestamp>/` inside the repo tree.

One awkwardness worth naming: `runtime/bench.c`, which the queue item points
at, is a microbenchmark over a lifted image (rng and noise call costs, lookup
costs) that prints prose lines. It is not the scene runner, and its output
shape says nothing an A/B decision needs. The records here therefore store
the perfbench scene runs, which are what perfab compares. If bench.c ever
wants records too, it can emit the same metric names and this tool will
ingest them; nobody has forced that shape yet.

## The record format

One text file per run, one `key value` pair per line, values are single
tokens (spaces become underscores at write time). A record looks like:

```
noitaforge-bench-run 1
id 20261211-173416-adade1
date 2026-12-11T17:34:16Z
version v0.1.1-test
scene jungle
label base
binary build/noitaforge
machine AU_KPXY60649J
machine_id 68e47a505d75
status complete
source /path/to/perfbench.txt
frames 1799
fps 59.940000
frame_ms_median 16.700000
...
meta.uncapped=1
```

Field notes:

- `id` is the UTC stamp plus a short suffix, and it is also the file name
  (`<id>.txt`), so records sort chronologically by name. Writes are
  exclusive-create: a clash bumps the suffix instead of overwriting.
- `date` is UTC ISO (`2026-12-12T04:30:00Z` shape).
- `version` is caller stamped: pass `--version` (a git describe or short sha
  works well), or set the `NOITAFORGE_VERSION` environment variable. Without
  either, the record says `unknown`. The tool does not shell out to git, so
  the caller owns this stamp.
- `machine` is the hostname, sanitized to letters, digits, dots and dashes.
- `machine_id` is 12 hex characters: a fingerprint (FNV-1a) of the hardware
  UUID from `kern.uuid`. It is stable across reboots and renames of the
  account, and the UUID itself is never written down. If the UUID sysctl is
  unavailable, the fingerprint falls back to model, core count and cpu brand.
- `status` is `complete` when the terminator line is `done`, `failed` when a
  `fail` line appears (a later `done` does not whitewash it), and
  `incomplete` otherwise.
- Metrics are the eleven the workflow already trusts: `fps`,
  `frame_ms_median/p90/p99/max`, `work_ms_median/p95`, `cpu_ms_median/p95`,
  `swap_ms_median/p95`, plus the measured `frames` count. A metric the run
  did not report is simply absent from the file.
- `meta.<k>=<v>` lines carry whatever extra stamps the caller passes with
  repeated `--meta k=v` (binary path, uncapped flag, profile name, you name
  it). `--label` and `--binary` are the conventional spellings of the two
  most useful ones.
- Unknown keys are ignored when reading, so newer records stay readable by
  older builds of the tool. A file without the `noitaforge-bench-run 1`
  header, or without id and date, reads as corrupt: `list` skips it with a
  warning, `show` and `diff` refuse it.

## Storage

Records live outside the repo tree, in
`~/Library/Application Support/noitaforge/bench-runs/` by default, or in
`$NOITAFORGE_BENCH_DIR` when that variable is set. That directory is the
product's own data dir (the same parent that holds settings and snapshots),
so records follow the app rather than any checkout. `benchrun record` refuses
to write inside the current working directory tree, since a checkout is the
one place records must never accumulate; set
`NOITAFORGE_BENCH_ALLOW_REPO=1` to override the refusal on purpose. Reading
back (`list`, `show`, `diff`) has no such restriction.

## Commands

```
benchrun record <perfbench.txt|-> [--scene S] [--label L] [--version V]
                [--binary PATH] [--meta k=v ...]
benchrun list [--limit N]
benchrun show <id|path|baseline>
benchrun diff <A> <B> [--threshold PCT] [--strict]
benchrun baseline <id|path>
```

- `record` ingests a perfbench.txt (with or without the `PERFBENCH` prefix,
  which covers both the file perfbench.sh leaves behind and its stripped
  stdout) or standard input with `-`. Scene is parsed from the init line
  unless `--scene` overrides it.
- `list` prints records newest first (name order is chronological).
- `show` prints one record in full. The pseudo-id `baseline` resolves
  through the baseline file (see below), as does a full path.
- `baseline <id>` marks a record as the reference diff target. It is stored
  as a one-line `baseline` file in the store directory, next to the records.
- `diff <A> <B>` compares B against A.

## Diff semantics

Each metric shows A's value, B's value, the percentage delta
`(B - A) / A * 100`, and a verdict. Direction is built in: higher fps is
better, every millisecond metric wants to go down. A metric is a
`REGRESSION` when it moved against its good direction by more than the
threshold (default 2.0 percent, `--threshold PCT` to change), an
`improvement` when it moved the good way past the same bar, and `same`
otherwise. A metric missing on either side, or an A-side zero, diffs as
`n/a` and counts as same: absent data never manufactures a verdict.

Two honest warnings ride along: if the scenes differ, or the machine ids
differ, the diff says so at the top. Both records are still printed, because
a cross-scene or cross-machine comparison is sometimes exactly what you want
to look at, but it should never pass silently.

Exit status is 0 unless `--strict` is given, in which case any regression
makes it 1. That is the hook a future gate can hang on without the default
invocation ever failing a script that just wants the table.

One caveat to keep pinned to the wall: a single jungle run is noisy (the
perfbench header puts session cpu noise around 15 percent). A diff between
two single records is a review aid, not a measurement. The systematic home
for A/B work remains perfab's interleaved repeats with medians; the section
below describes how records plug into that flow once someone wires it.

## How this wires into perfbench and perfab later

Nothing in `tools/perfbench.sh` or `tools/perfab.sh` calls `benchrun` yet,
by design: rewiring those scripts is a separate parity-proven change, and it
needs live runs to prove, which is owner work. The intended wiring is small:

1. In `perfbench.sh run`, after the summary is written (where the `$3` copy
   is made today), add one line: pipe the summary into
   `benchrun record - --scene "${SCENE:-jungle}" --binary "${NOITAFORGE_BIN:-build/noitaforge}"`.
   The binary path matters because perfab's whole point is which binary ran.
2. In `perfab.sh`, record each accepted run the same way (the `$f` file it
   already keeps), then run `benchrun diff` over the stored ids instead of
   recomputing medians in awk, or alongside it during the transition.
3. The host tests for that change are the parity ones this repo already uses
   for script migrations (run both sides, diff the outputs), plus a live
   jungle session on the owner's machine.

Until then the manual flow is two commands: run perfbench as today, then
`benchrun record` its output file with a `--version` stamp. The record and
diff paths are exercised offline by `benchrun_test.c` and by synthetic runs.

## Deferred

- Live verification: no record here has ever come from a real game run. The
  first live session should record one jungle run, eyeball the record
  against `perfbench.txt`, and mark it as baseline.
- Group diffs (medians over the N repeats of a perfab cell) need the perfab
  wiring above; the record format already carries everything they need.
- `runtime/bench.c` microbenchmark records, if they are ever wanted.
