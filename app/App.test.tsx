import { expect, open, test } from "nsh/test";

// The app-level test: the shell's nav rail switches surfaces, and the two
// ported companion surfaces (SteamImportSurface, SaveManagerSurface) render
// inside the real app. This file was the spike's tap-counter test; the app
// is now the NSH port of the SwiftUI setup companion, whose surfaces own
// their own content.

test("shell opens on the wizard and navigates the ported surfaces", async () => {
  const app = await open("./App.tsx", { width: 520, height: 900 });

  // The first-run wizard is the default surface.
  expect(app.texts()).toContain("Set up Noita");
  expect(app.texts()).toContain("Welcome");

  // Windows Saves: the headless host cannot start a native probe.
  await app.press("label:Windows saves");
  expect(app.texts()).toContain("Windows Saves");
  expect(app.texts()).toContain("Prepare Steam (debug)");

  // Save Manager: the listing depends on the host’s actual save store.
  await app.press("label:Saves");
  expect(app.texts()).toContain("Save Manager");
  expect(app.texts()).toContain("Validate");
  expect(app.texts()).toContain("Wipe Slot…");
});
