#pragma once
#define GL_SILENCE_DEPRECATION
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl.h>
#define GL_GLEXT_PROTOTYPES
#include <OpenGL/glext.h>

#include "hle.h"
#include "host.h"

// NOITAFORGE_GL=metal swaps the GL symbol layer to runtime/glmetal.m; gl_backend_metal is set
// once at startup and gl_backend_current() is what every generated thunk gates on.
extern int gl_backend_metal;
int gl_backend_current(void);
void gl_ctx_set(int on);  // GLECTX: publish the GL_CTX lifecycle answer (sdl2.c create/delete)
#define GL_CTX gl_backend_current()

void *gl_buf_ptr(GLenum binding, uint32_t p);

uint32_t gl_guest_ptr(const void *p);

uint32_t gl_sync_guest(GLsync s);
GLsync gl_sync_host(uint32_t h);

uint32_t gl_proc_address(const char *name);
