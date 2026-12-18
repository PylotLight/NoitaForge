import { Picker, signal, Text, View } from "nsh";
import * as fs from "fs/promises";
import process from "process";
import { helper } from "../tools";
import { ACCENT, GlassPanel } from "../components/Glass";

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
  const selected = props.selected;
  return (
    <View
      role="button"
      accessibilityLabel={props.title}
      accessibilityHint={props.hint}
      onPress={() => {
        if (!props.enabled) props.onUnavailable?.();
        else props.onSelect();
      }}
      class="px-2.5 py-1 rounded-md active:opacity-80"
      style={{
        backgroundColor: selected ? ACCENT : "rgba(255,255,255,0.08)",
        opacity: !props.enabled && !selected ? 0.75 : 1,
      }}
    >
      <Text
        style={{
          fontSize: 11,
          fontWeight: selected ? "600" : "400",
          color: selected ? "#FFFFFF" : "#9C94B4",
        }}
      >
        {props.title}
      </Text>
    </View>
  );
}

// Tiny header action (SwiftUI plain secondary buttons: "Re-check FMOD",
// "Reset to defaults").
function HeaderLink(props: { title: string; onPress: () => void }) {
  return (
    <View
      role="button"
      accessibilityLabel={props.title}
      onPress={props.onPress}
      class="active:opacity-80"
    >
      <Text class="text-[10px] text-muted-foreground">{props.title}</Text>
    </View>
  );
}

