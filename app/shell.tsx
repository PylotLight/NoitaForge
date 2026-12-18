import { signal, Text, View } from "nsh";
import { Dialog } from "nsh/base";
import { Window } from "nsh/desktop";
import { Aurora, Eyebrow, GlassButton, GlassPanel } from "./components/Glass";
import { SurfaceId, SurfaceNav } from "./components/Nav";
import { WizardSurface } from "./surfaces/wizard";
import { BackendsSurface } from "./surfaces/backends";
import { SteamCloudSurface } from "./surfaces/steamCloud";
import { SaveManagerSurface } from "./surfaces/saveManager";
import { SteamImportSurface } from "./surfaces/steamImport";
import { BenchSurface } from "./surfaces/bench";

// The app shell: one main window, a segmented rail over the surfaces, and the
// interactive-window layer (a dialog here; a second window on demand). The
// surfaces own their own content; the shell owns placement and navigation.

function AboutDialog(props: { open: boolean; onClose: () => void }) {
  return (
    <Dialog open={props.open} role="dialog" accessibilityLabel="About NoitaForge">
      <GlassPanel class="p-5 gap-3" accent>
        <Eyebrow text="NoitaForge" />
        <Text class="text-[18px] font-bold text-foreground">One app for all of Noita</Text>
        <Text class="text-[13px] text-muted-foreground">
          Setup, saves, benchmarks and mods from a packaged Mac app — the guest
          runtime is lifted from your own licensed install.
        </Text>
        <GlassButton title="Close" primary onPress={props.onClose} />
      </GlassPanel>
    </Dialog>
  );
}

function SaveManagerWindow() {
  return (
    <View class="p-4">
      <SaveManagerSurface />
    </View>
  );
}

export function AppShell() {
  const active = signal<SurfaceId>("wizard");
  const showAbout = signal(false);
  return (
    <View
      macos={{ backdrop: { material: "underWindowBackground", blending: "behindWindow" } }}
      style={{ width: 480, position: "relative" }}
    >
      <Aurora />
      <View class="p-5 gap-4" style={{ paddingTop: 42 }}>
        <SurfaceNav active={active()} onSelect={(id) => active.set(id)} />
        {active() === "wizard" ? <WizardSurface /> : null}
        {active() === "saves" ? <SaveManagerSurface /> : null}
        {active() === "steamImport" ? <SteamImportSurface /> : null}
        {active() === "steamCloud" ? <SteamCloudSurface /> : null}
        {active() === "backends" ? <BackendsSurface /> : null}
        {active() === "bench" ? <BenchSurface /> : null}
        <View class="flex-row gap-3">
          <GlassButton title="About" onPress={() => showAbout.set(true)} />
          <GlassButton
            title="Saves in a window"
            onPress={() =>
              Window.open(() => <SaveManagerWindow />, {
                id: "saves-window",
                title: "Save manager",
                defaultSize: { width: 460, height: 420 },
              })
            }
          />
        </View>
      </View>
      <AboutDialog open={showAbout()} onClose={() => showAbout.set(false)} />
    </View>
  );
}