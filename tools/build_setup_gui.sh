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
    now=$(shasum -a 256 "$src" | cut -d' ' -f1)
    if [ ! -x "$out" ] || [ ! -f "$out.sha256" ] || [ "$(cat "$out.sha256")" != "$now" ]; then
        xcrun swiftc "$@" "$src" -o "$out" && codesign -s - -f "$out" && echo "$now" >"$out.sha256"
    fi
}
# Like compile_if_changed for binaries built from several sources: the key is the
# combined hash of all sources, so editing any one of them rebuilds. The setup
# app and the cloudfetch CLI both share tools/cloudfetch_core.swift (the
# wakmodel.swift multi-file precedent); the app and the save CLI share
# tools/save_core.swift the same way; the app's Bench view card reads the bench
# store through tools/bench_core.swift.
compile_pair_changed() {  # compile_pair_changed <out> <src1> <src2>... [extra swiftc flags...]
    local out=$1; shift
    local srcs=()
    while [ $# -gt 0 ]; do
        case "$1" in -*) break ;; *) srcs+=("$1"); shift ;;
        esac
    done
    mkdir -p "$(dirname "$out")"
    local now next=0
    now=$(shasum -a 256 "${srcs[@]}" | shasum -a 256 | cut -d' ' -f1)
    if [ ! -x "$out" ] || [ ! -f "$out.sha256" ] || [ "$(cat "$out.sha256")" != "$now" ]; then
        xcrun swiftc "$@" "${srcs[@]}" -o "$out" && codesign -s - -f "$out" && echo "$now" >"$out.sha256"
    fi
}
compile_pair_changed build/gui/Setup tools/setup_gui/SetupApp.swift tools/cloudfetch_core.swift tools/save_core.swift tools/bench_core.swift tools/settings_resolver.swift -parse-as-library
# Top-level-code binaries (wizard/launcher) with the shared resolver:
# swiftc allows top-level statements only in a file named main.swift, so
# stage the entry file under that name in a temp dir (pass 32).
compile_staged_main_changed() {  # compile_staged_main_changed <out> <main_src> <extra_src>...
    local out=$1 main_src=$2; shift 2
    mkdir -p "$(dirname "$out")"
    local now
    now=$(shasum -a 256 "$main_src" "$@" | shasum -a 256 | cut -d' ' -f1)
    if [ ! -x "$out" ] || [ ! -f "$out.sha256" ] || [ "$(cat "$out.sha256")" != "$now" ]; then
        local stage; stage=$(mktemp -d)
        cp "$main_src" "$stage/main.swift"
        local extra=()
        for f in "$@"; do cp "$f" "$stage/$(basename "$f")"; extra+=("$stage/$(basename "$f")"); done
        xcrun swiftc "$stage/main.swift" "${extra[@]}" -o "$out" && codesign -s - -f "$out" && echo "$now" >"$out.sha256"
        rm -rf "$stage"
    fi
}
compile_staged_main_changed build/native/wizard tools/wizard.swift tools/settings_resolver.swift
compile_staged_main_changed build/native/Launcher tools/launcher.swift tools/settings_resolver.swift
# FMOD validation helper (pass 32): disposable dlopen smoke probe used by
# the shared FMODProbe validator in wizard/setup/launcher.
now=$(shasum -a 256 tools/fmodprobe.c | cut -d' ' -f1)
if [ ! -x build/native/fmodprobe ] || [ ! -f build/native/fmodprobe.sha256 ] || [ "$(cat build/native/fmodprobe.sha256)" != "$now" ]; then
    clang -O1 tools/fmodprobe.c -o build/native/fmodprobe && codesign -s - -f build/native/fmodprobe && echo "$now" >build/native/fmodprobe.sha256
fi
# Single-writer settings helper (Pass 56 B3): the in-game Mod Settings
# surface execs this to persist engine choices; never the game itself.
now=$(shasum -a 256 tools/engines_write.c | cut -d' ' -f1)
if [ ! -x build/native/engines_write ] || [ ! -f build/native/engines_write.sha256 ] || [ "$(cat build/native/engines_write.sha256)" != "$now" ]; then
    clang -O1 tools/engines_write.c -o build/native/engines_write && codesign -s - -f build/native/engines_write && echo "$now" >build/native/engines_write.sha256
fi
compile_if_changed tools/mod.swift build/native/noitaforge-mod
compile_pair_changed build/native/noitaforge-cloudfetch tools/cloudfetch_core.swift tools/cloudfetch.swift -parse-as-library
compile_pair_changed build/native/noitaforge-save tools/save_core.swift tools/save.swift -parse-as-library
echo "build/gui/Setup + build/native/wizard + Launcher + noitaforge-mod + noitaforge-cloudfetch + noitaforge-save ($(du -h build/gui/Setup | cut -f1))"