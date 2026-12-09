#!/usr/bin/env bash
# gui_smoke.sh: drive the glass setup window by synthetic input, to test the GUI itself without
# a human. Clicks a real button (Game folder…), verifies the open panel appears as a new window,
# dismisses it with Escape, and checks the user-folder log got the launch event. Reports what it
# could and could not do: synthetic input needs Accessibility trust for this shell's host, and
# the script says so plainly instead of pretending.
#   tools/gui_smoke.sh            repo pipeline
#   MINA4MAC_PIPELINE=... tools/gui_smoke.sh
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT=$(pwd)
export MINA4MAC_PIPELINE=${MINA4MAC_PIPELINE:-$ROOT}
PASS=0; FAIL=0
ok()  { echo "PASS: $*"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }

for h in uiprobe uievent; do
    [ -x "build/$h" ] || xcrun swiftc -O "tools/$h.swift" -o "build/$h" || { echo "cannot build $h"; exit 1; }
done

pkill -f "build/gui/Setup" 2>/dev/null; sleep 0.5
mkdir -p "$HOME/Library/Logs/mina4mac"
touch "$HOME/Library/Logs/mina4mac/setup.log"
before=$(wc -l < "$HOME/Library/Logs/mina4mac/setup.log" | tr -d ' ')

MINA4MAC_PIPELINE="$ROOT" build/gui/Setup >/dev/null 2>&1 &
G=$!
sleep 4
kill -0 "$G" 2>/dev/null && ok "setup window process alive" || { bad "setup window died on launch"; exit 1; }

probe=$(build/uiprobe "$G")
echo "$probe" | head -3
TRUSTED=$(echo "$probe" | grep -c "AXIsProcessTrusted: true")
nwin() { build/winlist "$G" 2>/dev/null | wc -l | tr -d ' '; }
base=$(nwin)

# aim: AX gives exact button frames. SwiftUI exposes no titles on these buttons, so aim by
# geometry: the wide buttons (traffic lights are 16px) in top-to-bottom order, second of them
# is "Game folder…". The open panel appearing is the proof the right one was pressed.
if [ "$TRUSTED" = 1 ]; then
    line=$(echo "$probe" | awk '/AXButton/ {split($0, f, "frame="); split(f[2], g, " ");
                                           if (g[3] + 0 >= 50) print g[1], g[2], g[3], g[4]}' | sed -n 2p)
    if [ -n "$line" ]; then
        read -r bx by bw bh <<<"$line"
        cx=$((bx + bw / 2)); cy=$((by + bh / 2))
        ok "AX tree reachable: button frames read, aiming at the 2nd wide button"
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
sleep 1.5
after=$(nwin)
if [ "$after" -gt "$base" ]; then
    ok "click on 'Game folder…' opened a panel window ($base -> $after windows)"
    build/uievent key 53 "$G"   # Escape; synthetic keys may be blocked in this context
    sleep 0.8
    gone=$(nwin)
    if [ "$gone" -le "$base" ]; then
        ok "Escape dismissed the panel ($after -> $gone)"
    else
        build/uiprobe "$G" cancel >/dev/null 2>&1
        sleep 0.8
        gone=$(nwin)
        [ "$gone" -le "$base" ] \
            && ok "panel dismissed via AX cancel (synthetic keys blocked here, AX works) ($after -> $gone)" \
            || bad "panel survived both Escape and AX cancel ($gone windows)"
    fi
else
    bad "click landed but no new window ($base -> $after): synthetic input likely not trusted"
fi

tail -n +"$((before + 1))" "$HOME/Library/Logs/mina4mac/setup.log" | grep -q "setup app launched" \
    && ok "launch event appended to ~/Library/Logs/mina4mac/setup.log" \
    || bad "no launch event appended to the user-folder log"

kill -TERM "$G" 2>/dev/null
echo "gui_smoke: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
