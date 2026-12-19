import { Picker, effect, signal, Text, View } from "nsh";
import type { JSX } from "nsh/jsx-runtime";
import { Window } from "nsh/desktop";
import { Input } from "nsh/base";
import * as fs from "fs/promises";
import process from "process";
import type { ChildProcess } from "process";
import { BODY_TEXT, animateSwap, Eyebrow, GlassButton, SubtleAction, WARNING } from "../components/Glass";
import { BuildProgress, WizardProgress, WizardStepCard } from "../components/Wizard";
import { helper } from "../tools";
import { BackendsSurface } from "./backends";
import { SteamCloudSurface } from "./steamCloud";

const descriptions = [
  ["Welcome", "NoitaForge builds a Mac app from your own licensed copy of Noita. Have your Steam or GOG copy ready."],
  ["Game files", "Use an existing Noita folder, a GOG offline installer, or download the Windows files through Steam."],
  ["Backends and FMOD", "The default graphics and audio backends work without any extra downloads. You can change them here or add the optional FMOD fallback."],
  ["Build and install", "NoitaForge verifies your files, builds the runtime, then installs Noita.app in your Applications folder. The first build can take several minutes."],
  ["Steam Cloud", "Optional: sign in for the Steam Cloud tools, or continue to Play. You can manage your Steam account and import Windows saves later in Save Manager."],
  ["Play", "Noita is installed in ~/Applications. You can also launch it from Finder or Spotlight."],
] as const;

const [welcome, game, backends, build, cloud, play] = descriptions.map((_, index) => index);
const gameApp = `${process.env.HOME}/Applications/Noita.app`;
type Source = { kind: "folder" | "gog"; path: string } | { kind: "steam" };
type Pick = "folder" | "gog" | "fmod";
type SteamStatus = "checking" | "installed" | "downloaded" | "missing" | "unavailable";

// One pending question from the setup tool's @@ protocol (tools/wizard.swift
// PROTOCOL mode): the tool blocks on stdin until the UI answers with exactly
// one line. `pendingAsk` holds it until `answerAsk` writes that line.
type PendingAsk =
  | { kind: "text"; prompt: string }
  | { kind: "confirm"; prompt: string }
  | { kind: "choice"; prompt: string; options: string[] }
  | { kind: "explain"; title: string; body: string; url: string; ext: string; skip: boolean }
  | { kind: "pickdir"; prompt: string }
  | { kind: "pickfile"; prompt: string };

