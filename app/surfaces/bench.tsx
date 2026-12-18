import { signal, Text, View } from "nsh";
import { Select } from "nsh/base";
import type { SelectItem } from "nsh/base";
import type { JSX } from "nsh/jsx-runtime";
import { GlassButton, GlassPanel } from "../components/Glass";

// Bench Runs card, ported from BenchModel (~1411) and the "bench-runs"
// CollapsibleCard (~2049) in tools/setup_gui/SetupApp.swift, with the store
// layer from tools/bench_core.swift (benchParseRecord, benchDiff,
// benchFormatMetric/benchFormatPct/benchFormatDiffSummary) and
// benchVerdictColor (SetupApp.swift ~1397). State fields mirror the Swift
// model 1:1; the diff is direction-aware (fps up is good, every ms metric
// wants to go down) with the 2.0% verdict threshold, the scene/machine
// mismatch warnings and the "[baseline]" marker included.
// STUB: the store listing is not wired yet — benchListStore below reads
// synthetic fixtures (bench_test.swift's shape) instead of the real store
// dir, and refresh()/compare() keep the Swift control flow (the picker
// defaults, the "pick two runs first" guard) without touching the
// filesystem. Recording a run stays CLI-side (benchrun record
// <perfbench.txt>), as in Swift: the card's buttons are Compare and
// Refresh.

// MARK: - the record (bench_core.swift ~37)

type BenchRunRecord = {
  id: string;
  date: string; // UTC ISO as written (2026-12-12T04:30:00Z shape)
  version: string;
  scene: string;
  label: string;
  binary: string;
  machine: string;
  machineID: string;
  status: string; // complete | failed | incomplete
  source: string;
  frames: number | null; // null = the run did not report it
  metrics: Record<string, number>; // absent metric = not reported
  meta: string[]; // "k=v" tokens exactly as written
  path: string;
};

// The metric order mirrors BENCH_METRICS in bench_store.c: fps first (the
// only higher-is-better metric), then the frame/work/cpu/swap families.
const BENCH_METRIC_NAMES: readonly string[] = [
  "fps",
  "frame_ms_median",
  "frame_ms_p90",
  "frame_ms_p99",
  "frame_ms_max",
  "work_ms_median",
  "work_ms_p95",
  "cpu_ms_median",
  "cpu_ms_p95",
  "swap_ms_median",
  "swap_ms_p95",
];
const BENCH_HIGHER_BETTER = new Set(["fps"]); // fps only; ms metrics want to go down

// benchParseRecord (bench_core.swift ~66), mirroring bench_run_read: the
// header gate, bare-key skip, single-token values, meta.<k=v> lines and
// ignored unknown keys. Returns null for a corrupt record (no header, no
// id or no date).
function benchParseRecord(text: string, path: string): BenchRunRecord | null {
  let id = "";
  let date = "";
  let version = "";
  let scene = "";
  let label = "";
  let binary = "";
  let machine = "";
  let machineID = "";
  let status = "";
  let source = "";
  let frames: number | null = null;
  const metrics: Record<string, number> = {};
  const meta: string[] = [];
  let header = false;
  for (const raw of text.split("\n")) {
    const tok = raw.split(/[ \t\r]+/).filter((t) => t !== "");
    const key = tok[0];
    if (key === undefined) continue; // lines before the header: skipped
    if (!header) {
      header = key === "noitaforge-bench-run" && tok[1] === "1";
      continue;
    }
    if (key.startsWith("meta.")) {
      meta.push(key.slice(5));
      continue;
    }
    if (tok.length <= 1) continue; // a bare key inside a headed file: skip it
    const val = tok[1];
    switch (key) {
      case "id":
        id = val;
        break;
      case "date":
        date = val;
        break;
      case "version":
        version = val;
        break;
      case "scene":
        scene = val;
        break;
      case "label":
        label = val;
        break;
      case "binary":
        binary = val;
        break;
      case "machine":
        machine = val;
        break;
      case "machine_id":
        machineID = val;
        break;
      case "status":
        status = val;
        break;
      case "source":
        source = val;
        break;
      case "frames": {
        const n = Number(val);
        frames = Number.isInteger(n) ? n : null;
        break;
      }
      default:
        // Unknown keys are ignored: newer records stay readable by older tools.
        if (BENCH_METRIC_NAMES.includes(key)) {
          const v = Number(val);
          if (Number.isFinite(v)) metrics[key] = v;
        }
    }
  }
  if (!header || id === "" || date === "") return null;
  return {
    id,
    date,
    version,
    scene,
    label,
    binary,
    machine,
    machineID,
    status,
    source,
    frames,
    metrics,
    meta,
    path,
  };
}

