#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "heap.h"
#include "opengl32.h"

/* Cont80 present-pass audit state: current guest viewport + default-FB
 * draw target, maintained by the hand-written glViewport/
 * glBindFramebuffer thunks below (read by the fb=0 draw trace). */
static GLint NF_CUR_VP[4] = {0, 0, 0, 0};
static GLuint NF_CUR_FB;  // GL_FRAMEBUFFER/DRAW_FRAMEBUFFER binding (0 = default)
static GLint NF_CUR_FB_W, NF_CUR_FB_H;
static void nf_fb_size_at_draw(void);  // cont83 fwd (defined with draw logging below)
static int nf_present_snap(void);  // cont86-letterbox fwd (defined with storage/pin block below)
static void nf_present_pin(void);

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
    nf_fb_size_at_draw();  // cont83: scene-pass FBO sizes at draw time
    GLsizei n = (GLsizei)ARG(4);
    const void *idx[256];
    if (n > 256) n = 256;  // not expected
    for (GLsizei i = 0; i < n; i++) idx[i] = gl_buf_ptr(GL_ELEMENT_ARRAY_BUFFER_BINDING, rd32(ARG(3) + 4 * i));
    if (base_vertex) glMultiDrawElementsBaseVertex(ARG(0), ARG_PTR(1), ARG(2), idx, n, ARG_PTR(5));
    else glMultiDrawElements(ARG(0), ARG_PTR(1), ARG(2), idx, n);
}
HOST_STDCALL(opengl32, glMultiDrawElements, 20) { if (GL_CTX) multi_draw(argp, 0); }
HOST_STDCALL(opengl32, glMultiDrawElementsBaseVertex, 24) { if (GL_CTX) multi_draw(argp, 1); }

/* Cont78 mouse-trace viewport record (NOITAFORGE_MOUSE_TRACE=1, same gate
 * as sdl2.c; default off, behavior unchanged when unset): hand-written
 * glViewport (GL_HAND in genGl.swift) replicating the generated thunk's
 * GL_CTX gate + Metal guard-stub semantics exactly, plus a change-only
 * [mouse-trace] line logging the guest's viewport args so the letterbox
 * analysis can see which layer computes the content Y offset. */
__attribute__((weak)) void *gl_host_fn(const char *name);  // libGL lookup, defined in glmetal.m; absent in GL-only binaries
static int nf_viewport_trace_on(void) {
    static int on = -1;
    if (on < 0) { const char *e = getenv("NOITAFORGE_MOUSE_TRACE"); on = e && *e && strcmp(e, "0"); }
    return on;
}
HOST_STDCALL(opengl32, glViewport, 16) {
    GLint vx = (GLint)ARG(0), vy = (GLint)ARG(1);
    GLsizei vw = (GLsizei)ARG(2), vh = (GLsizei)ARG(3);
    NF_CUR_VP[0] = vx; NF_CUR_VP[1] = vy; NF_CUR_VP[2] = vw; NF_CUR_VP[3] = vh;  // cont80 draw-time viewport record
    if (nf_viewport_trace_on()) {  // cont79: cumulative call count (per-frame repeats visible, changes still logged once)
        static GLint lx, ly; static GLsizei lw, lh; static int seen;
        static unsigned calls;
        calls++;
        if (!seen || vx != lx || vy != ly || vw != lw || vh != lh) {
            seen = 1; lx = vx; ly = vy; lw = vw; lh = vh;
            fprintf(stderr, "[mouse-trace] glViewport x=%d y=%d w=%d h=%d backend=%s calls=%u\n",
                    vx, vy, vw, vh, gl_backend_metal ? "metal" : "gl", calls);
        } else if (calls % 300 == 0) {
            fprintf(stderr, "[mouse-trace] glViewport calls=%u last=(%d,%d,%d,%d) backend=%s\n",
                    calls, vx, vy, vw, vh, gl_backend_metal ? "metal" : "gl");
        }
    }
    if (!GL_CTX) return;
    static int mok_glViewport = -1;
    static int logged_glViewport;
    int stub = 0;
    if (gl_backend_metal) {
        if (mok_glViewport < 0)
            mok_glViewport = gl_host_fn ? ((void *)&glViewport != gl_host_fn("glViewport")) : 1;
        if (!mok_glViewport) {
            stub = 1;
            if (!logged_glViewport) {
                logged_glViewport = 1;
                fprintf(stderr, "glmetal: %s not implemented in Metal mode (guard stub)\n", "glViewport");
            }
        }
    }
    if (!stub) glViewport(vx, vy, vw, vh);
}

/* Cont79 present-path audit (same trace gate): hand-written FBO bind/blit
 * replicating the generated thunks' GL_CTX + Metal guard-stub semantics,
 * plus bounded [mouse-trace] records — bind target changes and the first
 * 20 blit rects — so the final-present path (FBO -> default framebuffer)
 * is visible during menu runs without flooding the log. */
