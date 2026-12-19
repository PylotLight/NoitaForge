import { mount } from "nsh";
import { AppWindow } from "./appWindow";

// The app's entry: one main window. Unified hidden title bar (the traffic
// lights float over the glass), transparent over the behind-window vibrancy,
// and the window follows its content. Everything else lives in the shell and
// the surfaces it composes.

mount(() => <AppWindow />);
