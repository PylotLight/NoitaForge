import { expect, open, test } from "nsh/test";

test("workshop manifest parser and detector catch missing content", async () => {
  const app = await open("./workshop-parsers-smoke.tsx", { width: 520, height: 500 });
  await app.waitUntil(() => app.texts().some((t) => t.startsWith("no-content:")));
  expect(app.texts()).toContain("installed: 2442641701,3032128572,3338209310,3357618827,3386002831,3457095839");
  expect(app.texts()).toContain("missing: 3338209310,3357618827,3386002831,3457095839");
  expect(app.texts()).toContain("invalid: none");
  expect(app.texts()).toContain("stale: 3457095839 total=6");
  expect(app.texts()).toContain("empty: 3457095839");
  expect(app.texts()).toContain("healthy: ok");
  expect(app.texts()).toContain("absent: ok");
  expect(app.texts()).toContain("no-content: 6");
});

test("stale workshop manifest offers a confirmed reset and reports success", async () => {
  const app = await open("./workshop-stale-smoke.tsx", { width: 560, height: 900 });
  await app.waitUntil(() => app.shows("label:Reset workshop cache"));
  expect(app.texts()).toContain("Steam workshop files are missing");
  expect(app.texts().some((t) => t.includes("2 of 6 workshop items"))).toBe(true);
  expect(app.texts().some((t) => t.includes("3032128572, 3457095839"))).toBe(true);
  expect(app.texts()).toContain("Reset calls: 0");

  await app.press("label:Reset workshop cache");
  expect(app.texts()).toContain("Reset and restart Steam");
  expect(app.shows("label:Not now")).toBe(true);
  expect(app.texts()).toContain("Reset calls: 0");
  await app.press("label:Not now");
  expect(app.shows("label:Reset and restart Steam")).toBe(false);
  expect(app.texts()).toContain("Reset calls: 0");

  await app.press("label:Reset workshop cache");
  await app.press("label:Reset and restart Steam");
  expect(app.texts()).toContain("Reset calls: 1");
  expect(app.texts()).toContain("Workshop cache reset");
  expect(app.shows("label:Reset workshop cache")).toBe(false);
});

test("healthy workshop cache stays quiet", async () => {
  const app = await open("./workshop-ok-smoke.tsx", { width: 560, height: 900 });
  await app.wait(50);
  expect(app.texts()).toContain("Healthy probe");
  expect(app.shows("label:Reset workshop cache")).toBe(false);
  expect(app.texts().some((t) => t.includes("Steam workshop files are missing"))).toBe(false);
});