HOST_STDCALL(opengl32, glBindFramebuffer, 8) {
    GLenum target = (GLenum)ARG(0);
    GLuint fb = (GLuint)ARG(1);
    if (nf_viewport_trace_on()) {
        static GLenum lt; static GLuint lfb; static int seen;
        if (!seen || target != lt || fb != lfb) {
            seen = 1; lt = target; lfb = fb;
            fprintf(stderr, "[mouse-trace] glBindFramebuffer target=%#x fb=%u backend=%s\n",
                    target, fb, gl_backend_metal ? "metal" : "gl");
        }
    }
    if (!GL_CTX) return;
    static int mok_glBindFramebuffer = -1;
    static int logged_glBindFramebuffer;
    int stub = 0;
    if (gl_backend_metal) {
        if (mok_glBindFramebuffer < 0)
            mok_glBindFramebuffer = gl_host_fn ? ((void *)&glBindFramebuffer != gl_host_fn("glBindFramebuffer")) : 1;
        if (!mok_glBindFramebuffer) {
            stub = 1;
            if (!logged_glBindFramebuffer) {
                logged_glBindFramebuffer = 1;
                fprintf(stderr, "glmetal: %s not implemented in Metal mode (guard stub)\n", "glBindFramebuffer");
            }
        }
    }
    if (!stub) glBindFramebuffer(target, fb);
    /* Cont80: draw-target tracking + FBO size record (GL backend; the
     * Metal shim's fb ids are shim-managed, no host query there). */
    if (!stub && target != GL_READ_FRAMEBUFFER) {
        NF_CUR_FB = fb; NF_CUR_FB_W = NF_CUR_FB_H = 0;
        if (fb && GL_CTX && !gl_backend_metal && nf_viewport_trace_on()) {
            GLint qw = 0, qh = 0, tex = 0, otype = 0, prev = 0;
            glGetFramebufferAttachmentParameteriv(target, GL_COLOR_ATTACHMENT0, GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, &otype);
            glGetFramebufferAttachmentParameteriv(target, GL_COLOR_ATTACHMENT0, GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, &tex);
            if (tex && otype == GL_RENDERBUFFER) {  // cont80: renderbuffer attachment size
                glGetIntegerv(GL_RENDERBUFFER_BINDING, &prev);
                glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)tex);
                glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &qw);
                glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &qh);
                glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)prev);
            } else if (tex) {  // size via bound-texture level query (binding restored after)
                glGetIntegerv(GL_TEXTURE_BINDING_2D, &prev);
                glBindTexture(GL_TEXTURE_2D, (GLuint)tex);
                glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_WIDTH, &qw);
                glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_HEIGHT, &qh);
                glBindTexture(GL_TEXTURE_2D, (GLuint)prev);
            }
            NF_CUR_FB_W = qw; NF_CUR_FB_H = qh;
            fprintf(stderr, "[mouse-trace] glBindFramebuffer fb=%u size=%dx%d backend=gl\n", fb, qw, qh);
        }
    }
}
HOST_STDCALL(opengl32, glBlitFramebuffer, 40) {
    GLint sx0 = (GLint)ARG(0), sy0 = (GLint)ARG(1), sx1 = (GLint)ARG(2), sy1 = (GLint)ARG(3);
    GLint dx0 = (GLint)ARG(4), dy0 = (GLint)ARG(5), dx1 = (GLint)ARG(6), dy1 = (GLint)ARG(7);
    GLbitfield mask = (GLbitfield)ARG(8);
    GLenum filter = (GLenum)ARG(9);
    if (nf_viewport_trace_on()) {
        static unsigned blits;
        if (++blits <= 20)
            fprintf(stderr, "[mouse-trace] glBlitFramebuffer src=(%d,%d,%d,%d) dst=(%d,%d,%d,%d) mask=%#x filter=%#x backend=%s\n",
                    sx0, sy0, sx1, sy1, dx0, dy0, dx1, dy1, mask, filter, gl_backend_metal ? "metal" : "gl");
    }
    if (!GL_CTX) return;
    static int mok_glBlitFramebuffer = -1;
    static int logged_glBlitFramebuffer;
    int stub = 0;
    if (gl_backend_metal) {
        if (mok_glBlitFramebuffer < 0)
            mok_glBlitFramebuffer = gl_host_fn ? ((void *)&glBlitFramebuffer != gl_host_fn("glBlitFramebuffer")) : 1;
        if (!mok_glBlitFramebuffer) {
            stub = 1;
            if (!logged_glBlitFramebuffer) {
                logged_glBlitFramebuffer = 1;
                fprintf(stderr, "glmetal: %s not implemented in Metal mode (guard stub)\n", "glBlitFramebuffer");
            }
        }
    }
    if (!stub) glBlitFramebuffer(sx0, sy0, sx1, sy1, dx0, dy0, dx1, dy1, mask, filter);
}

/* Cont80 final-present discriminator: hand-written draw thunks (gen
 * GL_CTX + Metal guard semantics replicated; element pointers via
 * gl_buf_ptr like the generated thunks) logging DEFAULT-framebuffer
 * draws only — the guest's present pass — with the viewport active at
 * draw time and cheap vertex/index ranges. Bounded: first 30 fb=0
 * draws + every 300th, trace env only. */
/* Cont83: log each nonzero FBO's attachment size at first draw (bind-time
 * query reads 0 because the guest binds before attaching). */
