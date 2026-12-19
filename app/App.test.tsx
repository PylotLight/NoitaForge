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
  const selectedColor = app.viewStyle("label:Setup")?.backgroundColor;
  expect(selectedColor).toBeTruthy();
  expect(app.accessibility("label:Setup")?.selected).toBe(true);
  expect(app.enabled("label:Quit")).toBe(true);
  expect(app.shows("label:Saves in a window")).toBe(false);

  expect(app.shows("label:Windows saves")).toBe(false);
  expect(app.shows("label:Steam Cloud")).toBe(false);
  await app.press("label:Save Manager");
  expect(app.accessibility("label:Save Manager")?.selected).toBe(true);
  expect(app.accessibility("label:Setup")?.selected).toBe(false);
  expect(app.viewStyle("label:Save Manager")?.backgroundColor).toBe(selectedColor);
  expect(app.viewStyle("label:Setup")?.backgroundColor).not.toBe(selectedColor);
  expect(app.texts()).toContain("Local saves");
  expect(app.texts()).toContain("Validate");
  expect(app.texts()).toContain("Wipe Slot…");
  const viewport = app.layout("id:save-manager")!;
  const wipe = app.layout("label:Wipe Slot…")!;
  expect(wipe.x + wipe.width).toBeLessThanOrEqual(viewport.x + viewport.width);
  // The Steam side lives behind the Save Manager's "Steam" tab now.
  await app.press("label:Steam");
  // The cloud session probe is async IO with variable latency (it reads the
  // session marker off disk); wait for its status line to settle instead of
  // guessing a delay, so the session-state assertions below see the result.
  await app.waitUntil(() =>
    app.texts().some((t) => t.startsWith("session stored") || t.startsWith("no session stored")),
  );
  expect(app.texts()).toContain("Steam saves");
  expect(app.texts()).toContain("Prepare Steam (debug)");
  // The cloud account card is inline (not collapsible) inside the Steam tab,
  // so its session controls are already on screen. Which set shows depends on
  // the session (CI runners have no marker; dev machines usually do) — the
  // invariant is exactly one set: never neither, never both.
  expect(app.shows("label:Log in to Steam")).toBe(!app.shows("label:Refresh Cloud session"));
  expect(app.shows("label:Log in to Steam") || app.shows("label:Refresh Cloud session")).toBe(true);

  await app.press("label:Backends");
  expect(app.texts()).toContain("Backends");
  expect(app.texts()).toContain("Metal (Default)");

  await app.press("label:Bench");
  expect(app.texts()).toContain("Bench Runs");
});

test("Quit exits the app, and closing its window quits under the manifest's quitMode", async () => {
  const app = await open("./App.tsx", { width: 520, height: 900, platform: "macos" });
  await app.press("label:Quit");
  expect(app.quit()).toBe(true);

  const closer = await open("./App.tsx", { width: 520, height: 900, platform: "macos" });
  await closer.window("main").pressClose();
  expect(closer.quit()).toBe(true);
  expect(closer.windowIds()).toEqual([]);
});

test("Quit asks before interrupting a running setup", async () => {
  const app = await open("./quit-smoke.tsx", { width: 560, height: 900, platform: "macos" });
  await app.press("label:Next");
  await app.press("label:Download with Steam");
  await app.press("label:Next");
  await app.press("label:Next");
  await app.press("label:Build and install");
  await app.press("label:Quit");
  expect(app.shows("label:Quit during setup")).toBe(true);
  expect(app.quit()).toBe(false);
  await app.press("label:Keep working");
  expect(app.shows("label:Quit during setup")).toBe(false);
  expect(app.shows("label:Setup progress")).toBe(true);
  await app.press("label:Quit");
  await app.press("label:Quit anyway");
  expect(app.quit()).toBe(true);
});

test("native close and platform quit requests protect a running setup", async () => {
  const app = await open("./quit-smoke.tsx", { width: 560, height: 900, platform: "macos" });
  await app.press("label:Next");
  await app.press("label:Download with Steam");
  await app.press("label:Next");
  await app.press("label:Next");
  await app.press("label:Build and install");

  await app.window("main").pressClose();
  expect(app.shows("label:Quit during setup")).toBe(true);
  expect(app.windowIds()).toContain("main");
  expect(app.quit()).toBe(false);
  await app.press("label:Keep working");
  expect(app.shows("label:Setup progress")).toBe(true);

  await app.quitRequest();
  expect(app.shows("label:Quit during setup")).toBe(true);
  expect(app.quit()).toBe(false);
  await app.press("label:Keep working");
  expect(app.shows("label:Quit during setup")).toBe(false);
  await app.quitRequest();
  await app.press("label:Quit anyway");
  expect(app.quit()).toBe(true);
});

