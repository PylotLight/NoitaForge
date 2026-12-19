import { effect, signal, Text, View } from "nsh";
import * as fs from "fs/promises";
import process from "process";
import type { Signal } from "nsh";
import type { ChildProcess } from "process";
import { helper } from "../tools";
import { Dialog, Progress } from "nsh/base";
import { SteamCloudSurface } from "./steamCloud";
import {
  animateCollapse,
  GlassButton,
  GlassDivider,
  GlassPanel,
  StatusPill,
  WARNING,
} from "../components/Glass";

// Windows Saves import, ported from SteamImportModel (~871) and
// SteamDebugSheet (~1560) in tools/setup_gui/SetupApp.swift, with the card
// UI (and its state-dynamic button bar) from ContentView (~1902). State
// fields mirror the Swift model 1:1, including the import-progress parsing
// (the @@ markers from the GUI protocol) and the progress-summary format.
// Steam preparation and imports use the existing system and wrapper tools.

type SteamDebugState =
  | "unknown"
  | "probing"
  | "portReady"
  | "steamClosed"
  | "runningNoPort"
  | "portTaken"
  | "failed";

// SteamDebugState.label (SetupApp.swift ~857).
function stateLabel(state: SteamDebugState): string {
  switch (state) {
    case "unknown":
    case "probing":
      return "checking";
    case "portReady":
      return "debug ready";
    case "steamClosed":
      return "Steam not running";
    case "runningNoPort":
      return "needs debug restart";
    case "portTaken":
      return "port 8080 taken";
    case "failed":
      return "prepare failed";
  }
}

function etaText(secs: number): string {
  if (secs < 60) return `${secs}s`;
  const m = Math.floor(secs / 60);
  const s = secs % 60;
  if (m < 60) return `${m}m${String(s).padStart(2, "0")}s`;
  return `${Math.floor(m / 60)}h${m % 60}m`;
}

function lastPathComponent(path: string): string {
  const parts = path.split("/");
  return parts[parts.length - 1] ?? path;
}