static void nf_fb_size_at_draw(void) {
    if (!nf_viewport_trace_on() || NF_CUR_FB == 0 || gl_backend_metal) return;
    static GLuint seen[128];
    static int nseen;
    for (int i = 0; i < nseen; i++) if (seen[i] == NF_CUR_FB) return;
    if (nseen >= 128) return;
    seen[nseen++] = NF_CUR_FB;
    GLint tex = 0, otype = 0, qw = 0, qh = 0, prev = 0;
    glGetFramebufferAttachmentParameteriv(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, &otype);
    glGetFramebufferAttachmentParameteriv(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, &tex);
    if (tex && otype == GL_RENDERBUFFER) {
        glGetIntegerv(GL_RENDERBUFFER_BINDING, &prev);
        glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)tex);
        glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &qw);
        glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &qh);
        glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)prev);
    } else if (tex) {
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &prev);
        glBindTexture(GL_TEXTURE_2D, (GLuint)tex);
        glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_WIDTH, &qw);
        glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_HEIGHT, &qh);
        glBindTexture(GL_TEXTURE_2D, (GLuint)prev);
    }
    fprintf(stderr, "[mouse-trace] fb-draw fb=%u size=%dx%d type=%#x vp=(%d,%d,%d,%d) backend=gl\n",
            NF_CUR_FB, qw, qh, otype, NF_CUR_VP[0], NF_CUR_VP[1], NF_CUR_VP[2], NF_CUR_VP[3]);
}
static int nf_fb0_draw_log(void) {
    if (!nf_viewport_trace_on() || NF_CUR_FB != 0) return 0;
    static unsigned n;
    n++;
    return n <= 30 || n % 300 == 0;
}
static void nf_fb0_draw_note(const char *what, unsigned mode, long long a, long long b) {
    fprintf(stderr, "[mouse-trace] fb0-draw %s mode=%#x a=%lld b=%lld vp=(%d,%d,%d,%d) backend=%s\n",
            what, mode, a, b, NF_CUR_VP[0], NF_CUR_VP[1], NF_CUR_VP[2], NF_CUR_VP[3],
            gl_backend_metal ? "metal" : "gl");
    /* Cont83: present-pass sampled texture size (scene FBO dims), once. */
    static int tex_logged;
    if (!tex_logged && !gl_backend_metal && GL_CTX) {
        GLint tex = 0, qw = 0, qh = 0;
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &tex);
        if (tex) {
            glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_WIDTH, &qw);
            glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_HEIGHT, &qh);
            tex_logged = 1;
            fprintf(stderr, "[mouse-trace] fb0-present texture=%d size=%dx%d (scene FBO dims at first present draw)\n", tex, qw, qh);
        }
    }
}
/* Cont80: dump the first <=4 vertex positions of an fb=0 DrawArrays when
 * they live in host-readable client arrays (guest memory via the bridge;
 * VBO-resident positions are not host-readable and are reported as such).
 * GL backend only (Metal attrib pointers are shim-internal). */
