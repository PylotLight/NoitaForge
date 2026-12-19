import { expect, open, test } from "nsh/test";
import type { App } from "nsh/test";

const openProbe = (hasSession = false) => open("./steamCloud-smoke.tsx", {
  width: 560,
  height: 900,
  platform: "macos",
  modules: {
    "fs/promises": {
      readFile: (path: string) => {
        if (hasSession && path.endsWith("/cloud-session.json")) return JSON.stringify({ modified: 1 });
        throw new Error("No session or local account");
      },
    },
  },
});

async function login(app: App, username: string, entry = "Log in to Steam") {
  await app.press(`label:${entry}`);
  await app.press("label:Password");
  await app.clear("label:Steam username");
  await app.type("label:Steam username", username);
  await app.type("label:Steam password", "test-password");
  await app.press("label:Log in");
}

test("Steam Guard stays editable while login is busy and Send writes a line", async () => {
  const app = await openProbe();
  await login(app, "test-user");
  expect(app.shows("label:Working...")).toBe(true);
  expect(app.enabled("label:Steam username")).toBe(false);
  expect(app.enabled("label:Steam password")).toBe(false);
  expect(app.enabled("label:Steam Guard code")).toBe(true);
  expect(app.enabled("label:Send Steam Guard code")).toBe(false);
  await app.type("label:Steam Guard code", "ABCDE");
  await app.press("label:Send Steam Guard code");
  expect(app.shows("label:Send Steam Guard code")).toBe(false);
  await app.press("label:Cancel");
  expect(app.texts()).toContain('Child writes: ["test-password\\n","ABCDE\\n"]');
});

test("cancelled Steam login events cannot reset a retry", async () => {
  const app = await openProbe();
  await login(app, "test-user");
  await app.press("label:Cancel");
  await login(app, "test-user");
  expect(app.shows("label:Working...")).toBe(true);
  expect(app.texts().join("\n")).not.toContain("cancelled child diagnostics");
  await app.type("label:Steam Guard code", "FGHIJ");
  await app.press("label:Send Steam Guard code");
  await app.press("label:Cancel");
  expect(app.texts()).toContain('Child writes: ["test-password\\n","test-password\\n","FGHIJ\\n"]');
});

test("rejected first-login credentials stay in the sheet without an expired session", async () => {
  const app = await openProbe();
  await login(app, "bad-login");
  expect(app.texts().join("\n")).toContain("Steam rejected the credentials (HTTP 401)");
  await app.press("label:Cancel");
  expect(app.texts()).not.toContain("Session expired — log in again");
  expect(app.shows("label:Log in to Steam")).toBe(true);
});

test("a stored session gets the expiry affordance for auth errors only", async () => {
  const app = await openProbe(true);
  await login(app, "offline", "Switch account");
  expect(app.texts()).toContain("Login failed (1); see details above.");
  await app.press("label:Cancel");
  expect(app.texts()).not.toContain("Session expired — log in again");
  await login(app, "bad-login", "Switch account");
  await app.press("label:Cancel");
  expect(app.texts()).toContain("Session expired — log in again");
});
