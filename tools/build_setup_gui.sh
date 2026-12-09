#!/usr/bin/env bash
# build_setup_gui.sh: compile the glass setup GUI (tools/setup_gui/SetupApp.swift, SwiftUI) into
# build/gui/Setup, ad-hoc signed. The packaged app ships it as Contents/MacOS/Setup and the
# wrapper runs it for first-run setup when the bundle carries it; on a repo checkout you can run
# it directly with NOITAFORGE_PIPELINE pointing at the tree.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/gui
xcrun swiftc -O -parse-as-library tools/setup_gui/SetupApp.swift -o build/gui/Setup
codesign -s - -f build/gui/Setup
echo "build/gui/Setup ($(du -h build/gui/Setup | cut -f1))"