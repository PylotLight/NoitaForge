#!/usr/bin/env bash
# build_setup_gui.sh: compile the glass setup GUI (tools/setup_gui/SetupApp.swift, SwiftUI) into
# build/gui/Setup, ad-hoc signed. The packaged app ships it as Contents/MacOS/Setup and the
# wrapper runs it for first-run setup when the bundle carries it; on a repo checkout you can run
# it directly with NOITAFORGE_PIPELINE pointing at the tree.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/gui build/native
# Recompile only what changed: repacks run often and three swiftc invocations are the slow part.
# Each binary keys on its own source, so editing the wizard does not rebuild the window.
# No -O anywhere on purpose: an optimizing build once dropped whole button literals from the
# binary (swiftc literal pooling bug); these have no hot path, so the extra startup milliseconds
# are the cheapest insurance there is.
compile_if_changed() {  # compile_if_changed <src> <out> [extra swiftc flags...]
    local src=$1 out=$2; shift 2
    mkdir -p "$(dirname "$out")"
    local now next=0
    # Hash the primary source plus any extra .swift inputs passed as flags, so
    # multi-file builds (wak-preview = wakmodel.swift + wak_preview.swift)
    # rebuild when a dependency changes, not just the primary file.
    local hashfiles="$src" a
    for a in "$@"; do case "$a" in *.swift) hashfiles="$hashfiles $a" ;; esac; done
    now=$(shasum -a 256 $hashfiles | shasum -a 256 | cut -d' ' -f1)
    if [ ! -x "$out" ] || [ ! -f "$out.sha256" ] || [ "$(cat "$out.sha256")" != "$now" ]; then
        xcrun swiftc "$@" "$src" -o "$out" && codesign -s - -f "$out" && echo "$now" >"$out.sha256"
    fi
}
compile_if_changed tools/setup_gui/SetupApp.swift build/gui/Setup -parse-as-library
compile_if_changed tools/wizard.swift build/native/wizard
compile_if_changed tools/launcher.swift build/native/Launcher
compile_if_changed tools/mod.swift build/native/noitaforge-mod
compile_if_changed tools/wak.swift build/native/noitaforge-wak
compile_if_changed tools/wak_preview.swift build/native/noitaforge-wak-preview -parse-as-library tools/wakmodel.swift
echo "build/gui/Setup + build/native/wizard + Launcher + noitaforge-mod + noitaforge-wak + noitaforge-wak-preview ($(du -h build/gui/Setup | cut -f1))"