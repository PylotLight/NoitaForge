import { signal, Text, View } from "nsh";
import { SteamImportSurface, type SteamDebugTools } from "./surfaces/steamImport";

// In-memory Steam stand-in: never launches processes or accesses save files.
export function SteamDebugHarness(props: { running: boolean }) {
  const running = signal(props.running);
  const ready = signal(false);
  const fail = signal(false);
  const quits = signal(0);
  const launches = signal(0);
  let finishLaunch: (() => void) | undefined;
  const tools: SteamDebugTools = {
    probe: async () => ready() ? "ready" : "none",
    steamRunning: async () => running(),
    detectedCount: async () => null,
    quitSteam: async () => { quits.update((v) => v + 1); running.set(false); },
    launchSteam: async () => {
      launches.update((v) => v + 1);
      if (fail()) throw new Error("mock launch failed");
      await new Promise<void>((resolve) => { finishLaunch = resolve; });
      running.set(true);
      ready.set(true);
    },
    wait: async () => {},
  };
  return (
    <View>
      <View role="button" accessibilityLabel="Complete mock launch" onPress={() => finishLaunch?.()}>
        <Text>Complete mock launch</Text>
      </View>
      <View role="button" accessibilityLabel="Fail mock launch" onPress={() => fail.set(true)}>
        <Text>Fail mock launch</Text>
      </View>
      <View role="button" accessibilityLabel="Steam starts externally" onPress={() => running.set(true)}>
        <Text>Steam starts externally</Text>
      </View>
      <Text>{`Mock quit ${quits()}, launch ${launches()}`}</Text>
      <SteamImportSurface importBusy={signal(false)} localBusy={() => false} onImportFinished={() => {}} debugTools={tools} />
    </View>
  );
}
