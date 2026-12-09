#!/usr/bin/env bash
# Interleaved A/B of NOITAFORGE_VSYNC (late vs sdl) on top of tools/perfab.sh. perfab varies binaries, this
# comparison varies an env var, so each side is an exec wrapper pinning one mode (regenerated here when
# missing); caffeinate's child stays the game pid either way. ABBA pairs per scene, medians and min-max
# from perfab, B=late against A=sdl.
#
# The machine must be idle: runs gate on the 1-min loadavg (GATE_LOAD, default 3) for up to GATE_WAIT
# minutes (default 45) and then give up rather than produce garbage -- perfab retries a stalled run once,
# but sustained occlusion or load invalidates everything.
#
#   tools/ab_vsync.sh                    heavy:2 jungle:2, gated, with alerts
#   tools/ab_vsync.sh flood:4 heavy:3    other scenes / pair counts
#   GATE=0 NOTIFY=0 tools/ab_vsync.sh    no gate, no alerts (headless)
#
# Results: build/ab_vsync_<ts>.log plus build/perfab/<ts>/ (per-run summaries and raw frame logs).
# What is measured and what is still open: docs/VSYNC-AB.md.
set -euo pipefail
cd "$(dirname "$0")/.."
. tools/noitaforge_env.sh
ROOT=$(pwd)
SPECS=${*:-"heavy:2 jungle:2"}
GATE=${GATE:-1}; GATE_LOAD=${GATE_LOAD:-3}; GATE_WAIT=${GATE_WAIT:-45}
NOTIFY=${NOTIFY:-1}

notice() {  # notice <title> <body>: best-effort user alert (notification + spoken)
    [ "$NOTIFY" = 1 ] || return 0
    osascript -e "display notification \"$2\" with title \"$1\" sound name \"Glass\"" >/dev/null 2>&1 || true
    /usr/bin/say "$2" >/dev/null 2>&1 || true
}

for s in late sdl; do  # per-side wrappers: pin the mode around the real launcher
    f="build/ab_$s"
    [ -x "$f" ] && continue
    printf '#!/bin/bash\nexec env NOITAFORGE_VSYNC=%s "%s/build/noitaforge" "$@"\n' "$s" "$ROOT" >"$f"
    chmod +x "$f"
done

T=$(date +%Y%m%d-%H%M%S)
LOG=build/ab_vsync_$T.log
if [ "$GATE" = 1 ]; then
    tries=0; max=$((GATE_WAIT * 3))
    while :; do
        l=$(sysctl -n vm.loadavg | awk '{printf "%d", $1}')
        [ "$l" -lt "$GATE_LOAD" ] && break
        [ "$tries" -ge "$max" ] && {
            echo "gate: load $l still >= $GATE_LOAD after ${GATE_WAIT} min, giving up" | tee -a "$LOG"
            notice "noitaforge A/B" "Machine still busy, A/B not run."
            exit 1
        }
        tries=$((tries + 1))
        sleep 20
    done
fi
notice "noitaforge A/B" "Starting; machine busy until about $(date -v+15M +%H:%M). Log $LOG"
{
    echo "== vsync A/B: A=sdl B=late, specs: $SPECS; started $(date) =="
    for spec in $SPECS; do
        scene=${spec%%:*}; n=${spec##*:}
        echo "-- scene $scene, n=$n ABBA pairs (A=sdl B=late) --"
        SCENE=$scene tools/perfab.sh build/ab_sdl build/ab_late "$n" 2>&1
    done
    echo "finished $(date)"
} >>"$LOG" 2>&1
cat "$LOG"
notice "noitaforge A/B done" "Results in $LOG"