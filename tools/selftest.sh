#!/usr/bin/env bash
# The game-independent half of the suite: save-side round-trips on a throwaway fixture tree.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT=$(pwd)
PASS=0; FAIL=0
ok() { echo "PASS: $*"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }

FIX=$(mktemp -d "${TMPDIR:-/tmp}/noitaforge-selftest.XXXXXX")
trap 'rm -rf "$FIX"' EXIT
export HOME="$FIX/home"
mkdir -p "$HOME"
export NOITAFORGE_GAME_DIR="$FIX/game" NOITAFORGE_SAVE="$FIX/save" NOITAFORGE_PRESET_DIR="$FIX/presets"
mkdir -p "$NOITAFORGE_GAME_DIR/mods" "$NOITAFORGE_SAVE/save_shared" "$NOITAFORGE_SAVE/save00" "$NOITAFORGE_SAVE/save01"
mkdir -p "$FIX/src/AlphaMod" "$FIX/src/BetaMod"
echo "-- alpha" >"$FIX/src/AlphaMod/init.lua"
echo "-- beta" >"$FIX/src/BetaMod/init.lua"
# Two save slots exactly as the game writes them: one mod listed, flags differing per slot.
cat >"$NOITAFORGE_SAVE/save00/mod_config.xml" <<'EOF'
<Mods>
  <Mod enabled="1" name="Alpha" settings_fold_open="0" workshop_item_id="0" >
  </Mod>
</Mods>
EOF
cat >"$NOITAFORGE_SAVE/save01/mod_config.xml" <<'EOF'
<Mods>
  <Mod enabled="0" name="Alpha" settings_fold_open="0" workshop_item_id="0" >
  </Mod>
</Mods>
EOF
printf '<SaveSettings sandbox="0" />\n' >"$NOITAFORGE_SAVE/save_shared/config.xml"
MC="$ROOT/build/native/noitaforge-mod"
[ -x "$MC" ] || bash "$ROOT/tools/build_setup_gui.sh" >/dev/null
NF="$ROOT/tools/noitaforge.sh"
SNAPROOT="$HOME/Library/Application Support/noitaforge/snapshots"
BACKROOT="$HOME/Library/Application Support/noitaforge/backups"

# --- noitaforge-mod --------------------------------------------------------------------------------------------
if "$MC" install "$FIX/src/AlphaMod" Alpha >/dev/null 2>&1 &&
   "$MC" install "$FIX/src/BetaMod" >/dev/null 2>&1 &&
   [ -d "$NOITAFORGE_GAME_DIR/mods/Alpha" ] && [ -d "$NOITAFORGE_GAME_DIR/mods/BetaMod" ]; then
    ok "noitaforge-mod install copies mod dirs (explicit name, and name-from-dir)"
else
    bad "noitaforge-mod install"
fi

if "$MC" enable Alpha >/dev/null 2>&1 &&
   grep -q 'enabled="1" name="Alpha"' "$NOITAFORGE_SAVE/save00/mod_config.xml" &&
   grep -q 'enabled="1" name="Alpha"' "$NOITAFORGE_SAVE/save01/mod_config.xml"; then
    ok "noitaforge-mod enable flips the flag in every save slot (adds when absent)"
else
    bad "noitaforge-mod enable"
fi

if "$MC" disable Alpha >/dev/null 2>&1 &&
   grep -q 'enabled="0" name="Alpha"' "$NOITAFORGE_SAVE/save00/mod_config.xml" &&
   grep -q 'enabled="0" name="Alpha"' "$NOITAFORGE_SAVE/save01/mod_config.xml" &&
   ! grep -q 'enabled="1" name="Alpha"' "$NOITAFORGE_SAVE/save01/mod_config.xml"; then
    ok "noitaforge-mod disable clears the flag everywhere"
else
    bad "noitaforge-mod disable"
fi

