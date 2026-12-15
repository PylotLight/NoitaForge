import Foundation

// bench_core.swift — the read-only bench store layer, compiled into the setup
// app (the Bench view card) alongside cloudfetch_core.swift and save_core.swift
// (the same wiring), and testable offline by tools/bench_test.swift.
//
// The store belongs to benchrun (runtime/bench_store.c, poc/system-improve
// branch; docs/BENCH-RUNNER.md): one text record per run, in
// ~/Library/Application Support/noitaforge/bench-runs/ ($NOITAFORGE_BENCH_DIR
// overrides), "key value" lines with single-token values behind a
// "noitaforge-bench-run 1" header, plus a one-line "baseline" file naming the
// reference record. This file parses that format read-only and computes the
// documented diff: per-metric percent delta, direction-aware (fps up is good,
// every millisecond metric wants to go down), threshold verdicts at the 2.0%
// default. It never writes the store.
//
// Why parse directly instead of shelling out to benchrun: the binary only
// exists once poc/system-improve is merged (the engine build produces it),
// and the card must work today on any checkout that has a store. The format
// is simple, documented, and stable by design (newer records stay readable by
// older readers: unknown keys are ignored). Drift risk, stated plainly:
// bench_store.c is the format's authority. This parser mirrors bench_run_read
// line for line (header gate, bare-key skip, single-token values, unknown
// keys ignored) and bench_diff for the verdicts; two simplifications are
// safe because the C writer owns the files: metric values are parsed with
// Double()/Int() (the writer emits clean "%.6f"/"%ld" tokens, no strtod
// partial-parse cases). If the format ever bumps its header version, records
// read as corrupt here exactly as they would in the C reader. The parser was
// cross-checked against the C tool on synthetic fixtures (docs/
// CLOUD-AND-SAVE-HANDOFF.md); a future merge may re-point the card at the
// CLI, but the store format itself needs no change.

let benchFm = FileManager.default

// MARK: - the record

struct BenchRunRecord {
    let id: String
    let date: String      // UTC ISO as written (2026-12-12T04:30:00Z shape)
    let version: String
    let scene: String
    let label: String
    let binary: String
    let machine: String
    let machineID: String
    let status: String    // complete | failed | incomplete
    let source: String
    let frames: Int?      // nil = the run did not report it
    let metrics: [String: Double] // the eleven metric names; absent = not reported
    let meta: [String]    // "k=v" tokens exactly as written
    let path: String
}

// The metric order mirrors BENCH_METRICS in bench_store.c: fps first (the
// only higher-is-better metric), then the frame/work/cpu/swap families.
let benchMetricNames = ["fps", "frame_ms_median", "frame_ms_p90", "frame_ms_p99", "frame_ms_max",
                        "work_ms_median", "work_ms_p95", "cpu_ms_median", "cpu_ms_p95",
                        "swap_ms_median", "swap_ms_p95"]
let benchHigherBetter = ["fps"] // fps only; every ms metric wants to go down

// MARK: - record parsing (mirrors bench_run_read)

// Returns nil for a corrupt record: no header line, or no id/date. Unknown
// keys are ignored; bare keys (no value) are skipped; lines before the
// header are skipped, exactly like the C reader.
func benchParseRecord(path: String) -> BenchRunRecord? {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
    var id = "", date = "", version = "", scene = "", label = "", binary = ""
    var machine = "", machineID = "", status = "", source = ""
    var frames: Int? = nil
    var metrics: [String: Double] = [:]
    var meta: [String] = []
    var header = false
    for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
        let tok = raw.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" }).map(String.init)
        guard let key = tok.first else { continue }
        if !header {
            header = key == "noitaforge-bench-run" && tok.count > 1 && tok[1] == "1"
            continue
        }
        if key.hasPrefix("meta.") { // meta lines are one token: meta.<k=v>
            meta.append(String(key.dropFirst(5)))
            continue
        }
        guard tok.count > 1 else { continue } // a bare key inside a headed file: skip it
        let val = tok[1]
        switch key {
        case "id": id = val
        case "date": date = val
        case "version": version = val
        case "scene": scene = val
        case "label": label = val
        case "binary": binary = val
        case "machine": machine = val
        case "machine_id": machineID = val
        case "status": status = val
        case "source": source = val
        case "frames": frames = Int(val)
        default:
            if benchMetricNames.contains(key) { metrics[key] = Double(val) }
            // unknown keys are ignored: newer records stay readable by older tools
        }
    }
    guard header, !id.isEmpty, !date.isEmpty else { return nil }
    return BenchRunRecord(id: id, date: date, version: version, scene: scene, label: label,
                          binary: binary, machine: machine, machineID: machineID, status: status,
                          source: source, frames: frames, metrics: metrics, meta: meta, path: path)
}

// MARK: - the store directory (mirrors bench_store_dir)

// $NOITAFORGE_BENCH_DIR, else ~/Library/Application Support/noitaforge/
// bench-runs. Like the C resolver, an unset HOME with no override resolves to
// nil (the card shows the helpful empty state).
func benchStoreDir() -> String? {
    let env = ProcessInfo.processInfo.environment
    if let e = env["NOITAFORGE_BENCH_DIR"], !e.isEmpty { return e }
    guard let h = env["HOME"], !h.isEmpty else { return nil }
    return h + "/Library/Application Support/noitaforge/bench-runs"
}

