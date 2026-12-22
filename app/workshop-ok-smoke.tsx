import { mount, Text, View } from "nsh";
import { WorkshopCheckCard } from "./surfaces/workshopCheck";
import type { WorkshopCheckResult } from "./workshop";

function probe() {
  return (
    <View class="gap-2">
      <WorkshopCheckCard
        check={async (): Promise<WorkshopCheckResult> => ({ state: "ok" })}
        reset={async () => ({ code: 0, stdout: "", stderr: "" })}
      />
      <Text>Healthy probe</Text>
    </View>
  );
}

mount(probe);
