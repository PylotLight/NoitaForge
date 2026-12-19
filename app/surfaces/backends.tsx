import { effect, signal, Text, View } from "nsh";
import type { JSX } from "nsh/jsx-runtime";
import * as fs from "fs/promises";
import process from "process";
import { helper } from "../tools";
import {
  GlassDivider,
  GlassPanel,
  SubtleAction,
  WARNING,
} from "../components/Glass";
import { palette } from "../components/Theme";

// Backends card, ported from BackendsModel + BackendChoice in
// tools/setup_gui/SetupApp.swift (BackendsModel ~529, BackendChoice ~344,
// card UI in ContentView ~1794). Defaults mirror the Swift model: graphics
// "metal", audio "lifted-fmod", saved values nil until a refresh reads the
// settings file, FMOD probe not checked.
// Backend writes use the same locked helper as the Swift app.

type ChoiceProps = {
  title: string;
  selected: boolean;
  enabled: boolean;
  hint?: string;
  onSelect: () => void;
  onUnavailable?: () => void;
};

// One pill choice (SwiftUI BackendChoice): accent fill when selected,
// dimmed when unavailable; tapping an unavailable choice runs its
// unavailable-tap handler instead of selecting it.
function BackendChoice(props: ChoiceProps) {
  return (
    <View
      role="button"
      accessibilityLabel={props.title}
      accessibilityHint={props.hint}
      accessibilityState={{ selected: props.selected }}
      onPress={() => {
        if (!props.enabled) props.onUnavailable?.();
        else props.onSelect();
      }}
      class="px-3 py-1.5 active:opacity-80"
      style={{
        backgroundColor: props.selected ? palette().accent : "rgba(255,255,255,0.07)",
        borderRadius: 10,
        borderCurve: "continuous",
        borderWidth: 1,
        borderColor: props.selected ? "rgba(255,255,255,0.22)" : "rgba(255,255,255,0.12)",
        opacity: !props.enabled && !props.selected ? 0.65 : 1,
        cursor: "pointer",
        transitionProperty: "background-color, border-color, opacity",
        transitionDuration: "180ms",
        transitionTimingFunction: "ease-out",
      }}
    >
      <Text
        style={{
          fontSize: 12,
          fontWeight: props.selected ? "600" : "500",
          color: props.selected ? "#FFFFFF" : "#B8B0CE",
        }}
      >
        {props.title}
      </Text>
    </View>
  );
}

