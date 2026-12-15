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

#include "glmetal.h"

__attribute__((weak)) int gl_backend_metal;  /* the extern glmetal.h declares; 0 for the test links */

__attribute__((weak)) void gl_ctx_set(int on) {
    (void)on; /* GLECTX: no cache to write in the links that lack opengl32.c */
}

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
