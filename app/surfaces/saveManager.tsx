import { signal, Text, View } from "nsh";
import { Dialog, Select } from "nsh/base";
import type { SelectItem } from "nsh/base";
import type { JSX } from "nsh/jsx-runtime";
import { GlassButton, GlassPanel } from "../components/Glass";

// Save Manager card, ported from SaveManagerModel (~1237) and WipeSlotSheet
// (~1595) in tools/setup_gui/SetupApp.swift, with the card UI from
// ContentView (~1966) and the listing/formatting helpers from
// tools/save_core.swift (saveFormatBytes/saveFormatDate/saveIsSlotName).
// State fields mirror the Swift model 1:1. Restore and Wipe stay
// snapshot-first, exactly as in Swift. STUB: the local save layer
// (saveListSlots/Snapshots/Backups, saveValidate/saveCreateSnapshot/
// saveCreateBackup/saveRestoreFromSnapshot/saveWipeSlot/...) is not wired
// yet, so refresh() lists nothing (the "no save root yet" state) and every
// action runs through the same busy/result flow as Swift's run(), then
// surfaces a stub message instead of touching the filesystem.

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

const SAVE_STUB =
  "The local save layer is not wired in the NSH port yet (stub) — use noitaforge-save for now.";

// saveResolvedPath(saveRootDir()) as the Swift refresh shows it when no
// save root exists yet; the port resolves no paths yet.
const SAVE_ROOT_STUB =
  "~/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita";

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

  // Stub for refresh(): Swift lists the save root, snapshots and backups
  // (save_core.swift) and keeps the pickers valid (first slot name, newest
  // snapshot/backup last). With no filesystem layer wired, every list is
  // empty and the status line reads as Swift's "no save root yet".
  const refresh = () => {
    slots.set([]);
    snapshots.set([]);
    backups.set([]);
    statusText.set(`no save root yet (${SAVE_ROOT_STUB})`);
    chosenSlot.set("");
    chosenSnapshot.set("");
    chosenBackup.set("");
  };
  refresh();

  // run() (~1274): busy/result flow identical to Swift; the work itself is
  // the stub. Swift runs it off-thread and re-refreshes on landing.
  const run = (label: string, work: () => string) => {
    if (busy()) return;
    void label; // Swift logs "<label> started/finished" to the Setup log.
    busy.set(true);
    result.set("");
    // TODO: run the save_core operation off-thread, put its message (or
    // the SaveRuntimeFault/SaveUsageFault text) in result, then refresh().
    try {
      result.set(work());
    } catch (e) {
      result.set(e instanceof Error ? e.message : String(e));
    }
    busy.set(false);
    refresh();
  };

  const validate = () => {
    // Swift returns the full saveFormatReport(r) findings text.
    run("validate", () => SAVE_STUB);
  };

  const snapshotNow = () => {
    run("snapshot", () => SAVE_STUB);
  };

  const backupChosen = () => {
    if (chosenSlot() === "") {
      result.set("no slot to back up");
      return;
    }
    const slot = chosenSlot();
    run(`backup ${slot}`, () => SAVE_STUB);
  };

  const restoreChosen = () => {
    if (chosenSlot() === "" || chosenSnapshot() === "") {
      result.set("pick a slot and a snapshot first");
      return;
    }
    const slot = chosenSlot();
    run(`restore ${slot}`, () => SAVE_STUB);
  };

  const deleteChosenSnapshot = () => {
    if (chosenSnapshot() === "") return;
    run("delete snapshot", () => SAVE_STUB);
  };

  const deleteChosenBackup = () => {
    if (chosenBackup() === "") return;
    run("delete backup", () => SAVE_STUB);
  };

  // The steam-sync game-closed pattern: never wipe under a running game.
  // Swift checks pgrep; the port has no process check wired yet.
  const gameIsRunning = () => false;

  const wipeChosenSlot = () => {
    if (busy() || chosenSlot() === "") return;
    if (gameIsRunning()) {
      result.set("the game is running — close it first, then wipe a slot");
      return;
    }
    showWipeSheet.set(true);
  };

  const confirmWipeSlot = () => {
    showWipeSheet.set(false);
    if (chosenSlot() === "") return;
    const slot = chosenSlot();
    run(`wipe slot ${slot}`, () => SAVE_STUB);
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

  // Referenced for parity with the stubbed listings (save_core.swift):
  // refresh() keeps a first-slot-name picker default via isSlotName.
  void isSlotName;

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
