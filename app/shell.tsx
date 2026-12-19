import { effect, Image, PanResponder, signal, Text, View } from "nsh";
import { Dialog } from "nsh/base";
import { Application, Window } from "nsh/desktop";
import iconSource from "./assets/icon-source.png";
import {
  animateSwap,
  Aurora,
  Eyebrow,
  GlassButton,
  GlassDivider,
  GlassPanel,
  SubtleAction,
} from "./components/Glass";
import { SurfaceId, SurfaceNav } from "./components/Nav";
import { ACCENT_NAMES, PALETTES, accentName, setAccent } from "./components/Theme";
import { createWizard, WizardSurface } from "./surfaces/wizard";
import { BackendsSurface } from "./surfaces/backends";
import { preloadSaves, SaveManagerSurface } from "./surfaces/saveManager";
import { BenchSurface } from "./surfaces/bench";

// The app shell: one main window, a branded header with utility actions,
// and a segmented rail over the surfaces.
const shellWidth = 560;
const shellPadding = 20;

function AboutDialog(props: { open: boolean; onClose: () => void }) {
  return (
    <Dialog
      open={props.open}
      role="dialog"
      accessibilityLabel="About NoitaForge"
      onOpenChange={(e) => {
        if (!e.open) props.onClose();
      }}
    >
      <View style={{ width: shellWidth, paddingTop: 46, paddingHorizontal: 44 }}>
      <GlassPanel class="p-4 gap-3" accent>
        <View style={{ width: 400 }} class="gap-3">
          <View class="flex-row items-center gap-3">
            <Image
              src={iconSource}
              style={{ width: 40, height: 40, borderRadius: 10, borderCurve: "continuous" }}
            />
            <View class="gap-0.5">
              <Eyebrow text="NoitaForge" />
              <Text class="text-[17px] font-bold text-foreground">One app for all of Noita</Text>
            </View>
          </View>
          <Text class="text-[13px] text-muted-foreground" style={{ lineHeight: 19 }}>
            Set up Noita for Mac using your own licensed game files. Manage saves
            and run benchmarks from the same app.
          </Text>
          <GlassDivider />
          <View class="gap-1.5">
            <Text class="text-[13px] font-medium" style={{ color: "#E0DCE9" }}>
              Accent
            </Text>
            <View class="flex-row gap-2">
              <Each of={ACCENT_NAMES}>
                {(name) => (
                  <View
                    role="button"
                    accessibilityLabel={PALETTES[name()].label}
                    accessibilityState={{ selected: accentName() === name() }}
                    onPress={() => setAccent(name())}
                    class="px-2.5 py-1 active:opacity-80"
                    style={{
                      backgroundColor:
                        accentName() === name() ? PALETTES[name()].solid : "rgba(15,13,24,0.9)",
                      borderRadius: 999,
                      borderCurve: "continuous",
                      borderWidth: 1,
                      borderColor: accentName() === name() ? "rgba(255,255,255,0.22)" : "rgba(255,255,255,0.12)",
                      cursor: "pointer",
                    }}
                  >
                    <Text
                      style={{
                        fontSize: 12,
                        fontWeight: "600",
                        color: accentName() === name() ? "#FFFFFF" : "#E0DCE9",
                      }}
                    >
                      {PALETTES[name()].label}
                    </Text>
                  </View>
                )}
              </Each>
            </View>
          </View>
          <GlassDivider />
          <View class="flex-row items-center justify-between">
            <Text class="text-[12px] text-muted-foreground">macOS Companion</Text>
            <GlassButton title="Close" primary size="sm" onPress={props.onClose} />
          </View>
        </View>
      </GlassPanel>
      </View>
    </Dialog>
  );
}

