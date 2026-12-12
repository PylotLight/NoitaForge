#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "heap.h"
#include "opengl32.h"

int gl_backend_metal;
__attribute__((weak)) int gl_metal_current(void);

// GLECTX (NOITAFORGE_GLECTX): cache the per-call GL_CTX query (CGLGetCurrentContext in GL mode,
// the weak gl_metal_current call in Metal mode). SDL_GL_CreateContext / SDL_GL_DeleteContext
// (sdl2.c, in both generators' HAND sets) publish the lifecycle answer with gl_ctx_set; until
// one does, the cache is UNKNOWN and gl_backend_current asks as before, so a context made
// outside these hostcalls (the host tests) keeps the live answer. The cached flag is a
// process-wide "a context lives", not per-thread current-ness: sound for the game's single
// render thread, which is what the opt-in flag exists to acknowledge.
static int gl_ctx_cache = -1;  // -1 unknown; 0/1 the cached GL_CTX answer (atomic, as rt.c's)

void gl_ctx_set(int on) { __atomic_store_n(&gl_ctx_cache, on, __ATOMIC_RELEASE); }

static int gl_ctx_cache_on(void) {  // NOITAFORGE_GLECTX, read once
    static int on = -1;
    if (on < 0) {
        const char *e = getenv("NOITAFORGE_GLECTX");
        on = e != NULL;
    }
    return on;
}

int gl_backend_current(void) {
    if (gl_ctx_cache_on()) {
        int v = __atomic_load_n(&gl_ctx_cache, __ATOMIC_ACQUIRE);
        if (v >= 0) return v;
    }
    if (gl_backend_metal) {
        if (!gl_metal_current) {
            static int p;
            if (!p) {
                p = 1;
                fprintf(stderr, "opengl32: gl_metal_current is NULL (glmetal not linked?)\n");
            }
            return 0;
        }
        return gl_metal_current();
    }
    return CGLGetCurrentContext() != NULL;
}

void *gl_buf_ptr(GLenum binding, uint32_t p) {
    GLint buf = 0;
    glGetIntegerv(binding, &buf);
    return buf ? (void *)(uintptr_t)p : host_ptr(p);
}

uint32_t gl_guest_ptr(const void *p) {
    uintptr_t a = (uintptr_t)p;
    return a >= (uintptr_t)MEM && a - (uintptr_t)MEM < (1ull << 32) ? (uint32_t)(a - (uintptr_t)MEM) : (uint32_t)a;
}

uint32_t gl_proc_address(const char *name) {
    if (strncmp(name, "gl", 2) || rt_has_import("opengl32.dll", name)) return rt_thunk("opengl32.dll", name);
    return 0;
}

enum { MAX_SYNCS = 1024 };
static GLsync SYNCS[MAX_SYNCS];
static pthread_mutex_t SYNCS_LOCK = PTHREAD_MUTEX_INITIALIZER;

uint32_t gl_sync_guest(GLsync s) {
    if (!s) return 0;
    pthread_mutex_lock(&SYNCS_LOCK);
    uint32_t i = 0;
    while (i < MAX_SYNCS && SYNCS[i]) i++;
    if (i < MAX_SYNCS) SYNCS[i] = s;
    pthread_mutex_unlock(&SYNCS_LOCK);
    if (i == MAX_SYNCS) { fprintf(stderr, "opengl32: too many GLsync objects\n"); exit(2); }
    return i + 1;
}

GLsync gl_sync_host(uint32_t h) { return h - 1 < MAX_SYNCS ? SYNCS[h - 1] : NULL; }

HOST_STDCALL(opengl32, glDeleteSync, 4) {
    uint32_t h = ARG(0);
    if (!GL_CTX || h - 1 >= MAX_SYNCS) return;
    glDeleteSync(SYNCS[h - 1]);
    __atomic_store_n(&SYNCS[h - 1], NULL, __ATOMIC_RELEASE);
}

static void shader_dump(uint32_t sh, uint32_t n, const GLchar *const *v, const GLint *lens) {
    static char dir[4096];
    static int tried;
    if (!tried) {
        const char *e = getenv("NOITAFORGE_SHADER_DIR");
        tried = 1;
        if (e && *e) snprintf(dir, sizeof dir, "%s", e);
    }
    if (!dir[0]) return;
    char path[4200];
    snprintf(path, sizeof path, "%s/shader_%u.glsl", dir, sh);
    FILE *f = fopen(path, "w");
    if (!f) return;
    for (uint32_t i = 0; i < n; i++) {
        if (lens && lens[i] >= 0) fwrite(v[i], 1, (size_t)lens[i], f);
        else if (v[i]) fputs(v[i], f);
        fputc('\n', f);
    }
    fclose(f);
}

HOST_STDCALL(opengl32, glShaderSource, 16) {
    if (!GL_CTX) return;
    uint32_t n = ARG(1), strs = ARG(2);
    const GLchar *v[64];
    if (n > 64) n = 64;  // not expected: one shader is a handful of strings
    for (uint32_t i = 0; i < n; i++) v[i] = host_ptr(rd32(strs + 4 * i));
    shader_dump(ARG(0), n, v, ARG_PTR(3));
    glShaderSource(ARG(0), n, v, ARG_PTR(3));
}