// MARK: - the diff (bench_core.swift ~160)

type BenchDiffRow = {
  metric: string;
  a: number | null;
  b: number | null;
  pct: number | null; // null = n/a: absent data never manufactures a verdict
  verdict: "REGRESSION" | "improvement" | "same";
};

type BenchDiff = {
  rows: BenchDiffRow[];
  sceneMismatch: boolean;
  machineMismatch: boolean;
  anyRegression: boolean;
  thresholdPct: number;
};

// benchDiff (bench_core.swift ~184): B is compared against A; pct =
// (B - A) / A * 100; higher-better is fps only; a metric missing on either
// side, or an A-side zero, diffs as n/a and counts as same.
function benchDiff(a: BenchRunRecord, b: BenchRunRecord, thresholdPct = 2.0): BenchDiff {
  const rows: BenchDiffRow[] = [];
  let anyRegression = false;
  for (const name of BENCH_METRIC_NAMES) {
    const av = a.metrics[name];
    const bv = b.metrics[name];
    if (av === undefined || bv === undefined || av === 0) {
      rows.push({ metric: name, a: av ?? null, b: bv ?? null, pct: null, verdict: "same" });
      continue;
    }
    const pct = ((bv - av) / av) * 100.0;
    const moved = BENCH_HIGHER_BETTER.has(name) ? pct : -pct; // positive = improvement
    let verdict: BenchDiffRow["verdict"];
    if (moved < -thresholdPct) {
      verdict = "REGRESSION";
      anyRegression = true;
    } else if (moved > thresholdPct) {
      verdict = "improvement";
    } else {
      verdict = "same";
    }
    rows.push({ metric: name, a: av, b: bv, pct, verdict });
  }
  // Scene mismatch: the strings differ (empty vs non-empty counts). Machine
  // mismatch: both ids present and different.
  const sceneMismatch = a.scene !== b.scene;
  const machineMismatch =
    a.machineID !== "" && b.machineID !== "" && a.machineID !== b.machineID;
  return { rows, sceneMismatch, machineMismatch, anyRegression, thresholdPct };
}

// MARK: - display formatting (the CLI's shapes: metrics %.2f, deltas %+.1f%%)

function benchFormatMetric(v: number | null): string {
  return v === null ? "-" : v.toFixed(2);
}

function benchFormatPct(pct: number | null): string {
  if (pct === null) return "n/a";
  return `${pct >= 0 ? "+" : ""}${pct.toFixed(1)}%`;
}

function benchFormatDiffSummary(d: BenchDiff): string {
  const regression = d.rows.filter((r) => r.verdict === "REGRESSION").length;
  const improvement = d.rows.filter((r) => r.verdict === "improvement").length;
  const same = d.rows.filter((r) => r.verdict === "same").length;
  const thr = d.thresholdPct.toFixed(1);
  return (
    `${regression} regression(s), ${improvement} improvement(s), ${same} same` +
    ` (threshold ${thr}%; single runs are noisy, prefer medians over repeats)`
  );
}

// benchVerdictColor (SetupApp.swift ~1397): REGRESSION red, improvement
// green, same secondary — in the app's theme colors.
function benchVerdictColor(verdict: string): string {
  return verdict === "REGRESSION"
    ? "#E5484D"
    : verdict === "improvement"
      ? "#22C55E"
      : "#9C94B4";
}

// MARK: - the store (bench_core.swift ~110)

// benchStoreDir (bench_core.swift ~115): $NOITAFORGE_BENCH_DIR, else
// ~/Library/Application Support/noitaforge/bench-runs. Like the C resolver,
// an unset HOME with no override resolves to null (the empty state).
function benchStoreDir(): string | null {
  const e = process.env.NOITAFORGE_BENCH_DIR ?? "";
  if (e !== "") return e;
  const h = process.env.HOME ?? "";
  if (h === "") return null;
  return `${h}/Library/Application Support/noitaforge/bench-runs`;
}

type BenchStoreListing = {
  storeDir: string;
  dirExists: boolean;
  runs: BenchRunRecord[]; // newest first (ids start with the UTC stamp)
  corruptFiles: string[]; // record files that would not parse (skipped)
  baselineID: string | null; // the baseline file's first token; null = none
  baselineMissing: boolean; // the baseline names a record not in the store
};