if "$MC" enable Beta >/dev/null 2>&1 && "$MC" save-preset p1 >/dev/null 2>&1 &&
   [ -f "$NOITAFORGE_PRESET_DIR/p1" ]; then
    ok "noitaforge-mod save-preset writes the on/off set"
else
    bad "noitaforge-mod save-preset"
fi

# move the set away from the preset, then apply the preset back
if "$MC" enable Alpha >/dev/null 2>&1 && "$MC" disable Beta >/dev/null 2>&1 &&
   grep -q 'enabled="1" name="Alpha"' "$NOITAFORGE_SAVE/save00/mod_config.xml" &&
   "$MC" load-preset p1 >/dev/null 2>&1 &&
   grep -q 'enabled="0" name="Alpha"' "$NOITAFORGE_SAVE/save00/mod_config.xml" &&
   grep -q 'enabled="1" name="Beta"' "$NOITAFORGE_SAVE/save00/mod_config.xml" &&
   grep -q 'enabled="1" name="Beta"' "$NOITAFORGE_SAVE/save01/mod_config.xml"; then
    ok "noitaforge-mod load-preset restores the saved set in every slot"
else
    bad "noitaforge-mod load-preset"
fi

listed=$("$MC" list 2>/dev/null)
case "$listed" in
*Alpha*Beta*) ok "noitaforge-mod list reports installed mods and per-slot flags" ;;
*) bad "noitaforge-mod list" ;;
esac

if "$MC" remove Alpha >/dev/null 2>&1 && [ ! -d "$NOITAFORGE_GAME_DIR/mods/Alpha" ] &&
   ! grep -q 'name="Alpha"' "$NOITAFORGE_SAVE/save00/mod_config.xml" &&
   ! grep -q 'name="Alpha"' "$NOITAFORGE_SAVE/save01/mod_config.xml"; then
    ok "noitaforge-mod remove drops the dir and its entry in every save slot"
else
    bad "noitaforge-mod remove"
fi

if "$MC" enable "bad name!" >/dev/null 2>&1; then
    bad "noitaforge-mod accepts an invalid mod name"
else
    ok "noitaforge-mod rejects invalid mod names"
fi

# --- snapshot (the native save manager through the dispatcher's legacy verb mapping) ------------------------
echo original >"$NOITAFORGE_SAVE/save00/marker.txt"
if "$NF" snapshot save s1 >/dev/null 2>&1 &&
   [ -f "$SNAPROOT/s1/save00/marker.txt" ]; then
    ok "noitaforge.sh snapshot save captures the whole save dir"
else
    bad "noitaforge.sh snapshot save"
fi

echo changed >"$NOITAFORGE_SAVE/save00/marker.txt"
if "$NF" snapshot restore s1 >/dev/null 2>&1 &&
   cmp -s "$NOITAFORGE_SAVE/save00/marker.txt" <(echo original); then
    ok "noitaforge.sh snapshot restore brings the whole save back"
else
    bad "noitaforge.sh snapshot restore"
fi
if [ -d "$SNAPROOT/"pre-restore-all-* ]; then
    ok "the whole-save restore is snapshot-first (pre-restore-all backup kept)"
else
    bad "no pre-restore-all backup"
fi

sllist=$("$NF" snapshot list 2>/dev/null)
case "$sllist" in
*s1*) ssdel=1 ;; *) ssdel="" ;;
esac
if [ -n "$ssdel" ] && "$NF" snapshot delete s1 >/dev/null 2>&1 &&
   [ ! -d "$SNAPROOT/s1" ]; then
    ok "noitaforge.sh snapshot list and delete round-trip"
else
    bad "noitaforge.sh snapshot list/delete"
fi