static void nf_dump_quad_verts(GLint first, GLsizei count) {
    if (gl_backend_metal || !GL_CTX) return;
    { GLint vao = 0; glGetIntegerv(0x85B5 /*GL_VERTEX_ARRAY_BINDING*/, &vao);
      fprintf(stderr, "  vao=%d\n", vao); }  // cont83: bound VAO at draw call
    /* cont80: dump EVERY enabled generic attrib slot (guest position may
     * not be slot 0), values only for client-array (host-readable) slots. */
    for (int slot = 0; slot < 8; slot++) {
        GLint en = 0;
        glGetVertexAttribiv(slot, GL_VERTEX_ATTRIB_ARRAY_ENABLED, &en);
        if (!en) continue;
        void *p = NULL;
        glGetVertexAttribPointerv(slot, GL_VERTEX_ATTRIB_ARRAY_POINTER, &p);
        GLint sz = 0, typ = 0, stride = 0, vb = 0;
        glGetVertexAttribiv(slot, GL_VERTEX_ATTRIB_ARRAY_SIZE, &sz);
        glGetVertexAttribiv(slot, GL_VERTEX_ATTRIB_ARRAY_TYPE, &typ);
        glGetVertexAttribiv(slot, GL_VERTEX_ATTRIB_ARRAY_STRIDE, &stride);
        glGetVertexAttribiv(slot, GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING, &vb);
        const char *base = NULL;
        if (!vb && p && (uintptr_t)p >= (uintptr_t)MEM && (uintptr_t)p < (uintptr_t)MEM + (1ull << 32)) base = (const char *)p;
        fprintf(stderr, "  attrib%d size=%d type=%#x stride=%d buffer=%d values=%s\n", slot, sz, typ, stride, vb, base ? "readable" : "vbo-or-foreign");
        if (base && typ == GL_FLOAT && sz >= 2 && stride > 0 && stride <= 256) {
            int n = count < 4 ? (int)count : 4;
            for (int i = 0; i < n; i++) {
                const float *v = (const float *)(base + (size_t)(first + i) * (size_t)stride);
                fprintf(stderr, "    a%d v%d=(%.4f,%.4f,%.4f,%.4f)\n", slot, first + i,
                        v[0], sz > 1 ? v[1] : 0.0f, sz > 2 ? v[2] : 0.0f, sz > 3 ? v[3] : 0.0f);
            }
        }
    }
    /* Classic vertex array fallback (only when no generic attrib enabled). */
    {
        GLint any = 0;
        for (int slot = 0; slot < 8 && !any; slot++) {
            glGetVertexAttribiv(slot, GL_VERTEX_ATTRIB_ARRAY_ENABLED, &any);
        }
        if (any) return;
        void *p = NULL;
        glGetPointerv(GL_VERTEX_ARRAY_POINTER, &p);
        GLint vb = 0;
        glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &vb);
        const char *base = NULL;
        if (!vb && p && (uintptr_t)p >= (uintptr_t)MEM && (uintptr_t)p < (uintptr_t)MEM + (1ull << 32)) base = (const char *)p;
        fprintf(stderr, "  vertex-array (assumed vec2 float stride8) ptr=%p buffer=%d values=%s\n", p, vb, base ? "readable" : "vbo-or-foreign");
        if (!base) return;
        int n = count < 4 ? (int)count : 4;
        for (int i = 0; i < n; i++) {
            const float *v = (const float *)(base + (size_t)(first + i) * 8u);
            fprintf(stderr, "    v%d=(%.4f,%.4f)\n", first + i, v[0], v[1]);
        }
    }
}
static void nf_idx_range(GLenum type, const void *p, GLsizei count, unsigned *mn, unsigned *mx, int *ok) {
    *ok = 0; *mn = 0; *mx = 0;
    if (!p || count <= 0 || count > 65536) return;
    unsigned lo = 0xffffffffu, hi = 0;
    for (GLsizei i = 0; i < count; i++) {
        unsigned v;
        if (type == GL_UNSIGNED_BYTE) v = ((const uint8_t *)p)[i];
        else if (type == GL_UNSIGNED_SHORT) v = ((const uint16_t *)p)[i];
        else if (type == GL_UNSIGNED_INT) v = ((const uint32_t *)p)[i];
        else return;
        if (v < lo) lo = v;
        if (v > hi) hi = v;
    }
    *mn = lo; *mx = hi; *ok = 1;
}
HOST_STDCALL(opengl32, glDrawArrays, 12) {
    GLenum mode = (GLenum)ARG(0);
    GLint first = (GLint)ARG(1);
    GLsizei count = (GLsizei)ARG(2);
    if (!GL_CTX) return;
    static int mok_glDrawArrays = -1;
    static int logged_glDrawArrays;
    int stub = 0;
    if (gl_backend_metal) {
        if (mok_glDrawArrays < 0)
            mok_glDrawArrays = gl_host_fn ? ((void *)&glDrawArrays != gl_host_fn("glDrawArrays")) : 1;
        if (!mok_glDrawArrays) {
            stub = 1;
            if (!logged_glDrawArrays) {
                logged_glDrawArrays = 1;
                fprintf(stderr, "glmetal: %s not implemented in Metal mode (guard stub)\n", "glDrawArrays");
            }
        }
    }
    if (!stub) {
        nf_fb_size_at_draw();  // cont83
        int logged = nf_fb0_draw_log();
        if (logged) {  // cont83: dump BEFORE the draw (guest VAO still bound)
            nf_fb0_draw_note("glDrawArrays", mode, first, count);
            nf_dump_quad_verts(first, count);
        }
        glDrawArrays(mode, first, count);
        if (logged && nf_present_snap()) nf_present_pin();  // cont86: post-draw pin+band (log-only)
    }
}
HOST_STDCALL(opengl32, glDrawElements, 16) {
    GLenum mode = (GLenum)ARG(0);
    GLsizei count = (GLsizei)ARG(1);
    GLenum type = (GLenum)ARG(2);
    const void *idx = gl_buf_ptr(GL_ELEMENT_ARRAY_BUFFER_BINDING, ARG(3));
    if (!GL_CTX) return;
    static int mok_glDrawElements = -1;
    static int logged_glDrawElements;
    int stub = 0;
    if (gl_backend_metal) {
        if (mok_glDrawElements < 0)
            mok_glDrawElements = gl_host_fn ? ((void *)&glDrawElements != gl_host_fn("glDrawElements")) : 1;
        if (!mok_glDrawElements) {
            stub = 1;
            if (!logged_glDrawElements) {
                logged_glDrawElements = 1;
                fprintf(stderr, "glmetal: %s not implemented in Metal mode (guard stub)\n", "glDrawElements");
            }
        }
    }
    if (!stub) {
        nf_fb_size_at_draw();  // cont83
        glDrawElements(mode, count, type, idx);
        if (nf_fb0_draw_log()) {
            unsigned mn, mx; int ok;
            GLint eb = 0;
            glGetIntegerv(GL_ELEMENT_ARRAY_BUFFER_BINDING, &eb);
            if (eb) { ok = 0; mn = mx = 0; }  // VBO offset: not host-readable, no scan
            else nf_idx_range(type, idx, count, &mn, &mx, &ok);
            fprintf(stderr, "[mouse-trace] fb0-draw glDrawElements mode=%#x count=%d type=%#x idx=%s%u..%u vp=(%d,%d,%d,%d) backend=%s\n",
                    mode, count, type, ok ? "" : "(unreadable) ", mn, mx,
                    NF_CUR_VP[0], NF_CUR_VP[1], NF_CUR_VP[2], NF_CUR_VP[3], gl_backend_metal ? "metal" : "gl");
        }
        if (nf_present_snap()) nf_present_pin();  // cont86: post-draw pin+band (log-only)
    }
}
HOST_STDCALL(opengl32, glDrawElementsBaseVertex, 20) {
    GLenum mode = (GLenum)ARG(0);
    GLsizei count = (GLsizei)ARG(1);
    GLenum type = (GLenum)ARG(2);
    const void *idx = gl_buf_ptr(GL_ELEMENT_ARRAY_BUFFER_BINDING, ARG(3));
    GLint base = (GLint)ARG(4);
    if (!GL_CTX) return;
    static int mok_glDrawElementsBaseVertex = -1;
    static int logged_glDrawElementsBaseVertex;
    int stub = 0;
    if (gl_backend_metal) {
        if (mok_glDrawElementsBaseVertex < 0)
            mok_glDrawElementsBaseVertex = gl_host_fn ? ((void *)&glDrawElementsBaseVertex != gl_host_fn("glDrawElementsBaseVertex")) : 1;
        if (!mok_glDrawElementsBaseVertex) {
            stub = 1;
            if (!logged_glDrawElementsBaseVertex) {
                logged_glDrawElementsBaseVertex = 1;
                fprintf(stderr, "glmetal: %s not implemented in Metal mode (guard stub)\n", "glDrawElementsBaseVertex");
            }
        }
    }
    if (!stub) {
        nf_fb_size_at_draw();  // cont83
        glDrawElementsBaseVertex(mode, count, type, idx, base);
        if (nf_fb0_draw_log()) nf_fb0_draw_note("glDrawElementsBaseVertex", mode, count, base);
    }
}


/* Cont83 query/uniform records (gen semantics replicated for the
 * hand-written set): GL_VIEWPORT gets the guest reads, and uniform
 * values set while the default framebuffer is bound (present-pass
 * shader inputs). Trace-gated, bounded. */
