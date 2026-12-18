import { Image, signal, Text, View } from "nsh";
import * as fs from "fs/promises";
import process from "process";
import type { ChildProcess } from "process";
import { helper } from "../tools";
import { Dialog, Input } from "nsh/base";
import { ACCENT, GlassButton, GlassPanel } from "../components/Glass";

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

const LOGIN_STUB =
  "QR login is not wired in the NSH port yet — use noitaforge-cloudfetch login --qr for now.";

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
      onPress={props.disabled ? undefined : props.onPress}
      class={props.disabled ? "flex-1 px-3 py-1.5 opacity-40" : "flex-1 px-3 py-1.5 active:opacity-80"}
      style={{
        backgroundColor: props.selected ? ACCENT : "rgba(255,255,255,0.08)",
        borderRadius: 8,
      }}
    >
      <Text
        class="text-[12px]"
        style={{
          fontWeight: props.selected ? "600" : "400",
          color: props.selected ? "#FFFFFF" : "#9C94B4",
          textAlign: "center",
        }}
      >
        {props.title}
      </Text>
    </View>
  );
}

export function SteamCloudSurface() {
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
  // TODO: parse loginusers.vdf for the most recent local Steam account.
  // A successful cloudfetch login also records the account in the marker.
  const detectedAccount = signal("");
  const cloudAuthFailed = signal(false);
  const loginMode = signal<LoginMode>("password");
  const qrImageUrl = signal<string | null>(null);
  const qrStatus = signal("");
  const guardOffers = signal<GuardOffer[]>([]);
  // False until the first expanded toggle: the card starts expanded so
  // the surface is useful standalone (Swift starts collapsed in its
  // accordion; the shell composes surfaces, not accordion cards).
  const expanded = signal(true);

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
  void refreshStatus();

  const refreshSession = () => {
    void refreshStatus();
    sheetMessage.update((m) => m + `[steam cloud] session status refreshed (${statusText()})\n`);
  };

  const noteCloudAuthFailure = () => {
    cloudAuthFailed.set(true);
  };

  let loginChild: ChildProcess | null = null;
  let loginCancelled = false;
  const cancelLogin = () => {
    if (loginChild) { loginCancelled = true; loginChild.kill(); }
    if (busy()) {
      // The child is terminated above before clearing the sheet.
      busy.set(false);
      sheetMessage.set("");
      sheetError.set("");
      password.set("");
      guardCode.set("");
      qrImageUrl.set(null);
      qrStatus.set("");
      guardOffers.set([]);
      showLogin.set(false);
      return;
    }
    showLogin.set(false);
    sheetError.set("");
    sheetMessage.set("");
    password.set("");
    guardCode.set("");
    qrImageUrl.set(null);
    qrStatus.set("");
    guardOffers.set([]);
  };

  const chooseGuard = (index: number) => {
    try { loginChild?.write(`${index + 1}\n`); guardOffers.set([]); }
    catch (e) { sheetError.set(String(e)); }
  };

  const startLogin = () => {
    if (busy()) return;
    const u = username().trim();
    if (!u || !password()) { sheetError.set("username and password are required"); return; }
    if (u.includes("\n") || password().includes("\n") || guardCode().includes("\n")) { sheetError.set("Credentials cannot contain newlines"); return; }
    busy.set(true); sheetError.set(""); sheetMessage.set("starting the Steam login...\n");
    loginCancelled = false;
    try {
      const child = process.spawn(helper("noitaforge-cloudfetch"), ["login", u], { stdin: "pipe" });
      loginChild = child;
      child.write(`${password()}\n`); password.set("");
      let buffer = "";
      let sentCode = false, choiceShown = false;
      child.on("stderr", (text) => {
        buffer += text;
        if (!sentCode && buffer.includes("Steam Guard code (5 characters from the Steam app)")) {
          sentCode = true;
          if (guardCode().trim()) { child.write(`${guardCode().trim()}\n`); guardCode.set(""); }
          else { sheetError.set("A Steam Guard code is required; cancel and retry with your code."); child.kill(); }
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
        loginChild = null; busy.set(false); guardCode.set(""); guardOffers.set([]);
        if (loginCancelled) return;
        if (exit.code === 0) { showLogin.set(false); cloudAuthFailed.set(false); void refreshStatus(); }
        else if (!sheetError()) sheetError.set(exit.error || `Login failed (${exit.code ?? exit.signal}); see details above.`);
      });
    } catch (e) { loginChild = null; busy.set(false); password.set(""); sheetError.set(String(e)); }
  };

  const startQRLogin = () => {
    if (busy()) return;
    busy.set(true);
    qrImageUrl.set(null);
    qrStatus.set("starting the QR login...");
    sheetError.set("");
    sheetMessage.set("");
    // TODO: runQRLoginFlow (BeginAuthSessionViaQR): showQR renders the
    // code, the poll waits for scan + approval in the Steam app.
    busy.set(false);
    sheetError.set(LOGIN_STUB);
  };

  const summary = () =>
    hasSession()
      ? detectedAccount() === ""
        ? "session stored"
        : detectedAccount()
      : "not signed in";

  const inputClass = "px-3 py-2 rounded-(--radius) bg-muted border border-border";

  return (
    <View class="gap-3">
      <GlassPanel class="p-3 gap-2">
        <View
          role="button"
          accessibilityLabel="Steam Cloud"
          onPress={() => expanded.update((v) => !v)}
          class="flex-row items-center gap-2 active:opacity-80"
        >
          <View
            class="h-2 w-2 rounded-full"
            style={{ backgroundColor: hasSession() ? "#22C55E" : "#9C94B4" }}
          />
          <Text class="text-[13px] font-semibold text-foreground">Steam Cloud</Text>
          <Text class="text-[11px] text-muted-foreground">{summary()}</Text>
          <View style={{ flex: 1 }} />
          <Text class="text-[10px] text-muted-foreground">{expanded() ? "▾" : "▸"}</Text>
        </View>

        <If when={expanded()}>
          <View class="gap-2">
            <Text class="text-[11px] text-muted-foreground">{statusText()}</Text>

            <If when={detectedAccount() !== ""}>
              <Text class="text-[10px] text-muted-foreground">
                {`Detected Steam account: ${detectedAccount()}`}
              </Text>
            </If>

            <If when={cloudAuthFailed()}>
              <View class="gap-2">
                <View class="flex-row items-center gap-1.5">
                  <Text class="text-[11px]" style={{ color: "#F59E0B" }}>
                    ⚠
                  </Text>
                  <Text class="text-[11px] text-muted-foreground">
                    Session expired — log in again
                  </Text>
                </View>
                <GlassButton title="Log in again" onPress={() => showLogin.set(true)} />
              </View>
            </If>

            <If when={hasSession() && !cloudAuthFailed()}>
              <GlassButton title="Refresh" onPress={refreshSession} />
            </If>
            <If when={!hasSession() && !cloudAuthFailed()}>
              <GlassButton title="Log in to Steam" onPress={() => showLogin.set(true)} />
            </If>

            <Text class="text-[10px] text-muted-foreground">
              macOS may ask once to allow Keychain access for the cloud session — Always
              Allow stops repeat prompts.
            </Text>
            <Text class="text-[10px] text-muted-foreground">
              Stores only your Steam session cookie in the macOS Keychain for cloudfetch.
            </Text>
          </View>
        </If>
      </GlassPanel>

      <Dialog
        open={showLogin()}
        role="dialog"
        accessibilityLabel="Log in to Steam"
        onOpenChange={(e) => {
          if (!e.open) cancelLogin();
        }}
      >
        <GlassPanel class="p-4 gap-3" accent>
          <View style={{ width: 460 }} class="gap-3">
            <Text class="text-[15px] font-semibold text-foreground">Log in to Steam</Text>

            <View class="flex-row gap-2">
              <ModePill
                title="Password"
                selected={loginMode() === "password"}
                disabled={busy()}
                onPress={() => loginMode.set("password")}
              />
              <ModePill
                title="Scan QR code"
                selected={loginMode() === "qr"}
                disabled={busy()}
                onPress={() => loginMode.set("qr")}
              />
            </View>

            <If when={loginMode() === "password"}>
              <View class="gap-3">
                <Text class="text-[11px] text-muted-foreground">
                  The same login the CLI runs (noitaforge-cloudfetch login). The password
                  is encrypted in memory for Steam's login endpoint and never stored; only
                  the resulting session cookie goes into the Keychain. Steam Guard adapts
                  to your account: if it offers a code, paste it below; if it wants an
                  approval, just approve the sign-in in the Steam app.
                </Text>
                <Input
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
                  class={inputClass}
                  placeholder="Steam Guard code (if asked)"
                  value={guardCode()}
                  autoCapitalize="none"
                  autoCorrect={false}
                  autoComplete="one-time-code"
                  readonly={busy()}
                  onChange={(e) => guardCode.set(e.value)}
                />
              </View>
            </If>

            <If when={loginMode() === "qr"}>
              <View class="gap-3">
                <Text class="text-[11px] text-muted-foreground">
                  QR login: no password, no code. Start the QR login, scan the code with
                  the Steam mobile app (Steam Guard &gt; Scan QR Code) and approve the
                  sign-in there. Needs the Steam Guard Mobile Authenticator active. Only
                  approve a QR this window just showed you - it is your own login attempt
                  from this Mac.
                </Text>
                <If when={qrImageUrl()}>
                  {(url) => (
                    <View
                      class="p-2 self-start"
                      style={{ backgroundColor: "#FFFFFF", borderRadius: 6 }}
                    >
                      <Image src={url()} style={{ width: 240, height: 240 }} />
                    </View>
                  )}
                </If>
                <If when={qrImageUrl() === null}>
                  <Text class="text-[11px] text-muted-foreground">
                    {busy() ? "waiting for the QR..." : 'press "Start QR login" to show the code'}
                  </Text>
                </If>
                <If when={qrStatus() !== ""}>
                  <Text class="text-[11px] text-muted-foreground">{qrStatus()}</Text>
                </If>
              </View>
            </If>

            <If when={guardOffers().length > 0}>
              <View class="gap-2">
                <Text class="text-[11px] text-muted-foreground">
                  Steam offers several Steam Guard methods; pick one:
                </Text>
                <Each of={guardOffers()} key="index">
                  {(offer, index) => (
                    <GlassButton
                      title={guardOfferLabel(offer())}
                      onPress={() => chooseGuard(index())}
                    />
                  )}
                </Each>
              </View>
            </If>

            <If when={sheetMessage() !== ""}>
              <Text class="text-[10px] text-muted-foreground">{sheetMessage()}</Text>
            </If>
            <If when={sheetError() !== ""}>
              <Text class="text-[11px]" style={{ color: "#F59E0B" }}>
                {sheetError()}
              </Text>
            </If>

            <View class="flex-row items-center gap-2">
              <If when={busy()}>
                <Text class="text-[11px] text-muted-foreground">Working…</Text>
              </If>
              <If when={loginMode() === "password"}>
                <GlassButton
                  title={busy() ? "Working..." : "Log in"}
                  primary
                  onPress={startLogin}
                />
              </If>
              <If when={loginMode() === "qr"}>
                <GlassButton
                  title={busy() ? "Waiting..." : "Start QR login"}
                  primary
                  onPress={startQRLogin}
                />
              </If>
              <GlassButton title="Cancel" onPress={cancelLogin} />
            </View>
          </View>
        </GlassPanel>
      </Dialog>
    </View>
  );
}