// The shell owns this so switching tabs doesn't lose the setup choices or a running build.
export function createWizard(options?: {
  /** Skip spawning the setup tool: a test feeds the protocol lines by
   *  hand (`feedSetup`), so nothing races the real child's output. */
  dryRun?: boolean;
}) {
  const step = signal(welcome);
  const source = signal<Source | null>(null);
  const fmodPath = signal("");
  const fmodRequested = signal(false);
  const installed = signal(false);
  const finished = signal(false);
  const running = signal(false);
  const picking = signal(false);
  const launching = signal(false);
  const error = signal("");
  const status = signal("");
  // The build step's own progress: which phase of the guided run the
  // setup tool is in, and the engine's percentage while it builds.
  const buildPhase = signal<"prepare" | "build" | "install">("prepare");
  const buildPct = signal<number | null>(null);
  const buildStage = signal("");
  const steamStatus = signal<SteamStatus | null>(null);
  const openingSteam = signal(false);
  const steamCommand = signal("");
  const pendingAsk = signal<PendingAsk | null>(null);
  const askDraft = signal("");
  let child: ChildProcess | null = null;
  let cancelled = false;
  let lastError = "";
  const fmodSetup = {
    requested: fmodRequested,
    request: () => fmodRequested.set(true),
    clear: () => {
      if (fmodPath()) finished.set(false);
      fmodRequested.set(false);
      fmodPath.set("");
    },
  };
  const needsFMODInstaller = () => fmodRequested() && !fmodPath();

  void fs.exists(`${gameApp}/Contents/MacOS/Noita`).then((exists) => {
    if (exists) installed.set(true);
  }).catch(() => {});

  const go = (next: number) => {
    if (running() || picking() || next === step() || next < 0 || next >= descriptions.length) return;
    animateSwap();
    error.set("");
    step.set(next);
  };

  // Answer the pending @@ question with exactly one line on the child's
  // stdin, then clear it. In dryRun/test mode there is no child: the ask is
  // recorded in `pendingAsk` and answering just clears it, never crashing.
  const answerAsk = (value: string) => {
    pendingAsk.set(null);
    askDraft.set("");
    if (!child) return;
    try { child.write(`${value}\n`); } catch (e) { error.set(String(e)); }
  };

  // @@pickdir: the wizard's own --pick folder returns a real path (the NSH
  // Picker only yields file names, never absolute paths), so use it.
  const answerPickDir = async () => {
    try {
      const result = await process.run(helper("wizard"), ["--pick", "folder"], { timeoutMs: 600_000 });
      if (result.code !== 0) throw new Error(result.stderr || "Could not open the picker.");
      answerAsk(result.stdout.replace(/\r?\n$/, ""));
    } catch (e) { error.set(String(e)); }
  };

  // @@pickfile / @@explain file choice: the NSH Picker yields only a file
  // name (no absolute path), so this answers with the picked name; the
  // manual path input beside it is the way to give a real path.
  const answerPickFile = async (ext?: string) => {
    try {
      const picked = await Picker.pickFiles(
        ext ? { filters: [{ name: ext, extensions: [ext] }] } : undefined,
      );
      if (picked[0]) answerAsk(picked[0].name);
    } catch (e) { error.set(String(e)); }
  };

  const pick = async (kind: Pick) => {
    if (running() || picking()) return;
    picking.set(true);
    error.set("");
    try {
      const result = await process.run(helper("wizard"), ["--pick", kind], { timeoutMs: 600_000 });
      if (result.code !== 0) throw new Error(result.stderr || "Could not open the picker.");
      const path = result.stdout.replace(/\r?\n$/, "");
      if (!path) return;
      if (kind === "gog" && !/\.(exe|zip)$/i.test(path)) throw new Error("Choose a GOG .exe or .zip installer.");
      if (kind === "fmod" && !/\.dmg$/i.test(path)) throw new Error("Choose an FMOD .dmg installer.");
      if (kind === "fmod") fmodPath.set(path);
      else source.set({ kind, path });
      finished.set(false);
    } catch (e) {
      error.set(String(e));
    } finally {
      picking.set(false);
    }
  };

  const open = async (target: string) => {
    error.set("");
    try {
      const result = await process.run("/usr/bin/open", [target]);
      if (result.code !== 0) error.set(result.stderr.trim() || `Could not open ${target}.`);
    } catch (e) { error.set(String(e)); }
  };

  const launch = async () => {
    if (!installed() || launching()) return;
    launching.set(true);
    try { await open(gameApp); }
    finally { launching.set(false); }
  };

  const checkSteam = async () => {
    if (steamStatus() === "checking") return;
    error.set("");
    steamStatus.set("checking");
    try {
      const result = await process.run(helper("wizard"), ["--steam-status"], { timeoutMs: 5000 });
      const status = result.stdout.trim();
      if (result.code === 0 && (status === "installed" || status === "downloaded" || status === "missing")) {
        steamStatus.set(status);
        return;
      }
    } catch {
      // The setup tool will check again during the build if the probe fails.
    }
    steamStatus.set("unavailable");
  };

  const watchSteam = () => {
    let ended = false;
    try {
      const watcher = process.spawn(helper("wizard"), ["--watch-steam-download"]);
      let message = "";
      watcher.on("stderr", (text) => { message += text; }).on("exit", ({ code, error: exitError }) => {
        if (ended) return;
        ended = true;
        if (code !== 0) {
          error.set(exitError || message.trim() || "Couldn't watch the Steam download. Check Steam and try again.");
          return;
        }
        error.set("");
        steamStatus.set("downloaded");
        Window.get("main")?.focus();
      });
      return () => {
        if (ended) return;
        ended = true;
        watcher.kill();
      };
    } catch (e) {
      error.set(String(e));
    }
  };

  const openSteamConsole = async () => {
    if (openingSteam()) return;
    openingSteam.set(true);
    error.set("");
    try {
      const result = await process.run(helper("wizard"), ["--open-steam-console"]);
      if (result.code !== 0) error.set(result.stderr.trim() || "Could not open the Steam console.");
    } catch (e) {
      error.set(String(e));
    } finally {
      openingSteam.set(false);
    }
  };

  // One line of the setup tool's protocol, however it arrives (the real
  // child's stdout, or a test feeding the seam).
  const feedSetup = (line: string) => {
    const [kind, ...parts] = line.split(" ");
    const payload = parts.join(" ");
    if (kind === "@@steam") steamCommand.set(payload);
    else if (kind === "@@steamclosed") steamCommand.set("");
    else if (kind === "@@steamstat") status.set(payload);
    else if (kind === "@@phase") {
      buildPhase.set(payload === "build" || payload === "install" ? payload : "prepare");
      buildPct.set(null);
      buildStage.set("");
    } else if (kind === "@@build") {
      const pct = Number(parts[0]);
      const stage = parts.slice(1).join(" ");
      buildPhase.set("build");
      buildPct.set(Number.isFinite(pct) ? Math.max(0, Math.min(100, pct)) : null);
      buildStage.set(stage);
      // Never render a non-numeric percentage ("NaN%"): fall back to the
      // stage text alone when the first token is not a number.
      status.set(Number.isFinite(pct) ? `Building: ${pct}% · ${stage}` : stage ? `Building: ${stage}` : "Building…");
    } else if (kind === "@@text") {
      pendingAsk.set({ kind: "text", prompt: payload });
      askDraft.set("");
    } else if (kind === "@@confirm") {
      pendingAsk.set({ kind: "confirm", prompt: payload.replace(/\\n/g, "\n") });
      askDraft.set("");
    } else if (kind === "@@choice") {
      const parts = payload.split("||");
      if (parts.length > 1) { pendingAsk.set({ kind: "choice", prompt: parts[0] ?? "", options: parts.slice(1) }); askDraft.set(""); }
    } else if (kind === "@@explain") {
      const parts = payload.split("||");
      if (parts.length >= 4) {
        pendingAsk.set({ kind: "explain", title: parts[0] ?? "", body: parts[1] ?? "", url: parts[2] ?? "", ext: parts[3] ?? "", skip: parts.length < 5 || parts[4] === "skip" });
        askDraft.set("");
      }
    } else if (kind === "@@pickdir") {
      pendingAsk.set({ kind: "pickdir", prompt: payload });
      askDraft.set("");
    } else if (kind === "@@pickfile") {
      pendingAsk.set({ kind: "pickfile", prompt: payload });
      askDraft.set("");
    } else if (line.startsWith("first-run: ")) status.set(line.slice(11));
  };

  const start = async () => {
    const choice = source();
    if (!choice || running() || needsFMODInstaller()) return;
    const args = ["--guided"];
    if (choice.kind === "steam") args.push("--steam-depot");
    else args.push(choice.kind === "folder" ? "--game-dir" : "--gog", choice.path);
    if (fmodPath()) args.push("--fmod", fmodPath());
    status.set("Checking your game files…");
    error.set("");
    lastError = "";
    cancelled = false;
    pendingAsk.set(null);
    askDraft.set("");
    buildPhase.set("prepare");
    buildPct.set(null);
    buildStage.set("");
    running.set(true);
    if (options?.dryRun) return;

    try {
      // `await` is a no-op on the real child (a plain value) and unwraps
      // the promise a test's stand-in answers with.
      const spawned = process.spawn(helper("wizard"), args, {
        stdin: "pipe",
        lines: true,
        cwd: `${process.env.HOME}/Library/Application Support/noitaforge`,
      });
      const proc = await spawned;
      child = proc;
      proc.on("stdout", feedSetup).on("stderr", (line) => {
        if (line.trim()) lastError = line;
      }).on("exit", ({ code, error: exitError }) => {
        child = null;
        running.set(false);
        pendingAsk.set(null);
        steamCommand.set("");
        if (cancelled) status.set("Setup stopped.");
        else if (code === 0) {
          installed.set(true);
          fmodSetup.clear();
          finished.set(true);
          go(cloud);
        } else {
          error.set(exitError || lastError || `Setup stopped (exit ${code ?? "unknown"}).`);
        }
      });
    } catch (e) {
      child = null;
      running.set(false);
      error.set(`Could not start the setup tool: ${String(e)}`);
    }
  };

  return {
    step, source, fmodPath, fmodSetup, needsFMODInstaller, installed, finished, running, picking, launching, error, status,
    buildPhase, buildPct, buildStage,
    steamStatus, openingSteam, steamCommand, go, pick, open, start, launch,
    checkSteam, watchSteam, openSteamConsole, feedSetup,
    pendingAsk, askDraft, answerAsk, answerPickDir, answerPickFile,
    selectSteam: () => {
      if (source()?.kind !== "steam") finished.set(false);
      source.set({ kind: "steam" });
      error.set("");
      void checkSteam();
    },
    removeFMOD: () => {
      fmodPath.set("");
      finished.set(false);
    },
    cancel: () => {
      if (!child || cancelled) return;
      cancelled = true;
      status.set("Stopping setup…");
      child.kill();
    },
  };
}

