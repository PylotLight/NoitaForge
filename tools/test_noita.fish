#!/usr/bin/env fish
# Run in a desktop terminal. Keep the launcher in the foreground for its exit status.
set -l launcher ~/Applications/Noita.app/Contents/MacOS/Noita
set -l log ~/Library/Logs/noitaforge.log
set -l reports ~/Library/Logs/noitaforge
if not test -x "$launcher"
    echo "No executable at $launcher" >&2
    exit 1
end
if pgrep -x noitaforge >/dev/null
    echo "Quit the existing game before starting a new test." >&2
    exit 1
end
mkdir -p "$reports"; or exit 1
set -l before $reports/crash-*.txt
set -l old_log (stat -f %i "$log" 2>/dev/null)
set -l started (date +%s)
set -l samples (mktemp "$reports/audio-XXXXXXXX")
or exit 1
echo "Game log $log"
echo "Audio and memory samples $samples"
zsh (status dirname)/monitor_audio.zsh --wait >"$samples" 2>&1 &
set -l sampler $last_pid
"$launcher"
set -l rc $status
echo "Launcher exit $rc after "(math (date +%s) - $started)" seconds"
wait $sampler
for report in $reports/crash-*.txt
    if not contains -- "$report" $before
        echo "New crash report $report"
        head -n 8 "$report"
        if test $rc -eq 0
            set rc 1
        end
    end
end
if not test -f "$log"; or test (stat -f %i "$log") = "$old_log"
    echo "The launcher did not create a new game log." >&2
    exit 1
end
grep -E 'SDL_GL_CreateContext|endpoint ready|terminal path|FAULT-LATCH|guest entry aborted|\[lift-ga\] RESULT' "$log" | tail -n 10
if not grep -Eq 'SDL_GL_CreateContext .*ctx=0x[1-9a-fA-F]' "$log"
    echo "No successful graphics context recorded. Gameplay was not verified." >&2
    if test $rc -eq 0
        set rc 1
    end
end
exit $rc
