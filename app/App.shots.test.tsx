import { expect, open, test } from "nsh/test";

// Retakes the README's screenshots on the real platform: `nsh test
// --target macos app/App.shots.test.tsx` draws the window and saves each
// shot under assets/. Not part of the headless suite's assertions.

test("readme screenshots", async () => {
  const app = await open("./App.tsx", { width: 560, height: 760, platform: "macos" });
  // Headless draws no window: the shots only land under --target macos,
  // and the navigation below still runs everywhere.
  const shot = (path: string) => app.window("main").screenshot(path).catch(() => undefined);

  // Setup: the wizard's Backends step, flat on its step card.
  await app.press("label:Next");
  await app.press("label:Download with Steam");
  await app.press("label:Next");
  expect(app.texts()).toContain("Backends and FMOD");
  await shot("assets/screenshot-setup.png");

  // Save Manager: local slots at the top.
  await app.press("label:Save Manager");
  expect(app.texts()).toContain("Local saves");
  await shot("assets/screenshot-saves.png");

  // …and the Steam saves card with its import tools.
  await app.scroll("id:save-manager", 560);
  expect(app.texts().some((t) => t.includes("Steam (debug)"))).toBe(true);
  await shot("assets/screenshot-start.png");
});
