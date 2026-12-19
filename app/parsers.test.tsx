import { expect, open, test } from "nsh/test";

// Pure parsers rendered as text by parsers-smoke.tsx.
test("remotecache parser counts only Nolla_Games_Noita root-12 entries", async () => {
  const app = await open("./parsers-smoke.tsx", { width: 520, height: 400 });
  expect(app.texts()).toContain("remotecache count: 2");
});

test("loginusers parser prefers MostRecent, then highest timestamp", async () => {
  const app = await open("./parsers-smoke.tsx", { width: 520, height: 400 });
  expect(app.texts()).toContain("loginusers most recent: marked-user");
  expect(app.texts()).toContain("loginusers by timestamp: newer-user");
  expect(app.texts()).toContain("loginusers single account without timestamp: single-user");
  expect(app.texts()).toContain("loginusers empty: none");
});