# --- noitaforge.sh save (the dispatcher's save verb, offline) ------------------------------------------------
# save00 gets the structure the validator requires; the mod checks above only read mod_config.xml.
mkdir -p "$NOITAFORGE_SAVE/save00/world" "$NOITAFORGE_SAVE/save00/persistent/flags"
printf 'WORLDATA\n' >"$NOITAFORGE_SAVE/save00/world/area_-1.bin"
printf '<player><id>1</id></player>\n' >"$NOITAFORGE_SAVE/save00/player.xml"
printf '<world><seed>42</seed></world>\n' >"$NOITAFORGE_SAVE/save00/world_state.xml"
touch "$NOITAFORGE_SAVE/save00/persistent/flags/placeholder"

out=$("$NF" save validate --slot save00 2>&1); rc=$?
case "$out" in *"result: VALID"*) v=1 ;; *) v="" ;; esac
if [ "$rc" = 0 ] && [ -n "$v" ]; then
    ok "noitaforge.sh save validate --slot passes a complete slot"
else
    bad "noitaforge.sh save validate --slot (rc=$rc)"
fi

# save01 is deliberately incomplete, so the whole-root validate must fail it.
out=$("$NF" save validate 2>&1); rc=$?
case "$out" in *"result: INVALID"*) iv=1 ;; *) iv="" ;; esac
if [ "$rc" = 1 ] && [ -n "$iv" ]; then
    ok "noitaforge.sh save validate flags the incomplete save01 (INVALID, exit 1)"
else
    bad "noitaforge.sh save validate INVALID path (rc=$rc)"
fi

out=$("$NF" save list 2>&1); rc=$?
case "$out" in *"save root:"*) lr=1 ;; *) lr="" ;; esac
if [ "$rc" = 0 ] && [ -n "$lr" ]; then
    ok "noitaforge.sh save list shows the save root"
else
    bad "noitaforge.sh save list (rc=$rc)"
fi

if "$NF" save snapshot st-save >/dev/null 2>&1 &&
   [ -f "$SNAPROOT/st-save/save00/player.xml" ]; then
    ok "noitaforge.sh save snapshot captures the save under the shared snapshots dir"
else
    bad "noitaforge.sh save snapshot"
fi

printf '<player><id\n' >"$NOITAFORGE_SAVE/save00/player.xml" # truncated: corrupt XML
if "$NF" save restore --slot save00 --from st-save >/dev/null 2>&1 &&
   [ "$(cat "$NOITAFORGE_SAVE/save00/player.xml")" = "<player><id>1</id></player>" ]; then
    ok "noitaforge.sh save restore brings the slot back from the snapshot"
else
    bad "noitaforge.sh save restore"
fi

pre=$(ls -d "$SNAPROOT"/pre-restore-save00-* 2>/dev/null | head -1)
if [ -n "$pre" ] && [ -d "$pre/save00" ]; then
    ok "the dispatcher's save restore is snapshot-first (pre-restore snapshot kept)"
else
    bad "no pre-restore snapshot from the dispatcher's save restore"
fi

out=$("$NF" save backup --slot save00 2>&1); rc=$?
bak=$(ls -d "$BACKROOT"/save00-* 2>/dev/null | tail -1)
if [ "$rc" = 0 ] && [ -n "$bak" ] && [ -f "$bak/noitaforge-backup-manifest.txt" ]; then
    ok "noitaforge.sh save backup writes a sha256-manifested export"
else
    bad "noitaforge.sh save backup (rc=$rc)"
fi

printf '<player><name>changed</name></player>\n' >"$NOITAFORGE_SAVE/save00/player.xml"
if [ -n "$bak" ] && "$NF" save restore-backup --slot save00 --from "$bak" >/dev/null 2>&1 &&
   [ "$(cat "$NOITAFORGE_SAVE/save00/player.xml")" = "<player><id>1</id></player>" ]; then
    ok "noitaforge.sh save restore-backup restores from the verified backup"
else
    bad "noitaforge.sh save restore-backup"
fi

if "$NF" save delete-snapshot st-save >/dev/null 2>&1 &&
   [ ! -d "$SNAPROOT/st-save" ]; then
    ok "noitaforge.sh save delete-snapshot removes the snapshot"
