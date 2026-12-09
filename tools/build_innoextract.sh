#!/usr/bin/env bash
# build_innoextract.sh: compiles the vendored innoextract (ZLIB license) into
# build/native/innoextract -- the app's own Inno Setup unpacker, so the GOG route needs no
# external tool at all. Boost links statically (a clean Mac has no boost); zlib, bzip2 and
# libc++ link against OS-provided dylibs, so the result runs with only Command Line Tools.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
SRC=third_party/innoextract
BOOST=$(brew --prefix boost)
XZ=$(brew --prefix xz)
ZSTD=$(brew --prefix zstd)
OUT=build/native/innoextract
mkdir -p build/native
B=$(mktemp -d)
trap 'rm -rf "$B"' EXIT
cmake -S "$SRC" -B "$B" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_PREFIX_PATH="$BOOST;$XZ;$ZSTD" \
    -DCMAKE_EXE_LINKER_FLAGS="-L$ZSTD/lib" \
    -DBoost_USE_STATIC_LIBS=ON \
    -DLZMA_USE_STATIC_LIBS=ON >/dev/null
cmake --build "$B" -j"$(sysctl -n hw.ncpu)" >/dev/null
BIN=$(find "$B" -name innoextract -type f -perm -111 | head -1)
[ -n "$BIN" ] || { echo "build_innoextract: no binary produced"; exit 1; }
cp "$BIN" "$OUT"
# zstd has no static brew lib worth trusting on a clean Mac, and no OS one at all: ship the
# dylib beside the binary and repoint it at @loader_path, the same pattern as SDL2-compat.
for l in $(otool -L "$OUT" | awk '/libzstd/ {print $1}'); do
    b=$(basename "$l")
    install_name_tool -change "$l" "@loader_path/$b" "$OUT"
    cp -L "$l" "build/native/$b"
    codesign -s - -f "build/native/$b"
done
codesign -s - -f "$OUT"
echo "build/native/innoextract: $("$OUT" --version 2>/dev/null | head -1)"