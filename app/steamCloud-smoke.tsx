import { mount, signal, Text, View } from "nsh";
import type { ExitResult, OutputEvent } from "process";
import { SteamCloudSurface } from "./surfaces/steamCloud";

function probe() {
  const writes = signal<string[]>([]);
  let cancelledExit: (() => void) | undefined;

  const spawnLogin = (_command: string, args?: string[] | null) => {
    let stderr: ((line: string) => void) | undefined;
    let exit: ((result: ExitResult) => void) | undefined;
    function on(event: OutputEvent, handle: (line: string) => void): void;
    function on(event: "exit", handle: (result: ExitResult) => void): void;
    function on(event: OutputEvent | "exit", handle: ((line: string) => void) | ((result: ExitResult) => void)) {
      if (event === "stderr") stderr = handle as (line: string) => void;
      if (event !== "exit") return;
      exit = handle as (result: ExitResult) => void;
      // Reproduce the cancelled child's trailing stderr and exit arriving
      // only after the retry has already created a new child.
      cancelledExit?.();
      cancelledExit = undefined;
      if (args?.[1] === "bad-login") {
        stderr?.("cloudfetch: login failed: Steam rejected the credentials (HTTP 401)\n");
        exit({ code: 1 });
      } else if (args?.[1] === "offline") {
        stderr?.("cloudfetch: Could not connect to Steam\n");
        exit({ code: 1 });
      } else {
        stderr?.("Steam Guard code (5 characters from the Steam app): ");
      }
    }
    return {
      on,
      write(text: string) { writes.update((previous) => [...previous, text]); },
      kill() {
        cancelledExit = () => {
          stderr?.("cancelled child diagnostics");
          exit?.({ signal: "SIGTERM" });
        };
      },
    };
  };

  return (
    <View class="gap-3">
      <SteamCloudSurface spawnLogin={spawnLogin} />
      <Text>{`Child writes: ${JSON.stringify(writes())}`}</Text>
    </View>
  );
}

mount(probe);
