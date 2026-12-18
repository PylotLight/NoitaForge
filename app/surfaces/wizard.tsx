import { signal, Text, View } from "nsh";
import { Eyebrow, GlassButton } from "../components/Glass";
import { WizardProgress, WizardStepCard } from "../components/Wizard";

// The first-run wizard: a step flow with a progress rail, one step at a
// time, Back/Next. This is the app's "wizard feel" — the companion surfaces
// (saves, bench, mods) slot in beside it once setup is done.

type Step = { title: string; body: string };

const STEPS: Step[] = [
  {
    title: "Welcome",
    body: "One packaged app runs all of Noita — setup, saves, bench and mods, no Terminal.",
  },
  {
    title: "Game files",
    body: "Point NoitaForge at your licensed Steam or GOG install; it sha-checks the files and records the game dir.",
  },
  {
    title: "Runtime build",
    body: "Builds the derived runtime from your exe — ~110k functions, ThinLTO, 51 counted stubs.",
  },
  {
    title: "Steam Cloud",
    body: "Sign in to Steam; your Windows saves import once and macOS stays in sync.",
  },
  {
    title: "Play",
    body: "Done. Launch Noita — the companion (saves, bench, mods) stays one click away.",
  },
];

export function WizardSurface() {
  const step = signal(0);
  const last = STEPS.length - 1;
  const at = STEPS[step()];
  return (
    <View class="gap-4">
      <Eyebrow text="First run" />
      <Text class="text-[22px] font-bold text-foreground">Set up Noita</Text>
      <WizardProgress step={step()} total={STEPS.length} />
      <WizardStepCard title={at.title} body={at.body} />
      <View class="flex-row gap-3">
        <GlassButton
          title="Back"
          onPress={() => step.update((s) => Math.max(0, s - 1))}
          disabled={step() === 0}
        />
        <GlassButton
          title={step() === last ? "Finish" : "Next"}
          primary
          onPress={() => step.update((s) => Math.min(last, s + 1))}
        />
      </View>
    </View>
  );
}