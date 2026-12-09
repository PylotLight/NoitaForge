#!/bin/bash
# tools/make_icon.sh [source.png]: the full macOS icon set and .icns from one original image.
# The source is a 1024px original (assets/icon-source.png, generated for NoitaForge); every size
# Apple wants is derived from it here, so the icon is reproducible from the repo alone.
set -euo pipefail
cd "$(dirname "$0")/.."
SRC=${1:-assets/icon-source.png}
OUT=assets/NoitaForge.iconset
rm -rf "$OUT"; mkdir -p "$OUT"
for size in 16 32 64 128 256 512; do
    sips -z "$size" "$size" "$SRC" --out "$OUT/icon_${size}x${size}.png" > /dev/null
    sips -z "$((size * 2))" "$((size * 2))" "$SRC" --out "$OUT/icon_${size}x${size}@2x.png" > /dev/null
done
iconutil -c icns "$OUT" -o assets/NoitaForge.icns
rm -rf "$OUT"
ls -la assets/NoitaForge.icns