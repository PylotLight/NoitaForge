import { signal, Text, View } from "nsh";
import { Dialog, Progress } from "nsh/base";
import { GlassButton, GlassPanel } from "../components/Glass";

// Windows Saves import, ported from SteamImportModel (~871) and
// SteamDebugSheet (~1560) in tools/setup_gui/SetupApp.swift, with the card
// UI (and its state-dynamic button bar) from ContentView (~1902). State
// fields mirror the Swift model 1:1, including the import-progress parsing
// (the @@ markers from the GUI protocol) and the progress-summary format.
// STUB: the real wiring is not in yet — refresh() does not probe Steam's
// CEF debug port (127.0.0.1:8080), check for a running Steam process, or
// count remotecache.vdf entries (steam_sync_core.swift); prepare()/
// runEnsure() do not launch/restart Steam, and startImport() does not spawn
// the steam-sync-wrapper import-cloud subprocess. Those handlers keep the
// Swift control flow and terminal states, then surface a stub message.

type SteamDebugState =
  | "unknown"
  | "probing"
  | "portReady"
  | "steamClosed"
  | "runningNoPort"
  | "portTaken"
  | "failed";

const PROBE_STUB =
  "Steam debug-port probing is not wired in the NSH port yet (stub) — use the Swift app for now.";
const ENSURE_STUB =
  "Preparing Steam is not wired in the NSH port yet (stub) — start Steam manually with: open -a Steam --args -cef-enable-debugging";
const IMPORT_STUB =
  "Windows-saves import is not wired in the NSH port yet (stub) — use the steam-sync wrapper (swift tools/build.swift gui) for now.";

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

