#pragma once
#include "cpu.h"

// The crash reporter (runtime/crash.c). The launcher links it: crash_init() arms handlers for
// the fatal host signals, and a constructor installs rt_crash_hook so every honest exit --
// unimplemented import, heap fatal, the msvcr120 terminal cluster -- leaves one report in
// ~/Library/Logs/noitaforge/ (or NOITAFORGE_CRASH_DIR) next to the game log.
//
// rt.c owns the hook variable so heap.c and msvcr120.c reach it without crash.c being in their
// link: the harness, bench and test binaries keep the variable NULL and skip every report.
extern void (*rt_crash_hook)(const char *what, CPU *c, uint32_t caller);
// Async-signal-safe hard-mute hook for the audio backend (REV6-tranche):
// called from crash.c's fatal-signal handler before re-raise. The hook
// must only perform lock-free atomic stores (no locks/alloc/stdio).
extern void (*rt_signal_mute_hook)(void);

void crash_init(void);  // signal handlers; the launcher's main() calls it before any guest code

// Bounded rotation of the report directory: keep at most max_files crash-*.txt
// reports and max_bytes in total, evicting oldest first (mtime, then name).
// Other files, and directories with report-like names, are never touched.
// Runs only from crash_init()/the honest-exit path -- never from the signal
// handler, where opendir/readdir/malloc are not async-signal-safe; the next
// launch's crash_init bounds what a signal death left behind (one file per
// crash, and the handler re-raises, so at most one new file per process).
// NOITAFORGE_CRASH_KEEP_FILES / NOITAFORGE_CRASH_KEEP_BYTES override the caps.
enum { CRASH_KEEP_FILES = 20, CRASH_KEEP_BYTES = 4 << 20 };
void crash_rotate_dir(const char *dir, int max_files, int64_t max_bytes);