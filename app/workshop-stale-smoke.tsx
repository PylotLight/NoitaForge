import { mount, signal, Text, View } from "nsh";
import { WorkshopCheckCard } from "./surfaces/workshopCheck";
import type { WorkshopCheckResult } from "./workshop";

const calls = signal(0);

function probe() {
  return (
    <View class="gap-2">
      <WorkshopCheckCard
        check={async (): Promise<WorkshopCheckResult> => ({
          state: "stale",
          missing: ["3032128572", "3457095839"],
          total: 6,
        })}
        reset={async () => {
          calls.set(calls() + 1);
          return { code: 0, stdout: "backup: /tmp/appworkshop_881100.acf\n", stderr: "" };
        }}
      />
      <Text>{`Reset calls: ${calls()}`}</Text>
    </View>
  );
}

mount(probe);
