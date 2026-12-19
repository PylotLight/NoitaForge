import { effect, signal, Text, View } from "nsh";
import type { Signal } from "nsh";
import * as fs from "fs/promises";
import process from "process";
import { helper } from "../tools";
import { Dialog, Select } from "nsh/base";
import type { SelectItem } from "nsh/base";
import type { JSX } from "nsh/jsx-runtime";
import { SteamImportSurface } from "./steamImport";
import {
  GlassButton,
  GlassDivider,
  GlassPanel,
  StatusPill,
} from "../components/Glass";
import { palette } from "../components/Theme";

// Save Manager card, ported from SaveManagerModel (~1237) and WipeSlotSheet
// (~1595) in tools/setup_gui/SetupApp.swift, with the card UI from
// ContentView (~1966) and the listing/formatting helpers from
// tools/save_core.swift (saveFormatBytes/saveFormatDate/saveIsSlotName).
// Mutations use the native CLI, including its snapshot-first safety checks.

// save_core.swift SaveSlotInfo / SaveEntryInfo (`modified` as epoch ms,
// formatted by formatSaveDate like Swift's Date?).
type SaveSlotInfo = {
  name: string;
  path: string;
  bytes: number;
  files: number;
  modified: number | null;
  isSlotName: boolean;
};

type SaveEntryInfo = {
  name: string;
  path: string;
  bytes: number;
  files: number;
  modified: number | null;
};

const home = process.env.HOME ?? "";
const base = `${home}/Library/Application Support/noitaforge`;
const saveRoot = process.env.NOITAFORGE_SAVE || `${base}/AppData/LocalLow/Nolla_Games_Noita`;

// Total bytes/file count under `dir`, walking subdirectories in parallel.
async function walkDir(dir: string): Promise<[number, number]> {
  const children = await fs.readdir(dir);
  const stats = await Promise.all(
    children.map(async (child) => ({ child, st: await fs.lstat(`${dir}/${child}`) })),
  );
  let bytes = 0, files = 0;
  const subdirs: string[] = [];
  for (const { child, st } of stats) {
    if (st.isSymbolicLink()) continue;
    if (st.isDirectory()) subdirs.push(child);
    else { bytes += st.size; files++; }
  }
  const nested = await Promise.all(subdirs.map((d) => walkDir(`${dir}/${d}`)));
  for (const [b, f] of nested) { bytes += b; files += f; }
  return [bytes, files];
}

async function listEntries(root: string): Promise<SaveEntryInfo[]> {
  let entries: Awaited<ReturnType<typeof fs.readdir>>;
  try { entries = await fs.readdir(root); } catch (e) {
    if ((e as { code?: string }).code === "ENOENT") return [];
    throw e;
  }
  // Walk every entry in parallel: awaiting each slot's files one by one made
  // the listing take a second or two on a real save tree.
  const listed = await Promise.all(
    entries.sort().map(async (name): Promise<SaveEntryInfo | null> => {
      const path = `${root}/${name}`;
      const stat = await fs.stat(path);
      if (!stat.isDirectory()) return null;
      const [bytes, files] = await walkDir(path);
      return { name, path, bytes, files, modified: stat.mtimeMs };
    }),
  );
  return listed.filter((entry): entry is SaveEntryInfo => entry !== null);
}

