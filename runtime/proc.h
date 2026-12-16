#pragma once
#include "cpu.h"

#define STACKS_LO 0x1A000000u   // thread slot n: a PROT_NONE guard, then its stack
#define STACK_GUARD 0x10000u
#define STACK_SIZE 0x100000u    // 1 MB, noita.exe's SizeOfStackReserve
#define STACK_SLOT (STACK_GUARD + STACK_SIZE)
#define TEBS_LO 0x1F000000u     // thread slot n: TEB page, then its TLS pointer array page
#define TEB_SLOT 0x2000u
#define MAX_THREADS 64
#define PEB_ADDR 0x1F800000u
#define PROCESS_HEAP 0x1F810000u  // handle returned by GetProcessHeap; nothing lives there
#define GUEST_PID 0x100u          // guest thread n has id THREAD_TID(n)
#ifdef LIFT_THREAD_SLOT_REUSE
/* Generation-tagged TIDs (gate OFF by default = identical legacy encoding):
 * tid = GUEST_PID + 4*(slot+1) + (generation<<12); slot in low 12 bits,
 * generation above. Stale TIDs (old generation) never alias a reused slot:
 * thread_of resolves them to a dead sentinel instead of the occupant. */
#define THREAD_TID(n) (GUEST_PID + 4 * ((uint32_t)(n) + 1) + (rt_thread_generation(n) << 12))
#define THREAD_SLOT(tid) ((int)((((tid) - GUEST_PID) & 0xfffu) / 4) - 1)
#define THREAD_GEN(tid) (((tid) - GUEST_PID) >> 12)
#else
#define THREAD_TID(n) (GUEST_PID + 4 * ((uint32_t)(n) + 1))
#define THREAD_SLOT(tid) ((int)(((tid) - GUEST_PID) / 4) - 1)
#define THREAD_GEN(tid) 0u
#endif

enum {
    TEB_EXCEPTION_LIST = 0x00, TEB_STACK_BASE = 0x04, TEB_STACK_LIMIT = 0x08, TEB_SELF = 0x18,
    TEB_PID = 0x20, TEB_TID = 0x24, TEB_TLS_POINTER = 0x2c, TEB_PEB = 0x30, TEB_LAST_ERROR = 0x34,
    TEB_TLS_SLOTS = 0xe10,  // TlsAlloc slots 0..63
    TEB_CRT_ERRNO = 0xff0,  // HLE msvcr120's per-thread errno (a spare TEB field)
};
enum { PEB_BEING_DEBUGGED = 0x02, PEB_IMAGE_BASE = 0x08, PEB_PROCESS_HEAP = 0x18,
       PEB_OS_MAJOR = 0xa4, PEB_OS_MINOR = 0xa8, PEB_OS_BUILD = 0xac, PEB_OS_PLATFORM = 0xb0 };

void rt_process_init(uint32_t exe_base);

uint32_t rt_thread_init(CPU *c);
int rt_thread_reserve(void);
void rt_thread_release(int n);  // gated reuse: returns slot to the free list (no-op when gate off)
uint32_t rt_thread_generation(int n);  // current generation of slot n (0 when gate off)
int rt_slot_reserved(int n);  // cont70: explicit reserved state (1 when gate off: no concept)
void rt_slot_hold_dead(int n);  // cont72: mark slot pinned-dead (deferred release until last unpin; gate-off no-op)
void rt_slot_release_pinned_dead(int n);  // cont72: complete deferred release if held (gate-off no-op)
int thread_pin_tid(uint32_t tid);  // cont72/73: validated handle pin, 1 ok / 0 refused (thread.c)
void thread_unpin_tid(uint32_t tid);  // cont72: handle unpin (thread.c)
uint32_t rt_thread_setup(CPU *c, int n);

/* Cont65 lifted-only module TLS: descriptors parsed from the module PE
 * (index assigned after the exe's slot 0; template copied per guest
 * thread in rt_thread_setup; TLS callbacks invoked with
 * PROCESS_ATTACH at DllMain time on the main thread, THREAD_ATTACH
 * before guest-thread entry, THREAD_DETACH before FLS on exit).
 * Registration is called by main.c ONLY for fmod/fmodstudio in lifted
 * mode — default modes register nothing and are untouched. */
void rt_register_module_tls(uint32_t base);
void rt_tls_module_attach(uint32_t base);  // PROCESS_ATTACH (1) for one module (main thread)
void rt_tls_thread_attach(void);           // THREAD_ATTACH (2) for all registered modules
void rt_tls_thread_detach(void);           // THREAD_DETACH (3) for all registered modules

extern __thread CPU *rt_thread_cpu;