function Note(props: { children: JSX.Element; warning?: boolean }) {
  return (
    <Text class="text-[13px]" style={{ lineHeight: 19, color: props.warning ? WARNING : BODY_TEXT }}>
      {props.children}
    </Text>
  );
}

export function WizardSurface(props: { setup: ReturnType<typeof createWizard> }) {
  const s = props.setup;
  const step = s.step;
  effect(() => {
    if (step() === game && s.source()?.kind === "steam" && s.steamStatus() === "installed") {
      return s.watchSteam();
    }
  });
  const sourceLabel = () => {
    const source = s.source();
    if (!source) return "";
    return source.kind === "steam" ? "Steam Windows download" : source.path;
  };
  // Pending-ask accessors (the `If` child receives the `when` value, so the
  // ask is read through these instead).
  const askKind = () => s.pendingAsk()?.kind;
  const askPrompt = () => {
    const a = s.pendingAsk();
    return a ? (a.kind === "explain" ? a.title : a.prompt) : "";
  };
  const askOptions = (): string[] => {
    const a = s.pendingAsk();
    return a?.kind === "choice" ? a.options : [];
  };
  const askExplain = () => {
    const a = s.pendingAsk();
    return a?.kind === "explain" ? a : null;
  };

  return (
    <View class="gap-3.5">
      <View class="gap-1.5">
        <Eyebrow text="First run" />
        <Text class="text-[22px] font-bold text-foreground">Set up Noita</Text>
      </View>
      <WizardProgress step={step} total={descriptions.length} />
      <WizardStepCard
        stepIndex={step()}
        totalSteps={descriptions.length}
        title={descriptions[step()][0]}
        body={descriptions[step()][1]}
      >
        <If when={step() === welcome && s.installed()}>
          <GlassButton title="Open installed Noita" primary disabled={s.launching()} onPress={s.launch} />
        </If>
        <If when={step() === game}>
          <View class="flex-row gap-2">
            <GlassButton title="Choose a folder" disabled={s.picking()} onPress={() => s.pick("folder")} />
            <GlassButton title="Choose GOG installer" disabled={s.picking()} onPress={() => s.pick("gog")} />
            <GlassButton title="Download with Steam" disabled={s.picking()} onPress={s.selectSteam} />
          </View>
          <If when={s.source() !== null}>
            <Note>{`Selected: ${sourceLabel()}`}</Note>
          </If>
          <If when={s.source()?.kind === "steam"}>
            <If when={s.steamStatus() === "checking"}>
              <Note>Checking for Steam…</Note>
            </If>
            <If when={s.steamStatus() === "installed"}>
              <Note>Open the Steam console, paste the command from your clipboard, and press Return. NoitaForge will bring this window forward when the download is ready.</Note>
              <View class="flex-row gap-2 items-center">
                <GlassButton title="Open Steam console" size="sm" disabled={s.openingSteam()} onPress={s.openSteamConsole} />
                <SubtleAction title="Check again" onPress={s.checkSteam} />
              </View>
              <Note>Waiting for the Steam download to finish…</Note>
            </If>
            <If when={s.steamStatus() === "downloaded"}>
              <View accessibilityLiveRegion="polite">
                <Note>Steam download complete. Ready for the next step.</Note>
              </View>
            </If>
            <If when={s.steamStatus() === "missing"}>
              <Note>Steam for Mac wasn’t found. Install it and sign in to the account that owns Noita, then check again.</Note>
              <View class="flex-row gap-2">
                <SubtleAction title="Get Steam for Mac" onPress={() => s.open("https://store.steampowered.com/about/")} />
                <SubtleAction title="Check again" onPress={s.checkSteam} />
              </View>
            </If>
            <If when={s.steamStatus() === "unavailable"}>
              <Note>Couldn’t check for Steam. Try again, or continue and setup will check before starting the build.</Note>
              <SubtleAction title="Check again" onPress={s.checkSteam} />
            </If>
          </If>
        </If>
        <If when={step() === backends}>
          <BackendsSurface fmodSetup={s.fmodSetup} embedded>
            <View class="gap-2">
              <Note>Download the FMOD Studio API 2.01.x Mac installer and choose its DMG to use FMOD Dylib.</Note>
              <View class="flex-row gap-2 items-center">
                <SubtleAction title="FMOD downloads" onPress={() => s.open("https://www.fmod.com/download")} />
                <GlassButton title="Choose FMOD installer" size="sm" disabled={s.picking()} onPress={() => {
                  s.fmodSetup.request();
                  void s.pick("fmod");
                }} />
                <If when={s.fmodPath() !== ""}>
                  <SubtleAction title="Remove installer" onPress={s.removeFMOD} />
                </If>
              </View>
              <If when={s.fmodPath() !== ""}><Note>{s.fmodPath()}</Note></If>
            </View>
          </BackendsSurface>
        </If>
        <If when={step() === build}>
          <Note>{`Game source: ${sourceLabel()}`}</Note>
          <If when={s.running()}>
            <View class="gap-1.5">
              <BuildProgress pct={s.buildPct} />
              <Text class="text-[12px]" style={{ color: BODY_TEXT }}>
                {s.buildPct() !== null ? `${s.buildPct()}% · ${s.buildStage()}` : s.status()}
              </Text>
            </View>
          </If>
          <If when={!s.running() && s.status() !== ""}><Note>{s.status()}</Note></If>
          <If when={s.steamCommand() !== ""}>
            <Note>In Steam’s Console tab, paste the command already on your clipboard, then press Return. Setup continues when the files arrive.</Note>
            <Text class="font-mono text-[12px] text-foreground">{s.steamCommand()}</Text>
            <GlassButton title="Open Steam console" size="sm" disabled={s.openingSteam()} onPress={s.openSteamConsole} />
          </If>
          <If when={s.running() && s.steamCommand() !== ""}>
            <SubtleAction title="Cancel Steam setup" onPress={s.cancel} />
          </If>
        </If>
        <If when={step() === cloud}><SteamCloudSurface /></If>
        <If when={s.pendingAsk() !== null}>
          <View class="gap-2 p-2.5" style={{ borderRadius: 10, backgroundColor: "rgba(255,255,255,0.05)", borderWidth: 1, borderColor: "rgba(255,255,255,0.09)" }}>
            <If when={askKind() === "text" || askKind() === "pickdir" || askKind() === "pickfile"}>
              <Text class="text-[13px] font-semibold text-foreground">{askPrompt()}</Text>
              <Input
                accessibilityLabel="Wizard answer"
                class="px-3 py-2 rounded-(--radius) bg-muted border border-border"
                placeholder="Type your answer…"
                value={s.askDraft()}
                autoCapitalize="none"
                autoCorrect={false}
                onChange={(e) => s.askDraft.set(e.value)}
                onSubmit={() => s.answerAsk(s.askDraft())}
              />
              <View class="flex-row gap-2">
                <GlassButton title="Send" size="sm" onPress={() => s.answerAsk(s.askDraft())} />
                <If when={askKind() === "pickdir"}>
                  <GlassButton title="Choose folder…" size="sm" onPress={() => void s.answerPickDir()} />
                </If>
                <If when={askKind() === "pickfile"}>
                  <GlassButton title="Choose file…" size="sm" onPress={() => void s.answerPickFile()} />
                </If>
              </View>
            </If>
            <If when={askKind() === "confirm"}>
              <Text class="text-[13px] font-semibold text-foreground">{askPrompt()}</Text>
              <View class="flex-row gap-2">
                <GlassButton title="Yes" size="sm" onPress={() => s.answerAsk("y")} />
                <GlassButton title="No" size="sm" onPress={() => s.answerAsk("n")} />
              </View>
            </If>
            <If when={askKind() === "choice"}>
              <Text class="text-[13px] font-semibold text-foreground">{askPrompt()}</Text>
              <Each of={askOptions()}>
                {(option) => <GlassButton title={option()} size="sm" onPress={() => s.answerAsk(option())} />}
              </Each>
            </If>
            <If when={askExplain() !== null}>
              <Text class="text-[13px] font-semibold text-foreground">{askExplain()?.title}</Text>
              <Text class="text-[12px] text-muted-foreground">{askExplain()?.body}</Text>
              <View class="flex-row gap-2">
                <SubtleAction title="Open the download page" onPress={() => s.open(askExplain()?.url ?? "")} />
                <GlassButton title="Choose the downloaded file…" size="sm" onPress={() => void s.answerPickFile(askExplain()?.ext)} />
              </View>
              <Input
                accessibilityLabel="Wizard answer"
                class="px-3 py-2 rounded-(--radius) bg-muted border border-border"
                placeholder={`Path to the ${askExplain()?.ext ?? ""}…`}
                value={s.askDraft()}
                autoCapitalize="none"
                autoCorrect={false}
                onChange={(e) => s.askDraft.set(e.value)}
                onSubmit={() => s.answerAsk(s.askDraft())}
              />
              <View class="flex-row gap-2">
                <GlassButton title="Send" size="sm" onPress={() => s.answerAsk(s.askDraft())} />
                <If when={askExplain()?.skip === true}>
                  <GlassButton title="Skip for now" size="sm" onPress={() => s.answerAsk("")} />
                </If>
              </View>
            </If>
          </View>
        </If>
        <If when={s.error() !== ""}><Note warning>{s.error()}</Note></If>
      </WizardStepCard>

      <View class="flex-row items-center justify-between pt-1">
        <GlassButton title="Back" disabled={step() === welcome || s.running() || s.picking()} onPress={() => s.go(step() - 1)} />
        <If when={step() < build}>
          <GlassButton
            title="Next"
            primary
            disabled={s.picking() || (step() === backends && s.needsFMODInstaller()) || (step() === game && (
              !s.source() || (s.source()?.kind === "steam" && (
                s.steamStatus() === "checking" || s.steamStatus() === "missing" || s.steamStatus() === "installed"
              ))
            ))}
            onPress={() => s.go(step() + 1)}
          />
        </If>
        <If when={step() === build && !s.finished()}>
          <GlassButton title={s.running() ? "Setting up…" : "Build and install"} primary disabled={s.running() || !s.source()} onPress={s.start} />
        </If>
        <If when={step() === build && s.finished()}>
          <GlassButton title="Continue to Steam Cloud" primary onPress={() => s.go(cloud)} />
        </If>
        <If when={step() === cloud}>
          <GlassButton title="Continue to Play" primary onPress={() => s.go(play)} />
        </If>
        <If when={step() === play}>
          <GlassButton title="Play Noita" primary disabled={s.launching()} onPress={s.launch} />
        </If>
      </View>
    </View>
  );
}
