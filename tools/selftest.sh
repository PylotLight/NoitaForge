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
SS="$ROOT/tools/save-snapshot.sh"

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

# --- save-snapshot ---------------------------------------------------------------------------------------
echo original >"$NOITAFORGE_SAVE/save00/marker.txt"
if "$SS" save s1 >/dev/null 2>&1 &&
   [ -f "$HOME/Library/Application Support/noitaforge/snapshots/s1/save00/marker.txt" ]; then
    ok "save-snapshot save captures the whole save dir"
else
    bad "save-snapshot save"
fi

echo changed >"$NOITAFORGE_SAVE/save00/marker.txt"
# restore confirms on stdin before replacing; feed it the yes
if printf 'y\n' | "$SS" restore s1 >/dev/null 2>&1 &&
   cmp -s "$NOITAFORGE_SAVE/save00/marker.txt" <(echo original); then
    ok "save-snapshot restore brings the save back (and backs up first)"
else
    bad "save-snapshot restore"
fi
if [ -d "$HOME/Library/Application Support/noitaforge/snapshots/"s1.pre-restore.* ]; then
    ok "restore leaves a pre-restore backup of the replaced state"
else
    bad "no pre-restore backup"
fi

sllist=$("$SS" list 2>/dev/null)
case "$sllist" in
*s1*) ssdel=1 ;; *) ssdel="" ;;
esac
if [ -n "$ssdel" ] && "$SS" delete s1 >/dev/null 2>&1 &&
   [ ! -d "$HOME/Library/Application Support/noitaforge/snapshots/s1" ]; then
    ok "save-snapshot list and delete round-trip"
else
    bad "save-snapshot list/delete"
fi

echo "selftest: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]