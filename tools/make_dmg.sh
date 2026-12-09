#!/usr/bin/env bash
# make_dmg.sh: stage an app bundle plus a first-run README into a DMG -- the GitHub release
# artifact (docs/APP-VISION.md). The app inside is a SETUP app (tools/package_app.sh --setup-app):
# no derived runtime inside (it cannot ship), the wizard builds it on first run.
#   tools/make_dmg.sh <path-to-.app> [out.dmg]
#
# DLP-MANAGED MACHINES: corporate endpoint security (Forcepoint was observed) classifies a disk
# image as removable media, so hdiutil create copying the bundle into it trips containment: the
# process hangs or dies and a partial .dmg is left behind. On such machines the canonical image
# builder is the release workflow (.github/workflows/release.yml), which runs on a GitHub runner
# with no DLP agent; test locally with the .app bundle directly (no mounting) and let CI ship
# the image. See docs/RELEASE.md.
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
A setup wizard walks you through four steps, each skippable once done:

  1. dependencies   Command Line Tools only (Apple's own installer dialog opens).
  2. game files     YOUR licensed copy of Noita's Windows files: a Steam console
                    copy (download_app_depots 881100, depot_881101) or a GOG
                    offline installer unpacked with innoextract. The app never
                    ships game files; it builds the runtime from your copy.
  3. sound          optional FMOD (one-time download from fmood.com; the silent
                    stub is fine if you skip it).
  4. build          lifts and compiles the runtime from your files (a few minutes).

After that it is just a game: launch it normally. Mod presets, save snapshots
and the fps counter live in the bundled CLI (Contents/Resources/pipeline/tools/
noitaforge.sh); everything the wizard runs is a readable script.
EOF
hdiutil create -volname "Noita (noitaforge)" -srcfolder "$STAGE" -ov -format UDZO "$OUT" >/dev/null
rm -rf "$STAGE"
echo "$OUT ($(du -h "$OUT" | cut -f1))"