export function AppShell(props: {
  setup: ReturnType<typeof createWizard>;
  confirmQuit: () => boolean;
  requestQuit: () => void;
  keepWorking: () => void;
}) {
  const active = signal<SurfaceId>("wizard");
  const openedSaves = signal(false);
  const showAbout = signal(false);
  const confirmQuit = props.confirmQuit;
  const wizard = props.setup;

  // Warm the local saves listing at startup: the Save Manager mounts lazily
  // on first visit, and without this the walk started only after the click.
  // Guarded because a read-free effect re-runs on every render (SteamCloud-
  // Surface's initial load guards the same way) — the walk must start once.
  let preloaded = false;
  effect(() => {
    if (preloaded) return;
    preloaded = true;
    preloadSaves();
  });

  const selectSurface = (id: SurfaceId) => {
    if (id === active()) return;
    animateSwap();
    active.set(id);
    if (id === "saves") openedSaves.set(true);
  };

  // The frame's drag. macOS 27.2's window server refuses the title-bar
  // handoff for a frame the app draws (`performWindowDragWithEvent:`
  // completes without the window moving), so the frame moves the window
  // itself. A move's dx/dy are measured against the window's position when
  // the previous move was applied, so adding them to the window where it
  // is now lands it exactly at the gesture's start plus the pointer's
  // displacement from it: the feedback corrects itself, where an offset
  // from the gesture's start would lag half the drag. Buttons, fields and
  // scroll content keep their own touches; the frame takes the rest.
  const frameDrag = PanResponder.create({
    onMoveShouldSetPanResponder: (_e, g) => Math.abs(g.dx) + Math.abs(g.dy) > 8,
    onPanResponderMove: (_e, g) => {
      const win = Window.get("main");
      const state = win?.state();
      if (!win || !state) return;
      win.setBounds({
        origin: { x: state.bounds.origin.x + g.dx, y: state.bounds.origin.y + g.dy },
      });
    },
  });

  return (
    <View
      macos={{ backdrop: { material: "underWindowBackground", blending: "behindWindow" } }}
      desktop={{ windowDrag: false }}
      {...frameDrag.panHandlers}
      style={{ width: shellWidth, position: "relative", backgroundColor: "rgba(12,10,20,0.88)" }}
    >
      <Aurora />
      {/* The frame's grip: the empty strip under the window's buttons, so
          the window drags from it and a test can aim a drag at it. */}
      <View
        testID="drag-grip"
        style={{ position: "absolute", top: 0, left: 0, right: 0, height: 36 }}
      />
      <View class="pb-5 gap-3.5" style={{ paddingTop: 42, paddingHorizontal: shellPadding }}>
        <View class="flex-row items-center justify-between">
          <View class="flex-row items-center gap-2.5">
            <Image
              src={iconSource}
              style={{ width: 42, height: 42, borderRadius: 10, borderCurve: "continuous" }}
            />
            <Text class="text-[15px] font-bold text-foreground">NoitaForge</Text>
          </View>
          <View class="flex-row items-center gap-2">
            <SubtleAction
              title="About"
              onPress={() => {
                animateSwap();
                showAbout.set(true);
              }}
            />
            <SubtleAction title="Quit" onPress={props.requestQuit} />
          </View>
        </View>

        <SurfaceNav active={active} onSelect={selectSurface} />

        {active() === "wizard" ? (
          <WizardSurface setup={wizard} />
        ) : null}
        <If when={openedSaves()}>
          <View style={{ display: active() === "saves" ? "flex" : "none" }}>
            <SaveManagerSurface width={shellWidth - 2 * shellPadding} />
          </View>
        </If>
        {active() === "backends" ? <BackendsSurface /> : null}
        {active() === "bench" ? <BenchSurface /> : null}
      </View>
      <If when={showAbout() || confirmQuit()}>
        <View style={{ position: "absolute", top: 0, bottom: 0, left: 0, right: 0, backgroundColor: "rgba(0,0,0,0.65)", pointerEvents: "none" }} />
      </If>
      <AboutDialog open={showAbout()} onClose={() => showAbout.set(false)} />
      <Dialog
        open={confirmQuit()}
        role="dialog"
        accessibilityLabel="Quit during setup"
        onOpenChange={(e) => { if (!e.open) props.keepWorking(); }}
      >
        <View style={{ width: shellWidth, paddingTop: 46, paddingHorizontal: 44 }}>
        <GlassPanel class="p-4 gap-3">
          <Text class="text-[17px] font-semibold text-foreground">Quit during setup?</Text>
          <Text class="text-[13px] text-muted-foreground">Setup is still running. Quitting may interrupt installation.</Text>
          <View class="flex-row gap-2">
            <GlassButton title="Keep working" primary onPress={props.keepWorking} />
            <GlassButton title="Quit anyway" destructive onPress={() => Application.quit()} />
          </View>
        </GlassPanel>
        </View>
      </Dialog>
    </View>
  );
}
