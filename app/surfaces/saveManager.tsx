import { signal, Text, View } from "nsh";
import * as fs from "fs/promises";
import process from "process";
import { helper } from "../tools";
import { Dialog, Select } from "nsh/base";
import type { SelectItem } from "nsh/base";
import type { JSX } from "nsh/jsx-runtime";
import { GlassButton, GlassPanel } from "../components/Glass";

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

async function listEntries(root: string): Promise<SaveEntryInfo[]> {
  let entries: Awaited<ReturnType<typeof fs.readdir>>;
  try { entries = await fs.readdir(root); } catch (e) {
    if ((e as { code?: string }).code === "ENOENT") return [];
    throw e;
  }
  const result: SaveEntryInfo[] = [];
  for (const name of entries.sort()) {
    const path = `${root}/${name}`;
    const stat = await fs.stat(path);
    if (!stat.isDirectory()) continue;
    let bytes = 0, files = 0;
    const walk = async (dir: string) => {
      for (const child of await fs.readdir(dir)) {
        const p = `${dir}/${child}`;
        const st = await fs.lstat(p);
        if (st.isSymbolicLink()) continue;
        if (st.isDirectory()) await walk(p);
        else { bytes += st.size; files++; }
      }
    };
    await walk(path);
    result.push({ name, path, bytes, files, modified: stat.mtimeMs });
  }
  return result;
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

// A destructive action button (SwiftUI GlassButton destructive:):
// the theme's destructive token as a solid fill. NSH's GlassButton has no
// destructive variant, so this mirrors its shape with the theme color.
function DestructiveButton(props: {
  title: string;
  disabled?: boolean;
  onPress?: () => void;
}) {
  const off = props.disabled === true;
  return (
    <View
      role="button"
      accessibilityLabel={props.title}
      onPress={off ? undefined : props.onPress}
      class={off ? "self-start px-4 py-2 opacity-40" : "self-start px-4 py-2 active:opacity-80"}
      style={{ backgroundColor: "#E5484D", borderRadius: 14 }}
    >
      <Text style={{ fontSize: 13, fontWeight: "600", color: "#FFFFFF" }}>{props.title}</Text>
    </View>
  );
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
      <Text class="text-[11px] text-muted-foreground" style={{ width: 64 }}>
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
            <View class="flex-row items-center gap-2 px-3 py-2 rounded-(--radius) bg-muted border border-border active:opacity-80">
              <Text class="text-[12px] text-foreground">
                {props.value === "" ? props.label : props.value}
              </Text>
              <View style={{ flex: 1 }} />
              <Text class="text-[10px] text-muted-foreground">▾</Text>
            </View>
          }
        />
      </View>
    </View>
  );
}

