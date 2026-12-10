#pragma once
#define GL_SILENCE_DEPRECATION
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl.h>
#define GL_GLEXT_PROTOTYPES
#include <OpenGL/glext.h>

#include "hle.h"
#include "host.h"

#define GL_CTX __builtin_expect(CGLGetCurrentContext() != NULL, 1)

void *gl_buf_ptr(GLenum binding, uint32_t p);

uint32_t gl_guest_ptr(const void *p);

uint32_t gl_sync_guest(GLsync s);
GLsync gl_sync_host(uint32_t h);

uint32_t gl_proc_address(const char *name);