export function BackendsSurface() {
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
    audio() === "lifted-fmod"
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

  const refresh = async () => {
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
    savedAudio.set(a); savedGL.set(g); audio.set(a ?? "lifted-fmod"); gl.set(g ?? "metal");
    fmodOK.set(false); fmodDir.set(null);
    const explicit = process.env.NOITAFORGE_FMOD;
    const pipeline = process.env.NOITAFORGE_PIPELINE;
    const candidates = explicit ? [explicit] : pipeline ? [`${pipeline}/build/fmod_api/lib`] : [];
    fmodReason.set("no candidate dirs (set NOITAFORGE_FMOD or NOITAFORGE_PIPELINE)");
    for (const dir of candidates) {
      try {
        for (const lib of ["libfmod.dylib", "libfmodstudio.dylib"]) {
          const r = await process.run("/usr/bin/lipo", ["-archs", `${dir}/${lib}`], { timeoutMs: 5000 });
          if (r.code !== 0 || !r.stdout.split(/\s+/).includes("arm64")) throw new Error(`${lib} missing or has no arm64 slice`);
        }
        const probe = await process.run(helper("fmodprobe"), [dir], { timeoutMs: 5000 });
        if (probe.code !== 0) throw new Error(`FMOD probe failed (${probe.code}): ${probe.stderr || probe.stdout}`);
        fmodOK.set(true); fmodDir.set(dir); fmodReason.set("ok"); break;
      } catch (e) { fmodReason.set(String(e)); }
    }
  };
  void refresh();

  const choose = async (sel: ReturnType<typeof signal<string>>, key: string, value: string) => {
    const prev = sel();
    sel.set(value);
    writeFailed.set(!await writeBackend(key, value));
    if (writeFailed()) sel.set(prev);
    else { if (key === "NOITAFORGE_AUDIO") savedAudio.set(value); else savedGL.set(value); }
  };

  const resetToDefaults = async () => {
    const okG = await writeBackend("graphics", "default");
    const okA = await writeBackend("audio", "default");
    writeFailed.set(!okG || !okA);
    await refresh();
  };

  // SwiftUI: tapping unavailable "FMOD Dylib" picks the FMOD Studio API
  // 2.01.x macOS .dmg installer, runs `--fmod <dmg>`, and selects FMOD once
  // setup finishes with fmodOK (pendingFMODSelect). The picker is real;
  // the install/run step is a stub note for now.
  const pickFMODDmg = async () => {
    pendingFMODSelect.set(true);
    fmodNote.set("Choose the FMOD Studio API 2.01.x macOS .dmg installer…");
    try {
      const picked = await Picker.pickFiles({
        filters: [{ name: "FMOD Studio API installer", extensions: ["dmg"] }],
      });
      const dmg = picked[0];
      if (!dmg) {
        pendingFMODSelect.set(false);
        fmodNote.set("");
        return;
      }
      // TODO: run the setup flow with `--fmod <dmg>`, then if fmodOK
      // select "fmod" (with revert on write failure), as ContentView does.
      fmodNote.set(
        `FMOD installer chosen: ${dmg.name} — install is not wired in the NSH port yet (stub).`,
      );
    } catch {
      pendingFMODSelect.set(false);
      fmodNote.set("Could not open the file picker.");
    }
  };

  const fmodRelevant = () =>
    fmodOK() || savedAudio() === "fmod" || audio() === "fmod";

  return (
    <GlassPanel class="p-3 gap-2">
      <View class="flex-row items-center gap-2">
        <Text class="text-[13px] font-semibold text-foreground">Backends</Text>
        <View style={{ flex: 1 }} />
        <If when={fmodRelevant()}>
          <HeaderLink title="Re-check FMOD" onPress={refresh} />
        </If>
        <HeaderLink title="Reset to defaults" onPress={resetToDefaults} />
      </View>

      <View class="flex-row items-center gap-2">
        <Text class="text-[11px] text-muted-foreground" style={{ width: 56 }}>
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
        <Text class="text-[11px] text-muted-foreground" style={{ width: 56 }}>
          Audio
        </Text>
        <BackendChoice
          title="Lifted FMOD (Default)"
          selected={audio() === "lifted-fmod"}
          enabled
          hint={writeFailed() ? "Could not save the choice - reverted" : undefined}
          onSelect={() => choose(audio, "NOITAFORGE_AUDIO", "lifted-fmod")}
        />
        <BackendChoice
          title="Native"
          selected={audio() === "native"}
          enabled
          hint={writeFailed() ? "Could not save the choice - reverted" : undefined}
          onSelect={() => choose(audio, "NOITAFORGE_AUDIO", "native")}
        />
        <BackendChoice
          title="FMOD Dylib"
          selected={audio() === "fmod"}
          enabled={fmodOK()}
          hint={
            writeFailed()
              ? "Could not save the choice - reverted"
              : fmodOK()
                ? "Use installed macOS FMOD 2.01.x dylibs"
                : "Click to install macOS FMOD 2.01.x dylibs from a .dmg"
          }
          onSelect={() => choose(audio, "NOITAFORGE_AUDIO", "fmod")}
          onUnavailable={pickFMODDmg}
        />
      </View>

      <If when={writeFailed()}>
        <Text class="text-[10px]" style={{ color: "#F59E0B" }}>
          Could not save the choice - reverted
        </Text>
      </If>

      <If when={fmodNote() !== ""}>
        <Text class="text-[10px] text-muted-foreground">{fmodNote()}</Text>
      </If>

      <If when={envAudio() !== null}>
        <Text class="text-[10px]" style={{ color: "#F59E0B" }}>
          {`Audio effective: ${envAudio()} (environment override)`}
        </Text>
      </If>
      <If when={envAudio() === null && savedAudio() === "fmod" && !fmodOK()}>
        <View class="gap-1">
          <Text class="text-[10px]" style={{ color: "#F59E0B" }}>
            {`FMOD dylib unavailable (${fmodReason()}). Falling back to Native.`}
          </Text>
          <Text class="text-[10px] text-muted-foreground">
            Install a macOS 2.01.x FMOD pair via Advanced &gt; FMOD macOS dmg…
          </Text>
        </View>
      </If>
      <If when={envAudio() === null && !(savedAudio() === "fmod" && !fmodOK()) && fmodOK() && fmodDir() !== null}>
        <Text class="text-[10px] text-muted-foreground">{`Optional FMOD dylib ready: ${fmodDir()}`}</Text>
      </If>

      <If when={envGL() !== null}>
        <Text class="text-[10px]" style={{ color: "#F59E0B" }}>
          {`Graphics effective: ${envGL()} (environment override)`}
        </Text>
      </If>

      <Text class="text-[10px] text-muted-foreground">
        {`Applies on next launch (quit Noita first) · ${glLabel()} / ${audioLabel()}${savedGL() === null && savedAudio() === null ? " (defaults)" : ""}`}
      </Text>
    </GlassPanel>
  );
}
