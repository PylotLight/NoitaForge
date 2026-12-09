#!/usr/bin/env bash
# build_engine.sh: build the native engine: vendored capstone (static, arm64) then the Swift sources
# in engine/, ad-hoc signed. The engine is the recompiler and its tooling in native code (the Python
# pipeline in tools/ is the reference implementation the engine is parity-checked against).
#   tools/build_engine.sh            build build/engine
#   tools/build_engine.sh --clean    drop the capstone build first
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$(pwd)
CAP="$ROOT/third_party/capstone"
CB="$ROOT/build/capstone"
[ "${1:-}" = "--clean" ] && rm -rf "$CB"
mkdir -p "$CB"
if ! ls "$CB"/lib/libcapstone.a >/dev/null 2>&1; then
    # The vendored capstone's own make, arm64 only: a static archive the engine links against.
    make -C "$CAP" -j"$(sysctl -n hw.ncpu)" LIBARCHS=arm64 STATICLIB=ON >/dev/null 2>&1 ||
        make -C "$CAP" -j"$(sysctl -n hw.ncpu)" LIBARCHS=arm64 >/dev/null
    # The archive lands in the capstone tree's build dir; collect it where the link expects it.
    a=$(find "$CAP" "$CB" -name "libcapstone.a" 2>/dev/null | head -1)
    [ -n "$a" ] || { echo "capstone archive not built"; exit 1; }
    mkdir -p "$CB/lib"
    cp "$a" "$CB/lib/libcapstone.a"
fi
# The module map needs an absolute header path, so it is generated here, not checked in.
cat > "$CB/capstone.module.map" <<EOF
module capstone {
    header "$CAP/include/capstone/capstone.h"
    export *
}
EOF
xcrun swiftc -O -swift-version 5 \
    engine/ordlookup.swift engine/pe.swift engine/discover.swift engine/memorder.swift engine/procs.swift \
    engine/gensdl.swift engine/genGl.swift engine/build.swift \
    engine/lift.swift engine/regsum.swift engine/main.swift \
    -Xcc -fmodule-map-file="$CB/capstone.module.map" \
    -I "$CAP/include" \
    -L "$CB/lib" -lcapstone \
    -o build/engine
codesign -s - -f build/engine
echo "build/engine ($(du -h build/engine | cut -f1))"
