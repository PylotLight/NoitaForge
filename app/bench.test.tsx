import { expect, open, test } from "nsh/test";

// The bench surface renders the Bench Runs card (BenchModel + the bench-runs
// card in SetupApp.swift): the store status line, the stored-run rows with
// the baseline marker, the Base/Compare pickers, and the diff table with
// direction-aware verdicts. The stub store lists three fixture runs plus one
// corrupt file; the default comparison is baseline -> newest.

test("bench surface renders the store card", async () => {
  const app = await open("./bench-smoke.tsx", { width: 520, height: 1200 });
  const texts = app.texts();
  // Header + summary (CollapsibleCard ~2051).
  expect(texts).toContain("Bench Runs");
  expect(texts).toContain("3 run(s)");
  // BenchModel.statusText(for:).
  expect(texts).toContain(
    "3 run(s), baseline 20261211-173416-adade1, 1 corrupt file(s) skipped",
  );
  // The run rows: newest first, the baseline marked.
  expect(texts).toContain(
    "jungle  2026-12-13T09:15:00Z  v0.1.2-test  68e47a505d75  complete",
  );
  expect(texts).toContain(
    "jungle  2026-12-11T17:34:16Z  v0.1.1-test  68e47a505d75  complete  [baseline]",
  );
  expect(texts).toContain(
    "flood  2026-12-12T04:30:00Z  v0.1.1-test  112233445566  complete",
  );
  // The diff table (compare() runs up front in the port): fps improves past
  // the 2% threshold, work_ms_median regresses, the rest is same/n/a.
  expect(texts).toContain("59.94 -> 61.30");
  expect(texts).toContain("+2.3%");
  expect(texts).toContain("improvement");
  expect(texts).toContain("4.20 -> 4.52");
  expect(texts).toContain("+7.6%");
  expect(texts).toContain("REGRESSION");
  expect(texts).toContain("n/a");
  expect(texts).toContain(
    "1 regression(s), 1 improvement(s), 9 same (threshold 2.0%; single runs are noisy, prefer medians over repeats)",
  );
  // The buttons.
  expect(texts).toContain("Compare");
  expect(texts).toContain("Refresh");
});

test("bench surface collapses and re-expands", async () => {
  const app = await open("./bench-smoke.tsx", { width: 520, height: 1200 });
  expect(app.texts()).toContain("3 run(s), baseline 20261211-173416-adade1, 1 corrupt file(s) skipped");
  await app.press("Bench Runs"); // the header toggles the card
  expect(app.texts()).not.toContain(
    "3 run(s), baseline 20261211-173416-adade1, 1 corrupt file(s) skipped",
  );
  expect(app.texts()).not.toContain("Compare"); // the whole body hides
  await app.press("Bench Runs");
  expect(app.texts()).toContain(
    "3 run(s), baseline 20261211-173416-adade1, 1 corrupt file(s) skipped",
  );
});

test("bench surface compares again", async () => {
  const app = await open("./bench-smoke.tsx", { width: 520, height: 1200 });
  // "Compare" names both the Compare picker and the Compare button; the
  // button is the second pressable match.
  await app.press("Compare >> nth=1");
  expect(app.texts()).toContain(
    "1 regression(s), 1 improvement(s), 9 same (threshold 2.0%; single runs are noisy, prefer medians over repeats)",
  );
});

test("bench surface picks another base and diffs it", async () => {
  const app = await open("./bench-smoke.tsx", { width: 520, height: 1200 });
  // Open the Base picker and choose the flood run (a different scene and
  // machine than the newest run).
  await app.press("Base");
  await app.press("20261212-043000-f00dbab");
  await app.press("Compare >> nth=1");
  const texts = app.texts();
  expect(texts).toContain(
    "A 20261212-043000-f00dbab (2026-12-12T04:30:00Z, flood, v0.1.1-test) vs B 20261213-091500-dead01 (2026-12-13T09:15:00Z, jungle, v0.1.2-test)",
  );
  expect(texts).toContain("Warning: runs cross scenes; deltas are not like-for-like");
  expect(texts).toContain("Warning: different machines; treat deltas with care");
});
