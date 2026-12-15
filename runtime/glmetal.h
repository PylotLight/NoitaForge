#pragma once

// Metal backend (runtime/glmetal.m): NOITAFORGE_GL=metal. The generated opengl32 thunks call the
// GL symbols by name; glmetal.m defines them and forwards to the framework in GL mode, so one
// dispatch serves both backends. Single context on the rendering thread.
extern int gl_backend_metal;  // set once at startup (runtime/main.c), defined in runtime/opengl32.c
int gl_metal_init(void);             // device, queue, built-in fixed-function program
void *gl_metal_create_context(const char *title);  // CAMetalLayer over the SDL window's view
void gl_metal_destroy_context(void);
void gl_metal_present(void);         // commit + present the frame encoded since the last present
int gl_metal_current(void);          // a context exists