// STUB for benchListStore (bench_core.swift ~131): Swift lists the store
// dir and parses every *.txt plus the one-line "baseline" file. The NSH
// port has no filesystem layer wired yet, so the listing comes from
// synthetic fixtures in bench_test.swift's shape — the doc's example record
// (marked baseline), a cross-machine flood run and a newer jungle run —
// parsed by the ported benchParseRecord, so the card's structure (run rows,
// the pickers, the diff table) is live. One fixture is corrupt on purpose
// (a wrong header version), to keep the corrupt-file path honest.
// TODO: read the real store (fs readdir/readFile over benchStoreDir()) here.
const FIXTURE_BASELINE_ID = "20261211-173416-adade1";

const FIXTURE_RECORDS: { name: string; text: string }[] = [
  {
    name: "20261211-173416-adade1",
    text:
      [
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
        "work_ms_median 4.200000",
        "cpu_ms_median 9.900000",
        "meta.binary=build/noitaforge",
        "meta.uncapped=1",
      ].join("\n") + "\n",
  },
  {
    name: "20261212-043000-f00dbab",
    text:
      [
        "noitaforge-bench-run 1",
        "id 20261212-043000-f00dbab",
        "date 2026-12-12T04:30:00Z",
        "version v0.1.1-test",
        "scene flood",
        "label base",
        "binary build/noitaforge",
        "machine AU_WORKSHOP",
        "machine_id 112233445566",
        "status complete",
        "source /path/to/perfbench.txt",
        "frames 1799",
        "fps 51.200000",
        "frame_ms_median 19.500000",
        "work_ms_median 6.100000",
        "cpu_ms_median 12.400000",
        "meta.binary=build/noitaforge",
      ].join("\n") + "\n",
  },
  {
    name: "20261213-091500-dead01",
    text:
      [
        "noitaforge-bench-run 1",
        "id 20261213-091500-dead01",
        "date 2026-12-13T09:15:00Z",
        "version v0.1.2-test",
        "scene jungle",
        "label base",
        "binary build/noitaforge",
        "machine AU_KPXY60649J",
        "machine_id 68e47a505d75",
        "status complete",
        "source /path/to/perfbench.txt",
        "frames 1799",
        "fps 61.300000",
        "frame_ms_median 16.680000",
        "work_ms_median 4.520000",
        "cpu_ms_median 9.850000",
        "meta.binary=build/noitaforge",
        "meta.uncapped=1",
      ].join("\n") + "\n",
  },
  {
    // Corrupt on purpose: a future header version reads as corrupt, exactly
    // as the C reader agrees (bench_test.swift's corrupt-wrongversion).
    name: "corrupt-wrongversion",
    text:
      ["noitaforge-bench-run 2", "id 20261210-000000-cafe00", "date 2026-12-10T00:00:00Z"].join(
        "\n",
      ) + "\n",
  },
];

function benchListStore(dir: string): BenchStoreListing {
  const runs: BenchRunRecord[] = [];
  const corruptFiles: string[] = [];
  for (const rec of FIXTURE_RECORDS) {
    const parsed = benchParseRecord(rec.text, `${dir}/${rec.name}.txt`);
    if (parsed === null) corruptFiles.push(rec.name);
    else runs.push(parsed);
  }
  // Name order is chronological (ids start with the UTC stamp): sort by id,
  // then reverse — newest first, like bench_list_store.
  runs.sort((x, y) => (x.id < y.id ? -1 : x.id > y.id ? 1 : 0));
  runs.reverse();
  const baselineID = FIXTURE_BASELINE_ID;
  return {
    storeDir: dir,
    dirExists: true,
    runs,
    corruptFiles,
    baselineID,
    baselineMissing: !runs.some((r) => r.id === baselineID),
  };
}

// BenchModel.statusText(for:) (SetupApp.swift ~1454).
function benchStatusText(l: BenchStoreListing): string {
  if (!l.dirExists) {
    return `no bench store yet (${l.storeDir}); record a run with: benchrun record <perfbench.txt>`;
  }
  if (l.runs.length === 0) {
    return l.corruptFiles.length === 0
      ? "the store holds no runs yet; record one with: benchrun record <perfbench.txt>"
      : `no readable runs (${l.corruptFiles.length} corrupt file(s) skipped)`;
  }
  let s = `${l.runs.length} run(s)`;
  if (l.baselineID !== null) {
    s += l.baselineMissing
      ? `, baseline ${l.baselineID} is missing from the store`
      : `, baseline ${l.baselineID}`;
  }
  if (l.corruptFiles.length > 0) {
    s += `, ${l.corruptFiles.length} corrupt file(s) skipped`;
  }
  return s;
}