export function BackendsSurface(props: {
  fmodSetup?: { requested: () => boolean; request: () => void; clear: () => void };
  children?: JSX.Element;
  /** Inside a wizard step: the step card's panel already frames the
   *  content, so this renders bare — no panel, title or dividers of its
   *  own (the standalone Backends tab keeps them). */
  embedded?: boolean;
}) {
  // BackendsModel state.
  const gl = signal("metal");
  const audio = signal("lifted-fmod");
  const savedAudio = signal<string | null>(null);
  const savedGL = signal<string | null>(null);
  const fmodOK = signal(false);
  const fmodReason = signal("not checked");
  const fmodDir = signal<string | null>(null);
  const envAudio = signal<string | null>(null);
  const envGL = signal<string | null>(null);
  const writeFailed = signal(false);
  const pendingFMODSelect = signal(false);
  const fmodNote = signal("");

  const audioLabel = () =>
    props.fmodSetup?.requested()
      ? "FMOD Dylib (pending installation)"
      : audio() === "lifted-fmod"
      ? "Lifted FMOD"
      : audio() === "fmod"
        ? "FMOD Dylib"
        : audio() === "native"
          ? "Native"
          : audio();
  const glLabel = () => (gl() === "metal" ? "Metal" : "OpenGL");

  // The helper serializes writes with the in-game settings writer.
  const writeBackend = async (key: string, value: string): Promise<boolean> => {
    try {
      const r = await process.run(helper("engines_write"), [key === "NOITAFORGE_AUDIO" ? "audio" : key === "NOITAFORGE_GL" ? "graphics" : key, value], { timeoutMs: 5000 });
      return r.code === 0;
    } catch { return false; }
  };

  let refreshRequest = 0;
  const refresh = async () => {
    const request = ++refreshRequest;
    envAudio.set(process.env.NOITAFORGE_AUDIO || null);
    envGL.set(process.env.NOITAFORGE_GL || null);
    let a: string | null = null, g: string | null = null;
    try {
      const text = await fs.readFile(`${process.env.HOME}/Library/Application Support/noitaforge/settings`, "utf8");
      for (const line of text.split("\n")) {
        const m = line.match(/^\s*(NOITAFORGE_AUDIO|NOITAFORGE_GL)\s*=\s*([^\s]+)\s*$/);
        if (m?.[1] === "NOITAFORGE_AUDIO" && ["native", "fmod", "lifted-fmod"].includes(m[2])) a = m[2];
        if (m?.[1] === "NOITAFORGE_GL" && ["gl", "metal"].includes(m[2])) g = m[2];
      }
    } catch (e) { if ((e as { code?: string }).code !== "ENOENT") fmodNote.set(`Cannot read settings: ${String(e)}`); }
    if (request !== refreshRequest) return;
    savedAudio.set(a); savedGL.set(g); audio.set(a ?? "lifted-fmod"); gl.set(g ?? "metal");
    fmodOK.set(false); fmodDir.set(null);
    const explicit = process.env.NOITAFORGE_FMOD;
    const pipeline = process.env.NOITAFORGE_PIPELINE;
    const candidates = explicit ? [explicit] : [
      `${process.env.HOME}/Applications/Noita.app/Contents/Resources/pipeline/build/fmod_api/lib`,
      ...(pipeline ? [`${pipeline}/build/fmod_api/lib`] : []),
    ];
    fmodReason.set("no candidate dirs (set NOITAFORGE_FMOD or NOITAFORGE_PIPELINE)");
    for (const dir of candidates) {
      try {
        for (const lib of ["libfmod.dylib", "libfmodstudio.dylib"]) {
          const r = await process.run("/usr/bin/lipo", ["-archs", `${dir}/${lib}`], { timeoutMs: 5000 });
          if (r.code !== 0 || !r.stdout.split(/\s+/).includes("arm64")) throw new Error(`${lib} missing or has no arm64 slice`);
        }
        const probe = await process.run(helper("fmodprobe"), [dir], { timeoutMs: 5000 });
        if (probe.code !== 0) throw new Error(`FMOD probe failed (${probe.code}): ${probe.stderr || probe.stdout}`);
        fmodOK.set(true); fmodDir.set(dir); fmodReason.set("ok");
        if (props.fmodSetup?.requested()) await choose(audio, "NOITAFORGE_AUDIO", "fmod");
        break;
      } catch (e) { fmodReason.set(String(e)); }
    }
    if (request !== refreshRequest) return;
  };
  const choose = async (sel: ReturnType<typeof signal<string>>, key: string, value: string) => {
    const prev = sel();
    sel.set(value);
    const ok = await writeBackend(key, value);
    writeFailed.set(!ok);
    if (!ok) { sel.set(prev); return; }
    if (key === "NOITAFORGE_AUDIO") { savedAudio.set(value); props.fmodSetup?.clear(); }
    else savedGL.set(value);
  };

  const resetToDefaults = async () => {
    const okG = await writeBackend("graphics", "default");
    const okA = await writeBackend("audio", "default");
    writeFailed.set(!okG || !okA);
    // Refresh only when at least one write landed: a failed reset changed
    // nothing on disk, so re-reading would just clobber the visible state.
    if (okG || okA) {
      props.fmodSetup?.clear();
      await refresh();
    }
  };
  let initialRefresh = false;
  effect(() => {
    if (initialRefresh) return;
    initialRefresh = true;
    void refresh();
  });

  const pickFMODDmg = async () => {
    if (pendingFMODSelect()) return;
    pendingFMODSelect.set(true);
    fmodNote.set("Choose the FMOD Studio API 2.01.x macOS .dmg installer…");
    try {
      let dmg: string;
      try {
        const picked = await process.run(helper("wizard"), ["--pick", "fmod"], { timeoutMs: 600_000 });
        if (picked.code !== 0) throw new Error(picked.stderr.trim() || `exit ${picked.code ?? picked.signal}`);
        dmg = picked.stdout.replace(/\r?\n$/, "");
      } catch (e) {
        fmodNote.set(`Could not open the file picker: ${String(e)}`);
        return;
      }
      if (!dmg) {
        fmodNote.set("");
        return;
      }
      fmodNote.set(`Installing FMOD from ${dmg}…`);
      // --install-fmod writes to the installed game's pipeline without
      // running guided setup or modifying the packaged companion.
      const result = await process.run(helper("wizard"), ["--install-fmod", dmg], { timeoutMs: 600_000 });
      if (result.code !== 0) {
        const detail = result.stdout.trim().split("\n").at(-1) || result.stderr.trim();
        fmodNote.set(`FMOD install failed (${result.code ?? result.signal}): ${detail || "no setup output"}`);
        return;
      }
      fmodNote.set("");
      await refresh();
      if (fmodOK()) await choose(audio, "NOITAFORGE_AUDIO", "fmod");
    } catch (e) {
      fmodNote.set(`FMOD install failed: ${String(e)}`);
    } finally {
      pendingFMODSelect.set(false);
    }
  };

  const fmodRelevant = () =>
    fmodOK() || savedAudio() === "fmod" || audio() === "fmod";

  const content = (
    <View class="gap-3">
      <View class="flex-row items-center gap-2">
        <If when={!props.embedded}>
          <Text class="text-[14px] font-semibold text-foreground">Backends</Text>
        </If>
        <View style={{ flex: 1 }} />
        <If when={fmodRelevant()}>
          <SubtleAction title="Re-check FMOD" onPress={refresh} />
        </If>
        <SubtleAction title="Reset to defaults" onPress={resetToDefaults} />
      </View>

      <If when={!props.embedded}>
        <GlassDivider />
      </If>

      <View class="flex-row items-center gap-2">
        <Text class="text-[12px] text-muted-foreground" style={{ width: 64 }}>
          Graphics
        </Text>
        <BackendChoice
          title="Metal (Default)"
          selected={gl() === "metal"}
          enabled
          hint={writeFailed() ? "Could not save the choice - reverted" : undefined}
          onSelect={() => choose(gl, "NOITAFORGE_GL", "metal")}
        />
        <BackendChoice
          title="OpenGL (Stable)"
          selected={gl() === "gl"}
          enabled
          hint={writeFailed() ? "Could not save the choice - reverted" : undefined}
          onSelect={() => choose(gl, "NOITAFORGE_GL", "gl")}
        />
      </View>

      <View class="flex-row items-center gap-2">
        <Text class="text-[12px] text-muted-foreground" style={{ width: 64 }}>
          Audio
        </Text>
        <BackendChoice
          title="Lifted FMOD (Default)"
          selected={audio() === "lifted-fmod" && !props.fmodSetup?.requested()}
          enabled
          hint={writeFailed() ? "Could not save the choice - reverted" : undefined}
          onSelect={() => choose(audio, "NOITAFORGE_AUDIO", "lifted-fmod")}
        />
        <BackendChoice
          title="Native"
          selected={audio() === "native" && !props.fmodSetup?.requested()}
          enabled
          hint={writeFailed() ? "Could not save the choice - reverted" : undefined}
          onSelect={() => choose(audio, "NOITAFORGE_AUDIO", "native")}
        />
        <BackendChoice
          title="FMOD Dylib"
          selected={audio() === "fmod" || props.fmodSetup?.requested() === true}
          enabled={fmodOK()}
          hint={
            writeFailed()
              ? "Could not save the choice - reverted"
              : fmodOK()
                ? "Use installed macOS FMOD 2.01.x dylibs"
                : "Click to install macOS FMOD 2.01.x dylibs from a .dmg"
          }
          onSelect={() => choose(audio, "NOITAFORGE_AUDIO", "fmod")}
          onUnavailable={props.fmodSetup?.request ?? pickFMODDmg}
        />
      </View>

      <If when={props.fmodSetup !== undefined && !fmodOK() && (audio() === "fmod" || props.fmodSetup.requested())}>
        {props.children}
      </If>

      <If when={writeFailed()}>
        <Text class="text-[12px]" style={{ color: WARNING }}>
          Could not save the choice - reverted
        </Text>
      </If>

      <If when={fmodNote() !== ""}>
        <Text class="text-[12px] text-muted-foreground">{fmodNote()}</Text>
      </If>

      <If when={envAudio() !== null}>
        <Text class="text-[12px]" style={{ color: WARNING }}>
          {`Audio effective: ${envAudio()} (environment override)`}
        </Text>
      </If>
      <If when={envAudio() === null && savedAudio() === "fmod" && !fmodOK()}>
        <View class="gap-1">
          <Text class="text-[12px]" style={{ color: WARNING }}>
            {`FMOD dylib unavailable (${fmodReason()}). Falling back to Native.`}
          </Text>
          <If when={props.fmodSetup === undefined}>
            <Text class="text-[12px] text-muted-foreground">
              Install a macOS 2.01.x FMOD pair by choosing FMOD Dylib above.
            </Text>
          </If>
        </View>
      </If>
      <If when={envAudio() === null && !(savedAudio() === "fmod" && !fmodOK()) && fmodOK() && fmodDir() !== null}>
        <Text class="text-[12px] text-muted-foreground">{`Optional FMOD dylib ready: ${fmodDir()}`}</Text>
      </If>

      <If when={envGL() !== null}>
        <Text class="text-[12px]" style={{ color: WARNING }}>
          {`Graphics effective: ${envGL()} (environment override)`}
        </Text>
      </If>

      <If when={!props.embedded}>
        <GlassDivider />
      </If>

      <Text class="text-[12px] text-muted-foreground">
        {`Applies on next launch (quit Noita first) · ${glLabel()} / ${audioLabel()}${savedGL() === null && savedAudio() === null ? " (defaults)" : ""}`}
      </Text>
    </View>
  );

  // The wizard embeds it in its step card; the standalone tab keeps its
  // own glass panel.
  return props.embedded ? content : <GlassPanel class="p-4 gap-3">{content}</GlassPanel>;
}
