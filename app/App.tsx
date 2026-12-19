import { mount } from "nsh";
import { Window } from "nsh/desktop";
import { AppShell } from "./shell";

// The app's entry: one main window. Unified hidden title bar (the traffic
// lights float over the glass), transparent over the behind-window vibrancy,
// and the window follows its content. Everything else lives in the shell and
// the surfaces it composes.

mount(() => (
  <Window
    id="main"
    title="NoitaForge"
    transparent
    sizeToContent
    titleBar={{ style: "hidden", controlsOffset: { x: 18, y: 18 } }}
    defaultSize={{ width: 560, height: 540 }}
    minSize={{ width: 520, height: 380 }}
  >
    {AppShell}
  </Window>
));
