import { expect, open, test } from "nsh/test";

// The store belongs to the user; these smoke tests make no assumptions about
// whether it exists or what it contains.
test("bench surface renders the real store card", async () => {
  const app = await open("./bench-smoke.tsx", { width: 520, height: 1200 });
  expect(app.texts()).toContain("Bench Runs");
  expect(app.texts()).toContain("Compare");
  expect(app.texts()).toContain("Refresh");
});

test("bench surface collapses and re-expands", async () => {
  const app = await open("./bench-smoke.tsx", { width: 520, height: 1200 });
  await app.press("Bench Runs");
  expect(app.texts()).not.toContain("Refresh");
  await app.press("Bench Runs");
  expect(app.texts()).toContain("Refresh");
});

test("bench refresh keeps the card usable", async () => {
  const app = await open("./bench-smoke.tsx", { width: 520, height: 1200 });
  await app.press("Refresh");
  expect(app.texts()).toContain("Bench Runs");
});

test("bench compare keeps the card usable", async () => {
  const app = await open("./bench-smoke.tsx", { width: 520, height: 1200 });
  // With a populated store the Compare picker is also pressable.
  const texts = app.texts();
  await app.press(texts.includes("Base") ? "Compare >> nth=1" : "Compare");
  expect(app.texts()).toContain("Bench Runs");
});
