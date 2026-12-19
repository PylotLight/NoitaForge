import { expect, open, test } from "nsh/test";

test("starting Steam requires consent and shows inline progress", async () => {
  const app = await open("./steamDebug-start-smoke.tsx", { width: 560, height: 900 });
  await app.wait(50);
  await app.press("label:Start Steam (debug)");
  expect(app.texts()).toContain("Start Steam?");
  expect(app.texts()).toContain("Mock quit 0, launch 0");
  await app.press("label:Not now");
  expect(app.texts()).toContain("Mock quit 0, launch 0");
  await app.press("label:Start Steam (debug)");
  await app.press("label:Start Steam");
  expect(app.texts()).toContain("Mock quit 0, launch 1");
  expect(app.texts()).toContain("Starting Steam with debugging… (up to 90 seconds)");
  expect(app.shows("label:Not now")).toBe(false);
  await app.press("label:Complete mock launch");
  expect(app.texts()).toContain("Steam debug port ready");
  expect(app.shows("label:Import Windows saves")).toBe(true);
});

test("restarting Steam requires fresh consent and reports failures", async () => {
  const app = await open("./steamDebug-restart-smoke.tsx", { width: 560, height: 900 });
  await app.wait(50);
  await app.press("label:Restart Steam (debug)");
  expect(app.texts()).toContain("Restart Steam?");
  expect(app.texts()).toContain("Mock quit 0, launch 0");
  await app.press("label:Not now");
  expect(app.texts()).toContain("Mock quit 0, launch 0");
  await app.press("label:Fail mock launch");
  await app.press("label:Restart Steam (debug)");
  await app.press("label:Restart Steam");
  expect(app.texts()).toContain("Mock quit 1, launch 1");
  expect(app.texts().some((text) => text.includes("mock launch failed"))).toBe(true);
  await app.press("label:Prepare Steam (debug)");
  await app.press("label:Start Steam (debug)");
  expect(app.texts()).toContain("Start Steam?");
  expect(app.texts()).toContain("Mock quit 1, launch 1");
});

test("an approved restart progresses to ready and survives collapsing the card", async () => {
  const app = await open("./steamDebug-restart-smoke.tsx", { width: 560, height: 900 });
  await app.wait(50);
  await app.press("label:Restart Steam (debug)");
  await app.press("label:Restart Steam");
  expect(app.texts()).toContain("Mock quit 1, launch 1");
  expect(app.texts()).toContain("Starting Steam with debugging… (up to 90 seconds)");
  await app.press("label:Steam saves");
  await app.press("label:Steam saves");
  expect(app.texts()).toContain("Starting Steam with debugging… (up to 90 seconds)");
  await app.press("label:Complete mock launch");
  expect(app.texts()).toContain("Steam debug port ready");
});

test("a newly running Steam is not restarted after start-only consent", async () => {
  const app = await open("./steamDebug-start-smoke.tsx", { width: 560, height: 900 });
  await app.wait(50);
  await app.press("label:Start Steam (debug)");
  await app.press("label:Steam starts externally");
  await app.press("label:Start Steam");
  expect(app.texts()).toContain("Mock quit 0, launch 0");
  expect(app.texts().some((text) => text.includes("Steam started since the check"))).toBe(true);
});
