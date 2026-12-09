#!/usr/bin/env bash
# gui_smoke.sh: drive the glass setup window by synthetic input, to test the GUI itself without
# a human. Clicks the primary button (Set up Noita) with NOITAFORGE_NONINTERACTIVE=1: with no game
# install the wizard exits at the game step, so the proof is that exit event landing in the
# user-folder log -- button -> wizard wiring, end to end. Also checks the launch event got logged.
# Reports what it could and could not do: synthetic input needs Accessibility trust for this
# shell's host, and the script says so plainly instead of pretending.
#   tools/gui_smoke.sh            repo pipeline
#   NOITAFORGE_PIPELINE=... tools/gui_smoke.sh
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT=$(pwd)
export NOITAFORGE_PIPELINE=${NOITAFORGE_PIPELINE:-$ROOT}
PASS=0; FAIL=0
ok()  { echo "PASS: $*"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }

for h in uiprobe uievent; do
    [ -x "build/$h" ] || xcrun swiftc -O "tools/$h.swift" -o "build/$h" || { echo "cannot build $h"; exit 1; }
done

pkill -f "build/gui/Setup" 2>/dev/null; sleep 0.5
mkdir -p "$HOME/Library/Logs/noitaforge"
touch "$HOME/Library/Logs/noitaforge/setup.log"
before=$(wc -l < "$HOME/Library/Logs/noitaforge/setup.log" | tr -d ' ')

NOITAFORGE_NONINTERACTIVE=1 NOITAFORGE_PIPELINE="$ROOT" build/gui/Setup >/dev/null 2>&1 &
G=$!
sleep 4
kill -0 "$G" 2>/dev/null && ok "setup window process alive" || { bad "setup window died on launch"; exit 1; }

probe=$(build/uiprobe "$G")
echo "$probe" | head -3
TRUSTED=$(echo "$probe" | grep -c "AXIsProcessTrusted: true")
cx=""; cy=""
# aim: AX gives exact button frames. SwiftUI exposes no titles on these buttons, so aim by
# geometry: the wide buttons (traffic lights are 16px) in top-to-bottom order, first of them is
# "Set up Noita" -- the only wide button while Advanced stays collapsed.
if [ "$TRUSTED" = 1 ]; then
    line=$(echo "$probe" | awk '/AXButton/ {split($0, f, "frame="); split(f[2], g, " ");
                                           if (g[3] + 0 >= 50) print g[1], g[2], g[3], g[4]}' | sed -n 1p)
    if [ -n "$line" ]; then
        read -r bx by bw bh <<<"$line"
        cx=$((bx + bw / 2)); cy=$((by + bh / 2))
        ok "AX tree reachable: button frames read, aiming at the primary button"
    else
        bad "AX trusted but no wide buttons in tree"
    fi
else
    wx=$(echo "$probe" | awk '/^winbounds/{print $2; exit}')
    wy=$(echo "$probe" | awk '/^winbounds/{print $3; exit}')
    if [ -n "$wx" ]; then
        cx=$((wx + 186)); cy=$((wy + 293))
        bad "AX tree closed to this shell (grant Accessibility to host, then rerun): using estimated coords"
    else
        bad "no window bounds at all: cannot aim"; exit 1
    fi
fi

[ -n "$cx" ] || { bad "no click target"; exit 1; }
build/uievent click "$cx" "$cy"
# The primary button runs the wizard; with NOITAFORGE_NONINTERACTIVE=1 and no game install the
# wizard exits at the game step, so the proof is that exit event landing in the user-folder log.
exited=""
for _ in $(seq 1 30); do
    sleep 1
    if tail -n +"$((before + 1))" "$HOME/Library/Logs/noitaforge/setup.log" | grep -q "wizard exit"; then
        exited=1; break
    fi
done
if [ -n "$exited" ]; then
    ok "click on 'Set up Noita' ran the wizard to its expected non-interactive exit"
else
    bad "click landed but no 'wizard exit' event within 30s: synthetic input likely not trusted"
fi

tail -n +"$((before + 1))" "$HOME/Library/Logs/noitaforge/setup.log" | grep -q "setup app launched" \
    && ok "launch event appended to ~/Library/Logs/noitaforge/setup.log" \
    || bad "no launch event appended to the user-folder log"

kill -TERM "$G" 2>/dev/null
echo "gui_smoke: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
