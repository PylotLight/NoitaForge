import Foundation

// bench_test.swift — offline harness for tools/bench_core.swift (the bench
// store parse layer behind the setup app's Bench view card). Synthetic record
// fixtures under a temp directory only: the real store is never read or
// written (benchListStore takes an explicit dir; the store-dir resolver tests
// set NOITAFORGE_BENCH_DIR/HOME to temp paths first, the save_test pattern).
//
// Build (bench_core is a library file; this file's @main is the entry point):
//   xcrun swiftc -parse-as-library tools/bench_core.swift tools/bench_test.swift -o build/native/bench_test
// Run:   build/native/bench_test

var benchTestPass = 0
var benchTestFail = 0

func benchCheck(_ label: String, _ diffs: [String]) {
    if diffs.isEmpty {
        benchTestPass += 1
        print("PASS: \(label)")
    } else {
        benchTestFail += 1
        print("FAIL: \(label)")
        for d in diffs { print("      \(d)") }
    }
}

let benchTestFm = FileManager.default

// MARK: - fixtures

// Writes a record file exactly the way bench_run_write does: the header, then
// "key value" lines, metrics as %.6f tokens, meta lines as one token each.
func benchTestWrite(dir: String, name: String, lines: [String]) throws -> String {
    try benchTestFm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let path = dir + "/" + name + ".txt"
    try (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    return path
}

func benchTestGoodRecord(id: String, date: String, scene: String, machineID: String,
                         version: String = "v0.1.1-test", status: String = "complete",
                         fps: Double? = 59.94, frameMedian: Double? = 16.7,
                         workMedian: Double? = 4.2, cpuMedian: Double? = 9.9,
                         meta: [String] = ["binary=build/noitaforge", "uncapped=1"]) -> [String] {
    var lines = ["noitaforge-bench-run 1", "id \(id)", "date \(date)", "version \(version)",
                 "scene \(scene)", "label base", "binary build/noitaforge",
                 "machine AU_KPXY60649J"]
    if !machineID.isEmpty { lines.append("machine_id \(machineID)") } // the C writer omits empty values
    lines.append("status \(status)")
    lines.append("source /path/to/perfbench.txt")
    if let fps = fps { lines.append(String(format: "fps %.6f", fps)) }
    if let frameMedian = frameMedian { lines.append(String(format: "frame_ms_median %.6f", frameMedian)) }
    if let workMedian = workMedian { lines.append(String(format: "work_ms_median %.6f", workMedian)) }
    if let cpuMedian = cpuMedian { lines.append(String(format: "cpu_ms_median %.6f", cpuMedian)) }
    lines.append("frames 1799")
    for m in meta { lines.append("meta.\(m)") }
    return lines
}

// MARK: - tests

func benchTestParsing(_ work: String) {
    let dir = work + "/parse"
    do {
        // The doc's example record, field for field.
        let path = try benchTestWrite(dir: dir, name: "20261211-173416-adade1", lines: [
            "noitaforge-bench-run 1",
            "id 20261211-173416-adade1",
            "date 2026-12-11T17:34:16Z",
            "version v0.1.1-test",
            "scene jungle",
            "label base",
            "binary build/noitaforge",
            "machine AU_KPXY60649J",
            "machine_id 68e47a505d75",
            "status complete",
            "source /path/to/perfbench.txt",
            "frames 1799",
            "fps 59.940000",
            "frame_ms_median 16.700000",
            "meta.uncapped=1",
        ])
        guard let r = benchParseRecord(path: path) else {
            benchCheck("parse: the doc's example record parses", ["nil"])
            return
        }
        var diffs: [String] = []
        if r.id != "20261211-173416-adade1" { diffs.append("id: \(r.id)") }
        if r.date != "2026-12-11T17:34:16Z" { diffs.append("date: \(r.date)") }
        if r.version != "v0.1.1-test" { diffs.append("version: \(r.version)") }
        if r.scene != "jungle" { diffs.append("scene: \(r.scene)") }
        if r.label != "base" { diffs.append("label: \(r.label)") }
        if r.binary != "build/noitaforge" { diffs.append("binary: \(r.binary)") }
        if r.machine != "AU_KPXY60649J" { diffs.append("machine: \(r.machine)") }
        if r.machineID != "68e47a505d75" { diffs.append("machine_id: \(r.machineID)") }
        if r.status != "complete" { diffs.append("status: \(r.status)") }
        if r.source != "/path/to/perfbench.txt" { diffs.append("source: \(r.source)") }
        if r.frames != 1799 { diffs.append("frames: \(String(describing: r.frames))") }
        if r.metrics["fps"] != 59.94 { diffs.append("fps: \(String(describing: r.metrics["fps"]))") }
        if r.metrics["frame_ms_median"] != 16.7 { diffs.append("frame_ms_median: \(String(describing: r.metrics["frame_ms_median"]))") }
        if r.metrics["work_ms_median"] != nil { diffs.append("work_ms_median should be absent") }
        if r.meta != ["uncapped=1"] { diffs.append("meta: \(r.meta)") }
        benchCheck("parse: the doc's example record parses field for field", diffs)

        // Corrupt records: no header, no id, no date.
        let noHeader = try benchTestWrite(dir: dir, name: "corrupt-noheader", lines: [
            "id 20261211-000000-aaaaaa", "date 2026-12-11T00:00:00Z"])
        let noId = try benchTestWrite(dir: dir, name: "corrupt-noid", lines: [
            "noitaforge-bench-run 1", "date 2026-12-11T00:00:00Z"])
        let noDate = try benchTestWrite(dir: dir, name: "corrupt-nodate", lines: [
            "noitaforge-bench-run 1", "id 20261211-000000-aaaaaa"])
        let headerWrong = try benchTestWrite(dir: dir, name: "corrupt-wrongversion", lines: [
            "noitaforge-bench-run 2", "id 20261211-000000-aaaaaa", "date 2026-12-11T00:00:00Z"])
        benchCheck("parse: no header is corrupt",
                   benchParseRecord(path: noHeader) == nil ? [] : ["parsed anyway"])
        benchCheck("parse: missing id is corrupt", benchParseRecord(path: noId) == nil ? [] : ["parsed anyway"])
        benchCheck("parse: missing date is corrupt", benchParseRecord(path: noDate) == nil ? [] : ["parsed anyway"])
        benchCheck("parse: a future header version is corrupt (the C reader agrees)",
                   benchParseRecord(path: headerWrong) == nil ? [] : ["parsed anyway"])

        // Junk before the header is skipped; unknown keys ignored; bare keys skipped.
        let quirky = try benchTestWrite(dir: dir, name: "20261211-000000-aaaaaa", lines: [
            "junk before the header",
            "noitaforge-bench-run 1",
            "id 20261211-000000-aaaaaa",
            "date 2026-12-11T00:00:00Z",
            "barekey",
            "future_key 42",
            "fps 60.000000",
        ])
        if let r = benchParseRecord(path: quirky) {
            benchCheck("parse: junk skipped, unknown keys ignored, bare keys skipped",
                       r.id == "20261211-000000-aaaaaa" && r.metrics["fps"] == 60.0 ? [] : ["\(r)"])
        } else {
            benchCheck("parse: junk skipped, unknown keys ignored, bare keys skipped", ["nil"])
        }

        // Absent metrics stay absent (the diff must not manufacture verdicts).
        let sparse = try benchTestWrite(dir: dir, name: "20261211-000001-bbbbbb", lines: [
            "noitaforge-bench-run 1", "id 20261211-000001-bbbbbb", "date 2026-12-11T00:00:01Z",
            "fps 30.000000"])
        if let r = benchParseRecord(path: sparse) {
            benchCheck("parse: unreported metrics are absent, not zero",
                       r.metrics.count == 1 && r.metrics["fps"] == 30.0 && r.frames == nil ? [] : ["\(r.metrics)"])
        } else {
            benchCheck("parse: unreported metrics are absent, not zero", ["nil"])
        }
    } catch {
        benchCheck("parse: the fixtures write", ["unexpected error: \(error)"])
    }
}

func benchTestListing(_ work: String) {
    let dir = work + "/list"
    do {
        // Three good records + one corrupt, written out of order on purpose.
        _ = try benchTestWrite(dir: dir, name: "20261210-090000-aaaaaa",
                               lines: benchTestGoodRecord(id: "20261210-090000-aaaaaa", date: "2026-12-10T09:00:00Z",
                                                          scene: "jungle", machineID: "68e47a505d75"))
        _ = try benchTestWrite(dir: dir, name: "20261212-080000-cccccc",
                               lines: benchTestGoodRecord(id: "20261212-080000-cccccc", date: "2026-12-12T08:00:00Z",
                                                          scene: "flood", machineID: "68e47a505d75"))
        _ = try benchTestWrite(dir: dir, name: "20261211-120000-bbbbbb",
                               lines: benchTestGoodRecord(id: "20261211-120000-bbbbbb", date: "2026-12-11T12:00:00Z",
                                                          scene: "jungle", machineID: "ffffffffffff"))
        _ = try benchTestWrite(dir: dir, name: "20261211-235959-dddddd", lines: ["nope"])
        // A file without the .txt suffix is not a record file at all.
        try "not a record file".write(toFile: dir + "/notes", atomically: true, encoding: .utf8)
        let listing = benchListStore(dir: dir)
        benchCheck("list: newest first (id order is chronological)",
                   listing.runs.map { $0.id } == ["20261212-080000-cccccc", "20261211-120000-bbbbbb", "20261210-090000-aaaaaa"]
                       ? [] : ["got \(listing.runs.map { $0.id })"])
        benchCheck("list: the corrupt record is skipped and counted",
                   listing.corruptFiles == ["20261211-235959-dddddd.txt"] ? [] : ["got \(listing.corruptFiles)"])
        benchCheck("list: a non-record file is ignored",
                   listing.runs.count == 3 ? [] : ["got \(listing.runs.count)"])
        benchCheck("list: no baseline file means none set",
                   listing.baselineID == nil && !listing.baselineMissing ? [] : ["got \(String(describing: listing.baselineID))"])

        // The baseline file: one line, the reference id.
        try "20261210-090000-aaaaaa\n".write(toFile: dir + "/baseline", atomically: true, encoding: .utf8)
        let withBaseline = benchListStore(dir: dir)
        benchCheck("list: the baseline id is read",
                   withBaseline.baselineID == "20261210-090000-aaaaaa" && !withBaseline.baselineMissing ? [] : ["got \(String(describing: withBaseline.baselineID))"])
        try "20261210-090000-aaaaaa extra tokens\n".write(toFile: dir + "/baseline", atomically: true, encoding: .utf8)
        benchCheck("list: only the baseline file's first token counts",
                   benchListStore(dir: dir).baselineID == "20261210-090000-aaaaaa" ? [] : ["got tokens"])
        try "".write(toFile: dir + "/baseline", atomically: true, encoding: .utf8)
        benchCheck("list: an empty baseline file means none set",
                   benchListStore(dir: dir).baselineID == nil ? [] : ["got empty-as-set"])
        try "20990101-000000-zzzzzz\n".write(toFile: dir + "/baseline", atomically: true, encoding: .utf8)
        let stale = benchListStore(dir: dir)
        benchCheck("list: a stale baseline id is reported missing",
                   stale.baselineID == "20990101-000000-zzzzzz" && stale.baselineMissing ? [] : ["got \(String(describing: stale.baselineID))"])
        try benchTestFm.removeItem(atPath: dir + "/baseline")

        // A missing store directory is an empty state, not an error.
        let gone = benchListStore(dir: work + "/no-such-store")
        benchCheck("list: a missing store dir is an empty state",
                   !gone.dirExists && gone.runs.isEmpty ? [] : ["got \(gone.dirExists)"])
    } catch {
        benchCheck("list: the listing runs", ["unexpected error: \(error)"])
    }
}

func benchTestDiff(_ work: String) {
    let dir = work + "/diff"
    do {
        _ = try benchTestWrite(dir: dir, name: "a", lines: benchTestGoodRecord(
            id: "a", date: "2026-12-11T00:00:00Z", scene: "jungle", machineID: "68e47a505d75",
            fps: 60.0, frameMedian: 16.7, workMedian: 4.0, cpuMedian: 10.0))
        // B: fps up 5% (improvement), frame_ms down ~4.19% (improvement, ms wants down).
        _ = try benchTestWrite(dir: dir, name: "b", lines: benchTestGoodRecord(
            id: "b", date: "2026-12-12T00:00:00Z", scene: "jungle", machineID: "68e47a505d75",
            fps: 63.0, frameMedian: 16.0, workMedian: 4.0, cpuMedian: 10.0))
        // C: fps down 5% (regression), frame_ms up ~4.79% (regression).
        _ = try benchTestWrite(dir: dir, name: "c", lines: benchTestGoodRecord(
            id: "c", date: "2026-12-12T01:00:00Z", scene: "jungle", machineID: "68e47a505d75",
            fps: 57.0, frameMedian: 17.5, workMedian: 4.0, cpuMedian: 10.0))
        let a = benchParseRecord(path: dir + "/a.txt")!
        let b = benchParseRecord(path: dir + "/b.txt")!
        let c = benchParseRecord(path: dir + "/c.txt")!

        let dAB = benchDiff(a: a, b: b)
        func row(_ d: BenchDiff, _ metric: String) -> BenchDiffRow { d.rows.first { $0.metric == metric }! }
        benchCheck("diff: fps up is an improvement",
                   row(dAB, "fps").verdict == "improvement" && row(dAB, "fps").pct == 5.0 ? [] : ["got \(row(dAB, "fps"))"])
        benchCheck("diff: frame_ms down is an improvement (ms wants down)",
                   row(dAB, "frame_ms_median").verdict == "improvement" ? [] : ["got \(row(dAB, "frame_ms_median"))"])
        benchCheck("diff: unchanged metrics are same",
                   row(dAB, "work_ms_median").verdict == "same" && row(dAB, "work_ms_median").pct == 0.0 ? [] : ["got \(row(dAB, "work_ms_median"))"])
        // Unreported on one side only: n/a, never a manufactured verdict.
        let sparseDiff = try benchTestWrite(dir: dir, name: "sparse", lines: [
            "noitaforge-bench-run 1", "id sparse", "date 2026-12-12T09:00:00Z", "fps 60.000000"])
        benchCheck("diff: a metric missing on one side is n/a and counts as same",
                   row(benchDiff(a: a, b: benchParseRecord(path: sparseDiff)!), "work_ms_median").pct == nil
                       && row(benchDiff(a: a, b: benchParseRecord(path: sparseDiff)!), "work_ms_median").verdict == "same"
                       ? [] : ["got a manufactured verdict"])
        benchCheck("diff: swap metrics absent on both sides stay n/a",
                   row(dAB, "swap_ms_p95").verdict == "same" && row(dAB, "swap_ms_p95").pct == nil ? [] : ["got \(row(dAB, "swap_ms_p95"))"])

        let dAC = benchDiff(a: a, b: c)
        benchCheck("diff: fps down is a regression",
                   row(dAC, "fps").verdict == "REGRESSION" && row(dAC, "fps").pct == -5.0 ? [] : ["got \(row(dAC, "fps"))"])
        benchCheck("diff: frame_ms up is a regression",
                   row(dAC, "frame_ms_median").verdict == "REGRESSION" ? [] : ["got \(row(dAC, "frame_ms_median"))"])
        benchCheck("diff: anyRegression is set", dAC.anyRegression && !dAB.anyRegression ? [] : ["got \(dAC.anyRegression)/\(dAB.anyRegression)"])

        // Threshold semantics: the verdicts are strict inequalities at the bar.
        // Use the computed pct itself as the threshold so the float arithmetic
        // lands exactly on it (the C reader's verdicts are strict too).
        let exactPct = row(benchDiff(a: a, b: b), "fps").pct!
        benchCheck("diff: exactly at the threshold is same (strict bar)",
                   row(benchDiff(a: a, b: b, thresholdPct: exactPct), "fps").verdict == "same" ? [] : ["got not-same at the exact bar"])
        benchCheck("diff: a hair past the threshold is an improvement",
                   row(benchDiff(a: a, b: b, thresholdPct: exactPct - 0.001), "fps").verdict == "improvement" ? [] : ["got not-improvement just past"])
        benchCheck("diff: a custom threshold moves the bar",
                   row(benchDiff(a: a, b: c, thresholdPct: 10.0), "fps").verdict == "same" ? [] : ["got a regression under a 10% bar"])

        // A-side zero: n/a, never a manufactured verdict.
        let zero = try benchTestWrite(dir: dir, name: "zero", lines: benchTestGoodRecord(
            id: "zero", date: "2026-12-12T04:00:00Z", scene: "jungle", machineID: "68e47a505d75",
            fps: 0.0, frameMedian: 16.7, workMedian: 4.0, cpuMedian: 10.0))
        benchCheck("diff: an A-side zero diffs as n/a",
                   row(benchDiff(a: benchParseRecord(path: zero)!, b: b), "fps").pct == nil
                       && row(benchDiff(a: benchParseRecord(path: zero)!, b: b), "fps").verdict == "same" ? [] : ["got a manufactured verdict"])

        // The honest warnings: scene and machine mismatches.
        let otherScene = try benchTestWrite(dir: dir, name: "otherscene", lines: benchTestGoodRecord(
            id: "otherscene", date: "2026-12-12T05:00:00Z", scene: "flood", machineID: "68e47a505d75",
            fps: 60.0, frameMedian: 16.7, workMedian: 4.0, cpuMedian: 10.0))
        let otherMachine = try benchTestWrite(dir: dir, name: "othermachine", lines: benchTestGoodRecord(
            id: "othermachine", date: "2026-12-12T06:00:00Z", scene: "jungle", machineID: "ffffffffffff",
            fps: 60.0, frameMedian: 16.7, workMedian: 4.0, cpuMedian: 10.0))
        let noMachine = try benchTestWrite(dir: dir, name: "nomachine", lines: benchTestGoodRecord(
            id: "nomachine", date: "2026-12-12T07:00:00Z", scene: "jungle", machineID: "",
            fps: 60.0, frameMedian: 16.7, workMedian: 4.0, cpuMedian: 10.0, meta: []))
        let os = benchParseRecord(path: otherScene)!, om = benchParseRecord(path: otherMachine)!, nm = benchParseRecord(path: noMachine)!
        benchCheck("diff: a scene mismatch is flagged", benchDiff(a: a, b: os).sceneMismatch ? [] : ["not flagged"])
        benchCheck("diff: a machine mismatch is flagged", benchDiff(a: a, b: om).machineMismatch ? [] : ["not flagged"])
        benchCheck("diff: an absent machine id is not a mismatch", !benchDiff(a: a, b: nm).machineMismatch ? [] : ["flagged"])
        benchCheck("diff: same scene and machine carry no warnings",
                   !dAB.sceneMismatch && !dAB.machineMismatch ? [] : ["flagged"])

        // The summary line counts and the noise caveat, CLI shapes.
        benchCheck("diff: the summary counts verdicts",
                   benchFormatDiffSummary(dAC) == "2 regression(s), 0 improvement(s), 9 same (threshold 2.0%; single runs are noisy, prefer medians over repeats)"
                       ? [] : ["got \(benchFormatDiffSummary(dAC))"])
        benchCheck("format: metrics and deltas match the CLI shapes",
                   benchFormatMetric(16.7) == "16.70" && benchFormatMetric(nil) == "-"
                       && benchFormatPct(5.0) == "+5.0%" && benchFormatPct(-4.19) == "-4.2%" && benchFormatPct(nil) == "n/a"
                       ? [] : ["got \(benchFormatMetric(16.7)) \(benchFormatMetric(nil)) \(benchFormatPct(5.0)) \(benchFormatPct(-4.19)) \(benchFormatPct(nil))"])
        _ = dir
    } catch {
        benchCheck("diff: the diff runs", ["unexpected error: \(error)"])
    }
}

func benchTestStoreDir(_ work: String) {
    let custom = work + "/custom-bench-dir"
    setenv("NOITAFORGE_BENCH_DIR", custom, 1)
    setenv("HOME", work + "/fakehome", 1)
    benchCheck("store dir: NOITAFORGE_BENCH_DIR overrides", benchStoreDir() == custom ? [] : ["got \(benchStoreDir() ?? "nil")"])
    unsetenv("NOITAFORGE_BENCH_DIR")
    benchCheck("store dir: the HOME default", benchStoreDir() == work + "/fakehome/Library/Application Support/noitaforge/bench-runs"
                   ? [] : ["got \(benchStoreDir() ?? "nil")"])
    unsetenv("HOME")
    benchCheck("store dir: neither set resolves to nil (the card's empty state)", benchStoreDir() == nil ? [] : ["got \(benchStoreDir() ?? "nil")"])
    setenv("HOME", work + "/fakehome", 1) // restore for any later use
}

// MARK: - entry point

@main
struct BenchTestMain {
    static func main() {
        let work = NSTemporaryDirectory() + "nf-bench-test-\(ProcessInfo.processInfo.processIdentifier)"
        try? benchTestFm.createDirectory(atPath: work, withIntermediateDirectories: true)
        benchTestParsing(work)
        benchTestListing(work)
        benchTestDiff(work)
        benchTestStoreDir(work)
        try? benchTestFm.removeItem(atPath: work)
        print("bench_test: \(benchTestPass) passed, \(benchTestFail) failed")
        exit(benchTestFail == 0 ? 0 : 1)
    }
}