export function SteamImportSurface() {
  // SteamImportModel state.
  const state = signal<SteamDebugState>("unknown");
  const failureText = signal(""); // the .failed(String) payload
  const debugText = signal("checking Steam's debug port…");
  const debugBusy = signal(false); // ensure/launch/restart in flight
  const showDebugSheet = signal(false);
  const sheetModeRestart = signal(true); // true = restart copy, false = start copy
  const sheetProgress = signal("");
  const importBusy = signal(false);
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

  // CollapsibleCard summary for the windows-saves card (~1905).
  const summary = () =>
    importBusy()
      ? importTotal() > 0
        ? `${Math.floor(((importFetched() + importKeptExisting()) * 100) / importTotal())}% · importing`
        : "importing…"
      : stateLabel(state());

  const progressPct = () =>
    importTotal() > 0 ? Math.min(100, Math.max(0, (importFetched() * 100) / importTotal())) : 0;

  // Stub for refresh(): Swift probes steamDebugProbe() (8080 CDP shape),
  // steamAppRunning() and steamDetectedWindowsSaveCount() off-thread, then
  // applyProbe() maps them onto state/debugText/detectedText. The NSH port
  // reads nothing yet; the state stays .unknown ("checking") and the text
  // says so. (Swift also re-probes on a 3 s timer and on app activation;
  // omitted with the probe itself.)
  const refresh = () => {
    if (debugBusy() || importBusy()) return;
    debugText.set(PROBE_STUB);
  };
  refresh();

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

  // Stub for runEnsure(): Swift runs ensureSteamDebugPort off-thread
  // (graceful quit within 30 s, never a force-quit; launch with
  // -cef-enable-debugging, wait up to 90 s), streaming progress into
  // sheetProgress/debugText, then finishEnsure() lands the terminal state.
  const runEnsure = (restart: boolean) => {
    if (debugBusy()) return;
    debugBusy.set(true);
    sheetProgress.set(
      restart
        ? "asking Steam to quit… (up to 30 s)"
        : "starting Steam with -cef-enable-debugging… (up to 90 s)",
    );
    // TODO: ensureSteamDebugPort(allowRestart: restart), then
    // finishEnsure(failure): on failure state = .failed(msg) and
    // restartConsented clears; on success re-probe via refresh().
    debugBusy.set(false);
    showDebugSheet.set(false);
    sheetProgress.set("");
    state.set("failed");
    failureText.set(ENSURE_STUB);
    debugText.set(ENSURE_STUB);
    restartConsented = false;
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

  // Stub for startImport(): Swift spawns `steam-sync-wrapper import-cloud`
  // (plus --restart-steam-debug when consented) with
  // NOITAFORGE_GUI_PROTOCOL=1 and parses its @@ markers off the pipe. The
  // reset below mirrors Swift's; the spawn/stream is the TODO.
  const startImport = () => {
    if (importBusy() || debugBusy() || !canImport()) return;
    importBusy.set(true);
    importResult.set("");
    importProgress.set("importing…");
    importFilesSeen = 0;
    importBuf = "";
    resetImportProgress();
    importStart = Date.now();
    lastImportFailed.set(false);
    // TODO: spawn the wrapper, feed stdout lines to handleImportLine(),
    // and land finishImport() on exit (then refresh the save manager).
    importBusy.set(false);
    importProgress.set("");
    resetImportProgress();
    lastImportFailed.set(true);
    importResult.set(IMPORT_STUB);
  };

  const cancelImport = () => {
    if (!importBusy()) return;
    // Swift SIGTERMs the wrapper, whose termination handler lands
    // finishImport() and rewrites this message; the stub has no process
    // in flight, so it lands the same terminal state directly.
    importBusy.set(false);
    importProgress.set("");
    resetImportProgress();
    lastImportFailed.set(true);
    importResult.set(
      "import cancelled — any snapshot taken is listed under Save Manager",
    );
  };

  // handleImportLine (~1122): parses the wrapper's @@ progress markers.
  // Kept ready for the subprocess stub above; the rate is a ~10 s rolling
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
  // Referenced by the (stubbed) import stream; kept for the wiring TODO.
  void handleImportLine;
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

  return (
    <View class="gap-3">
      <GlassPanel class="p-3 gap-2">
        <View
          role="button"
          accessibilityLabel="Windows Saves"
          onPress={() => expanded.update((v) => !v)}
          class="flex-row items-center gap-2 active:opacity-80"
        >
          <View
            class="h-2 w-2 rounded-full"
            style={{
              backgroundColor:
                state() === "portReady"
                  ? "#22C55E"
                  : state() === "portTaken" || state() === "failed"
                    ? "#F59E0B"
                    : "#9C94B4",
            }}
          />
          <Text class="text-[13px] font-semibold text-foreground">Windows Saves</Text>
          <Text class="text-[11px] text-muted-foreground">{summary()}</Text>
          <View style={{ flex: 1 }} />
          <Text class="text-[10px] text-muted-foreground">{expanded() ? "▾" : "▸"}</Text>
        </View>

        <If when={expanded()}>
          <View class="gap-2">
            <Text
              class="text-[11px]"
              style={{ color: debugIsOrange() ? "#F59E0B" : "#9C94B4" }}
            >
              {debugText()}
            </Text>

            <If when={detectedText() !== ""}>
              <Text class="text-[10px] text-muted-foreground">{detectedText()}</Text>
            </If>

            <If when={importBusy() && importTotal() > 0}>
              <View class="gap-1">
                <Progress
                  value={progressPct()}
                  accessibilityLabel="Import progress"
                  trackClass="h-2 rounded-full bg-border"
                  indicatorClass="h-full rounded-full bg-primary"
                />
                <Text class="text-[10px] text-muted-foreground">{progressSummary()}</Text>
              </View>
            </If>

            <If when={importProgress() !== ""}>
              <Text class="text-[11px] text-muted-foreground">{importProgress()}</Text>
            </If>

            <If when={importResult() !== "" && !importBusy()}>
              <Text
                class="text-[11px]"
                style={{ color: lastImportFailed() ? "#F59E0B" : "#9C94B4" }}
              >
                {importResult()}
              </Text>
            </If>

            <View class="flex-row items-center gap-2">
              <If when={debugBusy()}>
                <Text class="text-[11px] text-muted-foreground">Working…</Text>
              </If>
              {/* State-dynamic bar (owner feedback): irrelevant buttons are
                  hidden entirely, not shown disabled — space matters. */}
              <If when={importBusy() || state() === "portReady"}>
                <GlassButton
                  title={importBusy() ? "Importing..." : "Import Windows saves"}
                  primary
                  disabled={importBusy() || debugBusy()}
                  onPress={startImport}
                />
                <If when={importBusy()}>
                  <GlassButton title="Cancel" onPress={cancelImport} />
                </If>
                <If when={!importBusy()}>
                  <GlassButton
                    title="Refresh"
                    disabled={debugBusy()}
                    onPress={refresh}
                  />
                </If>
              </If>
              <If when={!importBusy() && state() !== "portReady"}>
                <GlassButton
                  title={prepareTitle()}
                  primary
                  disabled={debugBusy()}
                  onPress={prepare}
                />
              </If>
            </View>

            <Text class="text-[10px] text-muted-foreground">
              {importBusy() || state() === "portReady"
                ? "Snapshots the current save first, then imports the Windows AutoCloud saves. NoitaForge never force-quits Steam."
                : "Prepare Steam to enable import. NoitaForge never force-quits it."}
            </Text>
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
        <GlassPanel class="p-4 gap-3" accent>
          <View style={{ width: 460 }} class="gap-3">
            <If when={sheetModeRestart()}>
              <View class="gap-2">
                <Text class="text-[15px] font-semibold text-foreground">
                  Restart Steam with debugging?
                </Text>
                <Text class="text-[11px] text-muted-foreground">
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
                <Text class="text-[11px] text-muted-foreground">
                  Steam isn't running. NoitaForge will start it with
                  -cef-enable-debugging and wait until the debug port answers (a first
                  launch or an update can take up to 90 s).
                </Text>
              </View>
            </If>

            <If when={debugBusy()}>
              <View class="gap-2">
                <Text class="text-[11px] text-muted-foreground">
                  {sheetProgress() === "" ? "working…" : sheetProgress()}
                </Text>
                <Text class="text-[10px] text-muted-foreground">
                  Steam is already closing or starting — closing this sheet doesn't stop
                  it; the card re-checks when it finishes.
                </Text>
              </View>
            </If>

            <View class="flex-row items-center gap-2">
              <GlassButton
                title={
                  debugBusy()
                    ? "Working..."
                    : sheetModeRestart()
                      ? "Restart Steam"
                      : "Start Steam"
                }
                primary
                disabled={debugBusy()}
                onPress={confirmSheet}
              />
              <GlassButton title="Not now" onPress={dismissSheet} />
            </View>
          </View>
        </GlassPanel>
      </Dialog>
    </View>
  );
}
