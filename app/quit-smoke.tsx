import { mount } from "nsh";
import { Window } from "nsh/desktop";
import { AppShell } from "./shell";
import { createWizard } from "./surfaces/wizard";

const setup = createWizard({ dryRun: true });
mount(() => (
  <Window id="main" title="NoitaForge" defaultSize={{ width: 560, height: 540 }}>
    <AppShell setup={setup} />
  </Window>
));
