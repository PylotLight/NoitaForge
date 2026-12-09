#!/usr/bin/env bash
# build_setup_gui.sh: compile the glass setup GUI (tools/setup_gui/SetupApp.swift, SwiftUI) into
# build/gui/Setup, ad-hoc signed. The packaged app ships it as Contents/MacOS/Setup and the
# wrapper runs it for first-run setup when the bundle carries it; on a repo checkout you can run
# it directly with NOITAFORGE_PIPELINE pointing at the tree.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/gui
# No -O here on purpose: an optimizing build once dropped whole button literals from the binary
# (swiftc literal pooling bug); the window has no hot path, so the extra startup milliseconds are
# the cheapest insurance there is.
xcrun swiftc -parse-as-library tools/setup_gui/SetupApp.swift -o build/gui/Setup
codesign -s - -f build/gui/Setup
echo "build/gui/Setup ($(du -h build/gui/Setup | cut -f1))"
# The wizard and the launcher are native too: the shipped product runs no shell scripts.
mkdir -p build/native
xcrun swiftc tools/wizard.swift -o build/native/wizard
codesign -s - -f build/native/wizard
if [ -f tools/launcher.swift ]; then
    xcrun swiftc tools/launcher.swift -o build/native/Launcher
    codesign -s - -f build/native/Launcher
fi
echo "build/native/wizard + Launcher"