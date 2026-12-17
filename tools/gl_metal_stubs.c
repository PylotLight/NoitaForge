/* Inert definitions for the host-test links only (tools/check.sh), never for a production binary.
 * Real definitions live in runtime/opengl32.c and runtime/glmetal.m.
 * - sdltest links neither opengl32.c (gl_backend_metal) nor glmetal.m (the backend), and
 *   runtime/sdl2.c references the Metal entry points. The test runs with gl_backend_metal = 0,
 *   so the stubs are never called.
 * - envtest links opengl32.c, whose weak reference to gl_metal_current, and the generated
 *   gl_gen.c, whose guard references gl_host_fn, both resolve to glmetal.m in the launcher;
 *   Mach-O ld does not zero undefined weak symbols, so this test link needs definitions.
 * gl_backend_metal is a weak definition on purpose: envtest also links opengl32.c's strong one
 * and Mach-O coalesces the two without a duplicate-symbol error. gl_ctx_set (GLECTX) follows
 * the same pattern: sdltest links no opengl32.c, so the stub stands in for the cache there. */
#include <stddef.h>
#include <stdint.h>

#include "glmetal.h"

__attribute__((weak)) int gl_backend_metal;  /* the extern glmetal.h declares; 0 for the test links */

__attribute__((weak)) void gl_ctx_set(int on) {
    (void)on; /* GLECTX: no cache to write in the links that lack opengl32.c */
}

/* Cont56: sdltest links sdl2.c (weak lift_null_dsp_clock_snapshot reference)
 * without lift_null.c; Mach-O ld will not zero the undefined weak, so this
 * weak stub stands in (real definition in runtime/lift_null.c; envtest
 * links lift_null.c too and coalesces weak+strong). Always "no sample". */
__attribute__((weak)) int lift_null_dsp_clock_snapshot(uint64_t *dsp_frames, uint64_t *mono_ns) {
    (void)dsp_frames; (void)mono_ns;
    return 0;
}

/* Slice A: sdltest links sdl2.c (weak gsimrt_frame reference at the swap
 * boundary) without gsimrt.m; same Mach-O rule, same weak stub. The boundary
 * hook is a no-op here (the test drives the swap path directly). Real
 * definition in runtime/gsimrt.m; the launcher link uses it. */
struct CPU;  /* the guest CPU state (cpu.h): the frame hook's parameter type */
__attribute__((weak)) void gsimrt_frame(struct CPU *c) {
    (void)c;
}

/* Cont59: lift_null.c verdict reads sdl2-owned event maxima weakly; test
 * links without sdl2.c (envtest) resolve to these zero stubs. */
__attribute__((weak)) uint64_t nf_input_max_dwell_ms(void) { return 0; }
__attribute__((weak)) uint64_t nf_input_max_sample_age_ms(void) { return 0; }

int gl_metal_current(void) {
    return 0;
}

void *gl_metal_create_context(const char *title) {
    (void)title;
    return NULL;
}

void gl_metal_destroy_context(void) {
}

void gl_metal_present(void) {
}

void *gl_host_fn(const char *name) {
    (void)name;
    return NULL;
}
