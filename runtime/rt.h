#pragma once
#include "cpu.h"

typedef struct { uint32_t addr; GuestFn fn; } FnEntry;
extern const FnEntry FN_TABLE[];
extern const int FN_COUNT;

void rt_init(void);

void rt_load_image(const char *path, uint32_t base);

uint32_t rt_map_pe(const char *path, uint32_t base);

GuestFn rt_lookup(uint32_t addr);

GuestFn rt_hook(uint32_t addr, GuestFn fn);

void rt_icprof(const char *path);
void rt_icprof_write(void);

#define THUNK_BASE 0xF0000000u
#define THUNK_STRIDE 16u

extern int rt_trace;
extern const char *rt_trace_filter;
int rt_traced(const char *dll, const char *name);  // rt_trace, and dll!name passes rt_trace_filter

void rt_count_imports(const char *path);

void rt_gl_survey(const char *path);

void rt_register_import(const char *dll, const char *name, GuestFn fn);

int rt_guest_threads_live(void);  // lift spike evidence: started && !done guest threads
int rt_flush_counts(void);  // lift spike: write import counts now (0 ok, -1/-2 fail when path set)

int rt_has_import(const char *dll, const char *name);

uint32_t rt_thunk(const char *dll, const char *name);

void rt_register_module(const char *dll, uint32_t base);

uint32_t rt_module_base(const char *dll);

uint32_t rt_export(uint32_t base, const char *name);

int rt_bind_imports(uint32_t base);
/* Importer-aware bind hook (cont.33 lifted-audio routing): when set, called
 * per import slot during rt_bind_imports BEFORE the IAT write; returning
 * nonzero overrides the bound address (resolved guest export or thunk).
 * NULL (default) = legacy binding, bit-identical behavior. */
extern uint32_t (*rt_import_wrap_hook)(uint32_t importer_base, const char *dll,
                                       const char *name, uint32_t resolved);

/* Pass 52 (Pass 56 contract): shared effective-engine status for the
 * window-title readout and future in-game settings rows. Publishers
 * record the ACTUAL backend in effect (after fallback); readers get
 * an immutable snapshot. Requests queue only (no persistence yet). */
typedef struct {
    int audio;          /* 0 stub, 1 native, 2 fmod, 3 lifted-fmod (valid only when audio_ready) */
    int audio_ready;    /* per-backend readiness: selector has resolved (PR review) */
    int audio_source;   /* 0 default, 1 env override, 2 saved (soft); kept separate from fallback */
    char audio_fallback[64];  /* reason only, never replaces the source */
    int gfx_metal;      /* 1 metal, 0 host GL (valid only when gfx_ready) */
    int gfx_ready;
    int gfx_source;     /* 0 default, 1 env override, 2 saved */
    char gfx_fallback[64];
    int published;      /* any backend ready (kept for existing readers) */
} NfEnginesStatus;

void nf_engines_publish_audio(int backend, int source, const char *fallback_reason);
/* Cont55: ready-parameterized publish (lifted id3 publishes ready=0/not-bound
 * until the endpoint decision completes (nf_audio_lifted_endpoint_ready). */
void nf_engines_publish_audio_ready(int backend, int source, const char *fallback_reason, int ready);
void nf_audio_lifted_initialized(void);  // fmod.c: guest Initialize rc=0 -> id3 ready=0 "endpoint pending"
void nf_audio_lifted_endpoint_ready(void);  // fmod.c: endpoint decision done (null bound / AUHAL started) -> id3 ready=1
/* Cont56 single resolved-mode derivation: set by main.c once, before any
 * mapping/binding; fmod.c status consumes THIS value (never re-reads env). */
extern int nf_audio_lifted_resolved;  // 1 = lifted-fmod selected for this process, 0 = not lifted
extern int nf_audio_lifted_soft;  // cont81: 1 = soft (default/saved) selection -> artifact failure falls back to native pre-mapping; 0 = hard env (fail closed)
void nf_engines_publish_graphics(int metal, int source, const char *fallback_reason);
const NfEnginesStatus *nf_engines_read(void);
void nf_engines_open(void);
int nf_engines_request(const char *key, const char *value);  /* "default" clears that key's pending */
const char *nf_engines_pending_audio(void);
const char *nf_engines_pending_gfx(void);
