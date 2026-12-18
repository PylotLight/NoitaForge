import { mount, signal, Text, View } from "nsh";
import {
  Accordion,
  AccordionItem,
  AccordionTrigger,
  AccordionPanel,
  Button,
} from "nsh/base";
import { Window } from "nsh/desktop";

// Spike: the wizard's card surface, restyled. Against the SwiftUI original in
// tools/setup_gui/SetupApp.swift. Under test: the NSH design system (theme
// tokens + nsh/base) + Liquid Glass over a luminous backdrop + a unified
// title bar + size-to-content, as a real Mac app face.

type Card = { id: string; title: string; summary: string; body: string; action: string };

const CARDS: Card[] = [
  {
    id: "files",
    title: "Game files",
    summary: "Steam or GOG",
    action: "Run step",
    body: "Point NoitaForge at your licensed install. It sha-checks the files and records the game dir.",
  },
  {
    id: "build",
    title: "Runtime build",
    summary: "Lift noita.exe",
    action: "Build runtime",
    body: "Builds the derived runtime from your exe — ~110k functions, ThinLTO, 51 counted stubs.",
  },
  {
    id: "cloud",
    title: "Steam Cloud",
    summary: "Sync saves",
    action: "Sign in",
    body: "Sign in to Steam; your Windows saves import once and macOS stays in sync.",
  },
];

const ACCENT = "#8B5CF6";

// A soft glow behind the glass, so the Liquid Glass has light to refract.
function Aurora() {
  return (
    <View style={{ position: "absolute", top: 0, right: 0, bottom: 0, left: 0, overflow: "hidden" }}>
      <View
        style={{
          position: "absolute", top: -70, left: -50, width: 280, height: 280,
          borderRadius: 999, backgroundColor: "#8B5CF6", opacity: 0.30, filter: "blur(64px)",
        }}
      />
      <View
        style={{
          position: "absolute", top: 140, right: -80, width: 300, height: 300,
          borderRadius: 999, backgroundColor: "#E8842C", opacity: 0.16, filter: "blur(72px)",
        }}
      />
      <View
        style={{
          position: "absolute", bottom: -100, left: 40, width: 280, height: 280,
          borderRadius: 999, backgroundColor: "#38BDF8", opacity: 0.12, filter: "blur(72px)",
        }}
      />
    </View>
  );
}

function WizardSurface() {
  const open = signal<string[]>([]);
  const isOpen = (id: string) => open().includes(id);

  return (
    <View
      macos={{ backdrop: { material: "underWindowBackground", blending: "behindWindow" } }}
      style={{ width: 440, position: "relative" }}
    >
      <Aurora />

      <View class="p-5 gap-3" style={{ paddingTop: 42 }}>
        <View class="flex-row items-center gap-2">
          <View class="h-4 w-1 rounded-full bg-primary" />
          <Text class="text-[11px] font-semibold text-muted-foreground">FIRST RUN</Text>
        </View>
        <Text class="text-[22px] font-bold text-foreground">Set up Noita</Text>
        <Text class="text-[13px] text-muted-foreground">Three steps; NoitaForge does the rest.</Text>

        <Accordion value={open()} onChange={(e) => open.set(e.value)} class="gap-3">
          {CARDS.map((c) => (
            <AccordionItem value={c.id}>
              <AccordionTrigger
                class="rounded-(--radius) px-4 py-3"
                style={{
                  glassEffect: "regular interactive",
                  glassTintColor: "rgba(255,255,255,0.05)",
                  borderWidth: 1,
                  borderColor: "rgba(255,255,255,0.16)",
                  boxShadow: [{ x: 0, y: 8, blur: 24, color: "rgba(0,0,0,0.35)" }],
                }}
                expandedStyle={{ borderColor: ACCENT }}
                hoverStyle={{ opacity: 0.94 }}
              >
                <View class="flex-row items-center gap-3">
                  <View
                    class={
                      isOpen(c.id)
                        ? "h-6 w-1 rounded-full bg-primary"
                        : "h-6 w-1 rounded-full bg-border"
                    }
                  />
                  <View class="flex-1 gap-0.5">
                    <Text class="text-[15px] font-semibold text-card-foreground">{c.title}</Text>
                    <Text class="text-[12px] text-muted-foreground">{c.summary}</Text>
                  </View>
                  <Text class="text-[16px] text-muted-foreground">{isOpen(c.id) ? "−" : "+"}</Text>
                </View>
              </AccordionTrigger>
              <AccordionPanel class="px-4 pb-4 pt-1 gap-3">
                <Text class="text-[13px] text-muted-foreground">{c.body}</Text>
                <Button
                  onPress={() => open.set(isOpen(c.id) ? [] : [c.id])}
                  class="self-start px-4 py-2 active:opacity-80"
                  style={{ backgroundColor: ACCENT, borderRadius: 14 }}
                >
                  <Text style={{ fontSize: 13, fontWeight: "600", color: "#FFFFFF" }}>
                    {c.action}
                  </Text>
                </Button>
              </AccordionPanel>
            </AccordionItem>
          ))}
        </Accordion>
      </View>
    </View>
  );
}

mount(() => (
  <Window
    id="main"
    title="NoitaForge — NSH spike"
    transparent
    sizeToContent
    titleBar={{ style: "hidden", controlsOffset: { x: 18, y: 18 } }}
    defaultSize={{ width: 480, height: 420 }}
    minSize={{ width: 380, height: 240 }}
  >
    {WizardSurface}
  </Window>
));