// saveFormatBytes (save_core.swift ~284).
function formatSaveBytes(n: number): string {
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${Math.round(n / 1024)}K`;
  if (n < 1024 * 1024 * 1024) return `${(n / (1024 * 1024)).toFixed(1)}M`;
  return `${(n / (1024 * 1024 * 1024)).toFixed(1)}G`;
}

// saveFormatDate (save_core.swift ~299): en_US_POSIX "yyyy-MM-dd HH:mm".
function formatSaveDate(ts: number | null): string {
  if (ts === null) return "unknown";
  const d = new Date(ts);
  const pad = (v: number) => String(v).padStart(2, "0");
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
}

// saveIsSlotName (save_core.swift ~124): save_shared, or save + 2 digits.
function isSlotName(name: string): boolean {
  if (name === "save_shared") return true;
  return /^save\d\d$/.test(name);
}

// The save-tree listing is app-wide state — the Save Manager mounts once —
// so it lives at module scope and the shell warms it at startup
// (preloadSaves): the first visit to the tab finds the data in place instead
// of walking the save tree after a click. `loaded` tells "no saves yet" apart
// from "still walking" so the card can show a skeleton, not an empty gap.
const slots = signal<SaveSlotInfo[]>([]);
const snapshots = signal<SaveEntryInfo[]>([]);
const backups = signal<SaveEntryInfo[]>([]);
const statusText = signal("checking...");
const loaded = signal(false);
const chosenSlot = signal("");
const chosenSnapshot = signal("");
const chosenBackup = signal("");

let refreshRequest = 0;
async function refreshSaves(): Promise<void> {
  const request = ++refreshRequest;
  try {
    const [ss, snaps, backs] = await Promise.all([
      listEntries(saveRoot), listEntries(`${base}/snapshots`), listEntries(`${base}/backups`),
    ]);
    if (request !== refreshRequest) return;
    const sl = ss.map((s) => ({ ...s, isSlotName: isSlotName(s.name) }));
    slots.set(sl); snapshots.set(snaps); backups.set(backs);
    statusText.set(sl.length ? `${sl.filter((s) => s.isSlotName).length} slot(s), ${snaps.length} snapshot(s), ${backs.length} backup(s)` : `no save root yet (${saveRoot})`);
    if (!sl.some((s) => s.name === chosenSlot())) chosenSlot.set(sl.find((s) => s.isSlotName)?.name ?? sl[0]?.name ?? "");
    if (!snaps.some((s) => s.name === chosenSnapshot())) chosenSnapshot.set(snaps[snaps.length - 1]?.name ?? "");
    if (!backs.some((s) => s.name === chosenBackup())) chosenBackup.set(backs[backs.length - 1]?.name ?? "");
    loaded.set(true);
  } catch (e) {
    if (request === refreshRequest) statusText.set(`Cannot read saves: ${String(e)}`);
  }
}

// Warm the listing with no card mounted yet (called once from the shell).
export function preloadSaves(): void {
  void refreshSaves();
}

// One labelled picker row (SwiftUI Picker("Slot"/"Snapshot"/"Backup")).
function SavePicker(props: {
  label: string;
  items: SelectItem[];
  value: string;
  onChange: (value: string) => void;
}): JSX.Element {
  return (
    <View class="flex-row items-center gap-2">
      <Text class="text-[12px] text-muted-foreground" style={{ width: 68 }}>
        {props.label}
      </Text>
      <View style={{ flex: 1 }}>
        <Select
          accessibilityLabel={props.label}
          items={props.items}
          value={props.value === "" ? null : props.value}
          placeholder={props.label}
          onChange={(e) => {
            if (e.value !== null) props.onChange(e.value);
          }}
          popupClass="bg-popover border border-border rounded-(--radius)"
          itemClass="px-3 py-2"
          trigger={
            <View
              class="flex-row items-center gap-2 px-3 py-1.5 bg-muted border border-border active:opacity-80"
              style={{ borderRadius: 10, borderCurve: "continuous", cursor: "pointer" }}
            >
              <Text class="text-[12px] text-foreground">
                {props.value === "" ? props.label : props.value}
              </Text>
              <View style={{ flex: 1 }} />
              <Text class="text-[11px] text-muted-foreground">▾</Text>
            </View>
          }
        />
      </View>
    </View>
  );
}

// The Save Manager holds two distinct jobs — local slot management and the
// Steam Cloud import — so it is tabbed rather than one long scroll. Both
// sections stay mounted (the inactive one hidden) so an in-flight import and
// the shared busy/importRevision signals survive a tab switch.
export function SaveManagerSurface(props: { width: number }) {
  const localBusy = signal(false);
  const importBusy = signal(false);
  const importRevision = signal(0);
  const tab = signal<"local" | "steam">("local");

  const tabButton = (id: "local" | "steam", label: string) => (
    <View
      role="tab"
      onPress={() => tab.set(id)}
      accessibilityLabel={label}
      accessibilityState={{ selected: tab() === id }}
      class="px-3 py-1.5 active:opacity-80"
      style={{
        backgroundColor: tab() === id ? palette().solid : "rgba(255,255,255,0.06)",
        borderRadius: 10,
        borderCurve: "continuous",
        cursor: "pointer",
      }}
    >
      <Text
        style={{
          fontSize: 12,
          fontWeight: tab() === id ? "600" : "500",
          color: tab() === id ? "#FFFFFF" : "#E0DCE9",
        }}
      >
        {label}
      </Text>
    </View>
  );

  // Both sections stay mounted (the inactive one hidden) so an in-flight
  // import and the shared busy/importRevision signals survive a tab switch.
  // No inner Scroll: like every other surface, the window sizeToContent and
  // hugs the visible tab's card, so nothing clips inside a fixed viewport.
  return (
    <View class="gap-2.5" style={{ width: props.width }}>
      <View role="tablist" class="flex-row items-center gap-2">
        {tabButton("local", "Local saves")}
        {tabButton("steam", "Steam")}
      </View>
      <View style={{ display: tab() === "local" ? "flex" : "none" }}>
        {/* The width keeps the surface's text wrapping at the shell's column:
            without a Scroll's contentStyle the paragraphs would otherwise
            size the window wider than the shell. */}
        <View testID="save-manager" class="gap-3 pb-2" style={{ width: props.width }}>
          <LocalSaves busy={localBusy} importing={importBusy} importRevision={importRevision} />
        </View>
      </View>
      <View style={{ display: tab() === "steam" ? "flex" : "none" }}>
        <View testID="save-manager-steam" class="gap-3 pb-2" style={{ width: props.width }}>
          <SteamImportSurface
            importBusy={importBusy}
            localBusy={localBusy}
            onImportFinished={() => importRevision.update((revision) => revision + 1)}
          />
        </View>
      </View>
    </View>
  );
}

function LocalSaves(props: {
  busy: Signal<boolean>;
  importing: () => boolean;
  importRevision: () => number;
}) {
  // SaveManagerModel state. The listing and the pickers' choices are module
  // state (refreshSaves); only this card's own transient state lives here.
  const result = signal("");
  const busy = props.busy;
  const blocked = () => busy() || props.importing();
  const showDeleteSnapshotConfirm = signal(false);
  const showDeleteBackupConfirm = signal(false);
  const showWipeSheet = signal(false);

  // Refresh on mount (the tree may have changed while the tab was closed) and
  // after every import. The startup preload means the first paint already has
  // the listing, so this re-walk never gates what the user sees.
  effect(() => {
    props.importRevision();
    void refreshSaves();
  });

  const run = async (_label: string, args: string[]) => {
    if (blocked()) return;
    busy.set(true); result.set("");
    try {
      const output = await process.run(helper("noitaforge-save"), args, { timeoutMs: 300000 });
      result.set([output.stdout.trim(), output.stderr.trim()].filter(Boolean).join("\n") || (output.code === 0 ? "Done" : `Command failed (${output.code})`));
    } catch (e) { result.set(String(e)); }
    busy.set(false);
    await refreshSaves();
  };

  const validate = () => {
    // Swift returns the full saveFormatReport(r) findings text.
    void run("validate", ["validate"]);
  };

  const snapshotNow = () => {
    void run("snapshot", ["snapshot"]);
  };

  const backupChosen = () => {
    if (chosenSlot() === "") {
      result.set("no slot to back up");
      return;
    }
    const slot = chosenSlot();
    void run(`backup ${slot}`, ["backup", "--slot", slot]);
  };

  const restoreChosen = () => {
    if (chosenSlot() === "" || chosenSnapshot() === "") {
      result.set("pick a slot and a snapshot first");
      return;
    }
    const slot = chosenSlot();
    void run(`restore ${slot}`, ["restore", "--slot", slot, "--from", chosenSnapshot()]);
  };

  const deleteChosenSnapshot = () => {
    if (chosenSnapshot() === "") return;
    void run("delete snapshot", ["delete-snapshot", chosenSnapshot()]);
  };

  const deleteChosenBackup = () => {
    if (chosenBackup() === "") return;
    void run("delete backup", ["delete-backup", chosenBackup()]);
  };

  // The steam-sync game-closed pattern: never wipe under a running game.
  // Swift checks pgrep; the port has no process check wired yet.
  const gameIsRunning = async () => {
    for (const args of [["-x", "noitaforge"], ["-x", "NoitaForge"], ["-f", "MacOS/noitaforge"], ["-f", "MacOS/NoitaForge"], ["-f", "noita\\.exe"]]) {
      const r = await process.run("/usr/bin/pgrep", args);
      if (r.code === 0) return true;
      if (r.code !== 1) throw new Error("Could not check whether the game is running");
    }
    return false;
  };

  const wipeChosenSlot = async () => {
    if (blocked() || chosenSlot() === "") return;
    try { if (await gameIsRunning()) {
      result.set("the game is running — close it first, then wipe a slot");
      return;
    }
    showWipeSheet.set(true);
    } catch (e) { result.set(`Cannot safely wipe: ${String(e)}`); }
  };

  const confirmWipeSlot = async () => {
    showWipeSheet.set(false);
    if (blocked() || chosenSlot() === "") return;
    const slot = chosenSlot();
    try {
      if (await gameIsRunning()) { result.set("the game is running — close it first, then wipe a slot"); return; }
      void run(`wipe slot ${slot}`, ["wipe-slot", slot]);
    } catch (e) { result.set(`Cannot safely wipe: ${String(e)}`); }
  };

  const cancelWipe = () => {
    showWipeSheet.set(false);
  };

  const confirmDeleteSnapshot = () => {
    showDeleteSnapshotConfirm.set(false);
    deleteChosenSnapshot();
  };

  const confirmDeleteBackup = () => {
    showDeleteBackupConfirm.set(false);
    deleteChosenBackup();
  };

  // CollapsibleCard summary for the save-manager card (~1969).
  const summary = () =>
    slots().length === 0
      ? "no saves"
      : `${slots().length} slot(s), ${snapshots().length} snapshot(s)`;

  const slotItems = (): SelectItem[] =>
    slots().map((s) => ({ value: s.name, title: s.name }));
  const snapshotItems = (): SelectItem[] =>
    snapshots().map((s) => ({ value: s.name, title: s.name }));
  const backupItems = (): SelectItem[] =>
    backups().map((b) => ({ value: b.name, title: b.name }));

  return (
    <View class="gap-3">
      <GlassPanel class="p-4 gap-3">
        {/* The tab owns the "Local saves" framing now, so this is a static
            title row (no collapse toggle); the body always renders. */}
        <View class="flex-row items-center gap-2.5">
          <Text class="text-[14px] font-semibold text-foreground">Local saves</Text>
          <StatusPill text={summary()} tone={slots().length > 0 ? "ok" : "muted"} />
        </View>

        <View class="gap-3">
          <GlassDivider />
          <Text class="text-[12px] text-muted-foreground">{statusText()}</Text>

          {/* Skeleton while the save tree is still being walked: the shape of
              the slot rows, so a cold open reads as loading, not empty. */}
          <If when={!loaded()}>
            <View class="gap-1.5">
              <View style={{ height: 30, borderRadius: 8, backgroundColor: "rgba(255,255,255,0.05)" }} />
              <View style={{ height: 30, borderRadius: 8, backgroundColor: "rgba(255,255,255,0.04)" }} />
              <View style={{ height: 30, borderRadius: 8, backgroundColor: "rgba(255,255,255,0.03)" }} />
            </View>
          </If>

          <If when={slots().length > 0}>
            <View class="gap-1.5">
              <Each of={slots().slice(0, 5)}>
                {(slot) => (
                  <View
                    class="flex-row items-center justify-between px-2.5 py-1.5"
                    style={{
                      borderRadius: 8,
                      backgroundColor: "rgba(255,255,255,0.04)",
                      borderWidth: 1,
                      borderColor: "rgba(255,255,255,0.07)",
                    }}
                  >
                    <Text
                      class="text-[12px] font-medium text-foreground"
                      style={{ fontFamily: "ui-monospace, Menlo, monospace" }}
                    >
                      {slot().name}
                    </Text>
                    <Text
                      class="text-[12px] text-muted-foreground"
                      style={{ fontFamily: "ui-monospace, Menlo, monospace" }}
                    >
                      {`${formatSaveBytes(slot().bytes)} · ${formatSaveDate(slot().modified)}`}
                    </Text>
                  </View>
                )}
              </Each>
              <If when={slots().length > 5}>
                <Text class="text-[12px] text-muted-foreground">
                  {`+${slots().length - 5} more`}
                </Text>
              </If>
            </View>
          </If>

          <If when={snapshots().length > 0}>
            {/* Capped like the slot list: snapshot names are long, and an
                unbounded join would grow the window without limit. */}
            <Text class="text-[12px] text-muted-foreground">
              {snapshots().length > 3
                ? `Snapshots: ${snapshots().slice(0, 3).map((s) => s.name).join(", ")} +${snapshots().length - 3} more`
                : `Snapshots: ${snapshots().map((s) => s.name).join(", ")}`}
            </Text>
          </If>

          <If when={slots().length > 0 || snapshots().length > 0 || backups().length > 0}>
            <View class="gap-2">
              <If when={slots().length > 0}>
                <SavePicker
                  label="Slot"
                  items={slotItems()}
                  value={chosenSlot()}
                  onChange={(v) => chosenSlot.set(v)}
                />
              </If>
              <If when={snapshots().length > 0}>
                <SavePicker
                  label="Snapshot"
                  items={snapshotItems()}
                  value={chosenSnapshot()}
                  onChange={(v) => chosenSnapshot.set(v)}
                />
              </If>
              <If when={backups().length > 0}>
                <SavePicker
                  label="Backup"
                  items={backupItems()}
                  value={chosenBackup()}
                  onChange={(v) => chosenBackup.set(v)}
                />
              </If>
            </View>
          </If>

          <If when={result() !== ""}>
            <View
              class="px-3 py-2"
              style={{
                borderRadius: 10,
                backgroundColor: "rgba(255,255,255,0.05)",
                borderWidth: 1,
                borderColor: "rgba(255,255,255,0.09)",
              }}
            >
              <Text class="text-[12px] text-foreground">{result()}</Text>
            </View>
          </If>

          <View class="flex-row items-center gap-2">
            <If when={busy()}>
              <Text class="text-[12px] text-muted-foreground">Working…</Text>
            </If>
            <GlassButton title="Snapshot" primary size="sm" disabled={blocked()} onPress={snapshotNow} />
            <GlassButton title="Validate" size="sm" disabled={blocked()} onPress={validate} />
            <GlassButton title="Backup" size="sm" disabled={blocked()} onPress={backupChosen} />
            <GlassButton title="Restore" size="sm" disabled={blocked()} onPress={restoreChosen} />
          </View>

          <GlassDivider />

          <View class="flex-row items-center gap-2">
            <GlassButton
              title="Delete Snapshot"
              destructive
              size="sm"
              disabled={blocked() || chosenSnapshot() === ""}
              onPress={() => showDeleteSnapshotConfirm.set(true)}
            />
            <GlassButton
              title="Delete Backup"
              destructive
              size="sm"
              disabled={blocked() || chosenBackup() === ""}
              onPress={() => showDeleteBackupConfirm.set(true)}
            />
            <View style={{ flex: 1 }} />
            <GlassButton
              title="Wipe Slot…"
              destructive
              size="sm"
              disabled={blocked() || chosenSlot() === ""}
              onPress={wipeChosenSlot}
            />
          </View>

          <Text class="text-[12px] text-muted-foreground">
            Restore and Wipe automatically snapshot your current save first.
          </Text>
        </View>
      </GlassPanel>

      <Dialog
        open={showDeleteSnapshotConfirm()}
        role="alertdialog"
        accessibilityLabel={`Delete snapshot ${chosenSnapshot()}?`}
        onOpenChange={(e) => {
          if (!e.open) showDeleteSnapshotConfirm.set(false);
        }}
      >
        <GlassPanel class="p-5 gap-3" accent>
          <View style={{ width: 420 }} class="gap-3">
            <Text class="text-[15px] font-semibold text-foreground">
              {`Delete snapshot ${chosenSnapshot()}?`}
            </Text>
            <Text class="text-[12px] text-muted-foreground" style={{ lineHeight: 17 }}>
              This permanently deletes the snapshot. Your saves are not affected.
            </Text>
            <GlassDivider />
            <View class="flex-row items-center justify-end gap-2">
              <GlassButton
                title="Cancel"
                size="sm"
                onPress={() => showDeleteSnapshotConfirm.set(false)}
              />
              <GlassButton title="Delete" destructive size="sm" onPress={confirmDeleteSnapshot} />
            </View>
          </View>
        </GlassPanel>
      </Dialog>

      <Dialog
        open={showDeleteBackupConfirm()}
        role="alertdialog"
        accessibilityLabel={`Delete backup ${chosenBackup()}?`}
        onOpenChange={(e) => {
          if (!e.open) showDeleteBackupConfirm.set(false);
        }}
      >
        <GlassPanel class="p-5 gap-3" accent>
          <View style={{ width: 420 }} class="gap-3">
            <Text class="text-[15px] font-semibold text-foreground">
              {`Delete backup ${chosenBackup()}?`}
            </Text>
            <Text class="text-[12px] text-muted-foreground" style={{ lineHeight: 17 }}>
              This permanently deletes the backup. Your saves are not affected.
            </Text>
            <GlassDivider />
            <View class="flex-row items-center justify-end gap-2">
              <GlassButton
                title="Cancel"
                size="sm"
                onPress={() => showDeleteBackupConfirm.set(false)}
              />
              <GlassButton title="Delete" destructive size="sm" onPress={confirmDeleteBackup} />
            </View>
          </View>
        </GlassPanel>
      </Dialog>

      <Dialog
        open={showWipeSheet()}
        role="alertdialog"
        accessibilityLabel={`Wipe slot ${chosenSlot()}?`}
        onOpenChange={(e) => {
          if (!e.open) cancelWipe();
        }}
      >
        <GlassPanel class="p-5 gap-3" accent>
          <View style={{ width: 420 }} class="gap-3">
            <Text class="text-[15px] font-semibold text-foreground">
              {`Wipe slot ${chosenSlot()}?`}
            </Text>
            <Text class="text-[12px] text-muted-foreground" style={{ lineHeight: 17 }}>
              {`This permanently deletes the ${chosenSlot()} directory. A snapshot of the whole save is taken first (pre-wipe-${chosenSlot()}-…), so the deletion can be undone afterwards from Snapshots. Close the game first — wiping is refused while it runs.`}
            </Text>
            <GlassDivider />
            <View class="flex-row items-center justify-end gap-2">
              <GlassButton title="Cancel" size="sm" onPress={cancelWipe} />
              <GlassButton title="Wipe Slot" destructive size="sm" onPress={confirmWipeSlot} />
            </View>
          </View>
        </GlassPanel>
      </Dialog>
    </View>
  );
}
