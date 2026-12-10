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

void crash_init(void);  // signal handlers; the launcher's main() calls it before any guest code