import { View, mount } from "nsh";
import { SubtleAction } from "./components/Glass";
import { createWizard, WizardSurface } from "./surfaces/wizard";

// Smoke entry: the guided setup on its own (no window chrome), plus a
// button that feeds the setup tool's protocol lines, for App.test.tsx's
// build-progress test.
function probe() {
  const setup = createWizard({ dryRun: true });
  return (
    <View class="gap-3">
      <WizardSurface setup={setup} />
      <SubtleAction
        title="Feed build line"
        onPress={() => setup.feedSetup("@@build 50 compiling the runtime")}
      />
    </View>
  );
}

mount(probe);