else
    bad "noitaforge.sh save delete-snapshot"
fi

"$NF" save restore --slot save00 >/dev/null 2>&1; rc=$?
if [ "$rc" = 2 ]; then
    ok "noitaforge.sh save rejects a restore without --from (usage error, exit 2)"
else
    bad "save restore usage error (rc=$rc, want 2)"
fi

# --- noitaforge.sh cloudfetch (the legacy fetch through the dispatcher, offline paths only) -------------------
out=$("$NF" cloudfetch 2>&1); rc=$?
case "$out" in *noitaforge-cloudfetch*) us=1 ;; *) us="" ;; esac
if [ "$rc" = 2 ] && [ -n "$us" ]; then
    ok "noitaforge.sh cloudfetch with no arguments prints usage (exit 2)"
else
    bad "noitaforge.sh cloudfetch usage (rc=$rc)"
fi

# A fresh fake HOME holds no Steam userdata: the offline list must say so, cleanly.
out=$("$NF" cloudfetch list --offline 2>&1); rc=$?
case "$out" in *"no local cloud cache"*) nc=1 ;; *) nc="" ;; esac
if [ "$rc" = 1 ] && [ -n "$nc" ]; then
    ok "noitaforge.sh cloudfetch list --offline reports the missing local cache"
else
    bad "noitaforge.sh cloudfetch list --offline nocache (rc=$rc)"
fi

# A fixture cache VDF, as the Steam client writes it: two legacy names plus one nf-* name.
cat >"$FIX/remotecache.vdf" <<'EOF'
"881100"
{
    "Nolla_Games_Noita/save00/player.xml"
    {
        "size"      "1234"
    }
    "Nolla_Games_Noita/save00/world_state.xml"
    {
        "size"      "567"
    }
    "nf-own-file"
    {
        "size"      "9"
    }
}
EOF
out=$("$NF" cloudfetch list --vdf "$FIX/remotecache.vdf" --offline 2>&1); rc=$?
case "$out" in *"Nolla_Games_Noita/save00/player.xml"*) hd=1 ;; *) hd="" ;; esac
case "$out" in *nf-own-file*) hf=1 ;; *) hf="" ;; esac
out2=$("$NF" cloudfetch list --vdf "$FIX/remotecache.vdf" --offline --include-nf 2>&1)
case "$out2" in *nf-own-file*) hi=1 ;; *) hi="" ;; esac
if [ "$rc" = 0 ] && [ -n "$hd" ] && [ -z "$hf" ] && [ -n "$hi" ]; then
    ok "noitaforge.sh cloudfetch list --offline reads the cache VDF (nf- names kept only with --include-nf)"
else
    bad "noitaforge.sh cloudfetch list --offline/--include-nf (rc=$rc)"
fi

out=$("$NF" cloudfetch import --from "$FIX/no-such-tree" 2>&1); rc=$?
case "$out" in *"not a directory"*) nd=1 ;; *) nd="" ;; esac
if [ "$rc" = 1 ] && [ -n "$nd" ]; then
    ok "noitaforge.sh cloudfetch import refuses a missing fetched tree"
else
    bad "noitaforge.sh cloudfetch import missing-tree (rc=$rc)"
fi

# --- the retirement (the whole-save script is gone; the native manager replaced it) ---------------------------
if [ ! -e "$ROOT/tools/save-snapshot.sh" ]; then
    ok "save-snapshot.sh is retired (the native save manager replaced it)"
else
    bad "save-snapshot.sh still exists"
fi
# selftest.sh itself names the retired script (in this very check), so it is excluded.
refs=$(grep -l "save-snapshot" "$ROOT"/tools/*.sh 2>/dev/null | grep -v "selftest\.sh$")
if [ -z "$refs" ]; then
    ok "no tool script references save-snapshot.sh anymore"
else
    bad "dangling save-snapshot.sh references: $refs"
fi

echo "selftest: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]