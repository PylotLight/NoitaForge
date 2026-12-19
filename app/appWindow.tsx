import { effect, signal } from "nsh";
import { Application, Window } from "nsh/desktop";
import { AppShell } from "./shell";
import { createWizard } from "./surfaces/wizard";

// All user-initiated quit routes share this guard. The native close button
// needs its own handler: quitRequest does not intercept window closes.
export function AppWindow(props?: { setup?: ReturnType<typeof createWizard> }) {
  const wizard = props?.setup ?? createWizard();
  const confirmQuit = signal(false);
  const requestQuit = () => {
    if (wizard.running()) confirmQuit.set(true);
    else Application.quit();
  };
  const keepWorking = () => {
    confirmQuit.set(false);
    Application.cancelQuitRequest();
  };

  effect(() => {
    const stop = Application.on("quitRequest", requestQuit);
    // Also ask for logout/shutdown; the platform may ultimately force it.
    Application.setQuitRequestOptions({ system: true });
    return () => stop();
  });

  return (
    <Window
      id="main"
      title="NoitaForge"
      transparent
      sizeToContent
      titleBar={{ style: "hidden", controlsOffset: { x: 18, y: 18 } }}
      defaultSize={{ width: 560, height: 540 }}
      minSize={{ width: 520, height: 380 }}
      closeOnPress={false}
      onClosePress={() => {
        if (wizard.running()) requestQuit();
        else Window.get("main")?.close();
      }}
    >
      <AppShell setup={wizard} confirmQuit={confirmQuit} requestQuit={requestQuit} keepWorking={keepWorking} />
    </Window>
  );
}
