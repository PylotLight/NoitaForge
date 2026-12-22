import { effect, signal, Text, View } from "nsh";
import process from "process";
import { helper } from "../tools";
import { BODY_TEXT, GlassButton, GlassPanel, SubtleAction, WARNING } from "../components/Glass";
import { checkWorkshopManifest } from "../workshop";
import type { WorkshopCheckResult } from "../workshop";

export type WorkshopResetResult = { code: number; stdout: string; stderr: string };

// Setup card that spots Steam's stale workshop manifest: appworkshop_881100.acf
// lists items as installed while their files under workshop/content/881100
// are gone. Offers the reset (quit Steam, back up the manifest, restart Steam)
// only after confirmation.
export function WorkshopCheckCard(props: {
  check?: () => Promise<WorkshopCheckResult>;
  reset?: () => Promise<WorkshopResetResult>;
} = {}) {
  const status = signal<"checking" | "ok" | "stale" | "resetting" | "reset" | "error">("checking");
  const missing = signal<string[]>([]);
  const total = signal(0);
  const error = signal("");
  const confirming = signal(false);

  const check = props.check ?? (() => checkWorkshopManifest());
  const reset = props.reset ?? (() =>
    process.run(helper("wizard"), ["--reset-workshop"], { timeoutMs: 120000 }));

  const runCheck = async () => {
    if (status() === "resetting") return;
    status.set("checking");
    error.set("");
    confirming.set(false);
    try {
      const result = await check();
      if (result.state === "stale" && result.missing.length > 0) {
        missing.set(result.missing);
        total.set(result.total);
        status.set("stale");
      } else {
        missing.set([]);
        total.set(0);
        status.set("ok");
      }
    } catch (e) {
      error.set(`Couldn't check Steam workshop files: ${String(e)}`);
      status.set("error");
    }
  };

  let started = false;
  effect(() => {
    if (started) return;
    started = true;
    void runCheck();
  });

  const doReset = async () => {
    if (status() === "resetting") return;
    confirming.set(false);
    status.set("resetting");
    error.set("");
    try {
      const result = await reset();
      if (result.code !== 0) {
        throw new Error(result.stderr.trim() || `Workshop reset failed (exit ${result.code}).`);
      }
      status.set("reset");
    } catch (e) {
      error.set(String(e));
      status.set("error");
    }
  };

  const visible = () => status() !== "checking" && status() !== "ok";

  return (
    <If when={visible()}>
      <GlassPanel class="p-3 gap-2" style={{ borderColor: "rgba(245,158,11,0.45)" }}>
        <If when={status() === "stale"}>
          <Text class="text-[13px] font-semibold" style={{ color: WARNING }}>Steam workshop files are missing</Text>
          <Text class="text-[12px]" style={{ lineHeight: 17, color: BODY_TEXT }}>
            {`${missing().length} of ${total()} workshop item${total() === 1 ? "" : "s"} listed as installed in Steam's manifest have no files under workshop/content/881100. Noita can load mods partially and show a blank screen.`}
          </Text>
          <Text class="font-mono text-[11px]" style={{ color: BODY_TEXT }}>{missing().join(", ")}</Text>
          <If when={!confirming()}>
            <View class="flex-row gap-2 items-center">
              <GlassButton title="Reset workshop cache" size="sm" onPress={() => confirming.set(true)} />
              <SubtleAction title="Check again" onPress={() => void runCheck()} />
            </View>
          </If>
          <If when={confirming()}>
            <Text class="text-[12px]" style={{ lineHeight: 17, color: BODY_TEXT }}>
              Reset Steam's workshop manifest? Steam will quit, the manifest will be moved to a backup under Application Support/noitaforge/backups, and Steam will restart to re-download your subscribed mods. Your saves and mod settings are not touched.
            </Text>
            <View class="flex-row gap-2">
              <GlassButton title="Not now" size="sm" onPress={() => confirming.set(false)} />
              <GlassButton title="Reset and restart Steam" primary size="sm" onPress={() => void doReset()} />
            </View>
          </If>
        </If>

        <If when={status() === "resetting"}>
          <Text class="text-[13px] font-semibold text-foreground">Resetting workshop cache…</Text>
          <Text class="text-[12px]" style={{ lineHeight: 17, color: BODY_TEXT }}>
            Asking Steam to quit, backing up the manifest and restarting Steam.
          </Text>
        </If>

        <If when={status() === "reset"}>
          <Text class="text-[13px] font-semibold text-foreground">Workshop cache reset</Text>
          <Text class="text-[12px]" style={{ lineHeight: 17, color: BODY_TEXT }}>
            The old manifest was backed up to Application Support/noitaforge/backups and Steam is re-downloading your mods. Wait for Steam's downloads to finish, then check again.
          </Text>
          <View class="flex-row gap-2 items-center">
            <SubtleAction title="Check again" onPress={() => void runCheck()} />
          </View>
        </If>

        <If when={status() === "error"}>
          <Text class="text-[13px] font-semibold" style={{ color: WARNING }}>Workshop check failed</Text>
          <Text class="text-[12px]" style={{ lineHeight: 17, color: BODY_TEXT }}>{error()}</Text>
          <View class="flex-row gap-2 items-center">
            <SubtleAction title="Try again" onPress={() => void runCheck()} />
          </View>
        </If>
      </GlassPanel>
    </If>
  );
}