// The run rows and diff values are monospaced in Swift
// (.system(size: 10, design: .monospaced)).
const MONO = { fontFamily: "ui-monospace, Menlo, monospace" };

// One labelled picker row (SwiftUI Picker("Base"/"Compare", ~2068)).
function RunPicker(props: {
  label: string;
  items: SelectItem[];
  value: string;
  onChange: (value: string) => void;
}): JSX.Element {
  return (
    <View class="flex-row items-center gap-2">
      <Text class="text-[11px] text-muted-foreground" style={{ width: 64 }}>
        {props.label}
      </Text>
      <View style={{ flex: 1 }}>
        <Select
          accessibilityLabel={props.label}
          items={props.items}
          value={props.value === "" ? null : props.value}
          placeholder={props.label}
          onChange={(e) => {
            if (e.value !== null) props.onChange(e.value);
          }}
          popupClass="bg-popover border border-border rounded-(--radius)"
          itemClass="px-3 py-2"
          trigger={
            <View class="flex-row items-center gap-2 px-3 py-2 rounded-(--radius) bg-muted border border-border active:opacity-80">
              <Text class="text-[12px] text-foreground">
                {props.value === "" ? props.label : props.value}
              </Text>
              <View style={{ flex: 1 }} />
              <Text class="text-[10px] text-muted-foreground">▾</Text>
            </View>
          }
        />
      </View>
    </View>
  );
}

