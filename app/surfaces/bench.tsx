import { effect, signal, Text, View } from "nsh";
import * as fs from "fs/promises";
import process from "process";
import { Select } from "nsh/base";
import type { SelectItem } from "nsh/base";
import type { JSX } from "nsh/jsx-runtime";
import {
  animateCollapse,
  GlassButton,
  GlassDivider,
  GlassPanel,
  StatusPill,
  WARNING,
} from "../components/Glass";

// Bench Runs card, ported from BenchModel (~1411) and the "bench-runs"
// CollapsibleCard (~2049) in tools/setup_gui/SetupApp.swift, with the store
// layer from tools/bench_core.swift (benchParseRecord, benchDiff,
// benchFormatMetric/benchFormatPct/benchFormatDiffSummary) and
// benchVerdictColor (SetupApp.swift ~1397). State fields mirror the Swift
// model 1:1; the diff is direction-aware (fps up is good, every ms metric
// wants to go down) with the 2.0% verdict threshold, the scene/machine
// mismatch warnings and the "[baseline]" marker included.
// Recording remains CLI-side; the card lists and compares real stored runs.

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
      : "#C8C2D4";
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

async function benchListStore(dir: string): Promise<BenchStoreListing> {
  const runs: BenchRunRecord[] = [];
  const corruptFiles: string[] = [];
  let names: string[];
  try { names = await fs.readdir(dir); } catch (e) {
    if ((e as { code?: string }).code !== "ENOENT") throw e;
    return { storeDir: dir, dirExists: false, runs, corruptFiles, baselineID: null, baselineMissing: false };
  }
  for (const name of names.filter((n) => n.length > 4 && n.endsWith(".txt")).sort()) {
    try {
      const record = benchParseRecord(await fs.readFile(`${dir}/${name}`, "utf8"), `${dir}/${name}`);
      if (record) runs.push(record); else corruptFiles.push(name);
    } catch { corruptFiles.push(name); }
  }
  runs.reverse();
  let baselineID: string | null = null;
  try { baselineID = (await fs.readFile(`${dir}/baseline`, "utf8")).trim().split(/\s+/)[0] || null; } catch { /* no baseline */ }
  return { storeDir: dir, dirExists: true, runs, corruptFiles, baselineID,
    baselineMissing: baselineID !== null && !runs.some((r) => r.id === baselineID) };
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
      <Text class="text-[12px] text-muted-foreground" style={{ width: 68 }}>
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
            <View
              class="flex-row items-center gap-2 px-3 py-1.5 bg-muted border border-border active:opacity-80"
              style={{ borderRadius: 10, borderCurve: "continuous", cursor: "pointer" }}
            >
              <Text class="text-[12px] text-foreground">
                {props.value === "" ? props.label : props.value}
              </Text>
              <View style={{ flex: 1 }} />
              <Text class="text-[11px] text-muted-foreground">▾</Text>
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

  // Resolve the store and preserve valid picker selections on refresh.
  const refresh = async () => {
    const dir = benchStoreDir();
    storeDir.set(dir ?? "");
    if (!dir) { statusText.set("bench store unavailable (HOME is unset)"); return; }
    let listing: BenchStoreListing;
    try { listing = await benchListStore(dir); } catch (e) { statusText.set(`Cannot read bench store: ${String(e)}`); return; }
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
    animateCollapse();
    const d = benchDiff(ra, rb);
    diff.set(d);
    diffLabels.set(
      `A ${ra.id} (${ra.date}, ${ra.scene}, ${ra.version}) vs B ${rb.id} (${rb.date}, ${rb.scene}, ${rb.version})`,
    );
    result.set(benchFormatDiffSummary(d));
  };

  let initialRefresh = false;
  effect(() => {
    if (initialRefresh) return;
    initialRefresh = true;
    void refresh();
  });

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
          <Text class="text-[12px] text-muted-foreground">{diffLabels()}</Text>
        </If>
        <If when={d.sceneMismatch}>
          <Text class="text-[12px]" style={{ color: WARNING }}>
            Warning: runs cross scenes; deltas are not like-for-like
          </Text>
        </If>
        <If when={d.machineMismatch}>
          <Text class="text-[12px]" style={{ color: WARNING }}>
            Warning: different machines; treat deltas with care
          </Text>
        </If>
        <View
          class="p-2.5 gap-1"
          style={{
            borderRadius: 10,
            backgroundColor: "rgba(255,255,255,0.04)",
            borderWidth: 1,
            borderColor: "rgba(255,255,255,0.08)",
          }}
        >
          <Each of={d.rows}>
            {(row) => (
              <View class="flex-row items-center gap-2">
                <Text class="text-[12px] text-muted-foreground" style={{ flex: 1 }}>
                  {row().metric}
                </Text>
                <Text
                  class="text-[12px] text-muted-foreground"
                  style={{ ...MONO, width: 120, textAlign: "right" }}
                >
                  {`${benchFormatMetric(row().a)} -> ${benchFormatMetric(row().b)}`}
                </Text>
                <Text
                  class="text-[12px]"
                  style={{ ...MONO, width: 58, textAlign: "right", color: benchVerdictColor(row().verdict) }}
                >
                  {benchFormatPct(row().pct)}
                </Text>
                <Text
                  class="text-[12px]"
                  style={{ width: 80, textAlign: "right", color: benchVerdictColor(row().verdict) }}
                >
                  {row().verdict}
                </Text>
              </View>
            )}
          </Each>
        </View>
        <If when={result() !== ""}>
          <Text class="text-[12px] text-muted-foreground">{result()}</Text>
        </If>
      </View>
    );
  };

  return (
    <GlassPanel class="p-4 gap-3">
      <View
        role="button"
        accessibilityLabel="Bench Runs"
        accessibilityState={{ expanded: expanded() }}
        onPress={() => {
          animateCollapse();
          expanded.update((v) => !v);
        }}
        class="flex-row items-center gap-2.5 active:opacity-80"
        style={{ cursor: "pointer" }}
      >
        <Text class="text-[14px] font-semibold text-foreground">Bench Runs</Text>
        <StatusPill text={summary()} tone={runs().length > 0 ? "ok" : "muted"} />
        <View style={{ flex: 1 }} />
        <Text class="text-[12px] text-muted-foreground">{expanded() ? "▾" : "▸"}</Text>
      </View>

      <If when={expanded()}>
        <View class="gap-3">
          <GlassDivider />
          <Text class="text-[12px] text-muted-foreground">{statusText()}</Text>

          {/* The stored runs, newest first, the first five (Swift ~2058). */}
          <If when={runs().length > 0}>
            <View class="gap-1.5">
              <Each of={runs().slice(0, 5)}>
                {(r) => (
                  <View
                    class="flex-row items-center justify-between px-2.5 py-1.5"
                    style={{
                      borderRadius: 8,
                      backgroundColor: "rgba(255,255,255,0.04)",
                      borderWidth: 1,
                      borderColor: "rgba(255,255,255,0.07)",
                    }}
                  >
                    <Text class="text-[12px] font-medium text-foreground" style={MONO}>
                      {`${r().scene}${baselineID() === r().id ? " [baseline]" : ""}`}
                    </Text>
                    <Text class="text-[12px] text-muted-foreground" style={MONO}>
                      {`${r().date} · ${r().version} · ${r().status}`}
                    </Text>
                  </View>
                )}
              </Each>
              <If when={runs().length > 5}>
                <Text class="text-[12px] text-muted-foreground">
                  {`+${runs().length - 5} more`}
                </Text>
              </If>
            </View>
          </If>

          <If when={runs().length > 0}>
            <View class="gap-2">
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
            </View>
          </If>

          {diffSection()}
          <If when={diff() === null && result() !== ""}>
            <Text class="text-[12px] text-muted-foreground">{result()}</Text>
          </If>

          <View class="flex-row items-center gap-2">
            <GlassButton title="Compare" primary size="sm" onPress={compare} />
            <GlassButton title="Refresh" size="sm" onPress={refresh} />
          </View>
        </View>
      </If>
    </GlassPanel>
  );
}
