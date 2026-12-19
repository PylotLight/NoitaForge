import { Image, effect, signal, Text, View } from "nsh";
import * as fs from "fs/promises";
import process from "process";
import type { ExitResult, OutputEvent } from "process";
import { helper } from "../tools";
import { Dialog, Input } from "nsh/base";
import {
  animateCollapse,
  GlassButton,
  GlassDivider,
  GlassPanel,
  StatusPill,
  WARNING,
} from "../components/Glass";
import { palette } from "../components/Theme";

// Steam Cloud card + login sheet, ported from SteamCloudModel (~582) and
// SteamLoginSheet (~1485) in tools/setup_gui/SetupApp.swift, with the card
// UI from ContentView (~1856). State fields mirror the Swift model 1:1.
// Password login delegates to cloudfetch; status reads its non-secret marker.

type LoginMode = "password" | "qr";

// cloudfetch_core.swift GuardOffer (EAuthSessionGuardType + message).
type GuardOffer = { type: number; message: string | null };

const GUARD_EMAIL_CODE = 2;
const GUARD_DEVICE_CODE = 3;
const GUARD_DEVICE_CONFIRMATION = 4;
const GUARD_EMAIL_CONFIRMATION = 5;

// steamAccountFromLoginUsers (cloudfetch_core.swift ~1363): the most recent
// local Steam account — the MostRecent "1" block wins, else the highest
// `timestamp`. Pure, for unit testing; returns null when no block has an
// AccountName.
export function mostRecentLoginUser(text: string): string | null {
  // Account blocks are direct children of "users". Consume quoted pairs
  // together so braces inside a value never affect depth.
  const blocks: Record<string, string>[] = [];
  let current: Record<string, string> | null = null;
  let depth = 0;
  for (const [token, key, value] of text.matchAll(/\/\/[^\r\n]*|"((?:[^"\\]|\\.)*)"(?:\s+"((?:[^"\\]|\\.)*)")?|[{}]/g)) {
    if (token === "{") {
      depth += 1;
      if (depth === 2) current = {};
    } else if (token === "}") {
      if (depth === 2 && current) {
        blocks.push(current);
        current = null;
      }
      depth = Math.max(0, depth - 1);
    } else if (depth === 2 && current && key !== undefined && value !== undefined) {
      current[key.toLowerCase()] = value.replace(/\\(["\\])/g, "$1");
    }
  }
  if (current) blocks.push(current);
  const users = blocks.filter((b) => b["accountname"]);
  const recent = users.find((b) => b["mostrecent"]?.trim() === "1");
  if (recent?.["accountname"]) return recent["accountname"];
  let best: string | null = null;
  let bestTs = Number.NEGATIVE_INFINITY;
  for (const b of users) {
    const stamp = b["timestamp"]?.trim() ?? "";
    const ts = /^-?\d+$/.test(stamp) ? Number(stamp) : Number.NEGATIVE_INFINITY;
    if (best === null || ts > bestTs) { bestTs = ts; best = b["accountname"]!; }
  }
  return best;
}

function guardOfferLabel(o: GuardOffer): string {
  switch (o.type) {
    case GUARD_DEVICE_CODE:
      return "authenticator code (the 5-character code in the Steam app)";
    case GUARD_EMAIL_CODE:
      return "email code" + (o.message ? ` (Steam mentions ${o.message})` : "");
    case GUARD_DEVICE_CONFIRMATION:
      return "approve the sign-in in the Steam mobile app";
    case GUARD_EMAIL_CONFIRMATION:
      return "approve the sign-in via the email Steam sent";
    default:
      return o.message || `wait for the approval (guard type ${o.type})`;
  }
}

// Segmented-picker pill (Password / Scan QR code), disabled while busy.
function ModePill(props: {
  title: string;
  selected: boolean;
  disabled: boolean;
  onPress: () => void;
}) {
  return (
    <View
      role="button"
      accessibilityLabel={props.title}
      accessibilityState={{ selected: props.selected }}
      onPress={props.disabled ? undefined : props.onPress}
      class={props.disabled ? "flex-1 px-3 py-1.5 opacity-40" : "flex-1 px-3 py-1.5 active:opacity-80"}
      style={{
        backgroundColor: props.selected ? palette().accent : "rgba(255,255,255,0.07)",
        borderRadius: 8,
        borderCurve: "continuous",
        cursor: props.disabled ? "default" : "pointer",
        transitionProperty: "background-color, opacity",
        transitionDuration: "180ms",
        transitionTimingFunction: "ease-out",
      }}
    >
      <Text
        class="text-[12px]"
        style={{
          fontWeight: props.selected ? "600" : "400",
          color: props.selected ? "#FFFFFF" : "#C8C2D4",
          textAlign: "center",
        }}
      >
        {props.title}
      </Text>
    </View>
  );
}

type LoginChild = {
  on(event: OutputEvent, handler: (text: string) => void): void;
  on(event: "exit", handler: (result: ExitResult) => void): void;
  write(text: string): void;
  kill(): void;
};

export function SteamCloudSurface(props: {
  initiallyExpanded?: boolean;
  /** False renders the account card inline (no collapse toggle) — used when
   *  it is already scoped by an enclosing tab, so the nesting is redundant. */
  collapsible?: boolean;
  spawnLogin?: (...args: Parameters<typeof process.spawn>) => LoginChild;
}) {
  const collapsible = props.collapsible ?? true;
  // SteamCloudModel state.
  const statusText = signal("checking...");
  const hasSession = signal(false);
  const showLogin = signal(false);
  const busy = signal(false);
  const sheetMessage = signal("");
  const sheetError = signal("");
  const username = signal("");
  const password = signal("");
  const guardCode = signal("");
  const guardNeeded = signal(false);
  // Prefilled from loginusers.vdf (most recent local Steam account) on
  // mount; a successful cloudfetch login also records the account in the
  // marker, which refreshStatus then picks up.
  const detectedAccount = signal("");
  const cloudAuthFailed = signal(false);
  const loginMode = signal<LoginMode>("qr");
  const qrText = signal<string | null>(null);
  const qrPng = signal("");
  const qrUrl = signal("");
  const qrStatus = signal("");
  const guardOffers = signal<GuardOffer[]>([]);
  const expanded = signal(props.initiallyExpanded ?? true);

  // This non-secret marker is written by cloudfetch on a successful Keychain
  // read or login; it avoids a Keychain prompt on every status refresh.
  const refreshStatus = async () => {
    try {
      const marker = JSON.parse(await fs.readFile(`${process.env.HOME}/Library/Application Support/noitaforge/cloud-session.json`, "utf8")) as { modified?: unknown; account?: unknown; service?: unknown };
      if (typeof marker.modified !== "number" || (marker.service !== undefined && marker.service !== (process.env.NOITAFORGE_CLOUDFETCH_SERVICE || "noitaforge-cloudfetch"))) throw new Error("invalid session marker");
      hasSession.set(true);
      const days = Math.floor(Math.max(0, Date.now() / 1000 - marker.modified) / 86400);
      statusText.set(`session stored (${days === 0 ? "today" : `${days} day(s) ago`})`);
      if (typeof marker.account === "string" && marker.account) detectedAccount.set(marker.account);
    } catch { hasSession.set(false); statusText.set("no session stored (or not checked yet)"); }
  };
  // Prefill username/detectedAccount from loginusers.vdf, then read the
  // session marker. Any failure leaves both empty (Swift: try? -> nil).
  const prefillFromLoginUsers = async () => {
    try {
      const text = await fs.readFile(`${process.env.HOME}/Library/Application Support/Steam/config/loginusers.vdf`, "utf8");
      const account = mostRecentLoginUser(text);
      if (account) { detectedAccount.set(account); username.set(account); }
    } catch { /* no Steam install / unreadable file: leave empty */ }
  };
  let initialLoad = false;
  effect(() => {
    if (initialLoad) return;
    initialLoad = true;
    void (async () => { await prefillFromLoginUsers(); await refreshStatus(); })();
  });

  const refreshSession = async () => {
    await refreshStatus();
    sheetMessage.update((m) => m + `[steam cloud] session status refreshed (${statusText()})\n`);
  };

  const noteCloudAuthFailure = (diagnostics: string) => {
    // A failed first login has no stored session to mark expired.
    if (hasSession() && /\b(?:session (?:may have )?expired|HTTP (?:401|403)|unauthori[sz]ed|forbidden|(?:invalid|bad) credentials|rejected the credentials|authentication failed)\b/i.test(diagnostics)) {
      cloudAuthFailed.set(true);
    }
  };

  const spawnLogin = props.spawnLogin ?? process.spawn;
  let loginChild: LoginChild | null = null;
  const cancelLogin = () => {
    const child = loginChild;
    loginChild = null; // Invalidate this attempt before killing it.
    child?.kill();
    busy.set(false);
    showLogin.set(false);
    sheetError.set("");
    sheetMessage.set("");
    password.set("");
    guardCode.set("");
    guardNeeded.set(false);
    qrText.set(null);
    qrUrl.set("");
    qrStatus.set("");
    qrPng.set("");
    guardOffers.set([]);
  };

  const chooseGuard = (index: number) => {
    try { loginChild?.write(`${index + 1}\n`); guardOffers.set([]); }
    catch (e) { sheetError.set(String(e)); }
  };

  // Send the Steam Guard code the user typed after the prompt appeared.
  // One-shot: `sentCode` in startLogin already guards the auto-send path.
  const sendGuardCode = () => {
    const code = guardCode().trim();
    if (!code || !loginChild) return;
    try { loginChild.write(`${code}\n`); guardCode.set(""); guardNeeded.set(false); }
    catch (e) { sheetError.set(String(e)); }
  };

  const startLogin = () => {
    if (busy()) return;
    const u = username().trim();
    if (!u || !password()) { sheetError.set("username and password are required"); return; }
    if (u.includes("\n") || password().includes("\n") || guardCode().includes("\n")) { sheetError.set("Credentials cannot contain newlines"); return; }
    busy.set(true); sheetError.set(""); sheetMessage.set("starting the Steam login...\n");
    try {
      const child = spawnLogin(helper("noitaforge-cloudfetch"), ["login", u], { stdin: "pipe" });
      loginChild = child;
      child.write(`${password()}\n`); password.set("");
      let buffer = "";
      let sentCode = false, choiceShown = false;
      child.on("stderr", (text) => {
        if (loginChild !== child) return;
        buffer += text;
        if (!sentCode && buffer.includes("Steam Guard code (5 characters from the Steam app)")) {
          sentCode = true;
          if (guardCode().trim()) { child.write(`${guardCode().trim()}\n`); guardCode.set(""); }
          else guardNeeded.set(true); // prompt + Send below; never kill the child here
        }
        if (!choiceShown && /guard method \[1-\d+\]/.test(buffer)) {
          choiceShown = true;
          const offers: GuardOffer[] = [];
          for (const match of buffer.matchAll(/cloudfetch:\s+\d+\. ([^\n]+)/g)) offers.push({ type: 0, message: match[1] });
          guardOffers.set(offers);
        }
        // The CLI outputs diagnostics, never credentials.
        sheetMessage.set(buffer.slice(-4000));
      });
      child.on("exit", (exit) => {
        if (loginChild !== child) return;
        loginChild = null; busy.set(false); guardCode.set(""); guardNeeded.set(false); guardOffers.set([]);
        if (exit.code === 0) { showLogin.set(false); cloudAuthFailed.set(false); void refreshStatus(); }
        else {
          noteCloudAuthFailure(`${buffer}\n${exit.error ?? ""}`);
          if (!sheetError()) sheetError.set(exit.error || `Login failed (${exit.code ?? exit.signal}); see details above.`);
        }
      });
    } catch (e) { loginChild = null; busy.set(false); password.set(""); sheetError.set(String(e)); }
  };

  const startQRLogin = () => {
    if (busy()) return;
    busy.set(true);
    qrText.set(null);
    qrUrl.set("");
    qrPng.set("");
    qrStatus.set("starting the QR login...");
    sheetError.set("");
    sheetMessage.set("");
    // The QR flow reads no stdin: cloudfetch shows the code on stdout (the
    // header line, then the half-block rows, re-rendered when Steam rotates
    // the challenge) and says everything else on stderr.
    let collecting = false;
    let diagnostics = "";
    const rows: string[] = [];
    try {
      const child = spawnLogin(helper("noitaforge-cloudfetch"), ["login", "--qr"], { lines: true });
      loginChild = child;
      child.on("stdout", (line) => {
        if (loginChild !== child) return;
        if (line.startsWith("Steam sign-in QR")) {
          collecting = true;
          rows.length = 0;
          return;
        }
        if (!collecting) return;
        const pngPrefix = "cloudfetch: QR PNG ";
        if (line.startsWith(pngPrefix)) {
          // The card's crisp render, one base64 PNG line after the ASCII
          // block; the ASCII stays as the fallback when it is missing.
          qrPng.set(line.slice(pngPrefix.length));
          return;
        }
        if (/^[█▀▄ ]*$/.test(line)) {
          // Publish as it streams: the block is complete per line, and the
          // poll that follows prints nothing until the phone approves.
          rows.push(line);
          qrText.set(rows.join("\n"));
          return;
        }
        collecting = false;
        qrText.set(rows.join("\n"));
      });
      child.on("stderr", (line) => {
        if (loginChild !== child) return;
        diagnostics = (diagnostics + line + "\n").slice(-4000);
        const challenge = line.match(/^cloudfetch: QR challenge: (.+)$/);
        if (challenge) {
          qrUrl.set(challenge[1]);
          return;
        }
        if (line.startsWith("cloudfetch: ")) qrStatus.set(line.slice("cloudfetch: ".length));
        else if (line.trim() && !line.startsWith("cloudfetch-debug: ")) {
          sheetMessage.set((sheetMessage() + line + "\n").slice(-4000));
        }
      });
      child.on("exit", (exit) => {
        if (loginChild !== child) return;
        loginChild = null;
        busy.set(false);
        if (exit.code === 0) {
          showLogin.set(false);
          cloudAuthFailed.set(false);
          void refreshStatus();
        } else {
          noteCloudAuthFailure(`${diagnostics}\n${exit.error ?? ""}`);
          if (!sheetError()) sheetError.set(exit.error || `QR login failed (${exit.code ?? exit.signal}); see details above.`);
        }
      });
    } catch (e) {
      loginChild = null;
      busy.set(false);
      sheetError.set(String(e));
    }
  };

  const summary = () =>
    hasSession()
      ? detectedAccount() === ""
        ? "session stored"
        : detectedAccount()
      : "not signed in";

  const inputClass = "px-3 py-2 rounded-(--radius) bg-muted border border-border";

  // The account card's header + body. It gets a glass sheet of its own when
  // collapsible (a standalone card, as in the wizard); when an enclosing tab
  // already supplies the sheet — the Save Manager's Steam tab — it renders
  // bare instead, because a second sheet inside the first is a box-in-a-box.
  const content = (
    <View class="gap-3">
      <View
        role={collapsible ? "button" : undefined}
        accessibilityLabel="Steam Cloud account"
        accessibilityState={collapsible ? { expanded: expanded() } : undefined}
        onPress={
          collapsible
            ? () => {
                animateCollapse();
                expanded.update((v) => !v);
              }
            : undefined
        }
        class={collapsible ? "flex-row items-center gap-2.5 active:opacity-80" : "flex-row items-center gap-2.5"}
        style={collapsible ? { cursor: "pointer" } : undefined}
      >
        <Text class="text-[14px] font-semibold text-foreground">Steam Cloud account</Text>
        <StatusPill
          text={summary()}
          tone={cloudAuthFailed() ? "warn" : hasSession() ? "ok" : "muted"}
        />
        <View style={{ flex: 1 }} />
        {collapsible && (
          <Text class="text-[12px] text-muted-foreground">{expanded() ? "▾" : "▸"}</Text>
        )}
      </View>

      <If when={!collapsible || expanded()}>
        <View class="gap-3">
          <GlassDivider />
          <Text class="text-[12px] text-muted-foreground">{statusText()}</Text>

          <If when={detectedAccount() !== ""}>
            <Text class="text-[12px] text-muted-foreground">
              {`Detected Steam account: ${detectedAccount()}`}
            </Text>
          </If>

          <If when={cloudAuthFailed()}>
            <View class="gap-2">
              <View class="flex-row items-center gap-1.5">
                <Text class="text-[12px]" style={{ color: WARNING }}>
                  ⚠
                </Text>
                <Text class="text-[12px] text-muted-foreground">
                  Session expired — log in again
                </Text>
              </View>
              <GlassButton
                title="Log in again"
                primary
                size="sm"
                onPress={() => showLogin.set(true)}
              />
            </View>
          </If>

          <If when={hasSession() && !cloudAuthFailed()}>
            <View class="flex-row gap-2">
              <GlassButton title="Refresh Cloud session" size="sm" onPress={refreshSession} />
              <GlassButton
                title="Switch account"
                size="sm"
                onPress={() => showLogin.set(true)}
              />
            </View>
          </If>
          <If when={!hasSession() && !cloudAuthFailed()}>
            <GlassButton
              title="Log in to Steam"
              primary
              size="sm"
              onPress={() => showLogin.set(true)}
            />
          </If>

          <View class="gap-1">
            <Text class="text-[12px] text-muted-foreground" style={{ lineHeight: 17 }}>
              macOS may ask once to allow Keychain access for the cloud session — Always
              Allow stops repeat prompts.
            </Text>
            <Text class="text-[12px] text-muted-foreground" style={{ lineHeight: 17 }}>
              Stores only your Steam session cookie in the macOS Keychain for cloudfetch.
            </Text>
          </View>
        </View>
      </If>
    </View>
  );

  return (
    <View class="gap-3">
      {collapsible ? <GlassPanel class="p-4 gap-3">{content}</GlassPanel> : content}

      <Dialog
        open={showLogin()}
        role="dialog"
        accessibilityLabel="Log in to Steam"
        onOpenChange={(e) => {
          if (!e.open) cancelLogin();
        }}
      >
        <GlassPanel class="p-5 pt-11 gap-3" accent style={{ width: 420 }}>
          <Text class="text-[15px] font-semibold text-foreground">Log in to Steam</Text>

          <View class="flex-row gap-2">
            <ModePill
              title="Scan QR code"
              selected={loginMode() === "qr"}
              disabled={busy()}
              onPress={() => loginMode.set("qr")}
            />
            <ModePill
              title="Password"
              selected={loginMode() === "password"}
              disabled={busy()}
              onPress={() => loginMode.set("password")}
            />
          </View>

          <If when={loginMode() === "password"}>
            <View class="gap-2.5">
              <Text class="text-[12px] text-muted-foreground" style={{ lineHeight: 17 }}>
                The same login the CLI runs (noitaforge-cloudfetch login). The password
                is encrypted in memory for Steam's login endpoint and never stored; only
                the resulting session cookie goes into the Keychain. Steam Guard adapts
                to your account: if it offers a code, paste it below; if it wants an
                approval, just approve the sign-in in the Steam app.
              </Text>
              <Input
                accessibilityLabel="Steam username"
                class={inputClass}
                placeholder="Steam username"
                value={username()}
                autoCapitalize="none"
                autoCorrect={false}
                autoComplete="username"
                readonly={busy()}
                onChange={(e) => username.set(e.value)}
              />
              <Input
                accessibilityLabel="Steam password"
                class={inputClass}
                placeholder="Steam password"
                value={password()}
                masked
                autoCapitalize="none"
                autoCorrect={false}
                autoComplete="current-password"
                readonly={busy()}
                onChange={(e) => password.set(e.value)}
              />
              <Input
                accessibilityLabel="Steam Guard code"
                class={inputClass}
                placeholder="Steam Guard code (if asked)"
                value={guardCode()}
                autoCapitalize="none"
                autoCorrect={false}
                autoComplete="one-time-code"
                readonly={busy() && !guardNeeded()}
                onChange={(e) => guardCode.set(e.value)}
              />
              <If when={guardNeeded()}>
                <View class="gap-2">
                  <Text class="text-[12px] text-muted-foreground" style={{ lineHeight: 17 }}>
                    Steam is asking for a Steam Guard code. Type it above, then send it.
                  </Text>
                  <GlassButton
                    title="Send Steam Guard code"
                    size="sm"
                    disabled={guardCode().trim() === ""}
                    onPress={sendGuardCode}
                  />
                </View>
              </If>
            </View>
          </If>

          <If when={loginMode() === "qr"}>
            <View class="gap-2.5">
              <Text
                class="text-[12px] text-muted-foreground"
                style={{ lineHeight: 17, textAlign: "center" }}
              >
                Scan the code with the Steam mobile app (Steam Guard &gt; Scan QR Code)
                and approve the sign-in there. Needs the Steam Guard Mobile
                Authenticator active.
              </Text>
              <If when={qrPng() !== "" || qrText() !== null}>
                <View
                  class="p-3 self-center"
                  style={{ backgroundColor: "#FFFFFF", borderRadius: 8 }}
                >
                  <If when={qrPng()}>
                    {(png) => (
                      // The card's crisp render: a nearest-neighbour PNG from
                      // the same matrix as the ASCII fallback below.
                      <Image
                        accessibilityLabel="Steam sign-in QR code"
                        src={`data:image/png;base64,${png()}`}
                        style={{ width: 168, height: 168 }}
                      />
                    )}
                  </If>
                  <If when={qrPng() === "" && qrText() !== null}>
                    {(text) => (
                      // Fallback: cloudfetch's half-block QR — dark modules on
                      // the white card, monospaced at one line per half-row so
                      // the blocks tile into scannable squares.
                      <Text
                        accessibilityLabel="Steam sign-in QR code"
                        style={{
                          fontFamily: "Menlo",
                          fontSize: 7,
                          lineHeight: 7,
                          color: "#16141D",
                        }}
                      >
                        {text()}
                      </Text>
                    )}
                  </If>
                </View>
              </If>
              <If when={qrText() === null && qrPng() === ""}>
                <Text
                  class="text-[12px] text-muted-foreground"
                  style={{ textAlign: "center" }}
                >
                  {busy() ? "waiting for the QR..." : 'press "Start QR login" to show the code'}
                </Text>
              </If>
              <If when={qrText() === null && qrUrl() !== ""}>
                <Text
                  class="font-mono text-[12px] text-muted-foreground"
                  style={{ textAlign: "center" }}
                >
                  {qrUrl()}
                </Text>
              </If>
              <If when={qrStatus() !== ""}>
                <Text
                  class="text-[12px] text-muted-foreground"
                  style={{ textAlign: "center" }}
                >
                  {qrStatus()}
                </Text>
              </If>
            </View>
          </If>

          <If when={guardOffers().length > 0}>
            <View class="gap-2">
              <Text class="text-[12px] text-muted-foreground">
                Steam offers several Steam Guard methods; pick one:
              </Text>
              <Each of={guardOffers()} key="index">
                {(offer, index) => (
                  <GlassButton
                    title={guardOfferLabel(offer())}
                    size="sm"
                    onPress={() => chooseGuard(index())}
                  />
                )}
              </Each>
            </View>
          </If>

          <If when={sheetMessage() !== ""}>
            <Text class="text-[12px] text-muted-foreground">{sheetMessage()}</Text>
          </If>
          <If when={sheetError() !== ""}>
            <Text class="text-[12px]" style={{ color: WARNING }}>
              {sheetError()}
            </Text>
          </If>

          <GlassDivider />

          <View class="flex-row items-center justify-end gap-2">
            <GlassButton title="Cancel" size="sm" onPress={cancelLogin} />
            <If when={loginMode() === "password"}>
              <GlassButton
                title={busy() ? "Working..." : "Log in"}
                primary
                size="sm"
                disabled={busy()}
                onPress={startLogin}
              />
            </If>
            <If when={loginMode() === "qr"}>
              <GlassButton
                title={busy() ? "Waiting..." : "Start QR login"}
                primary
                size="sm"
                disabled={busy()}
                onPress={startQRLogin}
              />
            </If>
          </View>
        </GlassPanel>
      </Dialog>
    </View>
  );
}