static int nf_uniform_log_on(void) {  // cont83: fb=0-bound uniform sets only
    if (!nf_viewport_trace_on() || NF_CUR_FB != 0) return 0;
    static unsigned n;
    return ++n <= 300;
}
HOST_STDCALL(opengl32, glGetIntegerv, 8) {
    GLenum pname = (GLenum)ARG(0);
    void *params = ARG_PTR(1);
    if (!GL_CTX) return;
    static int mok_glGetIntegerv = -1;
    static int logged_glGetIntegerv;
    int stub = 0;
    if (gl_backend_metal) {
        if (mok_glGetIntegerv < 0)
            mok_glGetIntegerv = gl_host_fn ? ((void *)&glGetIntegerv != gl_host_fn("glGetIntegerv")) : 1;
        if (!mok_glGetIntegerv) {
            stub = 1;
            if (!logged_glGetIntegerv) {
                logged_glGetIntegerv = 1;
                fprintf(stderr, "glmetal: %s not implemented in Metal mode (guard stub)\n", "glGetIntegerv");
            }
        }
    }
    if (!stub) {
        glGetIntegerv(pname, (GLint *)params);
        if (pname == GL_VIEWPORT && nf_viewport_trace_on() && ARG(1)) {
            static GLint last[4]; static int seen;
            GLint v0 = (GLint)rd32(ARG(1)), v1 = (GLint)rd32(ARG(1) + 4), v2 = (GLint)rd32(ARG(1) + 8), v3 = (GLint)rd32(ARG(1) + 12);
            if (!seen || v0 != last[0] || v1 != last[1] || v2 != last[2] || v3 != last[3]) {
                seen = 1; last[0]=v0; last[1]=v1; last[2]=v2; last[3]=v3;
                fprintf(stderr, "[mouse-trace] glGetIntegerv(GL_VIEWPORT) -> (%d,%d,%d,%d) fb=%u backend=%s\n",
                        v0, v1, v2, v3, NF_CUR_FB, gl_backend_metal ? "metal" : "gl");
            }
        }
    }
}
#define NF_UNIFORM_GUARD(name) \
    if (!GL_CTX) return; \
    static int mok_##name = -1; \
    static int logged_##name; \
    int stub = 0; \
    if (gl_backend_metal) { \
        if (mok_##name < 0) \
            mok_##name = gl_host_fn ? ((void *)&name != gl_host_fn(#name)) : 1; \
        if (!mok_##name) { \
            stub = 1; \
            if (!logged_##name) { logged_##name = 1; fprintf(stderr, "glmetal: %s not implemented in Metal mode (guard stub)\n", #name); } \
        } \
    }
HOST_STDCALL(opengl32, glUniform1f, 8) {
    GLint loc = (GLint)ARG(0); GLfloat x = ARG_F32(1);
    NF_UNIFORM_GUARD(glUniform1f)
    if (!stub) { glUniform1f(loc, x); if (nf_uniform_log_on()) fprintf(stderr, "[mouse-trace] fb0-uniform glUniform1f loc=%d v=%.6g vp=(%d,%d,%d,%d)\n", loc, x, NF_CUR_VP[0], NF_CUR_VP[1], NF_CUR_VP[2], NF_CUR_VP[3]); }
}
HOST_STDCALL(opengl32, glUniform2f, 12) {
    GLint loc = (GLint)ARG(0); GLfloat x = ARG_F32(1), y = ARG_F32(2);
    NF_UNIFORM_GUARD(glUniform2f)
    if (!stub) { glUniform2f(loc, x, y); if (nf_uniform_log_on()) fprintf(stderr, "[mouse-trace] fb0-uniform glUniform2f loc=%d v=(%.6g,%.6g) vp=(%d,%d,%d,%d)\n", loc, x, y, NF_CUR_VP[0], NF_CUR_VP[1], NF_CUR_VP[2], NF_CUR_VP[3]); }
}
HOST_STDCALL(opengl32, glUniform3f, 16) {
    GLint loc = (GLint)ARG(0); GLfloat x = ARG_F32(1), y = ARG_F32(2), z = ARG_F32(3);
    NF_UNIFORM_GUARD(glUniform3f)
    if (!stub) { glUniform3f(loc, x, y, z); if (nf_uniform_log_on()) fprintf(stderr, "[mouse-trace] fb0-uniform glUniform3f loc=%d v=(%.6g,%.6g,%.6g) vp=(%d,%d,%d,%d)\n", loc, x, y, z, NF_CUR_VP[0], NF_CUR_VP[1], NF_CUR_VP[2], NF_CUR_VP[3]); }
}
HOST_STDCALL(opengl32, glUniform4f, 20) {
    GLint loc = (GLint)ARG(0); GLfloat x = ARG_F32(1), y = ARG_F32(2), z = ARG_F32(3), w = ARG_F32(4);
    NF_UNIFORM_GUARD(glUniform4f)
    if (!stub) { glUniform4f(loc, x, y, z, w); if (nf_uniform_log_on()) fprintf(stderr, "[mouse-trace] fb0-uniform glUniform4f loc=%d v=(%.6g,%.6g,%.6g,%.6g) vp=(%d,%d,%d,%d)\n", loc, x, y, z, w, NF_CUR_VP[0], NF_CUR_VP[1], NF_CUR_VP[2], NF_CUR_VP[3]); }
}
HOST_STDCALL(opengl32, glUniform1i, 8) {
    GLint loc = (GLint)ARG(0); GLint x = (GLint)ARG(1);
    NF_UNIFORM_GUARD(glUniform1i)
    if (!stub) { glUniform1i(loc, x); if (nf_uniform_log_on()) fprintf(stderr, "[mouse-trace] fb0-uniform glUniform1i loc=%d v=%d vp=(%d,%d,%d,%d)\n", loc, x, NF_CUR_VP[0], NF_CUR_VP[1], NF_CUR_VP[2], NF_CUR_VP[3]); }
}
HOST_STDCALL(opengl32, glUniform2i, 12) {
    GLint loc = (GLint)ARG(0); GLint x = (GLint)ARG(1), y = (GLint)ARG(2);
    NF_UNIFORM_GUARD(glUniform2i)
    if (!stub) { glUniform2i(loc, x, y); if (nf_uniform_log_on()) fprintf(stderr, "[mouse-trace] fb0-uniform glUniform2i loc=%d v=(%d,%d) vp=(%d,%d,%d,%d)\n", loc, x, y, NF_CUR_VP[0], NF_CUR_VP[1], NF_CUR_VP[2], NF_CUR_VP[3]); }
}
HOST_STDCALL(opengl32, glUniform4i, 20) {
    GLint loc = (GLint)ARG(0); GLint x = (GLint)ARG(1), y = (GLint)ARG(2), z = (GLint)ARG(3), w = (GLint)ARG(4);
    NF_UNIFORM_GUARD(glUniform4i)
    if (!stub) { glUniform4i(loc, x, y, z, w); if (nf_uniform_log_on()) fprintf(stderr, "[mouse-trace] fb0-uniform glUniform4i loc=%d v=(%d,%d,%d,%d) vp=(%d,%d,%d,%d)\n", loc, x, y, z, w, NF_CUR_VP[0], NF_CUR_VP[1], NF_CUR_VP[2], NF_CUR_VP[3]); }
}
HOST_STDCALL(opengl32, glUniform1fv, 12) {
    GLint loc = (GLint)ARG(0); GLsizei count = (GLsizei)ARG(1); const GLfloat *v = ARG_PTR(2);
    NF_UNIFORM_GUARD(glUniform1fv)
    if (!stub) { glUniform1fv(loc, count, v); if (nf_uniform_log_on() && v) fprintf(stderr, "[mouse-trace] fb0-uniform glUniform1fv loc=%d count=%d v0=%.6g vp=(%d,%d,%d,%d)\n", loc, count, (double)v[0], NF_CUR_VP[0], NF_CUR_VP[1], NF_CUR_VP[2], NF_CUR_VP[3]); }
}
HOST_STDCALL(opengl32, glUniform2fv, 12) {
    GLint loc = (GLint)ARG(0); GLsizei count = (GLsizei)ARG(1); const GLfloat *v = ARG_PTR(2);
    NF_UNIFORM_GUARD(glUniform2fv)
    if (!stub) { glUniform2fv(loc, count, v); if (nf_uniform_log_on() && v) fprintf(stderr, "[mouse-trace] fb0-uniform glUniform2fv loc=%d count=%d v0=(%.6g,%.6g) vp=(%d,%d,%d,%d)\n", loc, count, (double)v[0], (double)v[1], NF_CUR_VP[0], NF_CUR_VP[1], NF_CUR_VP[2], NF_CUR_VP[3]); }
}
HOST_STDCALL(opengl32, glUniform3fv, 12) {
    GLint loc = (GLint)ARG(0); GLsizei count = (GLsizei)ARG(1); const GLfloat *v = ARG_PTR(2);
    NF_UNIFORM_GUARD(glUniform3fv)
    if (!stub) { glUniform3fv(loc, count, v); if (nf_uniform_log_on() && v) fprintf(stderr, "[mouse-trace] fb0-uniform glUniform3fv loc=%d count=%d v0=(%.6g,%.6g,%.6g) vp=(%d,%d,%d,%d)\n", loc, count, (double)v[0], (double)v[1], (double)v[2], NF_CUR_VP[0], NF_CUR_VP[1], NF_CUR_VP[2], NF_CUR_VP[3]); }
}
HOST_STDCALL(opengl32, glUniform4fv, 12) {
    GLint loc = (GLint)ARG(0); GLsizei count = (GLsizei)ARG(1); const GLfloat *v = ARG_PTR(2);
    NF_UNIFORM_GUARD(glUniform4fv)
    if (!stub) { glUniform4fv(loc, count, v); if (nf_uniform_log_on() && v) fprintf(stderr, "[mouse-trace] fb0-uniform glUniform4fv loc=%d count=%d v0=(%.6g,%.6g,%.6g,%.6g) vp=(%d,%d,%d,%d)\n", loc, count, (double)v[0], (double)v[1], (double)v[2], (double)v[3], NF_CUR_VP[0], NF_CUR_VP[1], NF_CUR_VP[2], NF_CUR_VP[3]); }
}
#undef NF_UNIFORM_GUARD


/* Cont86 letterbox instrumentation (design §3 items 1-3,6; all behind
 * nf_viewport_trace_on, log-only, zero behavior change when off):
 * storage-time FBO/texture sizes, present-pin snapshots (program,
 * matrices, VBO first floats), and the bridge-side content-band
 * readback. Hand-written thunks below replicate gen semantics. */
#define NF_GUARD(name) \
    if (!GL_CTX) return; \
    static int mok_##name = -1; \
    static int logged_##name; \
    int stub2 = 0; \
    if (gl_backend_metal) { \
        if (mok_##name < 0) \
            mok_##name = gl_host_fn ? ((void *)&name != gl_host_fn(#name)) : 1; \
        if (!mok_##name) { \
            stub2 = 1; \
            if (!logged_##name) { logged_##name = 1; fprintf(stderr, "glmetal: %s not implemented in Metal mode (guard stub)\n", #name); } \
        } \
    }
static int nf_storage_slot(void) {  // bounded storage log (first 256 storage calls)
    if (!nf_viewport_trace_on()) return 0;
    static unsigned n;
    return ++n <= 256;
}
HOST_STDCALL(opengl32, glTexImage2D, 36) {
    GLenum target = (GLenum)ARG(0); GLint level = (GLint)ARG(1); GLint internal = (GLint)ARG(2);
    GLsizei w = (GLsizei)ARG(3), h = (GLsizei)ARG(4); GLint border = (GLint)ARG(5);
    GLenum format = (GLenum)ARG(6), type = (GLenum)ARG(7);
    const void *pixels = gl_buf_ptr(GL_PIXEL_UNPACK_BUFFER_BINDING, ARG(8));
    NF_GUARD(glTexImage2D)
    if (!stub2) {
        glTexImage2D(target, level, internal, w, h, border, format, type, pixels);
        if (nf_storage_slot()) {
            GLint tex = 0;
            if (target == GL_TEXTURE_2D) glGetIntegerv(GL_TEXTURE_BINDING_2D, &tex);
            fprintf(stderr, "[mouse-trace] tex-storage target=%#x level=%d tex=%d %dx%d internal=%#x backend=%s\n",
                    target, level, tex, w, h, internal, gl_backend_metal ? "metal" : "gl");
        }
    }
}
HOST_STDCALL(opengl32, glRenderbufferStorage, 16) {
    GLenum target = (GLenum)ARG(0); GLenum internal = (GLenum)ARG(1);
    GLsizei w = (GLsizei)ARG(2), h = (GLsizei)ARG(3);
    NF_GUARD(glRenderbufferStorage)
    if (!stub2) {
        glRenderbufferStorage(target, internal, w, h);
        if (nf_storage_slot()) {
            GLint rb = 0; glGetIntegerv(GL_RENDERBUFFER_BINDING, &rb);
            fprintf(stderr, "[mouse-trace] rb-storage rb=%d %dx%d internal=%#x backend=%s\n", rb, w, h, internal, gl_backend_metal ? "metal" : "gl");
        }
    }
}
HOST_STDCALL(opengl32, glRenderbufferStorageMultisample, 20) {
    GLenum target = (GLenum)ARG(0); GLsizei samples = (GLsizei)ARG(1); GLenum internal = (GLenum)ARG(2);
    GLsizei w = (GLsizei)ARG(3), h = (GLsizei)ARG(4);
    NF_GUARD(glRenderbufferStorageMultisample)
    if (!stub2) {
        glRenderbufferStorageMultisample(target, samples, internal, w, h);
        if (nf_storage_slot()) {
            GLint rb = 0; glGetIntegerv(GL_RENDERBUFFER_BINDING, &rb);
            fprintf(stderr, "[mouse-trace] rb-storage-ms rb=%d samples=%d %dx%d internal=%#x backend=%s\n", rb, samples, w, h, internal, gl_backend_metal ? "metal" : "gl");
        }
    }
}
HOST_STDCALL(opengl32, glFramebufferTexture2D, 20) {
    GLenum target = (GLenum)ARG(0), attachment = (GLenum)ARG(1), textarget = (GLenum)ARG(2);
    GLuint texture = (GLuint)ARG(3); GLint level = (GLint)ARG(4);
    NF_GUARD(glFramebufferTexture2D)
    if (!stub2) {
        glFramebufferTexture2D(target, attachment, textarget, texture, level);
        if (nf_storage_slot()) {
            GLint fb = 0, qw = 0, qh = 0;
            glGetIntegerv(GL_FRAMEBUFFER_BINDING, &fb);
            if (texture && textarget == GL_TEXTURE_2D && !gl_backend_metal) {
                GLint prev = 0;
                glGetIntegerv(GL_TEXTURE_BINDING_2D, &prev);
                glBindTexture(GL_TEXTURE_2D, texture);
                glGetTexLevelParameteriv(GL_TEXTURE_2D, level, GL_TEXTURE_WIDTH, &qw);
                glGetTexLevelParameteriv(GL_TEXTURE_2D, level, GL_TEXTURE_HEIGHT, &qh);
                glBindTexture(GL_TEXTURE_2D, (GLuint)prev);
            }
            fprintf(stderr, "[mouse-trace] fb-attach-tex fb=%d attachment=%#x tex=%d level=%d size=%dx%d backend=%s\n",
                    fb, attachment, texture, level, qw, qh, gl_backend_metal ? "metal" : "gl");
        }
    }
}
HOST_STDCALL(opengl32, glFramebufferRenderbuffer, 16) {
    GLenum target = (GLenum)ARG(0), attachment = (GLenum)ARG(1), rendertarget = (GLenum)ARG(2);
    GLuint renderbuffer = (GLuint)ARG(3);
    NF_GUARD(glFramebufferRenderbuffer)
    if (!stub2) {
        glFramebufferRenderbuffer(target, attachment, rendertarget, renderbuffer);
        if (nf_storage_slot()) {
            GLint fb = 0, qw = 0, qh = 0;
            glGetIntegerv(GL_FRAMEBUFFER_BINDING, &fb);
            if (renderbuffer && !gl_backend_metal) {
                GLint prev = 0;
                glGetIntegerv(GL_RENDERBUFFER_BINDING, &prev);
                glBindRenderbuffer(GL_RENDERBUFFER, renderbuffer);
                glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &qw);
                glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &qh);
                glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)prev);
            }
            fprintf(stderr, "[mouse-trace] fb-attach-rb fb=%d attachment=%#x rb=%d size=%dx%d backend=%s\n",
                    fb, attachment, renderbuffer, qw, qh, gl_backend_metal ? "metal" : "gl");
        }
    }
}
HOST_STDCALL(opengl32, glGetFloatv, 8) {
    GLenum pname = (GLenum)ARG(0);
    void *params = ARG_PTR(1);
    NF_GUARD(glGetFloatv)
    if (!stub2) {
        glGetFloatv(pname, (GLfloat *)params);
        if (nf_viewport_trace_on() && ARG(1) &&
            (pname == GL_PROJECTION_MATRIX || pname == GL_MODELVIEW_MATRIX)) {
            static GLfloat lastP[16], lastM[16]; static int seen;
            const GLfloat *v = (const GLfloat *)params;
            int same = seen;
            if (same) for (int i = 0; i < 16; i++) if (v[i] != (pname == GL_PROJECTION_MATRIX ? lastP[i] : lastM[i])) same = 0;
            if (!same) {
                seen = 1;
                if (pname == GL_PROJECTION_MATRIX) memcpy(lastP, v, sizeof lastP); else memcpy(lastM, v, sizeof lastM);
                fprintf(stderr, "[mouse-trace] glGetFloatv(%s) [0]=%.4g [5]=%.4g [12]=%.4g [13]=%.4g [14]=%.4g fb=%u backend=%s\n",
                        pname == GL_PROJECTION_MATRIX ? "PROJECTION" : "MODELVIEW", v[0], v[5], v[12], v[13], v[14],
                        NF_CUR_FB, gl_backend_metal ? "metal" : "gl");
            }
        }
    }
}
HOST_STDCALL(opengl32, glUniformMatrix4fv, 16) {
    GLint loc = (GLint)ARG(0); GLsizei count = (GLsizei)ARG(1); GLboolean transpose = (GLboolean)ARG(2);
    const GLfloat *value = ARG_PTR(3);
    NF_GUARD(glUniformMatrix4fv)
    if (!stub2) {
        glUniformMatrix4fv(loc, count, transpose, value);
        if (nf_uniform_log_on() && value && count > 0)
            fprintf(stderr, "[mouse-trace] fb0-uniform glUniformMatrix4fv loc=%d count=%d tr=%d m00=%.4g m05=%.4g tx=%.4g ty=%.4g tz=%.4g vp=(%d,%d,%d,%d)\n",
                    loc, count, transpose, value[0], value[5], value[12], value[13], value[14],
                    NF_CUR_VP[0], NF_CUR_VP[1], NF_CUR_VP[2], NF_CUR_VP[3]);
    }
}
#undef NF_GUARD

