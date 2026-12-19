import { View, mount } from "nsh";
import { SubtleAction } from "./components/Glass";
import { createWizard, WizardSurface } from "./surfaces/wizard";

// Smoke entry: the guided setup on its own (no window chrome), plus
// buttons that feed the setup tool's protocol lines, for App.test.tsx's
// build-progress test and protocol.test.tsx's @@ ask tests.
function probe() {
  const setup = createWizard({ dryRun: true });
  return (
    <View class="gap-3">
      <WizardSurface setup={setup} />
      <SubtleAction
        title="Feed build line"
        onPress={() => setup.feedSetup("@@build 50 compiling the runtime")}
      />
      <SubtleAction
        title="Feed bad build line"
        onPress={() => setup.feedSetup("@@build NaN compiling the runtime")}
      />
      <SubtleAction
        title="Feed text ask"
        onPress={() => setup.feedSetup("@@text Where is your Noita folder?")}
      />
      <SubtleAction
        title="Feed confirm ask"
        onPress={() => setup.feedSetup("@@confirm Use the Steam depot copy?\\nIt will be copied first.")}
      />
      <SubtleAction
        title="Feed choice ask"
        onPress={() => setup.feedSetup("@@choice How should NoitaForge get Noita?||Steam||GOG")}
      />
      <SubtleAction
        title="Feed explain ask"
        onPress={() => setup.feedSetup("@@explain Add the optional FMOD fallback?||FMOD improves audio.||https://www.fmod.com/download||dmg||skip")}
      />
      <SubtleAction
        title="Feed pickdir ask"
        onPress={() => setup.feedSetup("@@pickdir Choose the Noita folder containing noita.exe.")}
      />
      <SubtleAction
        title="Feed pickfile ask"
        onPress={() => setup.feedSetup("@@pickfile Choose Noita's GOG offline installer (.exe or .zip)")}
      />
    </View>
  );
}

mount(probe);
