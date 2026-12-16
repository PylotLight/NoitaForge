#pragma once
#include <stdint.h>

void cs_init(uint32_t cs);

enum { H_CURRENT_PROCESS = 0xffffffffu, H_CURRENT_THREAD = 0xfffffffeu };
enum HandleKind { HK_FREE, HK_THREAD, HK_PROCESS, HK_FIND, HK_NOTIFY, HK_EVENT, HK_SEMAPHORE, HK_FILE };
uint32_t handle_new(enum HandleKind kind, uint64_t data);  // 0 if the table is full
int handle_get(uint32_t h, enum HandleKind kind, uint64_t *data);  // 0 if h isn't a live `kind` handle
int handle_close(uint32_t h);  // free h's table entry (not its host object); 0 if h isn't live

typedef struct CPU CPU;
/* Cont66 SRWLock/ConditionVariable cores (HOST wrappers in kernel32.c;
 * declared here for the contention fixture). Return conventions per SDM. */
void nf_srw_acquire_exclusive(CPU *c, uint32_t srw);
void nf_srw_acquire_shared(CPU *c, uint32_t srw);
void nf_srw_release_exclusive(CPU *c, uint32_t srw);
void nf_srw_release_shared(CPU *c, uint32_t srw);
int nf_srw_try_acquire_exclusive(CPU *c, uint32_t srw);
int nf_srw_try_acquire_shared(CPU *c, uint32_t srw);
void nf_cv_wake(CPU *c, uint32_t cvp, int all);
int nf_cv_sleep_srw(CPU *c, uint32_t cvp, uint32_t srw, uint32_t ms, uint32_t flags);  // cont68 flags-aware; 1 woken, 0 timeout (TEB err 1460)
int nf_cv_sleep_cs(CPU *c, uint32_t cvp, uint32_t cs, uint32_t ms);

typedef struct CPU CPU;
int fls_thread_exit(CPU *c);  // invoke this thread's FLS callbacks for non-NULL values (thread.c exit path); -1 on bound exhaustion
int fls_exit_failed_count(void);  // process-level count of FLS exit-bound exhaustions (lifecycle verdict)