/* Cont86 present-pin snapshot + content-band readback (design §3 items 2-3):
 * at bounded cadence (first 3 fb=0 sends + every 300th), log program,
 * guest matrices, bound-VBO first floats, and the default-FB center-column
 * content band. Log-only; GL backend readback (Metal bands come from the
 * screencap cells in the design matrix). */
static int nf_present_snap(void) {
    static unsigned n;
    n++;
    return n <= 3 || n % 300 == 0;
}
static void nf_present_pin(void) {
    if (gl_backend_metal) {
        static int once;
        if (!once) { once = 1; fprintf(stderr, "[mouse-trace] band-skip metal present-pin (screencap/matrix cells cover Metal)\n"); }
        return;
    }
    GLint prog = 0;
    glGetIntegerv(GL_CURRENT_PROGRAM, &prog);
    GLfloat proj[16] = {0}, mv[16] = {0};
    glGetFloatv(GL_PROJECTION_MATRIX, proj);
    glGetFloatv(GL_MODELVIEW_MATRIX, mv);
    fprintf(stderr, "[mouse-trace] present-pin prog=%d proj00=%.4g proj05=%.4g proj12=%.4g proj13=%.4g proj14=%.4g mv12=%.4g mv13=%.4g mv14=%.4g vp=(%d,%d,%d,%d)\n",
            prog, proj[0], proj[5], proj[12], proj[13], proj[14], mv[12], mv[13], mv[14],
            NF_CUR_VP[0], NF_CUR_VP[1], NF_CUR_VP[2], NF_CUR_VP[3]);
    GLint ab = 0;
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &ab);
    if (ab) {
        void *p = glMapBuffer(GL_ARRAY_BUFFER, GL_READ_ONLY);
        if (p) {
            const float *f = p;
            fprintf(stderr, "  vbo-first-floats: %.4g %.4g %.4g %.4g | %.4g %.4g %.4g %.4g | %.4g %.4g %.4g %.4g | %.4g %.4g %.4g %.4g\n",
                    f[0], f[1], f[2], f[3], f[4], f[5], f[6], f[7], f[8], f[9], f[10], f[11], f[12], f[13], f[14], f[15]);
            glUnmapBuffer(GL_ARRAY_BUFFER);
        }
    }
    // Content-band readback: center column of the default framebuffer.
    GLint H = NF_CUR_VP[1] + NF_CUR_VP[3];
    GLint cx = NF_CUR_VP[0] + NF_CUR_VP[2] / 2;
    if (H <= 0 || H > 8192 || NF_CUR_VP[2] <= 0) return;
    static GLfloat clearv[4];
    static int clearInit;
    if (!clearInit) { clearInit = 1; glGetFloatv(GL_COLOR_CLEAR_VALUE, clearv); }
    unsigned char *buf = (unsigned char *)malloc((size_t)H * 4);
    if (!buf) return;
    glReadPixels(cx, 0, 1, (GLsizei)H, GL_RGBA, GL_UNSIGNED_BYTE, buf);
    int cr = (int)(clearv[0] * 255.0f + 0.5f), cg = (int)(clearv[1] * 255.0f + 0.5f), cb = (int)(clearv[2] * 255.0f + 0.5f);
    int first = -1, last = -1;
    for (GLint y = 0; y < H; y++) {
        unsigned char *px = buf + (size_t)y * 4;
        if (abs((int)px[0] - cr) > 2 || abs((int)px[1] - cg) > 2 || abs((int)px[2] - cb) > 2) {
            if (first < 0) first = y;
            last = y;
        }
    }
    free(buf);
    fprintf(stderr, "[mouse-trace] band-present firstRowGL=%d lastRowGL=%d extentH=%d clear=(%d,%d,%d) vp=(%d,%d,%d,%d) backend=gl\n",
            first, last, (int)H, cr, cg, cb, NF_CUR_VP[0], NF_CUR_VP[1], NF_CUR_VP[2], NF_CUR_VP[3]);
}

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