struct BenchStoreListing {
    let storeDir: String
    let dirExists: Bool
    let runs: [BenchRunRecord]  // newest first (ids start with the UTC stamp: name order is chronological)
    let corruptFiles: [String]  // record files that would not parse (skipped, like list does)
    let baselineID: String?     // the baseline file's first token; nil = none set
    let baselineMissing: Bool   // the baseline names a record that is not in the store
}

func benchListStore(dir: String) -> BenchStoreListing {
    var isDir: ObjCBool = false
    guard benchFm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
        return BenchStoreListing(storeDir: dir, dirExists: false, runs: [], corruptFiles: [],
                                 baselineID: nil, baselineMissing: false)
    }
    let names = (try? benchFm.contentsOfDirectory(atPath: dir)) ?? []
    let recordNames = names.filter { $0.count > 4 && $0.hasSuffix(".txt") }.sorted()
    var runs: [BenchRunRecord] = []
    var corrupt: [String] = []
    for n in recordNames {
        if let r = benchParseRecord(path: dir + "/" + n) { runs.append(r) } else { corrupt.append(n) }
    }
    runs.reverse() // newest first, like list
    // The baseline file: one line, the reference record's id.
    var baselineID: String? = nil
    var baselineMissing = false
    if let text = try? String(contentsOfFile: dir + "/baseline", encoding: .utf8) {
        let tok = text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" })
            .map(String.init)
        if let id = tok.first, !id.isEmpty {
            baselineID = id
            baselineMissing = !runs.contains { $0.id == id }
        }
    }
    return BenchStoreListing(storeDir: dir, dirExists: true, runs: runs, corruptFiles: corrupt,
                             baselineID: baselineID, baselineMissing: baselineMissing)
}

// MARK: - the diff (mirrors bench_diff)

struct BenchDiffRow {
    let metric: String
    let a: Double?
    let b: Double?
    let pct: Double?   // nil = n/a: absent data never manufactures a verdict
    let verdict: String // "REGRESSION" | "improvement" | "same"
}

struct BenchDiff {
    let rows: [BenchDiffRow]
    let sceneMismatch: Bool
    let machineMismatch: Bool
    let anyRegression: Bool
    let thresholdPct: Double
    var regressionCount: Int { rows.filter { $0.verdict == "REGRESSION" }.count }
    var improvementCount: Int { rows.filter { $0.verdict == "improvement" }.count }
    var sameCount: Int { rows.filter { $0.verdict == "same" }.count }
}

// B is compared against A (the CLI's diff <A> <B>): pct = (B - A) / A * 100;
// higher-better is fps only; a metric missing on either side, or an A-side
// zero, diffs as n/a and counts as same.
func benchDiff(a: BenchRunRecord, b: BenchRunRecord, thresholdPct: Double = 2.0) -> BenchDiff {
    var rows: [BenchDiffRow] = []
    var anyRegression = false
    for name in benchMetricNames {
        let av = a.metrics[name]
        let bv = b.metrics[name]
        guard let av = av, let bv = bv, av != 0 else {
            rows.append(BenchDiffRow(metric: name, a: av, b: bv, pct: nil, verdict: "same"))
            continue
        }
        let pct = (bv - av) / av * 100.0
        let moved = benchHigherBetter.contains(name) ? pct : -pct // positive = improvement
        let verdict: String
        if moved < -thresholdPct {
            verdict = "REGRESSION"; anyRegression = true
        } else if moved > thresholdPct {
            verdict = "improvement"
        } else {
            verdict = "same"
        }
        rows.append(BenchDiffRow(metric: name, a: av, b: bv, pct: pct, verdict: verdict))
    }
    // Scene mismatch: the strings differ (empty vs non-empty counts). Machine
    // mismatch: both ids present and different.
    let sceneMismatch = a.scene != b.scene
    let machineMismatch = !a.machineID.isEmpty && !b.machineID.isEmpty && a.machineID != b.machineID
    return BenchDiff(rows: rows, sceneMismatch: sceneMismatch, machineMismatch: machineMismatch,
                     anyRegression: anyRegression, thresholdPct: thresholdPct)
}

// MARK: - display formatting (the CLI's shapes: metrics %.2f, deltas %+.1f%%)

func benchFormatMetric(_ v: Double?) -> String {
    guard let v = v else { return "-" }
    return String(format: "%.2f", v)
}

func benchFormatPct(_ pct: Double?) -> String {
    guard let pct = pct else { return "n/a" }
    return String(format: "%+.1f%%", pct)
}

func benchFormatDiffSummary(_ d: BenchDiff) -> String {
    let thr = String(format: "%.1f", d.thresholdPct)
    return "\(d.regressionCount) regression(s), \(d.improvementCount) improvement(s), \(d.sameCount) same"
        + " (threshold \(thr)%; single runs are noisy, prefer medians over repeats)"
}