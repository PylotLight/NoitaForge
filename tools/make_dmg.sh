#!/usr/bin/env bash
# make_dmg.sh: stage an app bundle plus a first-run README into a DMG (the release artifact).
#   tools/make_dmg.sh <path-to-.app> [out.dmg]
# On DLP-managed machines hdiutil create is blocked; CI is the canonical image builder
# (.github/workflows/release.yml, docs/RELEASE.md).
set -euo pipefail
cd "$(dirname "$0")/.."
APP=${1:?usage: tools/make_dmg.sh <path-to-.app> [out.dmg]}
OUT=${2:-build/NoitaForge-setup.dmg}
[ -d "$APP" ] || { echo "no app bundle at $APP"; exit 1; }
STAGE=$(mktemp -d)
cp -R "$APP" "$STAGE/"
cat >"$STAGE/READ ME FIRST.txt" <<'EOF'
Noita via noitaforge -- first run
===============================

This app is NOT signed with an Apple Developer ID. The first time you open it:
right-click (or control-click) the app in Finder and choose "Open", then "Open"
again in the dialog. macOS only asks this once.

What happens on first run
-------------------------
A setup wizard walks you through it one step at a time:

  1. game files   YOUR licensed copy of Noita's Windows files: a Steam console
                  copy (download_app_depots 881100, depot_881101) or a GOG
                  offline installer unpacked with innoextract. The app never
                  ships game files; it builds the runtime from your copy.
  2. sound        FMOD, a one-time download from fmod.com (free account).
                  Its licence blocks us from bundling it.
  3. steam        optional: the dylib from the Steamworks SDK, for achievements
                  and the in-game overlay. Skipping plays fully offline.
  4. build        lifts and compiles the runtime from your files (a few minutes).
  5. install      Noita lands in your Applications folder as its own app, with
                  the game's own icon.

After that it is just a game: launch it normally. Mod presets, save snapshots
and the fps counter live in the bundled CLI (Contents/Resources/pipeline/tools/
noitaforge.sh); everything the wizard runs is a readable script.
EOF
hdiutil create -volname "Noita (noitaforge)" -srcfolder "$STAGE" -ov -format UDZO "$OUT" >/dev/null
rm -rf "$STAGE"
echo "$OUT ($(du -h "$OUT" | cut -f1))"