test("platform quit requests exit normally when idle", async () => {
  const app = await open("./quit-smoke.tsx", { width: 560, height: 900, platform: "macos" });
  await app.quitRequest();
  expect(app.quit()).toBe(true);
});

test("the window drags by its frame", async () => {
  const app = await open("./App.tsx", { width: 520, height: 900, platform: "macos" });
  const before = app.window("main").state()!.bounds;
  await app.drag("id:drag-grip", { x: 60, y: 30 });
  await app.wait(150);
  const after = app.window("main").state()!.bounds;
  expect(after.origin.x !== before.origin.x || after.origin.y !== before.origin.y).toBe(true);
});

test("the accent theme recolors the glass", async () => {
  const app = await open("./App.tsx", { width: 560, height: 900 });
  const before = app.viewStyle("label:Setup")?.backgroundColor;
  await app.press("label:About");
  await app.press("label:Teal");
  await app.press("label:Close");
  expect(before).not.toBe("#08776cff");
  expect(app.viewStyle("label:Setup")?.backgroundColor).toBe("#08776cff");
});

test("About stays below window controls and all accent choices update selected state", async () => {
  const app = await open("./App.tsx", { width: 560, height: 380, platform: "macos" });
  await app.press("label:About");
  expect(app.layout("label:Close")!.y).toBeGreaterThan(46);
  for (const [name, fill] of [["Violet", "#7040dbff"], ["Teal", "#08776cff"], ["Amber", "#a25004ff"], ["Rose", "#c32346ff"]]) {
    await app.press(`label:${name}`);
    expect(app.accessibility(`label:${name}`)?.selected).toBe(true);
    expect(app.viewStyle(`label:${name}`)?.backgroundColor).toBe(fill);
  }
  await app.press("label:Violet");
  await app.press("label:Close");
  expect(app.shows("label:Close")).toBe(false);
});

test("the build step shows its own progress bar while setting up", async () => {
  const app = await open("./wizard-smoke.tsx", { width: 560, height: 900, platform: "macos" });
  await app.press("label:Next");
  await app.press("label:Download with Steam");
  await app.press("label:Next");
  await app.press("label:Next");
  expect(app.shows("label:Build and install")).toBe(true);
  expect(app.shows("label:Setup progress")).toBe(false);
  await app.press("label:Build and install");
  // While the setup tool reports no percentage yet: the sliding light.
  expect(app.shows("label:Setup progress")).toBe(true);
  await app.press("label:Feed build line");
  expect(app.texts()).toContain("50% · compiling the runtime");
});

test("setup goes back and keeps inline choices across tab switches", async () => {
  const app = await open("./App.tsx", { width: 560, height: 900 });
  expect(app.enabled("label:Back")).toBe(false);
  await app.press("label:Next");
  expect(app.texts()).toContain("Step 2 of 6");
  expect(app.enabled("label:Back")).toBe(true);
  expect(app.enabled("label:Next")).toBe(false);
  await app.press("label:Back");
  expect(app.texts()).toContain("Welcome");
  expect(app.enabled("label:Back")).toBe(false);

  await app.press("label:Next");
  await app.press("label:Download with Steam");
  expect(app.texts()).toContain("Selected: Steam Windows download");
  // The headless host can't run the native Steam probe. Don't imply that
  // Steam is missing when the probe itself is unavailable.
  expect(app.shows("label:Check again")).toBe(true);
  expect(app.shows("label:Get Steam for Mac")).toBe(false);
  await app.press("label:Next");
  expect(app.texts()).toContain("Backends and FMOD");
  expect(app.shows("label:Choose FMOD installer")).toBe(false);
  await app.press("label:FMOD Dylib");
  expect(app.accessibility("label:FMOD Dylib")?.selected).toBe(true);
  expect(app.shows("label:Choose FMOD installer")).toBe(true);
  expect(app.enabled("label:Next")).toBe(false);
  await app.press("label:Native");
  // The headless host cannot run the engines_write helper, so the write
  // fails and the choice reverts: the FMOD request stays pending (choose()
  // clears fmodSetup only after a successful write).
  expect(app.texts()).toContain("Could not save the choice - reverted");
  expect(app.shows("label:Choose FMOD installer")).toBe(true);
  expect(app.enabled("label:Next")).toBe(false);
  expect(app.accessibility("label:Setup")?.selected).toBe(true);
  await app.press("label:Save Manager");
  await app.press("label:Setup");
  expect(app.texts()).toContain("Step 3 of 6");
  await app.press("label:Back");
  expect(app.texts()).toContain("Selected: Steam Windows download");
  await app.press("label:Next");
  expect(app.texts()).toContain("Step 3 of 6");
});
