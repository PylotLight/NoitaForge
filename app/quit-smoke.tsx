import { mount } from "nsh";
import { AppWindow } from "./appWindow";
import { createWizard } from "./surfaces/wizard";

const setup = createWizard({ dryRun: true });
mount(() => <AppWindow setup={setup} />);