export function BenchSurface() {
  // BenchModel state (SetupApp.swift ~1411), 1:1.
  const statusText = signal("checking...");
  const storeDir = signal("");
  const runs = signal<BenchRunRecord[]>([]);
  const corruptCount = signal(0);
  const baselineID = signal<string | null>(null);
  const baselineMissing = signal(false);
  const chosenA = signal(""); // the base of the comparison (older)
  const chosenB = signal(""); // the compared run (newer)
  const diff = signal<BenchDiff | null>(null);
  const diffLabels = signal("");
  const result = signal("");
  // False until the first expanded toggle: the card starts expanded so the
  // surface is useful standalone (Swift starts collapsed in its accordion;
  // the shell composes surfaces, not accordion cards).
  const expanded = signal(true);

  // BenchModel.refresh() (~1426): resolve the store dir, list it, keep the
  // pickers valid (the base defaults to the baseline run or the oldest, the
  // compared run to the newest) and clear the diff. The listing itself is
  // the fixture stub above; the resolver and the picker defaults are real.
  // The fixture replaces benchListStore and reads no store dir, so it lists
  // even where the dir is unresolvable (HOME unset — e.g. the test host);
  // Swift's "unresolvable" empty state returns with the real store reader.
  const refresh = () => {
    const dir = benchStoreDir();
    storeDir.set(dir ?? "");
    const listing = benchListStore(dir ?? "");
    const rs = listing.runs;
    runs.set(rs);
    corruptCount.set(listing.corruptFiles.length);
    baselineID.set(listing.baselineID);
    baselineMissing.set(listing.baselineMissing);
    statusText.set(benchStatusText(listing));
    if (!rs.some((r) => r.id === chosenA())) {
      const baseline =
        listing.baselineID === null
          ? undefined
          : rs.find((r) => r.id === listing.baselineID);
      // Swift defaults to the baseline, else the oldest (runs.last: the
      // listing is newest first).
      chosenA.set(baseline?.id ?? rs[rs.length - 1]?.id ?? "");
    }
    if (!rs.some((r) => r.id === chosenB())) {
      chosenB.set(rs[0]?.id ?? "");
    }
    diff.set(null);
    diffLabels.set("");
    result.set("");
  };

  // BenchModel.compare() (~1469): diff the two picked runs, direction-aware,
  // with the mismatch warnings and the summary. Swift also appends the
  // comparison to the Setup log; the port has no log wired yet.
  const compare = () => {
    const a = chosenA();
    const b = chosenB();
    if (a === "" || b === "") {
      result.set("pick two runs first");
      return;
    }
    const ra = runs().find((r) => r.id === a);
    const rb = runs().find((r) => r.id === b);
    if (ra === undefined || rb === undefined) {
      result.set("one of the picked runs is gone; refresh");
      diff.set(null);
      return;
    }
    const d = benchDiff(ra, rb);
    diff.set(d);
    diffLabels.set(
      `A ${ra.id} (${ra.date}, ${ra.scene}, ${ra.version}) vs B ${rb.id} (${rb.date}, ${rb.scene}, ${rb.version})`,
    );
    result.set(benchFormatDiffSummary(d));
  };

  refresh();
  // The Swift card shows the diff only after a Compare press; the port runs
  // one comparison up front so the diff table is visible alongside the stub
  // store. Compare stays wired to the button.
  compare();

  // CollapsibleCard summary for the bench card (~2052).
  const summary = () =>
    runs().length === 0 ? "none recorded" : `${runs().length} run(s)`;

  // The Base picker annotates the baseline run (Swift ~2070).
  const baseItems = (): SelectItem[] =>
    runs().map((r) => ({
      value: r.id,
      title: baselineID() === r.id ? `${r.id} (baseline)` : r.id,
    }));
  const compareItems = (): SelectItem[] =>
    runs().map((r) => ({ value: r.id, title: r.id }));

  // The diff section (card UI ~2077): read through a helper so TS narrows
  // the signal; every read happens while JSX is built, so it stays
  // reactive.
  const diffSection = (): JSX.Element | null => {
    const d = diff();
    if (d === null) return null;
    return (
      <View class="gap-2">
        <If when={diffLabels() !== ""}>
          <Text class="text-[10px] text-muted-foreground">{diffLabels()}</Text>
        </If>
        <If when={d.sceneMismatch}>
          <Text class="text-[10px]" style={{ color: "#F59E0B" }}>
            Warning: runs cross scenes; deltas are not like-for-like
          </Text>
        </If>
        <If when={d.machineMismatch}>
          <Text class="text-[10px]" style={{ color: "#F59E0B" }}>
            Warning: different machines; treat deltas with care
          </Text>
        </If>
        <Each of={d.rows}>
          {(row) => (
            <View class="flex-row items-center gap-2">
              <Text class="text-[10px] text-muted-foreground">{row().metric}</Text>
              <Text class="text-[10px] text-muted-foreground" style={MONO}>
                {`${benchFormatMetric(row().a)} -> ${benchFormatMetric(row().b)}`}
              </Text>
              <Text
                class="text-[10px]"
                style={{ ...MONO, color: benchVerdictColor(row().verdict) }}
              >
                {benchFormatPct(row().pct)}
              </Text>
              <Text class="text-[10px]" style={{ color: benchVerdictColor(row().verdict) }}>
                {row().verdict}
              </Text>
            </View>
          )}
        </Each>
        <If when={result() !== ""}>
          <Text class="text-[10px] text-muted-foreground">{result()}</Text>
        </If>
      </View>
    );
  };

  return (
    <GlassPanel class="p-3 gap-2">
      <View
        role="button"
        accessibilityLabel="Bench Runs"
        onPress={() => expanded.update((v) => !v)}
        class="flex-row items-center gap-2 active:opacity-80"
      >
        <View
          class="h-2 w-2 rounded-full"
          style={{ backgroundColor: runs().length > 0 ? "#22C55E" : "#9C94B4" }}
        />
        <Text class="text-[13px] font-semibold text-foreground">Bench Runs</Text>
        <Text class="text-[11px] text-muted-foreground">{summary()}</Text>
        <View style={{ flex: 1 }} />
        <Text class="text-[10px] text-muted-foreground">{expanded() ? "▾" : "▸"}</Text>
      </View>

      <If when={expanded()}>
        <View class="gap-2">
          <Text class="text-[11px] text-muted-foreground">{statusText()}</Text>

          {/* The stored runs, newest first, the first five (Swift ~2058). */}
          <Each of={runs().slice(0, 5)}>
            {(r) => (
              <Text class="text-[10px] text-muted-foreground" style={MONO}>
                {`${r().scene}  ${r().date}  ${r().version}  ${r().machineID}  ${r().status}${baselineID() === r().id ? "  [baseline]" : ""}`}
              </Text>
            )}
          </Each>
          <If when={runs().length > 5}>
            <Text class="text-[10px] text-muted-foreground">
              {`+${runs().length - 5} more`}
            </Text>
          </If>

          <If when={runs().length > 0}>
            <RunPicker
              label="Base"
              items={baseItems()}
              value={chosenA()}
              onChange={(v) => chosenA.set(v)}
            />
            <RunPicker
              label="Compare"
              items={compareItems()}
              value={chosenB()}
              onChange={(v) => chosenB.set(v)}
            />
          </If>

          {diffSection()}

          <View class="flex-row items-center gap-2">
            <GlassButton title="Compare" onPress={compare} />
            <GlassButton title="Refresh" onPress={refresh} />
          </View>
        </View>
      </If>
    </GlassPanel>
  );
}
