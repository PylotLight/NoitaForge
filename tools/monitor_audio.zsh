#!/bin/zsh
# Run alongside Noita.app. Capture stdout with tee for a time-stamped session.
set -eu
log="$HOME/Library/Logs/noitaforge.log"
if [[ ${1:-} == --wait ]]; then
    for attempt in {1..50}; do
        if pgrep -x noitaforge >/dev/null; then break; fi
        sleep 0.2
    done
fi
pid=$(pgrep -x noitaforge) || { print -u2 "Launch Noita.app first"; exit 1; }
[[ $pid == <-> ]] || { print -u2 "Expected one noitaforge process"; exit 1; }
head -n 25 "$log" | grep -E 'launch audio|backend OPEN|manifest ok' || true
print "pid=$pid  columns: time elapsed rss_KiB pageins audio_counters"
for i in {0..126}; do
    stats=$(ps -p "$pid" -o etime=,rss=,pagein=) || {
        print -u2 "Game exited. See $log and ~/Library/Logs/noitaforge/crash-*.txt"
        tail -n 10 "$log"
        exit 1
    }
    sample=$(tail -n 5000 "$log" | awk '
        /^\[lift-auhal\] sample / { last=$0 }
        /FAULT-LATCH/ { print > "/dev/stderr" }
        END { print last ? last : "no recent AUHAL sample" }')
    print -r -- "$(date +%T) $stats $sample"
    if (( i < 126 )); then sleep 10; fi
done
