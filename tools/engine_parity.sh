#!/bin/bash
# engine_parity.sh: prove the native engine (engine/, build/engine) matches the Python reference
# (tools/*.py) byte for byte, on the same licensed image. For each module, both sides dump
# discovery, the memory-ordering audit, the register-preservation summaries and every function's
# lifted C; the dumps are diffed. Exit 0 when everything matches.
#
#   tools/engine_parity.sh [module ...]        default: msvcp120 noita
#
# The engine's caches are dropped before each run (its regsum key hashes the engine binary, so a
# rebuild invalidates them anyway). The Python side's pickles are checked for freshness and
# regenerated when stale (the reference is the ground truth; it must be current). The lift dumps are
# ~0.5 GB for noita; diffs stream to the terminal, dumps live in build/parity/.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT=$(pwd)
MODULES=("$@")
[ ${#MODULES[@]} -eq 0 ] && MODULES=(msvcp120 noita)

# The repo's own env runs the reference. Never point this at a venv inside a bundle: the bundle is
# a build artifact that packaging replaces underneath a running harness — that once emptied every
# reference dump mid-run and the empties masqueraded as parity diffs.
if command -v uv >/dev/null 2>&1; then
    PYRUN=(uv run)
else
    echo "parity: no uv — cannot run the Python reference" >&2
    exit 2
fi

bash tools/build_engine.sh || exit 1
mkdir -p build/parity
FAIL=0

for MOD in "${MODULES[@]}"; do
    echo "== $MOD: reference freshness"
    # discover.pkl must exist and be newer than nothing in particular; regsum.pkl must load fresh.
    if ! "${PYRUN[@]}" - "$MOD" <<'EOF'
import sys
sys.path.insert(0, "tools")
from pathlib import Path
from pe import build_dir
import regsum
mod = sys.argv[1]
p = build_dir(mod)
if not (p / "discover.pkl").exists():
    sys.exit("stale:discover")
if regsum.load(mod) is None:
    sys.exit("stale:regsum")
EOF
    then
        echo "   reference caches stale — regenerating (this lifts the whole module)"
        "${PYRUN[@]}" tools/discover.py "$MOD" || { echo "   discover failed"; FAIL=1; continue; }
        "${PYRUN[@]}" tools/regsum.py "$MOD" || { echo "   regsum failed"; FAIL=1; continue; }
    else
        echo "   fresh"
    fi

    # The engine recomputes everything from the image.
    rm -f "build/$MOD/discover.json" "build/$MOD/memorder.json" "build/$MOD/regsum.json"

    for STEP in insns memorder regsum lift; do
        echo "== $MOD: $STEP"
        case $STEP in
        insns)   DUMP="$ROOT/build/parity/${MOD}_insns_native.txt";
                 REF="$ROOT/build/parity/${MOD}_insns_ref.txt";
                 ./build/engine dump-insns "$MOD" > "$DUMP" 2>"$DUMP.err" || { echo "   ENGINE FAILED"; cat "$DUMP.err"; FAIL=1; continue; }
                 "${PYRUN[@]}" tools/engine_ref.py insns "$MOD" > "$REF" ;;
        memorder) DUMP="$ROOT/build/parity/${MOD}_memorder_native.txt";
                 REF="$ROOT/build/parity/${MOD}_memorder_ref.txt";
                 ./build/engine dump-memorder "$MOD" > "$DUMP" 2>"$DUMP.err" || { echo "   ENGINE FAILED"; cat "$DUMP.err"; FAIL=1; continue; }
                 "${PYRUN[@]}" tools/engine_ref.py memorder "$MOD" > "$REF" ;;
        regsum)  DUMP="$ROOT/build/parity/${MOD}_regsum_native.txt";
                 REF="$ROOT/build/parity/${MOD}_regsum_ref.txt";
                 ./build/engine dump-regsum "$MOD" > "$DUMP" 2>"$DUMP.err" || { echo "   ENGINE FAILED"; cat "$DUMP.err"; FAIL=1; continue; }
                 "${PYRUN[@]}" tools/engine_ref.py regsum "$MOD" > "$REF" ;;
        lift)    DUMP="$ROOT/build/parity/${MOD}_lift_native.txt";
                 REF="$ROOT/build/parity/${MOD}_lift_ref.txt";
                 ./build/engine dump-lift "$MOD" > "$DUMP" 2>"$DUMP.err" || { echo "   ENGINE FAILED"; cat "$DUMP.err"; FAIL=1; continue; }
                 "${PYRUN[@]}" tools/engine_ref.py lift "$MOD" > "$REF" ;;
        esac
        if [ ! -s "$REF" ] && [ ! -s "$DUMP" ]; then
            echo "   both empty??"
            FAIL=1
        elif [ ! -s "$REF" ]; then
            echo "   REFERENCE DUMP EMPTY — engine_ref.py failed under '${PYRUN[*]}'; this is NOT a parity verdict"
            FAIL=1
        elif diff -q "$DUMP" "$REF" > /dev/null 2>&1; then
            echo "   IDENTICAL ($(wc -l < "$DUMP" | tr -d ' ') lines)"
        else
            echo "   DIFFERS — first differences:"
            diff "$DUMP" "$REF" | head -20
            FAIL=1
        fi
        rm -f "$DUMP.err"
    done
done

if [ $FAIL -eq 0 ]; then
    echo "parity: ALL MATCH on ${MODULES[*]}"
else
    echo "parity: FAILURES (see above; dumps in build/parity/)" >&2
fi
exit $FAIL