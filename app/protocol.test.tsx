import { expect, open, test } from "nsh/test";

// The @@ protocol in dryRun mode: feedSetup records a pending ask without a
// child, the answer UI renders inline, and answering clears it.
test("@@text ask renders an input and Send clears it", async () => {
  const app = await open("./wizard-smoke.tsx", { width: 560, height: 900, platform: "macos" });
  await app.press("label:Feed text ask");
  expect(app.texts()).toContain("Where is your Noita folder?");
  expect(app.shows("label:Wizard answer")).toBe(true);
  await app.type("label:Wizard answer", "/Games/Noita");
  await app.press("label:Send");
  expect(app.shows("label:Wizard answer")).toBe(false);
});

test("@@confirm ask renders Yes/No and answering clears it", async () => {
  const app = await open("./wizard-smoke.tsx", { width: 560, height: 900, platform: "macos" });
  await app.press("label:Feed confirm ask");
  expect(app.texts()).toContain("Use the Steam depot copy?\nIt will be copied first.");
  await app.press("label:Yes");
  expect(app.shows("label:Yes")).toBe(false);
});

test("@@choice ask renders one button per option", async () => {
  const app = await open("./wizard-smoke.tsx", { width: 560, height: 900, platform: "macos" });
  await app.press("label:Feed choice ask");
  expect(app.texts()).toContain("How should NoitaForge get Noita?");
  expect(app.shows("label:Steam")).toBe(true);
  expect(app.shows("label:GOG")).toBe(true);
  await app.press("label:GOG");
  expect(app.shows("label:GOG")).toBe(false);
});

test("@@explain ask renders title, body and Skip for now", async () => {
  const app = await open("./wizard-smoke.tsx", { width: 560, height: 900, platform: "macos" });
  await app.press("label:Feed explain ask");
  expect(app.texts()).toContain("Add the optional FMOD fallback?");
  expect(app.texts()).toContain("FMOD improves audio.");
  expect(app.shows("label:Skip for now")).toBe(true);
  await app.press("label:Skip for now");
  expect(app.shows("label:Skip for now")).toBe(false);
});

test("@@pickdir keeps the folder picker and @@pickfile requires an absolute path", async () => {
  const app = await open("./wizard-smoke.tsx", { width: 560, height: 900, platform: "macos" });
  await app.press("label:Feed pickdir ask");
  expect(app.texts()).toContain("Choose the Noita folder containing noita.exe.");
  expect(app.shows("label:Choose folder…")).toBe(true);
  await app.press("label:Feed pickfile ask");
  expect(app.texts()).toContain("Choose Noita's GOG offline installer (.exe or .zip)");
  expect(app.shows("label:Choose file…")).toBe(false);
  await app.type("label:Wizard answer", "setup.exe");
  await app.press("label:Send");
  expect(app.texts()).toContain("Enter an absolute file path.");
  await app.clear("label:Wizard answer");
  await app.type("label:Wizard answer", "/Downloads/setup.exe");
  await app.press("label:Send");
  expect(app.shows("label:Wizard answer")).toBe(false);
});

test("@@build with a non-numeric percentage never renders NaN%", async () => {
  const app = await open("./wizard-smoke.tsx", { width: 560, height: 900, platform: "macos" });
  await app.press("label:Feed bad build line");
  expect(app.texts().join("\n")).not.toContain("NaN%");
});