static void multi_draw(uint32_t argp, int base_vertex) {
    GLsizei n = (GLsizei)ARG(4);
    const void *idx[256];
    if (n > 256) n = 256;  // not expected
    for (GLsizei i = 0; i < n; i++) idx[i] = gl_buf_ptr(GL_ELEMENT_ARRAY_BUFFER_BINDING, rd32(ARG(3) + 4 * i));
    if (base_vertex) glMultiDrawElementsBaseVertex(ARG(0), ARG_PTR(1), ARG(2), idx, n, ARG_PTR(5));
    else glMultiDrawElements(ARG(0), ARG_PTR(1), ARG(2), idx, n);
}
HOST_STDCALL(opengl32, glMultiDrawElements, 20) { if (GL_CTX) multi_draw(argp, 0); }
HOST_STDCALL(opengl32, glMultiDrawElementsBaseVertex, 24) { if (GL_CTX) multi_draw(argp, 1); }

HOST_STDCALL(opengl32, glGetString, 4) {
    static uint32_t cache[8];
    uint32_t name = ARG(0), i = name - GL_VENDOR;  // GL_VENDOR, _RENDERER, _VERSION, _EXTENSIONS: 0x1f00..3
    const char *s = GL_CTX ? (const char *)glGetString(name) : NULL;
    if (!s) return ret_i32(c, 0);
    if (i >= 4) {
        if (name != GL_SHADING_LANGUAGE_VERSION) return ret_i32(c, guest_strdup(s));  // not expected; leaks
        i = 4;
    }
    if (!__atomic_load_n(&cache[i], __ATOMIC_ACQUIRE)) {
        uint32_t g = guest_strdup(s), zero = 0;
        if (!__atomic_compare_exchange_n(&cache[i], &zero, g, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) heap_free(g);
    }
    ret_i32(c, cache[i]);
}

enum { MAX_MAPS = 64 };
static struct Map { CGLContextObj ctx; GLuint buf; GLenum access; void *host; uint32_t guest, size; } MAPS[MAX_MAPS];
static pthread_mutex_t MAPS_LOCK = PTHREAD_MUTEX_INITIALIZER;

static GLenum binding_of(GLenum target) {
    switch (target) {
    case GL_ARRAY_BUFFER: return GL_ARRAY_BUFFER_BINDING;
    case GL_ELEMENT_ARRAY_BUFFER: return GL_ELEMENT_ARRAY_BUFFER_BINDING;
    case GL_PIXEL_PACK_BUFFER: return GL_PIXEL_PACK_BUFFER_BINDING;
    case GL_PIXEL_UNPACK_BUFFER: return GL_PIXEL_UNPACK_BUFFER_BINDING;
    default: return 0;
    }
}

static struct Map *find_map(GLenum target, int create) {
    GLint buf = 0;
    GLenum b = binding_of(target);
    if (b) glGetIntegerv(b, &buf);
    CGLContextObj ctx = CGLGetCurrentContext();
    struct Map *free = NULL;
    for (int i = 0; i < MAX_MAPS; i++) {
        if (MAPS[i].ctx == ctx && MAPS[i].buf == (GLuint)buf) return &MAPS[i];
        if (!MAPS[i].ctx && !free) free = &MAPS[i];
    }
    if (!create) return NULL;
    if (!free) { fprintf(stderr, "opengl32: too many mapped buffers\n"); exit(2); }
    *free = (struct Map){.ctx = ctx, .buf = (GLuint)buf};
    return free;
}

HOST_STDCALL(opengl32, glMapBuffer, 8) {  // (target, access)
    GLenum target = ARG(0), access = ARG(1);
    void *host = GL_CTX ? glMapBuffer(target, access) : NULL;
    if (!host) return ret_i32(c, 0);
    GLint size = 0;
    glGetBufferParameteriv(target, GL_BUFFER_SIZE, &size);
    uint32_t g = heap_alloc((uint32_t)size);
    if (!g) { glUnmapBuffer(target); return ret_i32(c, 0); }
    if (access != GL_WRITE_ONLY) memcpy(P(g), host, (size_t)size);
    pthread_mutex_lock(&MAPS_LOCK);
    struct Map *m = find_map(target, 1);
    m->access = access, m->host = host, m->guest = g, m->size = (uint32_t)size;
    pthread_mutex_unlock(&MAPS_LOCK);
    ret_i32(c, g);
}

HOST_STDCALL(opengl32, glUnmapBuffer, 4) {  // (target)
    GLenum target = ARG(0);
    if (!GL_CTX) return ret_i32(c, 0);
    pthread_mutex_lock(&MAPS_LOCK);
    struct Map *m = find_map(target, 0), copy = m ? *m : (struct Map){0};
    if (m) *m = (struct Map){0};
    pthread_mutex_unlock(&MAPS_LOCK);
    if (copy.host && copy.access != GL_READ_ONLY) memcpy(copy.host, P(copy.guest), copy.size);
    heap_free(copy.guest);
    ret_i32(c, glUnmapBuffer(target));
}

HOST_STDCALL(opengl32, glGetBufferPointerv, 12) {  // (target, pname, params): GL_BUFFER_MAP_POINTER is the shadow
    if (!GL_CTX || !ARG(2)) return;
    pthread_mutex_lock(&MAPS_LOCK);
    struct Map *m = find_map(ARG(0), 0);
    wr32(ARG(2), m ? m->guest : 0);
    pthread_mutex_unlock(&MAPS_LOCK);
}

HOST_STDCALL(opengl32, wglGetProcAddress, 4) {
    const char *name = ARG_STR(0);
    ret_i32(c, name && !strncmp(name, "gl", 2) ? gl_proc_address(name) : 0);
}