export function SaveManagerSurface() {
  // SaveManagerModel state.
  const statusText = signal("checking...");
  const slots = signal<SaveSlotInfo[]>([]);
  const snapshots = signal<SaveEntryInfo[]>([]);
  const backups = signal<SaveEntryInfo[]>([]);
  const result = signal("");
  const busy = signal(false);
  const chosenSlot = signal("");
  const chosenSnapshot = signal("");
  const chosenBackup = signal("");
  const showDeleteSnapshotConfirm = signal(false);
  const showDeleteBackupConfirm = signal(false);
  const showWipeSheet = signal(false);
  // False until the first expanded toggle: the card starts expanded so the
  // surface is useful standalone (Swift starts collapsed in its accordion;
  // the shell composes surfaces, not accordion cards).
  const expanded = signal(true);

  const refresh = async () => {
    try {
      const [ss, snaps, backs] = await Promise.all([
        listEntries(saveRoot), listEntries(`${base}/snapshots`), listEntries(`${base}/backups`),
      ]);
      const sl = ss.map((s) => ({ ...s, isSlotName: isSlotName(s.name) }));
      slots.set(sl); snapshots.set(snaps); backups.set(backs);
      statusText.set(sl.length ? `${sl.filter((s) => s.isSlotName).length} slot(s), ${snaps.length} snapshot(s), ${backs.length} backup(s)` : `no save root yet (${saveRoot})`);
      if (!sl.some((s) => s.name === chosenSlot())) chosenSlot.set(sl.find((s) => s.isSlotName)?.name ?? sl[0]?.name ?? "");
      if (!snaps.some((s) => s.name === chosenSnapshot())) chosenSnapshot.set(snaps[snaps.length - 1]?.name ?? "");
      if (!backs.some((s) => s.name === chosenBackup())) chosenBackup.set(backs[backs.length - 1]?.name ?? "");
    } catch (e) { statusText.set(`Cannot read saves: ${String(e)}`); }
  };
  void refresh();

  const run = async (_label: string, args: string[]) => {
    if (busy()) return;
    busy.set(true); result.set("");
    try {
      const output = await process.run(helper("noitaforge-save"), args, { timeoutMs: 300000 });
      result.set([output.stdout.trim(), output.stderr.trim()].filter(Boolean).join("\n") || (output.code === 0 ? "Done" : `Command failed (${output.code})`));
    } catch (e) { result.set(String(e)); }
    busy.set(false);
    await refresh();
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
    if (busy() || chosenSlot() === "") return;
    try { if (await gameIsRunning()) {
      result.set("the game is running — close it first, then wipe a slot");
      return;
    }
    showWipeSheet.set(true);
    } catch (e) { result.set(`Cannot safely wipe: ${String(e)}`); }
  };

  const confirmWipeSlot = async () => {
    showWipeSheet.set(false);
    if (chosenSlot() === "") return;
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
      <GlassPanel class="p-3 gap-2">
        <View
          role="button"
          accessibilityLabel="Save Manager"
          onPress={() => expanded.update((v) => !v)}
          class="flex-row items-center gap-2 active:opacity-80"
        >
          <View
            class="h-2 w-2 rounded-full"
            style={{ backgroundColor: slots().length > 0 ? "#22C55E" : "#9C94B4" }}
          />
          <Text class="text-[13px] font-semibold text-foreground">Save Manager</Text>
          <Text class="text-[11px] text-muted-foreground">{summary()}</Text>
          <View style={{ flex: 1 }} />
          <Text class="text-[10px] text-muted-foreground">{expanded() ? "▾" : "▸"}</Text>
        </View>

        <If when={expanded()}>
          <View class="gap-2">
            <Text class="text-[11px] text-muted-foreground">{statusText()}</Text>

            <Each of={slots().slice(0, 5)}>
              {(slot) => (
                <Text
                  class="text-[10px] text-muted-foreground"
                  style={{ fontFamily: "ui-monospace, Menlo, monospace" }}
                >
                  {`${slot().name}  ${formatSaveBytes(slot().bytes)}  ${formatSaveDate(slot().modified)}`}
                </Text>
              )}
            </Each>
            <If when={slots().length > 5}>
              <Text class="text-[10px] text-muted-foreground">
                {`+${slots().length - 5} more`}
              </Text>
            </If>

            <If when={snapshots().length > 0}>
              <Text class="text-[10px] text-muted-foreground">
                {`Snapshots: ${snapshots().map((s) => s.name).join(", ")}`}
              </Text>
            </If>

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

            <If when={result() !== ""}>
              <Text class="text-[10px] text-muted-foreground">{result()}</Text>
            </If>

            <View class="flex-row items-center gap-2">
              <If when={busy()}>
                <Text class="text-[11px] text-muted-foreground">Working…</Text>
              </If>
              <GlassButton title="Validate" onPress={validate} />
              <GlassButton title="Snapshot" onPress={snapshotNow} />
            </View>
            <View class="flex-row items-center gap-2">
              <GlassButton title="Backup" onPress={backupChosen} />
              <GlassButton title="Restore" onPress={restoreChosen} />
            </View>
            <View class="flex-row items-center gap-2">
              <DestructiveButton
                title="Delete Snapshot"
                disabled={busy() || chosenSnapshot() === ""}
                onPress={() => showDeleteSnapshotConfirm.set(true)}
              />
              <DestructiveButton
                title="Delete Backup"
                disabled={busy() || chosenBackup() === ""}
                onPress={() => showDeleteBackupConfirm.set(true)}
              />
            </View>
            <DestructiveButton
              title="Wipe Slot…"
              disabled={busy() || chosenSlot() === ""}
              onPress={wipeChosenSlot}
            />

            <Text class="text-[10px] text-muted-foreground">
              Restore and Wipe automatically snapshot your current save first.
            </Text>
          </View>
        </If>
      </GlassPanel>

      <Dialog
        open={showDeleteSnapshotConfirm()}
        role="alertdialog"
        accessibilityLabel={`Delete snapshot ${chosenSnapshot()}?`}
        onOpenChange={(e) => {
          if (!e.open) showDeleteSnapshotConfirm.set(false);
        }}
      >
        <GlassPanel class="p-4 gap-3" accent>
          <View style={{ width: 460 }} class="gap-3">
            <Text class="text-[15px] font-semibold text-foreground">
              {`Delete snapshot ${chosenSnapshot()}?`}
            </Text>
            <Text class="text-[11px] text-muted-foreground">
              This permanently deletes the snapshot. Your saves are not affected.
            </Text>
            <View class="flex-row items-center gap-2">
              <DestructiveButton title="Delete" onPress={confirmDeleteSnapshot} />
              <GlassButton
                title="Cancel"
                onPress={() => showDeleteSnapshotConfirm.set(false)}
              />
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
        <GlassPanel class="p-4 gap-3" accent>
          <View style={{ width: 460 }} class="gap-3">
            <Text class="text-[15px] font-semibold text-foreground">
              {`Delete backup ${chosenBackup()}?`}
            </Text>
            <Text class="text-[11px] text-muted-foreground">
              This permanently deletes the backup. Your saves are not affected.
            </Text>
            <View class="flex-row items-center gap-2">
              <DestructiveButton title="Delete" onPress={confirmDeleteBackup} />
              <GlassButton
                title="Cancel"
                onPress={() => showDeleteBackupConfirm.set(false)}
              />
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
        <GlassPanel class="p-4 gap-3" accent>
          <View style={{ width: 460 }} class="gap-3">
            <Text class="text-[15px] font-semibold text-foreground">
              {`Wipe slot ${chosenSlot()}?`}
            </Text>
            <Text class="text-[11px] text-muted-foreground">
              {`This permanently deletes the ${chosenSlot()} directory. A snapshot of the whole save is taken first (pre-wipe-${chosenSlot()}-…), so the deletion can be undone afterwards from Snapshots. Close the game first — wiping is refused while it runs.`}
            </Text>
            <View class="flex-row items-center gap-2">
              <DestructiveButton title="Wipe Slot" onPress={confirmWipeSlot} />
              <GlassButton title="Cancel" onPress={cancelWipe} />
            </View>
          </View>
        </GlassPanel>
      </Dialog>
    </View>
  );
}