// steamParseDetectedCount (steam_sync_core.swift ~166): depth-tracked scan
// of a remotecache.vdf — count entries whose key starts with
// "Nolla_Games_Noita/" and whose block declares `"root" "12"`. Pure, for
// unit testing.
export function parseRemotecacheCount(text: string): number {
  const keyRe = /^\s*"((?:[^"\\]|\\.)*)"\s*(\{?)\s*$/;
  const kvRe = /^\s*"((?:[^"\\]|\\.)*)"\s+"((?:[^"\\]|\\.)*)"\s*$/;
  const delta = (line: string): number => {
    let d = 0, inQuotes = false, escaped = false;
    for (const ch of line) {
      if (escaped) { escaped = false; continue; }
      if (inQuotes) {
        if (ch === "\\") escaped = true;
        else if (ch === '"') inQuotes = false;
      } else if (ch === '"') inQuotes = true;
      else if (ch === "{") d += 1;
      else if (ch === "}") d -= 1;
    }
    return d;
  };
  const seen = new Set<string>();
  let count = 0;
  let depth = 0;
  let pendingKey: string | null = null;
  let entryKey: string | null = null;
  let entryIsRoot12 = false;
  for (const line of text.split("\n")) {
    if (depth === 1 && entryKey === null) {
      const m = keyRe.exec(line);
      if (m) {
        pendingKey = m[1]!;
        if (m[2] === "{") { entryKey = pendingKey; entryIsRoot12 = false; pendingKey = null; depth += delta(line); }
        continue;
      }
    }
    if (depth === 1 && entryKey === null && pendingKey !== null && line.trim() === "{") {
      entryKey = pendingKey; entryIsRoot12 = false; pendingKey = null;
      depth += delta(line);
      continue;
    }
    if (depth >= 2 && entryKey !== null) {
      const km = kvRe.exec(line);
      if (depth === 2 && km && km[1] === "root" && km[2] === "12") entryIsRoot12 = true;
      depth += delta(line);
      if (depth === 1) {
        if (entryIsRoot12 && entryKey.startsWith("Nolla_Games_Noita/") && !seen.has(entryKey)) {
          seen.add(entryKey); count += 1;
        }
        entryKey = null; entryIsRoot12 = false;
      }
      continue;
    }
    depth += delta(line);
    if (depth === 0) pendingKey = null;
  }
  return count;
}

// steamDetectedWindowsSaveCount (steam_sync_core.swift ~154): first readable
// userdata/<user>/881100/remotecache.vdf, sorted by user; null when none.
async function detectedWindowsSaveCount(): Promise<number | null> {
  const base = `${process.env.HOME}/Library/Application Support/Steam/userdata`;
  let users: string[];
  try { users = (await fs.readdir(base)).sort(); } catch { return null; }
  for (const user of users) {
    try {
      return parseRemotecacheCount(await fs.readFile(`${base}/${user}/881100/remotecache.vdf`, "utf8"));
    } catch { /* try the next user */ }
  }
  return null;
}

export function SteamImportSurface(props: {
  importBusy: Signal<boolean>;
  localBusy: () => boolean;
  onImportFinished: () => void;
}) {
  // SteamImportModel state.
  const state = signal<SteamDebugState>("unknown");
  const failureText = signal(""); // the .failed(String) payload
  const debugText = signal("checking Steam's debug port…");
  const debugBusy = signal(false); // ensure/launch/restart in flight
  const showDebugSheet = signal(false);
  const sheetModeRestart = signal(true); // true = restart copy, false = start copy
  const sheetProgress = signal("");
  const importBusy = props.importBusy;
  const importProgress = signal("");
  const importResult = signal("");
  const lastImportFailed = signal(false);
  const detectedText = signal("");
  const importFetched = signal(0);
  const importTotal = signal(0);
  const importBytes = signal(0);
  const importCurrentFile = signal("");
  const importKeptExisting = signal(0);
  const importRateFilesPerSec = signal<number | null>(null);
  const importRateBytesPerSec = signal<number | null>(null);
  // False until the first expanded toggle: the card starts expanded so the
  // surface is useful standalone (Swift starts collapsed in its accordion;
  // the shell composes surfaces, not accordion cards).
  const expanded = signal(true);

  // Non-published model internals, as in Swift.
  let restartConsented = false; // memoized until the state leaves runningNoPort
  let importBuf = "";
  let importFilesSeen = 0;
  let importStart: number | null = null;
  let progressSamples: { time: number; fetched: number; bytes: number }[] = [];

  const canImport = () => state() === "portReady";

  // SteamImportModel.progressSummary (~898).
  const progressSummary = () => {
    const pct = importTotal() > 0 ? Math.floor((importFetched() * 100) / importTotal()) : 0;
    let s = `${importFetched()} / ${importTotal()} · ${pct}%`;
    const rate = importRateFilesPerSec();
    if (rate !== null) {
      s += ` · ${rate >= 1 ? rate.toFixed(1) : rate.toFixed(2)} files/s`;
      if (importTotal() > importFetched()) {
        s += ` · ETA ~${etaText(Math.round((importTotal() - importFetched()) / rate))}`;
      }
    } else {
      s += " · measuring speed…";
    }
    s += ` · ${(importBytes() / 1048576).toFixed(1)} MB`;
    if (importKeptExisting() > 0) {
      s += ` · ${importKeptExisting()} kept existing (CDN 404)`;
    }
    if (importCurrentFile() !== "") {
      s += ` · ${lastPathComponent(importCurrentFile())}`;
    }
    return s;
  };

  // CollapsibleCard summary for the windows-saves card (~1905). Numerator
  // is fetched only, matching progressPct() (Swift's card summary adds
  // keptExisting; aligned here so the pill and the bar never disagree).
  const summary = () =>
    importBusy()
      ? importTotal() > 0
        ? `${Math.floor((importFetched() * 100) / importTotal())}% · importing`
        : "importing…"
      : stateLabel(state());

  const progressPct = () =>
    importTotal() > 0 ? Math.min(100, Math.max(0, (importFetched() * 100) / importTotal())) : 0;

  const probe = async (): Promise<"ready" | "foreign" | "none"> => {
    const r = await process.run("/usr/bin/curl", ["--noproxy", "*", "--max-time", "2", "-sS", "-w", "\n%{http_code}", "http://127.0.0.1:8080/json/version"], { timeoutMs: 4000 });
    if (r.code !== 0) return "none";
    const i = r.stdout.lastIndexOf("\n");
    try {
      const body = JSON.parse(r.stdout.slice(0, i)) as { webSocketDebuggerUrl?: unknown };
      return r.stdout.slice(i + 1).trim() === "200" && typeof body.webSocketDebuggerUrl === "string" ? "ready" : "foreign";
    } catch { return "foreign"; }
  };
  const steamRunning = async () => {
    for (const args of [["-x", "steam_osx"], ["-f", "/Applications/Steam.app"]]) {
      const r = await process.run("/usr/bin/pgrep", args);
      if (r.code === 0) return true;
      if (r.code !== 1) throw new Error("Steam process check failed");
    }
    return false;
  };
  const refresh = async () => {
    if (debugBusy() || importBusy()) return;
    try {
      const [p, running, detected] = await Promise.all([probe(), steamRunning(), detectedWindowsSaveCount()]);
      detectedText.set(detected !== null
        ? `${detected} Windows save files detected`
        : "Steam cloud cache not found — detected count unavailable");
      const next = p === "ready" ? "portReady" : p === "foreign" ? "portTaken" : running ? "runningNoPort" : "steamClosed";
      state.set(next);
      if (next !== "runningNoPort") restartConsented = false;
      debugText.set(next === "portReady" ? "Steam debug port ready" : next === "portTaken" ? "Port 8080 is in use by another application" : next === "runningNoPort" ? "Steam is running without debugging" : "Steam is not running");
    } catch (e) { state.set("failed"); debugText.set(`Steam probe failed: ${String(e)}`); }
  };
  let initialRefresh = false;
  effect(() => {
    if (initialRefresh) return;
    initialRefresh = true;
    void refresh();
  });

  const prepare = () => {
    if (debugBusy() || importBusy()) return;
    switch (state()) {
      case "portReady":
      case "portTaken":
      case "unknown":
      case "probing":
      case "failed":
        refresh(); // idempotent re-check / retry
        break;
      case "steamClosed":
        sheetModeRestart.set(false);
        sheetProgress.set("");
        showDebugSheet.set(true);
        break;
      case "runningNoPort":
        if (restartConsented) {
          runEnsure(true);
        } else {
          sheetModeRestart.set(true);
          sheetProgress.set("");
          showDebugSheet.set(true);
        }
        break;
    }
  };

  const confirmSheet = () => {
    if (debugBusy()) return;
    if (sheetModeRestart()) restartConsented = true;
    runEnsure(sheetModeRestart());
  };

  const dismissSheet = () => {
    // Closing the sheet never cancels Steam itself once the quit/launch
    // has begun; the background ensure keeps running and the card
    // re-probes when it lands.
    showDebugSheet.set(false);
  };

  const runEnsure = async (restart: boolean) => {
    if (debugBusy()) return;
    debugBusy.set(true);
    try {
      if (await probe() === "foreign") throw new Error("port 8080 is owned by another application");
      if (restart && await steamRunning()) {
        sheetProgress.set("asking Steam to quit… (up to 30 s)");
        await process.run("/usr/bin/osascript", ["-e", 'tell application "Steam" to quit']);
        const deadline = Date.now() + 30000;
        while (await steamRunning()) {
          if (Date.now() >= deadline) throw new Error("Steam did not quit within 30s — quit it manually");
          await new Promise<void>((resolve) => setTimeout(resolve, 500));
        }
      }
      sheetProgress.set("starting Steam with debugging… (up to 90 s)");
      const launched = await process.run("/usr/bin/open", ["-a", "Steam", "--args", "-cef-enable-debugging"]);
      if (launched.code !== 0) throw new Error(launched.stderr || "Could not start Steam");
      const deadline = Date.now() + 90000;
      while (await probe() !== "ready") {
        if (Date.now() >= deadline) throw new Error("Steam debug port did not come up within 90s");
        await new Promise<void>((resolve) => setTimeout(resolve, 1000));
      }
      debugBusy.set(false); showDebugSheet.set(false); sheetProgress.set("");
      await refresh();
    } catch (e) {
      debugBusy.set(false); showDebugSheet.set(false); sheetProgress.set("");
      state.set("failed"); failureText.set(String(e)); debugText.set(String(e)); restartConsented = false;
    }
  };

  const resetImportProgress = () => {
    // Clean progress reset on every terminal path (done/fail/cancel):
    // no stale bar or ETA survives into the next state.
    importFetched.set(0);
    importTotal.set(0);
    importBytes.set(0);
    importCurrentFile.set("");
    importKeptExisting.set(0);
    importRateFilesPerSec.set(null);
    importRateBytesPerSec.set(null);
    progressSamples = [];
    importStart = null;
  };

  let child: ChildProcess | null = null;
  let cancelled = false;
  const startImport = () => {
    if (props.localBusy() || importBusy() || debugBusy() || !canImport()) return;
    importBusy.set(true); importResult.set(""); importProgress.set("importing…");
    importFilesSeen = 0; importBuf = ""; resetImportProgress(); importStart = Date.now();
    lastImportFailed.set(false); cancelled = false;
    try {
      child = process.spawn(helper("steam-sync-wrapper"), ["import-cloud"], { lines: true });
      const onLine = (line: string) => { handleImportLine(line); if (!line.startsWith("@@") && line.trim()) importProgress.set(line); };
      child.on("stdout", onLine).on("stderr", onLine).on("exit", (exit) => {
        child = null; importBusy.set(false); importProgress.set(""); resetImportProgress();
        if (cancelled) { lastImportFailed.set(true); importResult.set("import cancelled — any snapshot taken is listed under Save Manager"); }
        else if (exit.code !== 0) { lastImportFailed.set(true); if (!importResult()) importResult.set(exit.error || `Import failed (${exit.code ?? exit.signal})`); }
        else if (!importResult()) importResult.set("Import completed. See Local saves for the results.");
        props.onImportFinished();
        void refresh();
      });
    } catch (e) { child = null; importBusy.set(false); importProgress.set(""); lastImportFailed.set(true); importResult.set(String(e)); }
  };

  const cancelImport = () => {
    if (!child) return;
    cancelled = true;
    child.kill();
  };

  // handleImportLine (~1122): parses the wrapper's @@ progress markers.
  // The rate is a ~10 s rolling
  // window, EMA-smoothed, and stays nil ("measuring speed…") until >=5
  // samples spanning >=1 s exist.
  const handleImportLine = (line: string) => {
    if (line.startsWith("@@ progress:keptExisting")) {
      const n = line.slice("@@ progress:keptExisting".length).trim();
      const parsed = Number.parseInt(n, 10);
      if (!Number.isNaN(parsed)) importKeptExisting.set(parsed);
    } else if (line.startsWith("@@ progress:detail")) {
      // @@ progress:detail fetched=N total=T bytes=B file=<name>
      const body = line.slice("@@ progress:detail".length);
      const fileAt = body.indexOf("file=");
      const fileName = fileAt >= 0 ? body.slice(fileAt + "file=".length) : "";
      for (const tok of body.split(" ")) {
        if (tok.startsWith("fetched=")) {
          const v = Number.parseInt(tok.slice("fetched=".length), 10);
          if (!Number.isNaN(v)) importFetched.set(v);
        } else if (tok.startsWith("total=")) {
          const v = Number.parseInt(tok.slice("total=".length), 10);
          if (!Number.isNaN(v)) importTotal.set(v);
        } else if (tok.startsWith("bytes=")) {
          const v = Number.parseInt(tok.slice("bytes=".length), 10);
          if (!Number.isNaN(v)) importBytes.set(v);
        }
      }
      importCurrentFile.set(
        fileName.startsWith("Nolla_Games_Noita/")
          ? fileName.slice("Nolla_Games_Noita/".length)
          : fileName,
      );
      const now = Date.now() / 1000;
      progressSamples.push({ time: now, fetched: importFetched(), bytes: importBytes() });
      progressSamples = progressSamples.filter((s) => s.time >= now - 30);
      if (progressSamples.length >= 5 && importFetched() >= 5) {
        const base = progressSamples.find((s) => s.time >= now - 10);
        if (base) {
          const dt = now - base.time;
          const df = importFetched() - base.fetched;
          if (dt >= 1.0 && df > 0) {
            const instF = df / dt;
            const instB = (importBytes() - base.bytes) / dt;
            const rf = importRateFilesPerSec();
            if (rf !== null) {
              importRateFilesPerSec.set(rf * 0.65 + instF * 0.35);
              importRateBytesPerSec.set(
                (importRateBytesPerSec() ?? instB) * 0.65 + instB * 0.35,
              );
            } else {
              importRateFilesPerSec.set(instF);
              importRateBytesPerSec.set(instB);
            }
          }
        }
      }
      importProgress.set("");
    } else if (line.startsWith("@@ progress:page")) {
      const n = line.slice("@@ progress:page".length).trim();
      importProgress.set(`page ${n} · ${importFilesSeen} file(s) downloaded`);
    } else if (line.startsWith("@@ progress:files")) {
      const n = Number.parseInt(line.slice("@@ progress:files".length).trim(), 10);
      if (!Number.isNaN(n)) importFilesSeen = n;
    } else if (line.startsWith("@@ state:snapshot")) {
      importProgress.set("snapshot taken — importing…");
    } else if (line.startsWith("@@ done:imported")) {
      const rest = line.slice("@@ done:imported".length).trim();
      const parts = rest === "" ? [] : rest.split(" ");
      const n = parts[0] ?? "?";
      let msg = `imported ${n} file(s)`;
      for (const p of parts) {
        if (p.startsWith("keptExisting=")) {
          const k = Number.parseInt(p.slice("keptExisting=".length), 10);
          if (!Number.isNaN(k) && k > 0) {
            importKeptExisting.set(k);
            msg += `; ${k} kept existing (CDN 404)`;
          }
        }
      }
      importResult.set(msg);
    } else if (line.includes("steam-sync: page ")) {
      importProgress.set(line.slice(line.indexOf("page ")));
    } else if (line.includes("download(s) failed")) {
      importResult.set(line);
    }
  };
  void importStart;
  void importBuf;

  const debugIsOrange = () => state() === "portTaken" || lastImportFailed();
  const prepareTitle = () =>
    debugBusy()
      ? "Working..."
      : state() === "steamClosed"
        ? "Start Steam (debug)"
        : state() === "runningNoPort"
          ? "Restart Steam (debug)"
          : "Prepare Steam (debug)";

  const statusTone = (): "ok" | "warn" | "muted" =>
    state() === "portReady"
      ? "ok"
      : state() === "portTaken" || state() === "failed"
        ? "warn"
        : "muted";

  return (
    <View class="gap-3">
      <GlassPanel class="p-4 gap-3">
        <View
          role="button"
          accessibilityLabel="Steam saves"
          accessibilityState={{ expanded: expanded() }}
          onPress={() => {
            animateCollapse();
            expanded.update((v) => !v);
          }}
          class="flex-row items-center gap-2.5 active:opacity-80"
          style={{ cursor: "pointer" }}
        >
          <Text class="text-[14px] font-semibold text-foreground">Steam saves</Text>
          <StatusPill text={summary()} tone={statusTone()} />
          <View style={{ flex: 1 }} />
          <Text class="text-[12px] text-muted-foreground">{expanded() ? "▾" : "▸"}</Text>
        </View>

        <If when={expanded()}>
          <View class="gap-3">
            <GlassDivider />
            <Text class="text-[12px] text-muted-foreground" style={{ lineHeight: 17 }}>
              Import your Windows saves from Steam Cloud. The import uses the Steam client in debug mode and snapshots your current saves first.
            </Text>
            <Text
              class="text-[12px]"
              style={{ color: debugIsOrange() ? WARNING : "#B8B0CE" }}
            >
              {debugText()}
            </Text>

            <If when={detectedText() !== ""}>
              <Text class="text-[12px] text-muted-foreground">{detectedText()}</Text>
            </If>

            <If when={importBusy() && importTotal() > 0}>
              <View class="gap-1.5">
                <Progress
                  value={progressPct()}
                  accessibilityLabel="Import progress"
                  trackClass="h-2 rounded-full bg-border"
                  indicatorClass="h-full rounded-full bg-primary"
                />
                <Text class="text-[12px] text-muted-foreground">{progressSummary()}</Text>
              </View>
            </If>

            <If when={importProgress() !== ""}>
              <Text class="text-[12px] text-muted-foreground">{importProgress()}</Text>
            </If>

            <If when={importResult() !== "" && !importBusy()}>
              <View
                class="px-3 py-2"
                style={{
                  borderRadius: 10,
                  backgroundColor: "rgba(255,255,255,0.05)",
                  borderWidth: 1,
                  borderColor: "rgba(255,255,255,0.09)",
                }}
              >
                <Text
                  class="text-[12px]"
                  style={{ color: lastImportFailed() ? WARNING : "#EFEDF5" }}
                >
                  {importResult()}
                </Text>
              </View>
            </If>

            <View class="flex-row items-center gap-2">
              <If when={debugBusy()}>
                <Text class="text-[12px] text-muted-foreground">Working…</Text>
              </If>
              {/* State-dynamic bar (owner feedback): irrelevant buttons are
                  hidden entirely, not shown disabled — space matters. */}
              <If when={importBusy() || state() === "portReady"}>
                <GlassButton
                  title={importBusy() ? "Importing..." : "Import Windows saves"}
                  primary
                  size="sm"
                  disabled={props.localBusy() || importBusy() || debugBusy()}
                  onPress={startImport}
                />
                <If when={importBusy()}>
                  <GlassButton title="Cancel" size="sm" onPress={cancelImport} />
                </If>
                <If when={!importBusy()}>
                  <GlassButton
                    title="Refresh"
                    size="sm"
                    disabled={debugBusy()}
                    onPress={refresh}
                  />
                </If>
              </If>
              <If when={!importBusy() && state() !== "portReady"}>
                <GlassButton
                  title={prepareTitle()}
                  primary
                  size="sm"
                  disabled={debugBusy()}
                  onPress={prepare}
                />
              </If>
            </View>

            <Text class="text-[12px] text-muted-foreground" style={{ lineHeight: 17 }}>
              Sign in through the Steam client for imports. The separate Steam Cloud account below is optional and is used by the cloud tools.
            </Text>
            <SteamCloudSurface initiallyExpanded={false} />
          </View>
        </If>
      </GlassPanel>

      <Dialog
        open={showDebugSheet()}
        role="dialog"
        accessibilityLabel={
          sheetModeRestart() ? "Restart Steam with debugging?" : "Start Steam with debugging?"
        }
        onOpenChange={(e) => {
          if (!e.open) dismissSheet();
        }}
      >
        <GlassPanel class="p-5 gap-3" accent>
          <View style={{ width: 420 }} class="gap-3">
            <If when={sheetModeRestart()}>
              <View class="gap-2">
                <Text class="text-[15px] font-semibold text-foreground">
                  Restart Steam with debugging?
                </Text>
                <Text class="text-[12px] text-muted-foreground" style={{ lineHeight: 17 }}>
                  NoitaForge reads Steam's cloud save pages through Steam's built-in browser
                  (the CEF debug port, 127.0.0.1:8080). Steam is running, but it wasn't
                  started with -cef-enable-debugging, and the port only opens at launch.
                  Pressing Restart asks Steam to quit gracefully, relaunches it with
                  debugging, and waits until it answers (up to ~2 minutes). Nothing is
                  deleted; anything Steam is downloading continues after the relaunch.
                  NoitaForge never force-quits Steam — if it doesn't close by itself within
                  30 s, quit it manually and press Prepare again.
                </Text>
              </View>
            </If>
            <If when={!sheetModeRestart()}>
              <View class="gap-2">
                <Text class="text-[15px] font-semibold text-foreground">
                  Start Steam with debugging?
                </Text>
                <Text class="text-[12px] text-muted-foreground" style={{ lineHeight: 17 }}>
                  Steam isn't running. NoitaForge will start it with
                  -cef-enable-debugging and wait until the debug port answers (a first
                  launch or an update can take up to 90 s).
                </Text>
              </View>
            </If>

            <If when={debugBusy()}>
              <View class="gap-1.5">
                <Text class="text-[12px] text-foreground">
                  {sheetProgress() === "" ? "working…" : sheetProgress()}
                </Text>
                <Text class="text-[12px] text-muted-foreground">
                  Steam is already closing or starting — closing this sheet doesn't stop
                  it; the card re-checks when it finishes.
                </Text>
              </View>
            </If>

            <GlassDivider />

            <View class="flex-row items-center justify-end gap-2">
              <GlassButton title="Not now" size="sm" onPress={dismissSheet} />
              <GlassButton
                title={
                  debugBusy()
                    ? "Working..."
                    : sheetModeRestart()
                      ? "Restart Steam"
                      : "Start Steam"
                }
                primary
                size="sm"
                disabled={debugBusy()}
                onPress={confirmSheet}
              />
            </View>
          </View>
        </GlassPanel>
      </Dialog>
    </View>
  );
}
