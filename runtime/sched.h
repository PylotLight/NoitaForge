#pragma once
#include <stdint.h>

void sched_init(void);          // read the env vars; sets the calling (main) thread's QoS
uint32_t sched_ncpu(void);      // the CPU count to report, 1..32
void sched_thread_start(void);  // at the start of a guest thread: set its QoS
void sched_sleep0(void);        // Sleep(0) / a yield inside a spin-wait loop
