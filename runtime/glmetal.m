// Metal backend for the GL subset Noita actually calls (docs/GL-SURFACE.md). Selected with
// NOITAFORGE_GL=metal; anything else keeps the host-GL path. The generated opengl32 thunks call
// these symbols by name; in GL mode each forwards to the framework symbol bound at load, so both
// paths share one dispatch. One context, one rendering thread, as on the GL path.
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>

#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "glmetal.h"
#include "glmetal_viewport.h"  // cont80: nf_metal_viewport rect math (unit-tested)
#include "gltrans.h"
#include "opengl32.h"

// ---- framework forwarding (GL mode) ----------------------------------------
// Flint ship-safety decoupling: the default GL path (NOITAFORGE_GL unset or =gl) must never run
// load-time Metal/framework binding nor exit(2). The constructor binds eagerly only under
// NOITAFORGE_GL=metal; GL-mode forwarding resolves the framework lazily on first use (glw_bind)
// and degrades to log-once dropped calls if the framework or a name is unavailable. Metal init
// failure still resets to GL in main.c; the lazy path keeps forwarding alive after that reset.
static void *GGL;
static int GGL_STATE;  // 0 unbound, 1 bound, 2 unavailable
static void glw_bind(void);
#define GLSYM(ret, name, args) static ret (*p_##name) args;
#define GLSYMV(ret, name, args) static ret (*p_##name) args;
// Void/value forwarders: lazy-bind then forward; a name the framework lacks degrades to a capped
// log + no-op instead of a null-pointer call (host GL path must never crash at startup).
static void glw_miss(const char *name) {
    static int n;
    if (n++ < 8)
        fprintf(stderr, "glmetal: %s unavailable on host GL path; call dropped\n", name);
}
#define GLFv(name, fn, call)                                                                            \
    do {                                                                                                \
        glw_bind();                                                                                     \
        if (fn)                                                                                         \
            fn call;                                                                                    \
        else                                                                                            \
            glw_miss(#name);                                                                            \
    } while (0)
#define GLFx(name, fn, call, nil) (glw_bind(), (fn) ? fn call : (glw_miss(#name), nil))
#define GLSYMX(ret, name, args) static ret (*p_##name) args;
#define GLBIND(name)                                                                                   \
    if (!p_##name) {                                                                                   \
        *(void **)&p_##name = dlsym(GGL, #name);                                                       \
    }

GLSYMV(void, glClear, (GLbitfield))
GLSYMV(void, glClearColor, (GLfloat, GLfloat, GLfloat, GLfloat))
GLSYMV(void, glEnable, (GLenum))
GLSYMV(void, glDisable, (GLenum))
GLSYMV(void, glBindTexture, (GLenum, GLuint))
GLSYMV(void, glTexParameteri, (GLenum, GLenum, GLint))
GLSYMV(void, glTexImage2D, (GLenum, GLint, GLint, GLsizei, GLsizei, GLint, GLenum, GLenum, const void *))
GLSYMV(void, glTexSubImage2D, (GLenum, GLint, GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, const void *))
GLSYMV(void, glGenTextures, (GLsizei, GLuint *))
GLSYMV(void, glDeleteTextures, (GLsizei, const GLuint *))
GLSYMV(void, glActiveTexture, (GLenum))
GLSYMV(void, glClientActiveTexture, (GLenum))
GLSYMV(void, glEnableClientState, (GLenum))
GLSYMV(void, glDisableClientState, (GLenum))
GLSYMV(void, glVertexPointer, (GLint, GLenum, GLsizei, const void *))
GLSYMV(void, glColorPointer, (GLint, GLenum, GLsizei, const void *))
GLSYMV(void, glTexCoordPointer, (GLint, GLenum, GLsizei, const void *))
GLSYMV(void, glBlendFunc, (GLenum, GLenum))
GLSYMV(void, glBlendFuncSeparate, (GLenum, GLenum, GLenum, GLenum))
GLSYMV(void, glDrawArrays, (GLenum, GLint, GLsizei))
GLSYMV(void, glUseProgram, (GLuint))
GLSYMX(GLuint, glCreateShader, (GLenum))
GLSYMV(void, glShaderSource, (GLuint, GLsizei, const GLchar *const *, const GLint *))
GLSYMV(void, glCompileShader, (GLuint))
GLSYMV(void, glGetShaderiv, (GLuint, GLenum, GLint *))
GLSYMV(void, glDeleteShader, (GLuint))
GLSYMV(void, glAttachShader, (GLuint, GLuint))
GLSYMX(GLuint, glCreateProgram, (void))
GLSYMV(void, glLinkProgram, (GLuint))
GLSYMV(void, glGetProgramiv, (GLuint, GLenum, GLint *))
GLSYMV(void, glDeleteProgram, (GLuint))
GLSYMX(GLint, glGetUniformLocation, (GLuint, const GLchar *))
GLSYMV(void, glUniform1i, (GLint, GLint))
GLSYMV(void, glUniform1f, (GLint, GLfloat))
GLSYMV(void, glUniform2f, (GLint, GLfloat, GLfloat))
GLSYMV(void, glUniform4f, (GLint, GLfloat, GLfloat, GLfloat, GLfloat))
GLSYMV(void, glUniform4fv, (GLint, GLsizei, const GLfloat *))
GLSYMV(void, glBindFramebuffer, (GLenum, GLuint))
GLSYMV(void, glGenFramebuffers, (GLsizei, GLuint *))
GLSYMX(GLenum, glCheckFramebufferStatus, (GLenum))
GLSYMV(void, glFramebufferTexture2D, (GLenum, GLenum, GLenum, GLuint, GLint))
GLSYMV(void, glBindBuffer, (GLenum, GLuint))
GLSYMV(void, glGenBuffers, (GLsizei, GLuint *))
GLSYMV(void, glBufferData, (GLenum, GLintptr, const void *, GLenum))
GLSYMX(void *, glMapBuffer, (GLenum, GLenum))
GLSYMX(GLboolean, glUnmapBuffer, (GLenum))
GLSYMV(void, glGetBufferPointerv, (GLenum, GLenum, void **))
GLSYMV(void, glMultiDrawElements, (GLenum, const GLsizei *, GLenum, const void *const *, GLsizei))
GLSYMV(void, glMultiDrawElementsBaseVertex, (GLenum, const GLsizei *, GLenum, const void *const *, GLsizei,
                                            const GLint *))
GLSYMV(void, glViewport, (GLint, GLint, GLsizei, GLsizei))
GLSYMV(void, glPushAttrib, (GLbitfield))
GLSYMV(void, glPopAttrib, (void))
GLSYMV(void, glMatrixMode, (GLenum))
GLSYMV(void, glLoadIdentity, (void))
GLSYMV(void, glOrtho, (GLdouble, GLdouble, GLdouble, GLdouble, GLdouble, GLdouble))
GLSYMV(void, glScalef, (GLfloat, GLfloat, GLfloat))
GLSYMX(const GLubyte *, glGetString, (GLenum))
GLSYMX(GLsync, glFenceSync, (GLenum, GLbitfield))
GLSYMX(GLenum, glClientWaitSync, (GLsync, GLbitfield, GLuint64))
GLSYMX(GLboolean, glIsSync, (GLsync))
GLSYMV(void, glDeleteSync, (GLsync))
GLSYMV(void, glGetIntegerv, (GLenum, GLint *))
GLSYMV(void, glGetBufferParameteriv, (GLenum, GLenum, GLint *))
GLSYMV(void, glScissor, (GLint, GLint, GLsizei, GLsizei))
GLSYMV(void, glGetBooleanv, (GLenum, GLboolean *))
GLSYMV(void, glGetFloatv, (GLenum, GLfloat *))
GLSYMV(void, glGetDoublev, (GLenum, GLdouble *))
GLSYMX(GLboolean, glIsEnabled, (GLenum))
GLSYMX(GLboolean, glIsTexture, (GLuint))
GLSYMX(GLboolean, glIsBuffer, (GLuint))
GLSYMX(GLboolean, glIsFramebuffer, (GLuint))
GLSYMX(GLboolean, glIsProgram, (GLuint))
GLSYMX(GLboolean, glIsShader, (GLuint))
GLSYMX(GLenum, glGetError, (void))
GLSYMV(void, glGetPointerv, (GLenum, void **))
GLSYMV(void, glPixelStorei, (GLenum, GLint))
GLSYMV(void, glPixelStoref, (GLenum, GLfloat))
GLSYMV(void, glColorMask, (GLboolean, GLboolean, GLboolean, GLboolean))
GLSYMV(void, glDepthFunc, (GLenum))
GLSYMV(void, glDepthMask, (GLboolean))
GLSYMV(void, glDepthRange, (GLclampd, GLclampd))
GLSYMV(void, glClearDepth, (GLclampd))
GLSYMV(void, glClearStencil, (GLint))
GLSYMV(void, glStencilFunc, (GLenum, GLint, GLuint))
GLSYMV(void, glStencilMask, (GLuint))
GLSYMV(void, glStencilOp, (GLenum, GLenum, GLenum))
GLSYMV(void, glAlphaFunc, (GLenum, GLclampf))
GLSYMV(void, glFrontFace, (GLenum))
GLSYMV(void, glCullFace, (GLenum))
GLSYMV(void, glPolygonMode, (GLenum, GLenum))
GLSYMV(void, glLineWidth, (GLfloat))
GLSYMV(void, glPointSize, (GLfloat))
GLSYMV(void, glHint, (GLenum, GLenum))
GLSYMV(void, glLogicOp, (GLenum))
GLSYMV(void, glShadeModel, (GLenum))
GLSYMV(void, glDrawBuffer, (GLenum))
GLSYMV(void, glReadBuffer, (GLenum))
GLSYMV(void, glFinish, (void))
GLSYMV(void, glFlush, (void))
GLSYMV(void, glReadPixels, (GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, void *))
GLSYMV(void, glGetTexParameteriv, (GLenum, GLenum, GLint *))
GLSYMV(void, glGetTexParameterfv, (GLenum, GLenum, GLfloat *))
GLSYMV(void, glGetTexLevelParameteriv, (GLenum, GLint, GLenum, GLint *))
GLSYMV(void, glGetTexLevelParameterfv, (GLenum, GLint, GLenum, GLfloat *))
GLSYMV(void, glGetBufferSubData, (GLenum, GLintptr, GLsizeiptr, void *))
GLSYMV(void, glDrawElements, (GLenum, GLsizei, GLenum, const void *))
GLSYMV(void, glDeleteBuffers, (GLsizei, const GLuint *))
GLSYMV(void, glDeleteFramebuffers, (GLsizei, const GLuint *))
GLSYMV(void, glDeleteRenderbuffers, (GLsizei, const GLuint *))
GLSYMV(void, glGenRenderbuffers, (GLsizei, GLuint *))
GLSYMV(void, glBindRenderbuffer, (GLenum, GLuint))
GLSYMV(void, glRenderbufferStorage, (GLenum, GLenum, GLsizei, GLsizei))
GLSYMX(GLboolean, glIsRenderbuffer, (GLuint))
GLSYMV(void, glGetRenderbufferParameteriv, (GLenum, GLenum, GLint *))
GLSYMV(void, glFramebufferRenderbuffer, (GLenum, GLenum, GLenum, GLuint))
GLSYMV(void, glGenerateMipmap, (GLenum))
GLSYMV(void, glDeleteQueries, (GLsizei, const GLuint *))
GLSYMV(void, glGenQueries, (GLsizei, GLuint *))
GLSYMV(void, glBindAttribLocation, (GLuint, GLuint, const GLchar *))
GLSYMX(GLuint, glGenLists, (GLsizei))
GLSYMV(void, glDeleteLists, (GLuint, GLsizei))
GLSYMV(void, glBlendEquation, (GLenum))
GLSYMV(void, glBlendEquationSeparate, (GLenum, GLenum))
GLSYMV(void, glBlendColor, (GLclampf, GLclampf, GLclampf, GLclampf))
GLSYMV(void, glBufferSubData, (GLenum, GLintptr, GLsizeiptr, const void *))

static void glmetal_bind_all(void) {
    if (!GGL) {
        GGL = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_NOW);
        if (!GGL) {
            fprintf(stderr, "glmetal: cannot open OpenGL.framework: %s\n", dlerror());
            return;
        }
    }
    GLBIND(glClear) GLBIND(glClearColor) GLBIND(glEnable) GLBIND(glDisable) GLBIND(glBindTexture)
    GLBIND(glTexParameteri) GLBIND(glTexImage2D) GLBIND(glTexSubImage2D) GLBIND(glGenTextures)
    GLBIND(glDeleteTextures) GLBIND(glActiveTexture) GLBIND(glClientActiveTexture)
    GLBIND(glEnableClientState) GLBIND(glDisableClientState) GLBIND(glVertexPointer) GLBIND(glColorPointer)
    GLBIND(glTexCoordPointer) GLBIND(glBlendFunc) GLBIND(glBlendFuncSeparate) GLBIND(glDrawArrays)
    GLBIND(glUseProgram) GLBIND(glCreateShader) GLBIND(glShaderSource) GLBIND(glCompileShader)
    GLBIND(glGetShaderiv) GLBIND(glDeleteShader) GLBIND(glAttachShader) GLBIND(glCreateProgram)
    GLBIND(glLinkProgram) GLBIND(glGetProgramiv) GLBIND(glDeleteProgram) GLBIND(glGetUniformLocation)
    GLBIND(glUniform1i) GLBIND(glUniform1f) GLBIND(glUniform2f) GLBIND(glUniform4f) GLBIND(glUniform4fv)
    GLBIND(glBindFramebuffer) GLBIND(glGenFramebuffers) GLBIND(glCheckFramebufferStatus)
    GLBIND(glFramebufferTexture2D) GLBIND(glBindBuffer) GLBIND(glGenBuffers) GLBIND(glBufferData)
    GLBIND(glMapBuffer) GLBIND(glUnmapBuffer) GLBIND(glGetBufferPointerv) GLBIND(glMultiDrawElements)
    GLBIND(glMultiDrawElementsBaseVertex) GLBIND(glViewport) GLBIND(glPushAttrib) GLBIND(glPopAttrib)
    GLBIND(glMatrixMode) GLBIND(glLoadIdentity) GLBIND(glOrtho) GLBIND(glScalef) GLBIND(glGetString)
    GLBIND(glFenceSync) GLBIND(glClientWaitSync) GLBIND(glIsSync) GLBIND(glDeleteSync)
    GLBIND(glGetIntegerv) GLBIND(glGetBufferParameteriv)
    GLBIND(glScissor) GLBIND(glGetBooleanv) GLBIND(glGetFloatv) GLBIND(glGetDoublev) GLBIND(glIsEnabled)
    GLBIND(glIsTexture) GLBIND(glIsBuffer) GLBIND(glIsFramebuffer) GLBIND(glIsProgram) GLBIND(glIsShader)
    GLBIND(glGetError) GLBIND(glGetPointerv) GLBIND(glPixelStorei) GLBIND(glPixelStoref) GLBIND(glColorMask)
    GLBIND(glDepthFunc) GLBIND(glDepthMask) GLBIND(glDepthRange) GLBIND(glClearDepth) GLBIND(glClearStencil)
    GLBIND(glStencilFunc) GLBIND(glStencilMask) GLBIND(glStencilOp) GLBIND(glAlphaFunc) GLBIND(glFrontFace)
    GLBIND(glCullFace) GLBIND(glPolygonMode) GLBIND(glLineWidth) GLBIND(glPointSize) GLBIND(glHint)
    GLBIND(glLogicOp) GLBIND(glShadeModel) GLBIND(glDrawBuffer) GLBIND(glReadBuffer) GLBIND(glFinish)
    GLBIND(glFlush) GLBIND(glReadPixels) GLBIND(glGetTexParameteriv) GLBIND(glGetTexParameterfv)
    GLBIND(glGetTexLevelParameteriv) GLBIND(glGetTexLevelParameterfv) GLBIND(glGetBufferSubData)
    GLBIND(glDrawElements) GLBIND(glDeleteBuffers) GLBIND(glDeleteFramebuffers) GLBIND(glDeleteRenderbuffers)
    GLBIND(glGenRenderbuffers) GLBIND(glBindRenderbuffer) GLBIND(glRenderbufferStorage) GLBIND(glIsRenderbuffer)
    GLBIND(glGetRenderbufferParameteriv) GLBIND(glFramebufferRenderbuffer) GLBIND(glGenerateMipmap)
    GLBIND(glDeleteQueries) GLBIND(glGenQueries) GLBIND(glBindAttribLocation) GLBIND(glGenLists)
    GLBIND(glDeleteLists) GLBIND(glBlendEquation) GLBIND(glBlendEquationSeparate) GLBIND(glBlendColor)
    GLBIND(glBufferSubData)
}

// Lazy, non-fatal bind for the host GL path: resolves the framework and every name on the first
// forwarded call; a name the framework lacks is handled per-call by the glw_* wrappers.
static void glw_bind(void) {
    if (GGL_STATE) return;
    GGL_STATE = 2;
    glmetal_bind_all();
    if (GGL) GGL_STATE = 1;
}

// Only NOITAFORGE_GL=metal binds at load time; the default GL path does nothing here (no dlopen,
// no exit(2)) and binds lazily through glw_bind on the first forwarded call.
__attribute__((constructor)) static void glmetal_bind(void) {
    const char *e = getenv("NOITAFORGE_GL");
    if (!e || strcmp(e, "metal")) return;
    glw_bind();
}

// ---- objects ------------------------------------------------------------------
enum { TSLOTS = 1 << 14 };
typedef struct {
    GLuint id;
    id<MTLTexture> t;
    GLsizei w, h;
    // EMBER-FRESH1: per-texture sampler params (GL params belong to the texture object, not the
    // unit it is sampled from; s* flags mark fields set via glTexParameteri while bound anywhere)
    GLint minf, magf, ws, wt;
    int smin, smag, sws, swt;
} Tex;
typedef struct {
    GLuint id;
    GLuint tex;
} Fbo;
typedef struct {
    GLuint id;
    id<MTLBuffer> b;
    GLsizei size;
} Buf;
typedef struct {
    GLuint id;
    GLenum type;
    char *src;
} Shader;
typedef struct {
    GLuint key;
    id<MTLRenderPipelineState> p;
} Pso;
typedef struct {
    GLuint id;
    GLuint vs, fs;
    GlProgramIr ir;
    id<MTLFunction> vfun, ffun;
    Pso *psos;
    int npso, caps;
    float uval[64][4];
    int usamp[64];  // sampler location -> texture unit
    int linked;
} Prog;
typedef struct {
    Tex *tex;
    Fbo *fbo;
    Buf *buf;
    Shader *sh;
    Prog *prog;
} Table;
static Table TB;

static void *tab_find(void *base, size_t es, GLuint id, int create) {
    uint32_t s = (id * 2654435761u) & (TSLOTS - 1);
    for (uint32_t i = 0;; i = (i + 1) & (TSLOTS - 1)) {
        char *e = (char *)base + (size_t)s * es;
        GLuint cur = *(GLuint *)e;
        if (!cur) {
            if (!create) return NULL;
            memset(e, 0, es);
            *(GLuint *)e = id;
            return e;
        }
        if (cur == id) return e;
        if (++i >= TSLOTS) return NULL;
    }
}
static Tex *tex_of(GLuint id) { return id ? tab_find(TB.tex, sizeof(Tex), id, 0) : NULL; }
static Buf *buf_of(GLuint id) { return id ? tab_find(TB.buf, sizeof(Buf), id, 0) : NULL; }
static Shader *sh_of(GLuint id) { return id ? tab_find(TB.sh, sizeof(Shader), id, 0) : NULL; }
static Prog *prog_of(GLuint id) { return id ? tab_find(TB.prog, sizeof(Prog), id, 0) : NULL; }
static Fbo *fbo_of(GLuint id) { return id ? tab_find(TB.fbo, sizeof(Fbo), id, 0) : NULL; }

// ---- state -----------------------------------------------------------------------
enum { MAXUNITS = 16 };
typedef struct {
    int size, type;
    GLsizei stride;
    const void *ptr;
    int on;
    GLuint spec_buf;  // QWEN-PERF2 H5PROBE: GL_ARRAY_BUFFER bound at pointer-spec time (census only)
} Arr;

// H3 fix: staging arena ring. One large buffer per slot; a frame suballocates at an advancing
// cursor and never wraps, so no draw's staging is rewritten until its slot is reused — which
// fences on the previous CB recorded for that slot having completed (see arena_begin_frame).
enum { ARENA_SLOTS = 3, ARENA_BYTES = 4 * 1024 * 1024 };
typedef struct {
    id<MTLBuffer> buf;
    id<MTLCommandBuffer> cb;  // last CB that read this slot; waited on before reuse
    NSUInteger used;
    NSMutableArray *extra;  // dedicated oversized allocations for the slot's frame
} ArenaSlot;

typedef struct {
    id<MTLDevice> dev;
    id<MTLCommandQueue> queue;
    CAMetalLayer *layer;
    NSView *view;
    id<MTLTexture> dummy;
    id<MTLTexture> white;  // 1x1 opaque white: FF identity sample when no texture unit is enabled
    id<MTLFunction> ff_v, ff_f;
    ArenaSlot arena[ARENA_SLOTS];
    int arena_cur, arena_active;
    id<MTLCommandBuffer> cb;
    id<MTLRenderCommandEncoder> enc;
    id<MTLTexture> enc_tgt;  // QWEN-PERF1: texture the open encoder renders into (encoder batching)
    id<CAMetalDrawable> drawable;
    GLuint cur_prog, cur_fbo, cur_bind, cur_client;
    GLuint arr_buf, elem_buf, unpack_buf, pack_buf;
    GLuint tex_bind[MAXUNITS];
    GLint minf[MAXUNITS], magf[MAXUNITS], ws[MAXUNITS], wt[MAXUNITS];
    Arr tc[MAXUNITS];
    Arr vao, ca;
    int blend_on;
    int tex2d_on[MAXUNITS];  // per-unit GL_TEXTURE_2D enable (unit = glActiveTexture unit at glEnable time)
    GLenum sf, df, sb, db;
    GLenum eq_rgb, eq_alpha;  // glBlendEquation state
    GLint unpack_align, unpack_rowlen, unpack_skip_px, unpack_skip_rows;  // glPixelStorei (UNPACK_*)
    GLfloat bcol[4];          // glBlendColor constant
    GLfloat clr[4];
    GLint vp[4];
    GLint sc[4];  // GL_SCISSOR_BOX (origin bottom-left, window coords)
    int sc_on;
    int attrib_stack[64], attrib_sp;
    int attrib_sc[80], attrib_sc_sp;  // per GL_SCISSOR_BIT push: x,y,w,h,on
    int attrib_tex[16], attrib_tex_sp;  // per GL_TEXTURE_BIT push: tex2d_on enable mask
    GLuint attrib_mask[16];
    int attrib_nmask;
    float mv[16], proj[16];
    int matrix_mode;
    int frame_draws;
    long present_n;  // EMBER-FRESH1 probe: swap (present) counter for per-frame log correlation
    // Target-aware pending clears (replaces the old single global ST.cleared flag):
    // keyed by bound FBO id (0 = default framebuffer, incl. GLRT dbg_rt redirection),
    // colour snapshotted at glClear time. Depth/stencil bits are not recorded: no pass or
    // PSO in this backend has depth/stencil attachments, so those clears remain no-ops.
    struct {
        GLuint fbo;
        int pending;
        GLfloat c[4];
    } pclr[32];
    int npclr;
    GLuint next_id;
} State;
static State ST;
static id<MTLTexture> gl_dbg_rt;
static int gl_dbg_noblend;
long gl_dbg_ndraw, gl_dbg_npso;
long gl_probe_fbo_draws;  // EMBER-POSTCHAIN probe: FBO-target draw counter for dump triggering
static int gl_dbg_err;
int gl_dbg_flk;           // QWEN-FLK probe: per-draw present/clear forensics (NOITAFORGE_FLK)
long gl_dbg_flk_ddraw, gl_dbg_flk_dverts;  // drawable-target draw/vert counters, reset per present
static int gl_dbg_flkcen; // EMBER-FLICKER probe: per-present staged-state hash census (NOITAFORGE_FLKCEN)
static long gl_dbg_flkcen_ndraw, gl_dbg_flkcen_dlg_n, gl_dbg_flkcen_alpha0;
static unsigned long long gl_dbg_flkcen_hash;
int gl_dbg_dtrace;         // QWEN-FLICKER2 probe: full per-draw census, all targets (NOITAFORGE_DTRACE)
static int gl_dbg_ptime;   // QWEN-PERF1 probe: encode-phase span per frame (NOITAFORGE_PTIME)
static int gl_dbg_nobatch; // QWEN-PERF1 A/B switch: NOITAFORGE_NOBATCH restores encoder-per-draw
static double g_ptime_t0;
static long g_ptime_n;
// QWEN-PERF2 (perf-audit items 2-3 + carryover censuses; all env-gated, default path unchanged)
static int gl_dbg_nouni0;  // A/B switch: NOITAFORGE_NOUNI0 restores full 4 KB uniform-blob zero-init
static int gl_dbg_nohoist; // A/B switch: NOITAFORGE_NOHOIST restores per-vertex read_attr staging
static int gl_dbg_stgver;  // probe: NOITAFORGE_STGVERIFY dual-path (hoisted vs legacy) staging memcmp
static int gl_dbg_stgspec; // NOITAFORGE_MTL_STGSPEC: specialize the staging loop per attribute slot
static int gl_dbg_sampzero;// probe: NOITAFORGE_SAMPZERO unbound-sampler census on prog paths
static int gl_dbg_ffmulti; // probe: NOITAFORGE_FFMULTI multi-unit GL_TEXTURE_2D enable census
static int gl_dbg_h5;      // probe: NOITAFORGE_H5PROBE VBO-offset draw exposure (spec vs draw buffer)
static int gl_dbg_subimg;  // probe: NOITAFORGE_SUBIMG tex_upload sub-dimension census (Stage 2 latent)
static double g_ptime_stg, g_ptime_idx; // QWEN-PERF2: last frame's staging / index-build time (PTIME)
static long g_sz_binds, g_sz_unbound;   // SAMPZERO: prog-path sampler binds / binds with no texture
static long g_fm_multi;                 // FFMULTI: multi-unit enable events
static long g_h5_off, g_h5_mis;        // H5PROBE: offset-pointer array-draws / spec!=draw-buffer pairs
static long g_subimg_total, g_subimg_shrink, g_subimg_offreg; // SUBIMG: sub-image calls / sub-dim (shrink) / offset region
static GLuint new_id(void) { return ++ST.next_id; }

static int GLTRACE;
#define TRACE(...)                                                                                       \
    do {                                                                                                 \
        if (GLTRACE) {                                                                                   \
            fprintf(stderr, "gltrace: ");                                                                  \
            fprintf(stderr, __VA_ARGS__);                                                                  \
            fprintf(stderr, "\n");                                                                         \
        }                                                                                                  \
    } while (0)

// sampler state cache
typedef struct {
    GLint minf, magf, ws, wt;
    id<MTLSamplerState> s;
} Smp;
static Smp SMP[64];
static int NSMP;
static id<MTLSamplerState> sampler_of(GLint minf, GLint magf, GLint ws, GLint wt) {
    for (int i = 0; i < NSMP; i++)
        if (SMP[i].minf == minf && SMP[i].magf == magf && SMP[i].ws == ws && SMP[i].wt == wt) return SMP[i].s;
    if (NSMP == 64) return nil;
    MTLSamplerDescriptor *d = [[MTLSamplerDescriptor alloc] init];
    d.minFilter = minf == GL_LINEAR ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    d.magFilter = magf == GL_LINEAR ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    d.sAddressMode = ws == GL_CLAMP_TO_EDGE ? MTLSamplerAddressModeClampToEdge : MTLSamplerAddressModeRepeat;
    d.tAddressMode = wt == GL_CLAMP_TO_EDGE ? MTLSamplerAddressModeClampToEdge : MTLSamplerAddressModeRepeat;
    id<MTLSamplerState> s = [ST.dev newSamplerStateWithDescriptor:d];
    SMP[NSMP++] = (Smp){minf, magf, ws, wt, s};
    return s;
}

// EMBER-FRESH1: sampler for texture t sampled from unit u — per-texture params where set via
// glTexParameteri (GL-correct), else the legacy per-unit values.
static id<MTLSamplerState> sampler_for(Tex *t, int u) {
    return sampler_of(t && t->smin ? t->minf : ST.minf[u], t && t->smag ? t->magf : ST.magf[u],
                      t && t->sws ? t->ws : ST.ws[u], t && t->swt ? t->wt : ST.wt[u]);
}

static void log_mtl(const char *what, NSError *e) {
    if (e) fprintf(stderr, "glmetal: %s: %s\n", what, [[e localizedDescription] UTF8String]);
}

static id<MTLFunction> msl_fn(const char *src, const char *name) {
    NSError *e = nil;
    id<MTLLibrary> lib = [ST.dev newLibraryWithSource:@(src) options:nil error:&e];
    log_mtl("MSL compile", e);
    if (!lib) return nil;
    id<MTLFunction> f = [lib newFunctionWithName:@(name)];
    if (!f) fprintf(stderr, "glmetal: MSL library has no %s\n", name);
    return f;
}

// program 0: the fixed-function pipeline the game draws through glUseProgram(0)
static const char *FF_SRC =
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "struct VIn { float4 pos [[attribute(0)]]; float4 col [[attribute(1)]];\n"
    "  float4 uv0 [[attribute(2)]]; float4 uv1 [[attribute(3)]]; };\n"
    "struct VOut { float4 pos [[position]]; float4 vtex_0; float4 vcol; };\n"
    "struct UV { float4x4 u_proj; float4x4 u_mv; };\n"
    "vertex VOut ff_vert(VIn in [[stage_in]], constant UV& U [[buffer(1)]]) {\n  VOut o;\n"
    "  o.pos = (U.u_proj * U.u_mv) * in.pos;\n  o.vcol = in.col;\n  o.vtex_0 = in.uv0;\n  return o;\n}\n"
    "struct FIn { float4 vtex_0; float4 vcol; };\n"
    "struct FOut { float4 color [[color(0)]]; };\n"
    "fragment FOut ff_frag(FIn in [[stage_in]], texture2d<float> st_0 [[texture(0)]], "
    "sampler sm_0 [[sampler(0)]], constant UV& U [[buffer(1)]]) {\n  FOut o;\n"
    "  o.color = st_0.sample(sm_0, in.vtex_0.xy) * in.vcol;\n  return o;\n}\n";

// ---- pipeline state -----------------------------------------------------------------
static MTLVertexDescriptor *vertex_desc(void) {
    MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
    for (int i = 0; i < 4; i++) {
        vd.attributes[i].format = MTLVertexFormatFloat4;
        vd.attributes[i].offset = i * 16;
        vd.attributes[i].bufferIndex = 0;
        vd.layouts[0].stride = 64;
        vd.layouts[0].stepFunction = MTLVertexStepFunctionPerVertex;
    }
    return vd;
}

static MTLBlendFactor blend_factor(GLenum f) {
    switch (f) {
    case GL_ONE: return MTLBlendFactorOne;
    case GL_ZERO: return MTLBlendFactorZero;
    case GL_SRC_ALPHA: return MTLBlendFactorSourceAlpha;
    case GL_ONE_MINUS_SRC_ALPHA: return MTLBlendFactorOneMinusSourceAlpha;
    case GL_SRC_COLOR: return MTLBlendFactorSourceColor;
    case GL_ONE_MINUS_SRC_COLOR: return MTLBlendFactorOneMinusSourceColor;
    case GL_DST_COLOR: return MTLBlendFactorDestinationColor;
    case GL_DST_ALPHA: return MTLBlendFactorDestinationAlpha;
    case GL_ONE_MINUS_DST_COLOR: return MTLBlendFactorOneMinusDestinationColor;
    case GL_ONE_MINUS_DST_ALPHA: return MTLBlendFactorOneMinusDestinationAlpha;
    case GL_CONSTANT_COLOR: return MTLBlendFactorBlendColor;
    case GL_ONE_MINUS_CONSTANT_COLOR: return MTLBlendFactorOneMinusBlendColor;
    default: return MTLBlendFactorZero;
    }
}

static MTLBlendOperation eq_op(GLenum e) {
    switch (e) {
    case GL_FUNC_SUBTRACT: return MTLBlendOperationSubtract;
    case GL_FUNC_REVERSE_SUBTRACT: return MTLBlendOperationReverseSubtract;
    case GL_MIN: return MTLBlendOperationMin;
    case GL_MAX: return MTLBlendOperationMax;
    default: return MTLBlendOperationAdd;  // GL_FUNC_ADD and anything unmodelled
    }
}

static Pso FFPSO[16];
static int NFFPSO;

static id<MTLRenderPipelineState> pso_for(Prog *p, MTLPixelFormat fmt) {
    GLuint key = 1;
    key = key * 31 + (p ? p->id : 0);
    key = key * 31 + (ST.blend_on ? 1 : 0) * 7 + ST.sf * 3 + ST.df * 5 + ST.sb * 11 + ST.db * 13;
    key = key * 31 + ST.eq_rgb * 17 + ST.eq_alpha * 19 +
          (GLuint)(ST.bcol[0] * 255.0f + 0.5f) * 3 + (GLuint)(ST.bcol[1] * 255.0f + 0.5f) * 5 +
          (GLuint)(ST.bcol[2] * 255.0f + 0.5f) * 7 + (GLuint)(ST.bcol[3] * 255.0f + 0.5f) * 11;
    key = key * 31 + fmt;
    Pso *cache = p ? p->psos : FFPSO;
    int *n = p ? &p->npso : &NFFPSO;
    for (int i = 0; i < *n; i++)
        if (cache[i].key == key) return cache[i].p;
    MTLRenderPipelineDescriptor *d = [[MTLRenderPipelineDescriptor alloc] init];
    d.vertexFunction = p ? p->vfun : ST.ff_v;
    d.fragmentFunction = p ? p->ffun : ST.ff_f;
    d.vertexDescriptor = vertex_desc();
    d.colorAttachments[0].pixelFormat = fmt;
    if (ST.blend_on && !gl_dbg_noblend) {
        d.colorAttachments[0].blendingEnabled = YES;
        d.colorAttachments[0].rgbBlendOperation = eq_op(ST.eq_rgb);
        d.colorAttachments[0].alphaBlendOperation = eq_op(ST.eq_alpha);
        d.colorAttachments[0].sourceRGBBlendFactor = blend_factor(ST.sf);
        d.colorAttachments[0].destinationRGBBlendFactor = blend_factor(ST.df);
        d.colorAttachments[0].sourceAlphaBlendFactor = blend_factor(ST.sb);
        d.colorAttachments[0].destinationAlphaBlendFactor = blend_factor(ST.db);
    }
    NSError *e = nil;
    id<MTLRenderPipelineState> pso = [ST.dev newRenderPipelineStateWithDescriptor:d error:&e];
    log_mtl("pipeline state", e);
    if (pso && getenv("NOITAFORGE_PSOLOG"))  // EMBER-FRESH1: creation-time blend vs draw-time (Stage2 suspect)
        fprintf(stderr,
                "glmetal: psocreate prog=%u frame=%ld key=%u blend_on=%d sf=%#x df=%#x sb=%#x db=%#x eq=%#x/%#x fmt=%lu "
                "descBlend=%d\n",
                p ? p->id : 0, ST.present_n, key, ST.blend_on, ST.sf, ST.df, ST.sb, ST.db, ST.eq_rgb, ST.eq_alpha,
                (unsigned long)fmt, (int)d.colorAttachments[0].blendingEnabled);
    {
        extern long gl_dbg_ndraw, gl_dbg_npso;
        gl_dbg_npso++;
    }
    if (!pso) return nil;
    if (p && p->npso >= p->caps) {
        p->caps = p->caps ? p->caps * 2 : 8;
        p->psos = realloc(p->psos, p->caps * sizeof *p->psos);
    }
    if (p && p->npso < p->caps) {
        cache = p->psos;
        cache[p->npso] = (Pso){key, pso};
        p->npso++;
    } else if (!p && NFFPSO < 16) {
        FFPSO[NFFPSO++] = (Pso){key, pso};
    }
    return pso;
}

// ---- draw ----------------------------------------------------------------------------
static void read_attr(const Arr *a, GLuint buf, GLsizei i, float *d4) {
    d4[0] = d4[1] = d4[2] = 0, d4[3] = 1;
    if (!a->on || a->size < 2) return;
    GLsizei stride = a->stride ? a->stride : (GLsizei)(a->size * (a->type == GL_UNSIGNED_BYTE ? 1 : 4));  // stride 0 = tightly packed
    const uint8_t *v = (const uint8_t *)a->ptr + (size_t)i * stride;
    if ((uintptr_t)a->ptr < 0x100000000ull && buf) {
        Buf *b = buf_of(buf);
        if (b) v = (const uint8_t *)b->b.contents + (uintptr_t)a->ptr + (size_t)i * stride;
    }
    switch (a->size) {
    case 2:
        if (a->type == GL_UNSIGNED_BYTE) {
            const uint8_t *u = v;
            d4[0] = u[0] / 255.0f, d4[1] = u[1] / 255.0f;
        } else {
            const float *f = (const float *)v;
            d4[0] = f[0], d4[1] = f[1];
        }
        break;
    case 3: {
        const float *f = (const float *)v;
        d4[0] = f[0], d4[1] = f[1], d4[2] = f[2];
        break;
    }
    default:
        if (a->type == GL_UNSIGNED_BYTE) {
            const uint8_t *u = v;
            for (int k = 0; k < 4; k++) d4[k] = u[k] / 255.0f;
        } else {
            const float *f = (const float *)v;
            for (int k = 0; k < 4; k++) d4[k] = f[k];
        }
        break;
    }
}

// QWEN-PERF2 item 3 (perf-audit): per-attribute draw-invariant setup, hoisted out of the
// per-vertex staging loop. read_attr re-checked on/size/stride/type and re-resolved the VBO
// pointer per vertex per attribute (a 63k-vertex batch: ~252k branch checks + ~252k buf_of
// hash lookups). AttrS captures those decisions once per draw; attr_read keeps read_attr's
// exact conversions, so staged bytes are identical by construction. NOITAFORGE_NOHOIST
// restores the legacy per-vertex loop for A/B; NOITAFORGE_STGVERIFY dual-path byte-compares
// the two on live draws (including VBO-offset batches) before either arm is trusted.
typedef struct {
    int on;               // a->on && a->size >= 2
    int size, ubyte;      // a->size; a->type == GL_UNSIGNED_BYTE
    GLsizei stride;       // resolved stride (a->stride, else tightly packed per read_attr)
    const uint8_t *base;  // resolved source: client ptr, or VBO contents + offset
} AttrS;

static void attr_setup(const Arr *a, GLuint buf, AttrS *s) {
    s->on = a->on && a->size >= 2;
    s->size = a->size;
    s->ubyte = a->type == GL_UNSIGNED_BYTE;
    s->stride = 0;
    s->base = NULL;
    if (!s->on) return;
    s->stride = a->stride ? a->stride : (GLsizei)(a->size * (s->ubyte ? 1 : 4));
    s->base = (const uint8_t *)a->ptr;
    if ((uintptr_t)a->ptr < 0x100000000ull && buf) {
        Buf *b = buf_of(buf);
        if (b) s->base = (const uint8_t *)b->b.contents + (uintptr_t)a->ptr;
    }
}

static void attr_read(const AttrS *s, GLsizei i, float *d4) {
    d4[0] = d4[1] = d4[2] = 0, d4[3] = 1;
    if (!s->on) return;
    const uint8_t *v = s->base + (size_t)i * s->stride;
    switch (s->size) {
    case 2:
        if (s->ubyte) {
            const uint8_t *u = v;
            d4[0] = u[0] / 255.0f, d4[1] = u[1] / 255.0f;
        } else {
            const float *f = (const float *)v;
            d4[0] = f[0], d4[1] = f[1];
        }
        break;
    case 3: {
        const float *f = (const float *)v;
        d4[0] = f[0], d4[1] = f[1], d4[2] = f[2];
        break;
    }
    default:
        if (s->ubyte) {
            const uint8_t *u = v;
            for (int k = 0; k < 4; k++) d4[k] = u[k] / 255.0f;
        } else {
            const float *f = (const float *)v;
            for (int k = 0; k < 4; k++) d4[k] = f[k];
        }
        break;
    }
}

// MTL_STGSPEC: specialize the hoisted staging loop per attribute slot. attr_read re-dispatches
// on size/type per vertex per slot; the kind is draw-invariant (attr_setup hoisted it), so one
// loop per slot runs attr_read's exact expressions: OFF slots pre-fill GL generation (0,0,0,1)
// at the staging stride, float slots copy bytes (memcpy: the same bytes, any stride/alignment),
// ubyte slots scale by /255.0f — the division, not a reciprocal multiply, which is not
// bit-exact. Staged bytes are identical by construction; NOITAFORGE_STGVERIFY byte-compares
// them against the legacy path on live draws, and NOITAFORGE_NOHOIST still restores the legacy
// loop wholesale (it wins over STGSPEC). A slot sized outside {2,3,4} (never seen in the
// census) keeps the generic per-vertex loop for the whole draw.
enum { STG_OFF, STG_F2, STG_F3, STG_F4, STG_U2, STG_U4 };

static int attr_kind(const AttrS *s) {
    if (!s->on) return STG_OFF;
    switch (s->size) {
    case 2:
        return s->ubyte ? STG_U2 : STG_F2;
    case 3:
        return STG_F3;  // attr_read reads size 3 as float3 whatever the type
    case 4:
        return s->ubyte ? STG_U4 : STG_F4;
    default:
        return -1;
    }
}

static void stg_slot(float *st, GLsizei count, GLint first, int off, int kind, const AttrS *s) {
    const uint8_t *v = s->base + (size_t)first * s->stride;
    float *d = st + off;  // the staging slot for this attribute; 16 floats (64 B) per vertex
    switch (kind) {
    case STG_OFF:
        for (GLsizei i = 0; i < count; i++, d += 16) d[0] = 0, d[1] = 0, d[2] = 0, d[3] = 1;
        break;
    case STG_F2:
        for (GLsizei i = 0; i < count; i++, d += 16, v += s->stride) {
            memcpy(d, v, 2 * sizeof *d);
            d[2] = 0, d[3] = 1;
        }
        break;
    case STG_F3:
        for (GLsizei i = 0; i < count; i++, d += 16, v += s->stride) {
            memcpy(d, v, 3 * sizeof *d);
            d[3] = 1;
        }
        break;
    case STG_F4:
        for (GLsizei i = 0; i < count; i++, d += 16, v += s->stride) memcpy(d, v, 4 * sizeof *d);
        break;
    case STG_U2:
        for (GLsizei i = 0; i < count; i++, d += 16, v += s->stride)
            d[0] = v[0] / 255.0f, d[1] = v[1] / 255.0f, d[2] = 0, d[3] = 1;
        break;
    default:  // STG_U4
        for (GLsizei i = 0; i < count; i++, d += 16, v += s->stride)
            d[0] = v[0] / 255.0f, d[1] = v[1] / 255.0f, d[2] = v[2] / 255.0f, d[3] = v[3] / 255.0f;
        break;
    }
}

static void stg_stage(GLsizei count, GLint first, float *st, const AttrS *a_pos, const AttrS *a_col,
                      const AttrS *a_tc0, const AttrS *a_tc1) {
    const AttrS *a[4] = {a_pos, a_col, a_tc0, a_tc1};
    int k[4];
    for (int j = 0; j < 4; j++)
        if ((k[j] = attr_kind(a[j])) < 0) {  // exotic size: the generic per-vertex loop
            for (GLsizei i = 0; i < count; i++)
                for (int j2 = 0; j2 < 4; j2++) attr_read(a[j2], first + i, st + (size_t)i * 16 + 4 * j2);
            return;
        }
    for (int j = 0; j < 4; j++) stg_slot(st, count, first, 4 * j, k[j], a[j]);
}

// QWEN-PERF2 STGVERIFY: dual-path staging compare. Re-stages the draw through the legacy
// per-vertex read_attr path into a second arena allocation and byte-compares against the
// hoisted staging. Env-gated; self-skips under PTIME so its cost never pollutes a perf arm.
static id<MTLBuffer> arena_alloc(NSUInteger bytes, NSUInteger *off_out);  // defined below (arena ring)
static int g_stgver_n, g_stgver_mis;
static void stg_verify(GLsizei count, GLint first, float *st, int ffU, int prog) {
    if (gl_dbg_ptime || g_stgver_n >= 8000) return;
    NSUInteger need = (NSUInteger)count * 16;
    NSUInteger voff = 0;
    id<MTLBuffer> vb2 = arena_alloc((NSUInteger)need * sizeof(float), &voff);
    float *st2 = (float *)((char *)vb2.contents + voff);
    for (GLsizei i = 0; i < count; i++) {
        float *d = st2 + (size_t)i * 16;
        read_attr(&ST.vao, ST.arr_buf, first + i, d);
        read_attr(&ST.ca, ST.arr_buf, first + i, d + 4);
        read_attr(!prog ? &ST.tc[ffU] : &ST.tc[0], ST.arr_buf, first + i, d + 8);
        read_attr(&ST.tc[1], ST.arr_buf, first + i, d + 12);
    }
    g_stgver_n++;
    size_t nb = need * sizeof(float);
    if (memcmp(st, st2, nb) != 0) {
        g_stgver_mis++;
        size_t k = 0;
        while (k < nb && ((const uint8_t *)st)[k] == ((const uint8_t *)st2)[k]) k++;
        fprintf(stderr, "glmetal: stgverify MISMATCH f=%ld prog=%d n=%d firstbyte=%zu float=%zu\n", (long)ST.present_n,
                prog, count, k, k / sizeof(float));
    } else if ((g_stgver_n % 512) == 0) {
        fprintf(stderr, "glmetal: stgverify ok n=%d mism=0\n", g_stgver_n);
    }
}

// QWEN-PERF2 carryover (c): H5 exposure census. read_attr resolves offset pointers against the
// DRAW-TIME GL_ARRAY_BUFFER (ST.arr_buf); GL semantics resolve against the buffer bound at
// POINTER-SPEC time (Arr.spec_buf, recorded this pass). An enabled array whose offset pointer's
// spec buffer differs from the draw-time buffer is an exposed H5 case (wrong-buffer read).
// Counts array-draw pairs; log-once per (kind, spec->draw) transition pair.
static void h5_arr(const char *kind, const Arr *a) {
    if (!a->on || (uintptr_t)a->ptr >= 0x100000000ull) return;  // off or client-space: not a VBO offset
    g_h5_off++;
    if (a->spec_buf == ST.arr_buf) return;
    g_h5_mis++;
    static const char *kd[64];
    static GLuint sp[64], dp[64];
    static char names[64][8];
    static int n;
    int dup = 0;
    for (int k = 0; k < n; k++)
        if (!strcmp(kd[k], kind) && sp[k] == a->spec_buf && dp[k] == ST.arr_buf) {
            dup = 1;
            break;
        }
    if (!dup && n < 64) {
        snprintf(names[n], sizeof names[n], "%s", kind);
        kd[n] = names[n];
        sp[n] = a->spec_buf;
        dp[n] = ST.arr_buf;
        n++;
        fprintf(stderr, "glmetal: h5mis kind=%s spec_buf=%u draw_buf=%u frame=%ld\n", kind, a->spec_buf,
                (unsigned)ST.arr_buf, (long)ST.present_n);
    }
}
static void h5_probe(void) {
    h5_arr("vao", &ST.vao);
    h5_arr("ca", &ST.ca);
    for (int i = 0; i < MAXUNITS; i++) {
        char kind[8];
        snprintf(kind, sizeof kind, "tc%d", i);
        h5_arr(kind, &ST.tc[i]);
    }
}

static int pclr_pending(GLuint fbo) {  // peek without consuming
    for (int i = 0; i < ST.npclr; i++)
        if (ST.pclr[i].fbo == fbo) return ST.pclr[i].pending;
    return 0;
}

static int pclr_take(GLuint fbo, GLfloat c[4]) {  // consume pending clear for exactly this target
    for (int i = 0; i < ST.npclr; i++)
        if (ST.pclr[i].fbo == fbo && ST.pclr[i].pending) {
            ST.pclr[i].pending = 0;
            memcpy(c, ST.pclr[i].c, sizeof ST.pclr[i].c);
            return 1;
        }
    return 0;
}

static void begin_pass(id<MTLTexture> target) {
    // QWEN-PERF1 (qwen-perf-audit ordering item 1, bounded variant): batch encoders per
    // target/load-run. Consecutive draws to the SAME target with NO pending clear reuse the open
    // encoder instead of paying a render-pass boundary (TBDR tile load/store + descriptor and
    // encoder churn, 59-96/frame measured). A pending clear for the target still forces a new
    // pass (clear consumption stays at pass creation, pclr_take below untouched); target switch
    // forces a new pass. Everything else (uniform blobs, PSOs, viewport/scissor, probes) is
    // per-draw and unchanged.
    GLuint pfbo = target ? ST.cur_fbo : 0;
    id<MTLTexture> tgt = target ? target : (gl_dbg_rt ? gl_dbg_rt : (ST.drawable ? ST.drawable.texture : nil));
    if (ST.enc && ST.enc_tgt == tgt && tgt && !pclr_pending(pfbo) && !gl_dbg_nobatch) {
        ST.frame_draws++;
        if (gl_dbg_flk)
            fprintf(stderr, "glmetal: flk pass f=%ld tex=%p clear=0 dwnull=0 reused=1\n", ST.present_n, (void *)tgt);
        return;
    }
    if (ST.enc) [ST.enc endEncoding], ST.enc = nil;
    if (!ST.cb) {
        ST.cb = [ST.queue commandBuffer];
        ST.drawable = [ST.layer nextDrawable];
        if (gl_dbg_ptime) g_ptime_t0 = CACurrentMediaTime();  // encode-phase span starts at first pass
    }
    MTLRenderPassDescriptor *pd = [MTLRenderPassDescriptor renderPassDescriptor];
    pd.colorAttachments[0].texture = target ? target : ST.drawable.texture;
    if (gl_dbg_rt && !target) pd.colorAttachments[0].texture = gl_dbg_rt;
    // Target-aware clear: consume only a pending clear recorded for THIS target (bound FBO id;
    // 0 = drawable/dbg_rt). Colour is the snapshot taken at glClear time, not current ST.clr.
    GLfloat snap[4] = {0};
    int clear = pclr_take(target ? ST.cur_fbo : 0, snap);
    pd.colorAttachments[0].loadAction = clear ? MTLLoadActionClear : MTLLoadActionLoad;
    pd.colorAttachments[0].storeAction = MTLStoreActionStore;
    if (clear) {
        extern int gl_dbg_clr[4];
        MTLClearColor cc = gl_dbg_clr[0] >= 0
                               ? MTLClearColorMake(gl_dbg_clr[0], gl_dbg_clr[1], gl_dbg_clr[2], gl_dbg_clr[3])
                               : MTLClearColorMake(snap[0], snap[1], snap[2], snap[3]);
        pd.colorAttachments[0].clearColor = cc;
        static int cpn;  // EMBER-POSTCHAIN probe: which target actually consumed each clear
        if (GLTRACE && (cpn++ % 37) == 0)
            fprintf(stderr, "glmetal: clearpass fbo=%u tex=%lux%lu color=%.3f,%.3f,%.3f,%.3f\n", ST.cur_fbo,
                    (unsigned long)pd.colorAttachments[0].texture.width,
                    (unsigned long)pd.colorAttachments[0].texture.height, cc.red, cc.green, cc.blue, cc.alpha);
    }
    ST.enc = [ST.cb renderCommandEncoderWithDescriptor:pd];
    ST.enc_tgt = pd.colorAttachments[0].texture;  // QWEN-PERF1: batch key for the open encoder
    ST.frame_draws++;
    if (gl_dbg_flk)  // QWEN-FLK: pass structure per frame (target + clear consumption)
        fprintf(stderr, "glmetal: flk pass f=%ld tex=%p clear=%d dwnull=%d\n", ST.present_n,
                (void *)pd.colorAttachments[0].texture, clear, (int)(pd.colorAttachments[0].texture == nil));
    static int bp;
    if (GLTRACE && bp++ < 40) TRACE("begin_pass target=%p clear=%d", target, clear);
}

static Tex *cur_target(void) {
    Fbo *f = fbo_of(ST.cur_fbo);
    return f ? tex_of(f->tex) : NULL;
}

// Bytes copied from uval[loc] into the uniform blob for each type. Matches the MSL member sizes
// in gltrans.c uniform_layout(): the meaningful data width (vec3 copies its 3 floats; the 4th
// blob byte is zero padding). int/bool are stored as int bit patterns by glUniform1i (see below),
// so int copies 4 B and bool copies its 1 byte. mat2 fits a uval row; mat3/mat4 exceed it and are
// never written (glUniformMatrix* are guard stubs), so the blob slot stays zeroed — the copy loop
// caps at the uval row to keep the read in bounds.
static GLsizei vec_bytes(int ty) {
    switch (ty) {
    case TY_FLOAT: return 4;
    case TY_VEC2: return 8;
    case TY_VEC3: return 12;
    case TY_VEC4: return 16;
    case TY_INT: return 4;
    case TY_BOOL: return 1;
    case TY_MAT2: return 16;
    case TY_MAT3: return 48;
    case TY_MAT4: return 64;
    default: return 16;
    }
}

static int mt_trace_on(void) {  // cont79: same NOITAFORGE_MOUSE_TRACE gate as sdl2.c/opengl32.c (default off)
    static int on = -1;
    if (on < 0) { const char *e = getenv("NOITAFORGE_MOUSE_TRACE"); on = e && *e && strcmp(e, "0"); }
    return on;
}
static void set_viewport(void) {
    Tex *ft = cur_target();
    int w = ft ? ft->w : gl_dbg_rt ? (int)gl_dbg_rt.width : (int)ST.layer.drawableSize.width;
    int h = ft ? ft->h : gl_dbg_rt ? (int)gl_dbg_rt.height : (int)ST.layer.drawableSize.height;
    // Cont79 FIX (was: rescale by drawable/guest-vp — for the guest's centered
    // letterbox viewport (0,72,1728,972) on a 1728x1117 drawable that computed
    // sy=1.14918, metal y=-82, height=1117: full-height stretch + top clip).
    // Guest glViewport args are in WINDOW POINTS (the guest sizes its viewport
    // from SDL_GetWindowSize: (0,30,960,540) in a 960x600 window), while the
    // drawable is in pixels — the correct scale is drawable/window =
    // layer.contentsScale (1.0 at scale-1, 2.0 Retina), NOT drawable/vp.
    // FBO targets are already in texture pixels: scale 1. Transform in
    // glmetal_viewport.h (nf_metal_viewport). Cont80: zero-size guest
    // viewport -> ZERO-AREA Metal viewport + matching zero scissor (was a
    // full-target substitution fallback, Terra-S3 cont79 review).
    double s = 1.0;
    if (!ft) {
        double cs = ST.layer.contentsScale;
        if (cs >= 0.25 && cs <= 8.0) s = cs;
    }
    NFMetalRect mr;
    int vp_zero = 0;
    nf_metal_viewport(ST.vp, h, s, &mr, &vp_zero);
    double mx = mr.x, my = mr.y, mw = mr.w, mh = mr.h;
    MTLViewport v = {mx, my, mw, mh, 0, 1};
    [ST.enc setViewport:v];
    if (mt_trace_on()) {  // cont79/80: computed-rect record (change-only) for the GL-vs-Metal viewport matrix
        static double lx, ly, lw, lh; static int seen;
        if (!seen || mx != lx || my != ly || mw != lw || mh != lh) {
            seen = 1; lx = mx; ly = my; lw = mw; lh = mh;
            fprintf(stderr, "[mouse-trace] metal-viewport guest=(%d,%d,%d,%d) metal=(%.0f,%.0f,%.0f,%.0f) scale=%.2f zero=%d target=%s %dx%d\n",
                    ST.vp[0], ST.vp[1], ST.vp[2], ST.vp[3], mx, my, mw, mh, s, vp_zero, ft ? "fbo" : "drawable", w, h);
        }
    }
    // GL_SCISSOR_TEST: GL rect is window coords (origin bottom-left); scale
    // like the viewport (cont79: contentsScale for drawable, 1 for FBO),
    // convert Y to Metal top-origin, clamp to the target. Cont80: a
    // zero-area guest viewport forces a matching zero-area scissor.
    MTLScissorRect sr;
    if (vp_zero) {
        sr = (MTLScissorRect){0, 0, 0, 0};
    } else if (!ST.sc_on) {
        sr = (MTLScissorRect){0, 0, (NSUInteger)w, (NSUInteger)h};
    } else {
        double x0 = ST.sc[0] * s, x1 = (ST.sc[0] + ST.sc[2]) * s;
        double y0 = h - (ST.sc[1] + ST.sc[3]) * s, y1 = h - ST.sc[1] * s;
        if (x0 < 0) x0 = 0;
        if (y0 < 0) y0 = 0;
        if (x1 > w) x1 = w;
        if (y1 > h) y1 = h;
        if (x1 < x0) x1 = x0;
        if (y1 < y0) y1 = y0;
        sr = (MTLScissorRect){(NSUInteger)x0, (NSUInteger)y0, (NSUInteger)(x1 - x0), (NSUInteger)(y1 - y0)};
    }
    [ST.enc setScissorRect:sr];
    // Settings-screen return can change FBO and scissor state without a
    // window resize. Sample both offscreen and drawable draws independently
    // so the existing mouse trace can distinguish that from a viewport or
    // drawable mismatch without emitting a line per draw.
    if (mt_trace_on()) {
        static double last[2];
        int kind = ft ? 1 : 0;
        double now = CACurrentMediaTime();
        if (now - last[kind] >= 1.0) {
            last[kind] = now;
            fprintf(stderr, "[mouse-trace] metal-state frame=%ld fbo=%u target=%s %dx%d texture=%lux%lu scale=%.2f vp=(%d,%d,%d,%d) scissor=%d (%d,%d,%d,%d)\n",
                    ST.present_n, ST.cur_fbo, ft ? "fbo" : "drawable", w, h,
                    (unsigned long)ST.enc_tgt.width, (unsigned long)ST.enc_tgt.height, s,
                    ST.vp[0], ST.vp[1], ST.vp[2], ST.vp[3], ST.sc_on,
                    ST.sc[0], ST.sc[1], ST.sc[2], ST.sc[3]);
        }
    }
}

static int tcprobe_on(void);  // EMBER-TCSTATE probe (defined near glBindTexture)
static int fflog_on(void);    // EMBER-FRESH1 probe (defined near glBindTexture)
static void tc_dump(void);

// H3 fix helpers. Invariant: a slot's staging memory is only reset (used=0, extras dropped)
// after the CB recorded for that slot has completed. Slots rotate once per frame (ST.cb==nil
// marks the first draw of a frame, since begin_pass creates the CB and present nils it), so
// with 3 slots a frame's arena cannot be rewritten until its CB is at least 2 frames done —
// and arena_begin_frame waits on that CB explicitly, so even a lagging GPU cannot be overrun.
static void arena_begin_frame(void) {
    if (ST.cb) return;  // mid-frame: keep suballocating from the current slot
    ST.arena_cur = (ST.arena_cur + 1) % ARENA_SLOTS;
    ArenaSlot *s = &ST.arena[ST.arena_cur];
    if (s->cb) {
        [s->cb waitUntilCompleted];
        s->cb = nil;
    }
    s->used = 0;
    [s->extra removeAllObjects];
    ST.arena_active = 1;
}

static id<MTLBuffer> arena_alloc(NSUInteger bytes, NSUInteger *off_out) {
    ArenaSlot *s = &ST.arena[ST.arena_cur];
    if (!s->buf) s->buf = [ST.dev newBufferWithLength:ARENA_BYTES options:MTLResourceStorageModeShared];
    NSUInteger aligned = (bytes + 255) & ~(NSUInteger)255;  // 256B: safe vertex-buffer offset alignment
    if (s->buf && s->used + aligned <= ARENA_BYTES) {
        *off_out = s->used;
        s->used += aligned;
        return s->buf;
    }
    // oversized for (the rest of) this frame: dedicated buffer, retained until the slot's CB completes
    id<MTLBuffer> b = [ST.dev newBufferWithLength:bytes ? bytes : 1 options:MTLResourceStorageModeShared];
    if (!s->extra) s->extra = [[NSMutableArray alloc] init];
    [s->extra addObject:b];
    *off_out = 0;
    return b;
}

// FF (prog 0) sampling-unit convention: GL fixed-function texturing samples the texture bound to
// the enabled texture unit(s). Rule (one mechanism for UVs + texture + sampler below): exactly one
// unit with GL_TEXTURE_2D enabled -> that unit; multiple enabled -> unit0 (pre-existing approximation);
// none enabled -> identity (white 1x1 sample, fragment = vertex colour — the fg287 big QUADS batches
// run mask=0/tc-off, so binding any texture at UV(0,0) multiplied their colours by a black texel).
static int ff_unit(void) {
    int found = -1, n = 0;
    for (int i = 0; i < MAXUNITS; i++)
        if (ST.tex2d_on[i]) { found = i, n++; }
    return n == 1 ? found : 0;
}
static int ff_unit_mask(void) {
    int m = 0;
    for (int i = 0; i < MAXUNITS; i++)
        if (ST.tex2d_on[i]) m |= 1 << i;
    return m;
}

// QWEN-PERF2 item 2 (perf-audit): zero only the USED prefix of a uniform blob instead of the full
// 4 KB stack array per draw. blob_v/blob_f (gltrans.c) pack every uniform with off >= 0 into
// [0, blob) contiguously (16-aligned, proj/mv appended for the vertex stage), so the used prefix
// covers every memcpy below; the 32-byte floor keeps the GLTRACE blob probes (fb[0..5]) reading
// defined zeros. NOITAFORGE_NOUNI0 restores the old full zero-init for A/B.
static void zero_blob(float *b, GLsizei used) {
    if (gl_dbg_nouni0) {
        memset(b, 0, 1024 * sizeof(float));
        return;
    }
    GLsizei z = used < 32 ? 32 : used;
    if (z > 1024 * (GLsizei)sizeof(float)) z = 1024 * (GLsizei)sizeof(float);
    memset(b, 0, z * sizeof(float));
}

static void draw_prims(GLenum mode, GLint first, GLsizei count) {
    if (!ST.layer || count <= 0) return;
    if (gl_dbg_dtrace)  // QWEN-FLICKER2: census of every issued draw (drawable + FBO), before the PSO
        fprintf(stderr, "glmetal: dtrace f=%ld prog=%u mode=%#x first=%d n=%d fbo=%u\n", ST.present_n,  // lookup so
                ST.cur_prog, mode, first, count, (unsigned)ST.cur_fbo);  // drops stay visible in the census
    if (gl_dbg_ptime && !ST.cb)  // QWEN-PERF2: frame boundary (cb nil until this frame's first pass)
        g_ptime_stg = g_ptime_idx = 0;  // reset last-frame staging / index-build timers
    Prog *p = prog_of(ST.cur_prog);
    Tex *ft = cur_target();
    id<MTLRenderPipelineState> pso = pso_for(p, ft ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatBGRA8Unorm);
    if (!pso) {  // QWEN-FLK: silent draw drop would leave recycled drawable content on screen
        static int pn_;
        if (gl_dbg_flk && pn_++ < 20)
            fprintf(stderr, "glmetal: flk NOPSO frame=%ld prog=%u n=%d fbo=%u\n", ST.present_n, ST.cur_prog, count,
                    ST.cur_fbo);
        return;
    }
    GLsizei need = count * 16;
    arena_begin_frame();  // H3: first draw of a frame selects+fences an arena slot; later draws suballocate
    NSUInteger voff = 0;
    id<MTLBuffer> vbuf = arena_alloc((NSUInteger)need * sizeof(float), &voff);
    float *st = (float *)((char *)vbuf.contents + voff);
    int ffU = ff_unit();  // EMBER-FRESH1: single enabled-texture-unit selection (see ff_unit)
    if (gl_dbg_flk && !ft && !gl_dbg_rt) {  // QWEN-FLK: per drawable draw, full clip/blend/texture state
        gl_dbg_flk_ddraw++;
        gl_dbg_flk_dverts += count;
        fprintf(stderr,
                "glmetal: flk draw f=%ld prog=%u mode=%#x first=%d n=%d vp=%d,%d,%d,%d sc=%d %d,%d,%d,%d "
                "bl=%d sf=%#x df=%#x sb=%#x db=%#x mask=%#x tex=%u\n",
                ST.present_n, ST.cur_prog, mode, first, count, ST.vp[0], ST.vp[1], ST.vp[2], ST.vp[3], ST.sc_on,
                ST.sc[0], ST.sc[1], ST.sc[2], ST.sc[3], ST.blend_on, ST.sf, ST.df, ST.sb, ST.db, ff_unit_mask(),
                ST.tex_bind[ffU]);
    }
    if (gl_dbg_h5) h5_probe();  // QWEN-PERF2 carryover (c): VBO-offset exposure census
    // QWEN-PERF2 item 3: default path hoists the draw-invariant per-attribute setup out of the
    // per-vertex loop (attr_setup above); NOITAFORGE_NOHOIST restores the legacy per-vertex
    // read_attr loop for A/B, and NOITAFORGE_MTL_STGSPEC further specializes the per-slot loops
    // (stg_stage). Identical outputs by construction; STGVERIFY byte-compares the paths
    // on live draws. Timing wrap feeds the PTIME stg_ms field (item 4 evidence base).
    double g_t0 = gl_dbg_ptime ? CACurrentMediaTime() : 0;
    if (gl_dbg_nohoist) {
        for (GLsizei i = 0; i < count; i++) {
            float *d = st + (size_t)i * 16;
            read_attr(&ST.vao, ST.arr_buf, first + i, d);
            read_attr(&ST.ca, ST.arr_buf, first + i, d + 4);
            // FF (prog 0) texcoords come from the enabled sampling unit's texcoord array (ff_unit);
            // when that array is off, read_attr yields GL generation (0,0,0,1) as before. The prior
            // client-active-unit selection was inert here (cur_client array off at fg287 draws).
            // Translated shaders use units 0/1 strictly.
            read_attr(!p ? &ST.tc[ffU] : &ST.tc[0], ST.arr_buf, first + i, d + 8);
            read_attr(&ST.tc[1], ST.arr_buf, first + i, d + 12);
        }
    } else {
        AttrS a_pos, a_col, a_tc0, a_tc1;
        attr_setup(&ST.vao, ST.arr_buf, &a_pos);
        attr_setup(&ST.ca, ST.arr_buf, &a_col);
        // FF (prog 0) texcoords come from the enabled sampling unit's texcoord array (ff_unit);
        // when that array is off, attr_read yields GL generation (0,0,0,1) exactly as read_attr did.
        attr_setup(!p ? &ST.tc[ffU] : &ST.tc[0], ST.arr_buf, &a_tc0);
        attr_setup(&ST.tc[1], ST.arr_buf, &a_tc1);
        if (gl_dbg_stgspec)
            stg_stage(count, first, st, &a_pos, &a_col, &a_tc0, &a_tc1);
        else {
            for (GLsizei i = 0; i < count; i++) {
                float *d = st + (size_t)i * 16;
                attr_read(&a_pos, first + i, d);
                attr_read(&a_col, first + i, d + 4);
                attr_read(&a_tc0, first + i, d + 8);
                attr_read(&a_tc1, first + i, d + 12);
            }
        }
        if (gl_dbg_stgver) stg_verify(count, first, st, ffU, p ? (int)p->id : 0);
    }
    if (gl_dbg_ptime) g_ptime_stg += CACurrentMediaTime() - g_t0;
    if (GLTRACE && ft && ST.cur_fbo == 287) {  // EMBER-FG287 probe: why do draws to fg287 land nothing?
        static int f4;
        if ((f4++ % 37) == 0 || count > 1000) {
            if (count > 1000 && tcprobe_on()) {  // EMBER-TCSTATE: dump ring before big batches (throttled)
                static int d287;
                if ((d287++ % 20) == 0) {
                    fprintf(stderr, "glmetal: tcdump before big fg287 draw n=%d\n", count);
                    tc_dump();
                }
            }
            fprintf(stderr,
                    "glmetal: fg287 prog=%u mode=%#x n=%d arr_buf=%u vao(on=%d ptr=%p str=%d) ca(on=%d ptr=%p) "
                    "tc0(on=%d ptr=%p) tc1(on=%d ptr=%p) ffu=%d mask=%#x tcF(on=%d ptr=%p str=%d) cur_client=%u "
                    "sc_on=%d sc=%d,%d,%d,%d mid=(%.1f,%.1f) last=(%.1f,%.1f) uv0=(%.3f,%.3f) uvMid=(%.3f,%.3f)\n",
                    ST.cur_prog, mode, count, ST.arr_buf, ST.vao.on, ST.vao.ptr, ST.vao.stride, ST.ca.on, ST.ca.ptr,
                    ST.tc[0].on, ST.tc[0].ptr, ST.tc[1].on, ST.tc[1].ptr, ffU, ff_unit_mask(), ST.tc[ffU].on,
                    ST.tc[ffU].ptr, ST.tc[ffU].stride, ST.cur_client, ST.sc_on, ST.sc[0], ST.sc[1], ST.sc[2], ST.sc[3],
                    count > 2 ? st[(size_t)(count / 2) * 16] : 0, count > 2 ? st[(size_t)(count / 2) * 16 + 1] : 0,
                    count > 3 ? st[(size_t)(count - 4) * 16] : 0, count > 3 ? st[(size_t)(count - 4) * 16 + 1] : 0,
                    st[8], st[9], count > 2 ? st[(size_t)(count / 2) * 16 + 8] : 0,
                    count > 2 ? st[(size_t)(count / 2) * 16 + 9] : 0);
            if (p)
                for (int i = 0; i < p->ir.n_uniforms; i++)
                    if (p->ir.uniforms[i].type == TY_SAMP) {
                        GLuint bt = ST.tex_bind[p->usamp[p->ir.uniforms[i].loc]];
                        Tex *tt = tex_of(bt);
                        fprintf(stderr, "glmetal: fg287 samp slot=%d unit=%d texid=%u rec=%dx%d\n",
                                p->ir.uniforms[i].slot, p->usamp[p->ir.uniforms[i].loc], bt, tt ? tt->w : 0,
                                tt ? tt->h : 0);
                    }
            else
                fprintf(stderr,
                        "glmetal: fg287 FF ffu=%d mask=%#x fftex=%u tcF.on=%d unit0tex=%u cur_bind=%u curtex=%u\n",
                        ffU, ff_unit_mask(), ST.tex_bind[ffU], ST.tc[ffU].on, ST.tex_bind[0], ST.cur_bind,
                        ST.tex_bind[ST.cur_bind]);
        }
    }
    if (!p && fflog_on()) {  // EMBER-FRESH1: prog0 draws with FF selection state (small: every 3rd; batches: all)
        static int fln;
        if ((count <= 8 && (fln++ % 3) == 0) || count > 8) {
            float xmin = 1e30f, xmax = -1e30f, ymin = 1e30f, ymax = -1e30f;
            float umin = 1e30f, umax = -1e30f, vmin = 1e30f, vmax = -1e30f;
            float cmin[4] = {1e30f, 1e30f, 1e30f, 1e30f}, cmax[4] = {-1e30f, -1e30f, -1e30f, -1e30f};
            for (GLsizei i = 0; i < count; i++) {
                float x = st[(size_t)i * 16], y = st[(size_t)i * 16 + 1];
                if (x < xmin) xmin = x;
                if (x > xmax) xmax = x;
                if (y < ymin) ymin = y;
                if (y > ymax) ymax = y;
                float u = st[(size_t)i * 16 + 8], v = st[(size_t)i * 16 + 9];
                if (u < umin) umin = u;
                if (u > umax) umax = u;
                if (v < vmin) vmin = v;
                if (v > vmax) vmax = v;
                for (int k = 0; k < 4; k++) {
                    float c = st[(size_t)i * 16 + 4 + k];
                    if (c < cmin[k]) cmin[k] = c;
                    if (c > cmax[k]) cmax[k] = c;
                }
            }
            fprintf(stderr,
                    "glmetal: fflog frame=%ld fbo=%u mode=%#x n=%d mask=%#x white=%d fftex=%u tcF.on=%d blend_on=%d "
                    "sf=%#x df=%#x sb=%#x db=%#x binds=%u,%u,%u,%u pos=[%.1f..%.1f]x[%.1f..%.1f] colR=[%.3f..%.3f] colG=[%.3f..%.3f] "
                    "colB=[%.3f..%.3f] colA=[%.3f..%.3f] uv=[%.3f..%.3f]x[%.3f..%.3f]\n",
                    ST.present_n, ST.cur_fbo, mode, count, ff_unit_mask(),
                    !ff_unit_mask() || ST.tex_bind[ffU] == 0, ST.tex_bind[ffU],
                    ST.tc[ffU].on, ST.blend_on, ST.sf, ST.df, ST.sb, ST.db, ST.tex_bind[0], ST.tex_bind[1],
                    ST.tex_bind[2], ST.tex_bind[3], xmin, xmax, ymin, ymax, cmin[0], cmax[0],
                    cmin[1], cmax[1], cmin[2], cmax[2], cmin[3], cmax[3], umin, umax, vmin, vmax);
        }
    }
    if (GLTRACE && p && p->id == 24) {  // EMBER-TCSTATE probe: prog24 layer draws (stars/parallax) — UV range + tc state + blend
        static int p24n;
        if ((p24n++ % 37) == 0) {
            float umin0 = 1e30f, umax0 = -1e30f, umin1 = 1e30f, umax1 = -1e30f, camin = 1e30f, camax = -1e30f;
            float pxmin = 1e30f, pxmax = -1e30f, pymin = 1e30f, pymax = -1e30f;  // EMBER-FRESH1: pos range (band ID)
            float crmin[3] = {1e30f, 1e30f, 1e30f}, crmax[3] = {-1e30f, -1e30f, -1e30f};
            float nxmin = 1e30f, nxmax = -1e30f, nymin = 1e30f, nymax = -1e30f;
            for (GLsizei i = 0; i < count; i++) {
                float u0 = st[(size_t)i * 16 + 8], v0 = st[(size_t)i * 16 + 9];
                if (u0 < umin0) umin0 = u0;
                if (u0 > umax0) umax0 = u0;
                if (v0 < umin1) umin1 = v0;
                if (v0 > umax1) umax1 = v0;
                float ca = st[(size_t)i * 16 + 7];
                if (ca < camin) camin = ca;
                if (ca > camax) camax = ca;
                float px = st[(size_t)i * 16], py = st[(size_t)i * 16 + 1];
                if (px < pxmin) pxmin = px;
                if (px > pxmax) pxmax = px;
                if (py < pymin) pymin = py;
                if (py > pymax) pymax = py;
                for (int k = 0; k < 3; k++) {  // EMBER-FRESH1: vertex RGB ranges (band tint ID)
                    float c = st[(size_t)i * 16 + 4 + k];
                    if (c < crmin[k]) crmin[k] = c;
                    if (c > crmax[k]) crmax[k] = c;
                }
                {  // EMBER-FRESH1: NDC rect via proj*mv (screen-space coverage for band/slab ID)
                    float vv[4] = {px, py, st[(size_t)i * 16 + 2], 1.0f}, mv4[4] = {0}, cp4[4] = {0};
                    for (int r = 0; r < 4; r++)
                        mv4[r] = ST.mv[0 * 4 + r] * vv[0] + ST.mv[1 * 4 + r] * vv[1] + ST.mv[2 * 4 + r] * vv[2] +
                                 ST.mv[3 * 4 + r] * vv[3];
                    for (int r = 0; r < 4; r++)
                        cp4[r] = ST.proj[0 * 4 + r] * mv4[0] + ST.proj[1 * 4 + r] * mv4[1] +
                                 ST.proj[2 * 4 + r] * mv4[2] + ST.proj[3 * 4 + r] * mv4[3];
                    float iw = cp4[3] ? 1.0f / cp4[3] : 1.0f, nx = cp4[0] * iw, ny = cp4[1] * iw;
                    if (nx < nxmin) nxmin = nx;
                    if (nx > nxmax) nxmax = nx;
                    if (ny < nymin) nymin = ny;
                    if (ny > nymax) nymax = ny;
                }
            }
            const char *snm = "?";
            GLuint stx = 0;
            int sunit = -1;
            for (int i = 0; i < p->ir.n_uniforms; i++)
                if (p->ir.uniforms[i].type == TY_SAMP) {
                    snm = p->ir.uniforms[i].name;
                    sunit = p->usamp[p->ir.uniforms[i].loc];
                    stx = ST.tex_bind[sunit];
                    break;
                }
            Tex *stt = tex_of(stx);
            fprintf(stderr,
                    "glmetal: prog24layer frame=%ld fbo=%u n=%d samp=%s unit=%d texid=%u rec=%dx%d uv0=[%.3f..%.3f]x[%.3f..%.3f] "
                    "pos=[%.1f..%.1f]x[%.1f..%.1f] "
                    "tc0.on=%d tc1.on=%d cur_client=%d blend_on=%d sf=%#x df=%#x sb=%#x db=%#x eq=%#x/%#x "
                    "sampstate(min=%#x mag=%#x ws=%#x wt=%#x) colA=[%.3f..%.3f] colRGB=[%.3f..%.3f,%.3f..%.3f,%.3f..%.3f] "
                    "ndc=[%.3f..%.3f]x[%.3f..%.3f]\n",
                    ST.present_n, ST.cur_fbo, count, snm, sunit, stx, stt ? stt->w : 0, stt ? stt->h : 0, umin0, umax0, umin1, umax1,
                    pxmin, pxmax, pymin, pymax,
                    ST.tc[0].on, ST.tc[1].on, ST.cur_client, ST.blend_on, ST.sf, ST.df, ST.sb, ST.db, ST.eq_rgb, ST.eq_alpha,
                    sunit >= 0 ? ST.minf[sunit] : 0, sunit >= 0 ? ST.magf[sunit] : 0, sunit >= 0 ? ST.ws[sunit] : 0,
                    sunit >= 0 ? ST.wt[sunit] : 0, camin, camax, crmin[0], crmax[0], crmin[1], crmax[1], crmin[2],
                    crmax[2], nxmin, nxmax, nymin, nymax);
            static int p24d;
            if (tcprobe_on() && p24d++ < 3) tc_dump();
        }
    }
    static int dn;
    if (GLTRACE && (dn++ % 499) == 0) {  // EMBER-FIX probe: sampled trace (was first-24-ever, expires long before menu)
        float v[4] = {st[0], st[1], st[2], st[3]};
        float clip[4] = {0};
        for (int r = 0; r < 4; r++)
            for (int c = 0; c < 4; c++) {
                double s = 0;
                for (int k = 0; k < 4; k++) s += ST.proj[k * 4 + r] * ST.mv[c * 4 + k];
                float m[4] = {0};
                for (int c2 = 0; c2 < 4; c2++) m[c2] = (float)s;
                (void)m;
                clip[r] = (float)(ST.proj[0 * 4 + r] * v[0] + ST.proj[1 * 4 + r] * v[1] + ST.proj[2 * 4 + r] * v[2] +
                                   ST.proj[3 * 4 + r] * v[3]);
            }
        (void)clip;
        float mvv[4] = {0};
        for (int r = 0; r < 4; r++)
            mvv[r] = ST.mv[0 * 4 + r] * v[0] + ST.mv[1 * 4 + r] * v[1] + ST.mv[2 * 4 + r] * v[2] + ST.mv[3 * 4 + r] * v[3];
        float cp[4] = {0};
        for (int r = 0; r < 4; r++)
            cp[r] = ST.proj[0 * 4 + r] * mvv[0] + ST.proj[1 * 4 + r] * mvv[1] + ST.proj[2 * 4 + r] * mvv[2] +
                    ST.proj[3 * 4 + r] * mvv[3];
        TRACE("draw v0=(%.1f %.1f) v1=(%.1f %.1f) v2=(%.1f %.1f) prog=%u mode=%#x first=%d n=%d fbo=%d vp=%d,%d,%d,%d arr=%u "
              "ndc=(%.2f %.2f %.2f) w=%.2f",
              st[0], st[1], count > 1 ? st[16] : 0, count > 1 ? st[17] : 0, count > 2 ? st[32] : 0,
              count > 2 ? st[33] : 0, ST.cur_prog, mode, first, count, (int)ST.cur_fbo, ST.vp[0], ST.vp[1], ST.vp[2],
              ST.vp[3], ST.arr_buf, cp[0] / (cp[3] ? cp[3] : 1), cp[1] / (cp[3] ? cp[3] : 1),
              cp[2] / (cp[3] ? cp[3] : 1), cp[3]);  // EMBER-FIX probe: vp/first/v1v2 fields added
    }
    if (gl_dbg_flkcen && !ft && !gl_dbg_rt) {  // EMBER-FLICKER: staged-state census, dialog-glyph family
        gl_dbg_flkcen_ndraw++;               // (prog0 draws under dialog scissor 76,80,1136,569). No readback/stall.
        if (!p && ST.sc_on && ST.sc[0] == 76 && ST.sc[1] == 80 && ST.sc[2] == 1136 && ST.sc[3] == 569) {
            gl_dbg_flkcen_dlg_n++;
            int cffwhite = !ff_unit_mask() || ST.tex_bind[ffU] == 0;
            Tex *ct = cffwhite ? NULL : tex_of(ST.tex_bind[ffU]);
            unsigned long long h = gl_dbg_flkcen_hash;
            unsigned long long mix = (unsigned long long)(mode * 31u + first * 7u + count) * 1099511628211ull;
            mix ^= (unsigned long long)ffU * 31u + (unsigned long long)ff_unit_mask() * 17u +
                   (unsigned long long)ST.tex_bind[ffU] * 13u + (unsigned long long)(uintptr_t)(ct && ct->t ? ct->t : nil) +
                   (unsigned long long)(uintptr_t)sampler_for(ct, ffU) * 3u +
                   (unsigned long long)(uintptr_t)pso * 7u +
                   (unsigned long long)ST.sf * 5u + (unsigned long long)ST.df * 7u + (unsigned long long)ST.sb * 11u +
                   (unsigned long long)ST.db * 13u + (unsigned long long)(ST.blend_on ? 1 : 0) * 19u +
                   (unsigned long long)ST.eq_rgb * 23u + (unsigned long long)ST.eq_alpha * 29u +
                   (unsigned long long)(ST.vp[0] * 31 + ST.vp[1] * 7 + ST.vp[2] * 13 + ST.vp[3] * 17) +
                   (unsigned long long)(ST.sc_on * 3 + ST.sc[0] * 5 + ST.sc[1] * 11 + ST.sc[2] * 7 + ST.sc[3] * 13);
            h ^= mix + 0x9e3779b97f4a7c15ull + (h << 6) + (h >> 2);
            for (int k = 0; k < 16; k++) {  // proj/mv state at draw time (not in staged verts)
                uint32_t bits;
                float fv[2] = {ST.proj[k], ST.mv[k]};
                for (int q = 0; q < 2; q++) {
                    memcpy(&bits, &fv[q], 4);
                    h ^= (unsigned long long)bits + 0x9e3779b97f4a7c15ull + (h << 6) + (h >> 2);
                }
            }
            for (int k = 0; k < 4; k++) {  // blend colour constant
                uint32_t bits;
                memcpy(&bits, &ST.bcol[k], 4);
                h ^= (unsigned long long)bits + 0x9e3779b97f4a7c15ull + (h << 6) + (h >> 2);
            }
            float amax = -1e30f;
            for (GLsizei i = 0; i < count; i++) {
                float *d = st + (size_t)i * 16;
                if (d[7] > amax) amax = d[7];
                for (int k = 0; k < 16; k++) {
                    uint32_t bits;
                    memcpy(&bits, &d[k], 4);
                    h ^= (unsigned long long)bits + 0x9e3779b97f4a7c15ull + (h << 6) + (h >> 2);
                }
            }
            if (amax <= 0.01f) gl_dbg_flkcen_alpha0++;
            gl_dbg_flkcen_hash = h;
        }
    }
    begin_pass(ft ? ft->t : nil);
    [ST.enc setRenderPipelineState:pso];
    [ST.enc setBlendColorRed:ST.bcol[0] green:ST.bcol[1] blue:ST.bcol[2] alpha:ST.bcol[3]];  // glBlendColor constant
    [ST.enc setVertexBuffer:vbuf offset:voff atIndex:0];  // H3: arena suballocation (offset = cursor)
    // uniform blobs laid out by the translator's IR offsets
    GLsizei vsz = p ? p->ir.blob_v : 128;
    float vb[1024];
    zero_blob(vb, vsz);  // QWEN-PERF2 item 2: used prefix only (was full 4 KB zero-init)
    if (p) {
        for (int i = 0; i < p->ir.n_uniforms; i++) {
            GlUniform *u = &p->ir.uniforms[i];
            if (u->off[0] < 0) continue;
            GLsizei nb = vec_bytes(u->type);
            if (nb > (GLsizei)sizeof(p->uval[0])) nb = (GLsizei)sizeof(p->uval[0]);  // never read past the uval row (mat3/mat4)
            memcpy((char *)vb + u->off[0], p->uval[u->loc], nb);
        }
        memcpy((char *)vb + p->ir.off_proj, ST.proj, 64);
        memcpy((char *)vb + p->ir.off_mv, ST.mv, 64);
        // FBO targets only: flip proj row-1 at write time so framebuffer storage is GL-ordered
        // (memory row 0 = image bottom). Render-target textures then sample correctly with
        // unchanged GL UVs at every hop (prog204/mids/FF composite); drawable draws and uploaded
        // textures are unaffected. (Former unconditional flip here was wrong: it flipped those too.)
        if (ft)
            for (int c = 0; c < 4; c++) *(float *)((char *)vb + p->ir.off_proj + c * 16 + 4) *= -1;
    } else {
        memcpy(vb, ST.proj, 64);
        memcpy(vb + 16, ST.mv, 64);  // vb is float*: +16 floats = 64 bytes = offsetof(u_mv). Correct as-is (unlike the IR byte-offset H1 above).
        if (ft) vb[1] = -vb[1], vb[5] = -vb[5], vb[9] = -vb[9], vb[13] = -vb[13];  // FBO write flip, as above
    }
    [ST.enc setVertexBytes:vb length:vsz atIndex:1];
    set_viewport();
    if (p) {
        GLsizei fsz = p->ir.blob_f;
        float fb[1024];
        zero_blob(fb, fsz);  // QWEN-PERF2 item 2: used prefix only (blob_f can be 0; floor 32B for probes)
        for (int i = 0; i < p->ir.n_uniforms; i++) {
            GlUniform *u = &p->ir.uniforms[i];
            if (u->off[1] < 0) continue;
            GLsizei nb = vec_bytes(u->type);
            if (nb > (GLsizei)sizeof(p->uval[0])) nb = (GLsizei)sizeof(p->uval[0]);  // never read past the uval row (mat3/mat4)
            memcpy((char *)fb + u->off[1], p->uval[u->loc], nb);
        }
        [ST.enc setFragmentBytes:fb length:fsz atIndex:1];
        if (GLTRACE && p->id == 204) {  // EMBER-POSTCHAIN probe: prog204 uniform values + blob slots
            static int u204;
            if ((u204++ % 997) == 0)
                for (int i = 0; i < p->ir.n_uniforms; i++) {
                    GlUniform *uu = &p->ir.uniforms[i];
                    if (uu->off[1] < 0) continue;
                    fprintf(stderr, "glmetal: prog204 uni %s ty=%d loc=%d off=%d uval=%.4f,%.4f,%.4f,%.4f blob=%.4f,%.4f,%.4f,%.4f\n",
                            uu->name, uu->type, uu->loc, uu->off[1], p->uval[uu->loc][0], p->uval[uu->loc][1],
                            p->uval[uu->loc][2], p->uval[uu->loc][3], fb[uu->off[1] / 4], fb[uu->off[1] / 4 + 1],
                            fb[uu->off[1] / 4 + 2], fb[uu->off[1] / 4 + 3]);
                }
        }
        for (int i = 0; i < p->ir.n_uniforms; i++) {
            GlUniform *u = &p->ir.uniforms[i];
            if (u->type != TY_SAMP) continue;
            Tex *t = tex_of(ST.tex_bind[p->usamp[u->loc]]);
            if (gl_dbg_sampzero) {  // QWEN-PERF2 carryover (a): unbound-sampler census on prog paths
                g_sz_binds++;
                GLuint bt = ST.tex_bind[p->usamp[u->loc]];
                if (!bt || !t) {
                    g_sz_unbound++;
                    static GLuint sp2[64], sl2[64];
                    static int n2;
                    int dup = 0;
                    for (int k = 0; k < n2; k++)
                        if (sp2[k] == p->id && sl2[k] == (GLuint)u->loc) {
                            dup = 1;
                            break;
                        }
                    if (!dup && n2 < 64) {
                        sp2[n2] = p->id;
                        sl2[n2] = (GLuint)u->loc;
                        n2++;
                        fprintf(stderr, "glmetal: sampzero prog=%u slot=%d loc=%d unit=%d tex=%u fbo=%u frame=%ld\n",
                                p->id, u->slot, u->loc, p->usamp[u->loc], bt, (unsigned)ST.cur_fbo, (long)ST.present_n);
                    }
                }
            }
            static int sn;
            if (GLTRACE && sn++ < 12) {
                TRACE("bind samp slot=%d loc=%d unit=%d texid=%u got=%d w=%d h=%d", u->slot, u->loc,
                      p->usamp[u->loc], ST.tex_bind[p->usamp[u->loc]], t != 0 && t->t != nil, t ? t->w : 0,
                      t ? t->h : 0);
                TRACE("frag blob: %.3f %.3f %.3f %.3f | %.3f %.3f", fb[0], fb[1], fb[2], fb[3], fb[4], fb[5]);
                for (int i = 0; i < p->ir.n_uniforms && i < 6; i++) {
                    GlUniform *uu = &p->ir.uniforms[i];
                    if (uu->off[1] < 0) continue;
                    TRACE("  funi %s ty=%d loc=%d off=%d val=%.3f %.3f", uu->name, uu->type, uu->loc, uu->off[1],
                          p->uval[uu->loc][0], p->uval[uu->loc][1]);
                }
            }
            {  // EMBER-POSTCHAIN probe: composite sampler bindings (any bind of an FBO texture, plus sampled others)
                static int psn;
                GLuint btex = ST.tex_bind[p->usamp[u->loc]];
                int isfbo = 0;
                if (btex && GLTRACE)  // the TSLOTS isfbo scan feeds only the trace line: never pay it per draw
                    for (int i = 0; i < TSLOTS; i++)
                        if (TB.fbo[i].id && TB.fbo[i].tex == btex) { isfbo = TB.fbo[i].id; break; }
                int wantprog = (p->id == 204 || p->id == 180 || p->id == 192 || p->id == 156 || p->id == 60);
                if (GLTRACE && ((isfbo && (psn++ % 97) == 0) || (wantprog && (psn++ % 97) == 0) || (!ft && (psn++ % 997) == 0)))
                    fprintf(stderr,
                            "glmetal: postsamp prog=%u slot=%d unit=%d texid=%u fbo=%d rec=%dx%d actual=%lux%lu "
                            "uval=%.4f,%.4f,%.4f,%.4f\n",
                            p->id, u->slot, p->usamp[u->loc], btex, isfbo, t ? t->w : 0,
                            t ? t->h : 0, t && t->t ? (unsigned long)t->t.width : 0UL,
                            t && t->t ? (unsigned long)t->t.height : 0UL, p->uval[u->loc][0], p->uval[u->loc][1],
                            p->uval[u->loc][2], p->uval[u->loc][3]);
            }
            [ST.enc setFragmentTexture:t && t->t ? t->t : ST.dummy atIndex:u->slot];
            [ST.enc setFragmentSamplerState:sampler_for(t, p->usamp[u->loc]) atIndex:u->slot];
        }
    } else {
        // EMBER-FRESH1: FF samples tex_bind[ffU] (single enabled unit; multiple -> unit0) — same unit
        // whose texcoord array staged UVs above; sampler state likewise from ffU. White identity when
        // no unit is enabled (mask 0: fg287 terrain batches) OR the enabled unit has no texture bound
        // (tex_bind==0: menu star batch in its enabled phase; host-GL default-texture sample is white,
        // GL control census stable — black dummy there made stars toggle every ~377 frames).
        int ffwhite = !ff_unit_mask() || ST.tex_bind[ffU] == 0;
        Tex *t = ffwhite ? NULL : tex_of(ST.tex_bind[ffU]);
        {
            static int ffn;
            int isfbo = 0;
            if (ST.tex_bind[ffU] && GLTRACE)  // trace-only isfbo scan (see the prog path above)
                for (int i = 0; i < TSLOTS; i++)
                    if (TB.fbo[i].id && TB.fbo[i].tex == ST.tex_bind[ffU]) { isfbo = TB.fbo[i].id; break; }
            if (GLTRACE && (ffU != 0 || isfbo || ST.tex_bind[ST.cur_bind] != ST.tex_bind[ffU] || ST.cur_fbo == 287) &&
                (ffn++ % 37) == 0)
                fprintf(stderr,
                        "glmetal: ffsamp ffu=%d mask=%#x fftex=%u white=%d tcF.on=%d isfbo=%d cur_bind=%d unit0tex=%u "
                        "unitcurtex=%u target_fbo=%u\n",
                        ffU, ff_unit_mask(), ST.tex_bind[ffU], ffwhite, ST.tc[ffU].on, isfbo, ST.cur_bind,
                        ST.tex_bind[0], ST.tex_bind[ST.cur_bind], ST.cur_fbo);
        }
        [ST.enc setFragmentTexture:t && t->t ? t->t : (ffwhite ? ST.white : ST.dummy) atIndex:0];
        [ST.enc setFragmentSamplerState:sampler_for(t, ffU) atIndex:0];
    }
    {
        extern long gl_dbg_ndraw, gl_dbg_npso;
        gl_dbg_ndraw++;
        if (ft) gl_probe_fbo_draws++;  // EMBER-POSTCHAIN probe counter
    }
    // staging above is compacted (slot i holds source vertex first+i), so all starts/indices are 0-based
    switch (mode) {
    case GL_TRIANGLES:
        [ST.enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:count];
        break;
    case GL_TRIANGLE_STRIP:
        [ST.enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:count];
        break;
    case GL_QUADS: {  // per-quad triangulation: (4k,4k+1,4k+2)(4k,4k+2,4k+3)
        if (count < 4) break;
        GLsizei in = (count / 4) * 6;
        NSUInteger ioff = 0;
        id<MTLBuffer> ibuf = arena_alloc((NSUInteger)in * sizeof(uint32_t), &ioff);  // H3: arena indices, offset below
        double ti = gl_dbg_ptime ? CACurrentMediaTime() : 0;  // QWEN-PERF2 item 4 evidence: build time
        uint32_t *ix = (uint32_t *)((char *)ibuf.contents + ioff);
        for (GLsizei k = 0; k < count / 4; k++)
            ix[k * 6] = 4 * k, ix[k * 6 + 1] = 4 * k + 1, ix[k * 6 + 2] = 4 * k + 2, ix[k * 6 + 3] = 4 * k,
            ix[k * 6 + 4] = 4 * k + 2, ix[k * 6 + 5] = 4 * k + 3;
        if (gl_dbg_ptime) g_ptime_idx += CACurrentMediaTime() - ti;
        [ST.enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:in indexType:MTLIndexTypeUInt32
                          indexBuffer:ibuf indexBufferOffset:ioff];
        break;
    }
    default:  // GL_TRIANGLE_FAN: Metal has no fan; emit the triangle list
        if (count < 3) break;
        GLsizei in = (count - 2) * 3;
        NSUInteger ioff = 0;
        id<MTLBuffer> ibuf = arena_alloc((NSUInteger)in * sizeof(uint32_t), &ioff);  // H3: arena indices, offset below
        double ti = gl_dbg_ptime ? CACurrentMediaTime() : 0;  // QWEN-PERF2 item 4 evidence: build time
        uint32_t *ix = (uint32_t *)((char *)ibuf.contents + ioff);
        for (GLsizei i = 0; i < count - 2; i++) ix[i * 3] = 0, ix[i * 3 + 1] = i + 1, ix[i * 3 + 2] = i + 2;
        if (gl_dbg_ptime) g_ptime_idx += CACurrentMediaTime() - ti;
        [ST.enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:in indexType:MTLIndexTypeUInt32
                          indexBuffer:ibuf indexBufferOffset:ioff];
        break;
    }
}

static void draw_elements(GLenum mode, GLsizei count, GLenum type, const void *indices, GLint base) {
    (void)mode;
    (void)base;
    if (!ST.layer || count <= 0) return;
    if (gl_dbg_dtrace)  // QWEN-FLICKER2: census of indexed draws (the vertex-staging-gap path)
        fprintf(stderr, "glmetal: dtrace elem f=%ld prog=%u mode=%#x count=%d type=%#x fbo=%u elem=%u arr=%u\n",
                ST.present_n, ST.cur_prog, mode, count, type, (unsigned)ST.cur_fbo, ST.elem_buf, ST.arr_buf);
    {  // QWEN-PERF2 carryover (d): tripwire. This path stages indices but no vertex buffer and no
         // uniforms/samplers — a known trap, decided document-not-implement on census evidence (0
         // DrawElements in every measured run: menu, transition, world; addendum 16 + qwen-perf2).
         // If it ever fires, the draw below reads garbage by construction; make that loud once.
        static int de_warned;
        if (!de_warned) {
            de_warned = 1;
            fprintf(stderr,
                    "glmetal: draw_elements CALLED prog=%u mode=%#x count=%d fbo=%u — no vertex staging/uniforms "
                    "(known gap; see METAL-POC deferred list)\n",
                    ST.cur_prog, mode, count, (unsigned)ST.cur_fbo);
        }
    }
    GLsizei isz = type == GL_UNSIGNED_SHORT ? 2 : 4;
    const uint8_t *ix = (const uint8_t *)indices;
    if ((uintptr_t)indices < 0x100000000ull && (ST.elem_buf || ST.arr_buf)) {
        Buf *b = buf_of(ST.elem_buf ? ST.elem_buf : ST.arr_buf);
        if (b) ix = (const uint8_t *)b->b.contents + (uintptr_t)indices;
    }
    arena_begin_frame();  // H3: same arena lifetime for element indices (vertex staging here remains a known latent gap)
    NSUInteger ioff = 0;
    id<MTLBuffer> ibuf = arena_alloc((NSUInteger)count * sizeof(uint32_t), &ioff);
    uint32_t *dst = (uint32_t *)((char *)ibuf.contents + ioff);
    for (GLsizei i = 0; i < count; i++) dst[i] = type == GL_UNSIGNED_SHORT ? ((const uint16_t *)ix)[i] : ((const uint32_t *)ix)[i];
    (void)isz;
    Prog *p = prog_of(ST.cur_prog);
    Tex *ft = cur_target();
    id<MTLRenderPipelineState> pso = pso_for(p, ft ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatBGRA8Unorm);
    if (!pso) return;
    begin_pass(ft ? ft->t : nil);
    [ST.enc setRenderPipelineState:pso];
    [ST.enc setBlendColorRed:ST.bcol[0] green:ST.bcol[1] blue:ST.bcol[2] alpha:ST.bcol[3]];  // glBlendColor constant
    set_viewport();
    [ST.enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:count indexType:MTLIndexTypeUInt32
                      indexBuffer:ibuf indexBufferOffset:ioff];
}

// ---- context ---------------------------------------------------------------------------
int gl_dbg_clr[4] = {-1, -1, -1, -1};

int gl_metal_init(void) {
    GLTRACE = getenv("NOITAFORGE_GLTRACE") != NULL;
    const char *dc = getenv("NOITAFORGE_GLCLR");
    if (dc && sscanf(dc, "%d,%d,%d,%d", &gl_dbg_clr[0], &gl_dbg_clr[1], &gl_dbg_clr[2], &gl_dbg_clr[3]) == 4)
        for (int i = 0; i < 4; i++) gl_dbg_clr[i] = gl_dbg_clr[i] * 255;
    TB.tex = calloc(TSLOTS, sizeof(Tex));
    TB.fbo = calloc(TSLOTS, sizeof(Fbo));
    TB.buf = calloc(TSLOTS, sizeof(Buf));
    TB.sh = calloc(TSLOTS, sizeof(Shader));
    TB.prog = calloc(TSLOTS, sizeof(Prog));
    if (!TB.tex || !TB.fbo || !TB.buf || !TB.sh || !TB.prog) {
        fprintf(stderr, "glmetal: object tables allocation failed\n");
        return 0;  // main.c resets gl_backend_metal and falls back to host GL
    }
    ST.dev = MTLCreateSystemDefaultDevice();
    if (!ST.dev) {
        fprintf(stderr, "glmetal: no Metal device\n");
        return 0;
    }
    ST.queue = [ST.dev newCommandQueue];
    gl_dbg_noblend = getenv("NOITAFORGE_GLNOBLEND") != NULL;
    gl_dbg_err = getenv("NOITAFORGE_GLERR") != NULL;
    gl_dbg_flk = getenv("NOITAFORGE_FLK") != NULL;
    gl_dbg_flkcen = getenv("NOITAFORGE_FLKCEN") != NULL;
    gl_dbg_dtrace = getenv("NOITAFORGE_DTRACE") != NULL;
    gl_dbg_ptime = getenv("NOITAFORGE_PTIME") != NULL;
    gl_dbg_nobatch = getenv("NOITAFORGE_NOBATCH") != NULL;
    gl_dbg_nouni0 = getenv("NOITAFORGE_NOUNI0") != NULL;    // QWEN-PERF2 A/B: restore full uniform zero-init
    gl_dbg_nohoist = getenv("NOITAFORGE_NOHOIST") != NULL;  // QWEN-PERF2 A/B: restore per-vertex read_attr loop
    gl_dbg_stgver = getenv("NOITAFORGE_STGVERIFY") != NULL; // QWEN-PERF2 probe: dual-path staging memcmp
    gl_dbg_stgspec = getenv("NOITAFORGE_MTL_STGSPEC") != NULL; // specialize the staging loop per attribute kind
    gl_dbg_sampzero = getenv("NOITAFORGE_SAMPZERO") != NULL; // QWEN-PERF2 probe: prog unbound-sampler census
    gl_dbg_ffmulti = getenv("NOITAFORGE_FFMULTI") != NULL;   // QWEN-PERF2 probe: multi-unit enable census
    gl_dbg_h5 = getenv("NOITAFORGE_H5PROBE") != NULL;       // QWEN-PERF2 probe: VBO-offset exposure census
    gl_dbg_subimg = getenv("NOITAFORGE_SUBIMG") != NULL;    // qwen-subq Stage 2: tex_upload sub-dim census
    if (getenv("NOITAFORGE_GLRT")) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                     width:1280
                                                                                    height:720
                                                                                 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        gl_dbg_rt = [ST.dev newTextureWithDescriptor:td];
    }
    MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                 width:1 height:1 mipmapped:NO];
    ST.dummy = [ST.dev newTextureWithDescriptor:dd];
    ST.white = [ST.dev newTextureWithDescriptor:dd];
    {  // opaque white texel: identity multiplier for untextured FF draws (mask==0)
        uint8_t wpx[4] = {255, 255, 255, 255};
        [ST.white replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:wpx bytesPerRow:4];
    }
    id<MTLFunction> v = msl_fn(FF_SRC, "ff_vert"), f = msl_fn(FF_SRC, "ff_frag");
    if (!v || !f) return 0;
    ST.ff_v = v, ST.ff_f = f;
    for (int i = 0; i < MAXUNITS; i++) ST.minf[i] = ST.magf[i] = GL_NEAREST, ST.ws[i] = ST.wt[i] = GL_CLAMP_TO_EDGE;
    ST.sf = GL_ONE, ST.df = GL_ZERO, ST.sb = GL_ONE, ST.db = GL_ZERO;
    ST.eq_rgb = ST.eq_alpha = GL_FUNC_ADD;  // bcol zero-initialised (static ST)
    ST.unpack_align = 4;                    // GL defaults: alignment 4, row_length/skip 0
    ST.clr[0] = ST.clr[1] = ST.clr[2] = 0, ST.clr[3] = 1;
    ST.vp[2] = ST.vp[3] = 0;
    ST.sc[2] = 1280, ST.sc[3] = 720;  // GL default scissor box; unused while sc_on=0
    for (int c = 0; c < 4; c++) {
        ST.mv[c * 4 + c] = 1, ST.proj[c * 4 + c] = 1;
    }
    ST.matrix_mode = GL_PROJECTION;
    return 1;
}

void *gl_metal_create_context(const char *title) {
    NSString *want = [NSString stringWithUTF8String:title ? title : ""];
    NSView *view = nil;
    for (NSWindow *w in [NSApp windows])
        if ([want length] && [[w title] isEqualToString:want]) {
            view = [w contentView];
            break;
        }
    if (!view) view = [[NSApp keyWindow] contentView];
    if (!view) {
        fprintf(stderr, "glmetal: no window titled '%s'\n", title ? title : "");
        return NULL;
    }
    ST.view = view;
    ST.layer = [CAMetalLayer layer];
    ST.layer.device = ST.dev;
    ST.layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    ST.layer.frame = [view bounds];
    ST.layer.contentsScale = [view.window backingScaleFactor] ?: 1;
    [view.layer addSublayer:ST.layer];
    return &ST;
}

void gl_metal_destroy_context(void) {
    if (ST.layer) [ST.layer removeFromSuperlayer];
    ST.layer = nil, ST.view = nil;
}

void gl_metal_present(void) {
    ST.present_n++;  // EMBER-FRESH1 probe frame counter
    if (gl_dbg_flk) {  // QWEN-FLK: frame boundary + what the frame carried to the drawable
        fprintf(stderr, "glmetal: flk present f=%ld ts=%.6f fd=%d ddraw=%ld dverts=%ld drawable=%p cb=%p\n",
                ST.present_n, [NSDate date].timeIntervalSince1970, ST.frame_draws, gl_dbg_flk_ddraw,
                gl_dbg_flk_dverts, (void *)ST.drawable, (void *)ST.cb);
        gl_dbg_flk_ddraw = gl_dbg_flk_dverts = 0;
    }
    if (gl_dbg_flkcen) {  // EMBER-FLICKER: per-present census line (also on early-return presents)
        fprintf(stderr, "glmetal: flkcen f=%ld ts=%.6f ndraw=%ld dlg_n=%ld dlg_hash=%016llx dlg_alpha0=%ld\n",
                ST.present_n, [NSDate date].timeIntervalSince1970, gl_dbg_flkcen_ndraw, gl_dbg_flkcen_dlg_n,
                gl_dbg_flkcen_hash, gl_dbg_flkcen_alpha0);
        gl_dbg_flkcen_ndraw = gl_dbg_flkcen_dlg_n = gl_dbg_flkcen_alpha0 = 0;
        gl_dbg_flkcen_hash = 0;
    }
    static int pn;
    if (GLTRACE && pn++ < 40)
        TRACE("present frame_draws=%d cb=%p layer=%p draws=%ld psos=%ld", ST.frame_draws, ST.cb, ST.layer,
              gl_dbg_ndraw, gl_dbg_npso);
    if (ST.view && ST.layer) {
        NSRect b = [ST.view bounds];
        if (!NSEqualRects([ST.layer frame], b)) [ST.layer setFrame:b];
    }
    if (mt_trace_on() && ST.layer) {  // cont86-letterbox (§3 item 5): Metal layer record at present, change-only
        static NSRect lfr; static double ldw, ldh, lcs; static int lseen;
        NSRect fr = [ST.layer frame];
        double dw2 = ST.layer.drawableSize.width, dh2 = ST.layer.drawableSize.height, cs2 = ST.layer.contentsScale;
        NSRect vb = ST.view ? [ST.view bounds] : NSZeroRect;
        if (!lseen || !NSEqualRects(fr, lfr) || dw2 != ldw || dh2 != ldh || cs2 != lcs) {
            lseen = 1; lfr = fr; ldw = dw2; ldh = dh2; lcs = cs2;
            fprintf(stderr, "[mouse-trace] metal-present frame=(%.0f,%.0f,%.0fx%.0f) drawable=%.0fx%.0f contentsScale=%.2f view=(%.0fx%.0f) vp=(%d,%d,%d,%d)\n",
                    fr.origin.x, fr.origin.y, fr.size.width, fr.size.height, dw2, dh2, cs2, vb.size.width, vb.size.height,
                    ST.vp[0], ST.vp[1], ST.vp[2], ST.vp[3]);
        }
    }
    if (!ST.frame_draws && !pclr_pending(0)) return;  // nothing drawn and no drawable clear pending (FBO pendings persist)
    if (!ST.layer) return;
    if (!ST.cb) begin_pass(nil);  // clear-only flush: consumes pending clear for fbo 0 if present
    if (ST.enc) [ST.enc endEncoding];
    ST.enc_tgt = nil;  // QWEN-PERF1: open encoder closed with the commit
    if (gl_dbg_ptime && (g_ptime_n++ % 60) == 0)  // QWEN-PERF1: encode-phase span (first pass .. commit)
        fprintf(stderr, "glmetal: ptime f=%ld enc_ms=%.2f stg_ms=%.2f idx_ms=%.2f\n", ST.present_n,
                (CACurrentMediaTime() - g_ptime_t0) * 1000.0, g_ptime_stg * 1000.0,
                g_ptime_idx * 1000.0);  // QWEN-PERF2: last frame's staging / index-build spans
    {  // QWEN-PERF2 carryover census summaries (every 600th present; probes only)
        static long perf2_n;
        if ((gl_dbg_sampzero || gl_dbg_ffmulti || gl_dbg_h5 || gl_dbg_subimg) && (++perf2_n % 600) == 0) {
            if (gl_dbg_sampzero)
                fprintf(stderr, "glmetal: sampzero_sum binds=%ld unbound=%ld\n", g_sz_binds, g_sz_unbound);
            if (gl_dbg_ffmulti) fprintf(stderr, "glmetal: ffmulti_sum events=%ld\n", g_fm_multi);
            if (gl_dbg_h5) fprintf(stderr, "glmetal: h5_sum off=%ld mismatched=%ld\n", g_h5_off, g_h5_mis);
            if (gl_dbg_subimg)
                fprintf(stderr, "glmetal: subimg_sum total=%ld offreg=%ld shrink=%ld\n", g_subimg_total,
                        g_subimg_offreg, g_subimg_shrink);
        }
    }
    {  // NOITAFORGE_GPUTIME=1: per-frame GPU busy ms from the committed CB's GPU timestamps;
        // the handler must be attached before commit (the assertion says so loudly)
        static int gt = -1;
        if (gt < 0) gt = getenv("NOITAFORGE_GPUTIME") != NULL;
        if (gt) {
            id<MTLCommandBuffer> cb = ST.cb;
            long pf = ST.present_n;
            [cb addCompletedHandler:^(id<MTLCommandBuffer> done){
                double g0 = cb.GPUStartTime, g1 = cb.GPUEndTime;
                fprintf(stderr, "glmetal: gputime f=%ld gpu_ms=%.2f\n", pf, (g1 > g0) ? (g1 - g0) * 1000.0 : -1.0);
            }];
        }
    }
    [ST.cb commit];
    if (ST.arena_active) {  // H3: this CB now owns the current slot's staging; fence its reuse on completion
        ST.arena[ST.arena_cur].cb = ST.cb;
        ST.arena_active = 0;
    }
    {  // EMBER-POSTCHAIN probe: dump FBO attachment textures when NOITAFORGE_FBODUMP=<dir> is set
        static const char *ddir;
        static int dcount;
        if (!ddir) ddir = getenv("NOITAFORGE_FBODUMP");
        static int pcnt;  // EMBER-POSTCHAIN probe ext: also dump on a present-count cadence (menu-only runs may have <2000 FBO draws)
        // QWEN-FLK ext: NOITAFORGE_FBODUMP_START gates the block on a present index so dumps can
        // be aimed late in a run (e.g. around in-world wand fire); default behaviour unchanged.
        static long dstart = -2;
        if (dstart == -2) {
            const char *ds = getenv("NOITAFORGE_FBODUMP_START");
            dstart = ds && *ds ? atol(ds) : -1;
        }
        if (ddir && (dstart < 0 || ST.present_n >= dstart) && dcount < 12 &&
            (dstart >= 0 ? (pcnt++ % 200) == 0
                         : (gl_probe_fbo_draws >= 2000 || (pcnt++ % 600) == 0))) {
            gl_probe_fbo_draws = 0;
            [ST.cb waitUntilCompleted];
            for (int i = 0; i < TSLOTS; i++) {
                Fbo *f = &TB.fbo[i];
                if (!f->id || !f->tex) continue;
                Tex *t = tex_of(f->tex);
                if (!t || !t->t) continue;
                NSUInteger tw = t->t.width, th = t->t.height;
                if (!tw || !th || tw > 2048 || th > 2048) continue;
                uint8_t *buf = malloc(tw * th * 4);
                if (!buf) continue;
                [t->t getBytes:buf bytesPerRow:tw * 4 fromRegion:MTLRegionMake2D(0, 0, tw, th) mipmapLevel:0];
                double mean = 0, meanA = 0;
                long nz = 0, nzA = 0, tot = 0;
                for (NSUInteger k = 0; k < tw * th; k += 16) {
                    mean += buf[k * 4];
                    meanA += buf[k * 4 + 3];
                    if (buf[k * 4] || buf[k * 4 + 1] || buf[k * 4 + 2]) nz++;
                    if (buf[k * 4 + 3]) nzA++;
                    tot++;
                }
                char path[1024];
                snprintf(path, sizeof path, "%s/fbo%u_tex%u_d%d.ppm", ddir, f->id, f->tex, dcount);
                FILE *pf = fopen(path, "wb");
                if (pf) {
                    fprintf(pf, "P6\n%lu %lu\n255\n", (unsigned long)tw, (unsigned long)th);
                    for (NSUInteger k = 0; k < tw * th; k++) {
                        uint8_t rgb[3] = {buf[k * 4], buf[k * 4 + 1], buf[k * 4 + 2]};
                        fwrite(rgb, 1, 3, pf);
                    }
                    fclose(pf);
                }
                fprintf(stderr,
                        "glmetal: fbodump d%d fbo=%u tex=%u rec=%dx%d actual=%lux%lu meanR=%.1f nzfrac=%.3f meanA=%.1f nzfracA=%.3f\n",
                        dcount, f->id, f->tex, t->w, t->h, (unsigned long)tw, (unsigned long)th, tot ? mean / tot : 0,
                        tot ? (double)nz / tot : 0, tot ? meanA / tot : 0, tot ? (double)nzA / tot : 0);
                free(buf);
            }
            for (int i = 0; i < TSLOTS; i++) {  // EMBER-POSTCHAIN probe ext: dump large regular textures (star layers)
                Tex *t = &TB.tex[i];
                if (!t->id || !t->t || t->w < 800 || t->h < 256) continue;
                NSUInteger tw = t->t.width, th = t->t.height;
                if (!tw || !th || tw > 2048 || th > 2048) continue;
                uint8_t *buf = malloc(tw * th * 4);
                if (!buf) continue;
                [t->t getBytes:buf bytesPerRow:tw * 4 fromRegion:MTLRegionMake2D(0, 0, tw, th) mipmapLevel:0];
                double meanR = 0, meanA = 0;
                long nzR = 0, nzA = 0, tot = 0;
                for (NSUInteger k = 0; k < tw * th; k += 16) {
                    meanR += buf[k * 4];
                    meanA += buf[k * 4 + 3];
                    if (buf[k * 4] || buf[k * 4 + 1] || buf[k * 4 + 2]) nzR++;
                    if (buf[k * 4 + 3]) nzA++;
                    tot++;
                }
                char path[1024];
                snprintf(path, sizeof path, "%s/tex%u_d%d.ppm", ddir, t->id, dcount);
                FILE *pf = fopen(path, "wb");
                if (pf) {
                    fprintf(pf, "P6\n%lu %lu\n255\n", (unsigned long)tw, (unsigned long)th);
                    for (NSUInteger k = 0; k < tw * th; k++) {
                        uint8_t rgb[3] = {buf[k * 4], buf[k * 4 + 1], buf[k * 4 + 2]};
                        fwrite(rgb, 1, 3, pf);
                    }
                    fclose(pf);
                }
                fprintf(stderr, "glmetal: texdump d%d tex=%u rec=%dx%d actual=%lux%lu meanR=%.1f nzRGB=%.3f meanA=%.1f nzA=%.3f\n",
                        dcount, t->id, t->w, t->h, (unsigned long)tw, (unsigned long)th, tot ? meanR / tot : 0,
                        tot ? (double)nzR / tot : 0, tot ? meanA / tot : 0, tot ? (double)nzA / tot : 0);
                free(buf);
            }
            dcount++;
        }
    }
    if (gl_dbg_err) {
        [ST.cb waitUntilCompleted];
        if (ST.cb.error) fprintf(stderr, "glmetal: cb error: %s\n", [[ST.cb.error localizedDescription] UTF8String]);
    }
    if (gl_dbg_flk && ST.drawable) {  // QWEN-FLK ext: dump the PRESENTED drawable texture (ground
                                       // truth for "did our frame carry the full dialog text")
        static long d0 = -2;
        static int dc;
        static long dstride = 30;
        static long dcmax = 24;  // EMBER-FLICKER: NOITAFORGE_FLKDRAWMAX raises the 24-dump cap (-1 = unlimited)
        if (d0 == -2) {
            const char *s = getenv("NOITAFORGE_FLKDRAW");
            d0 = s && *s ? atol(s) : -1;
            const char *st = getenv("NOITAFORGE_FLKDRAWSTRIDE");
            if (st && *st) dstride = atol(st);
            const char *mx = getenv("NOITAFORGE_FLKDRAWMAX");
            if (mx && *mx) dcmax = atol(mx);
        }
        if (d0 >= 0 && ST.present_n >= d0 && (ST.present_n - d0) % dstride == 0 && (dcmax < 0 || dc < dcmax)) {
            id<MTLTexture> dt = ST.drawable.texture;
            NSUInteger tw = dt.width, th = dt.height;
            if (tw && th && tw <= 4096 && th <= 4096) {
                uint8_t *buf = malloc(tw * th * 4);
                if (buf) {
                    [ST.cb waitUntilCompleted];  // drawable contents valid only after the CB runs
                    [dt getBytes:buf bytesPerRow:tw * 4 fromRegion:MTLRegionMake2D(0, 0, tw, th) mipmapLevel:0];
                    char path[1024];
                    snprintf(path, sizeof path, "%s/flkdraw_d%d_p%ld.ppm", getenv("NOITAFORGE_FBODUMP") ?: ".", dc,
                             ST.present_n);
                    FILE *pf = fopen(path, "wb");
                    if (pf) {
                        fprintf(pf, "P6\n%lu %lu\n255\n", (unsigned long)tw, (unsigned long)th);
                        for (NSUInteger k = 0; k < tw * th; k++) {
                            uint8_t rgb[3] = {buf[k * 4 + 2], buf[k * 4 + 1], buf[k * 4]};
                            fwrite(rgb, 1, 3, pf);
                        }
                        fclose(pf);
                        fprintf(stderr, "glmetal: flkdraw d%d p=%ld %lux%lu\n", dc, ST.present_n, (unsigned long)tw,
                                (unsigned long)th);
                    }
                    free(buf);
                }
            }
            dc++;
        }
    }
    if (gl_dbg_rt) {
        static int rn;
        static uint8_t *rbuf;
        int rr = rn++;
        static double rt0;  // EMBER-FIX probe: menu-time readback window (was presents 100-129, ~1-2s in)
        if (!rt0) rt0 = CACurrentMediaTime();
        double rel = CACurrentMediaTime() - rt0;
        if (rel >= 85.0 && rel < 115.0 && (rr % 20) == 0) {
            [ST.cb waitUntilCompleted];
            if (!rbuf) rbuf = malloc(1280 * 720 * 4);
            [gl_dbg_rt getBytes:rbuf bytesPerRow:1280 * 4 fromRegion:MTLRegionMake2D(0, 0, 1280, 720)
                    mipmapLevel:0];
            long nz = 0;
            int fx = -1, fy = -1;
            for (int y = 0; y < 720 && fx < 0; y++)
                for (int x = 0; x < 1280; x++) {
                    uint8_t *q = rbuf + (size_t)(y * 1280 + x) * 4;
                    if (q[0] || q[1] || q[2]) { fx = x, fy = y; }
                }
            for (size_t i = 0; i < 1280u * 720u; i++)
                if (rbuf[i * 4] || rbuf[i * 4 + 1] || rbuf[i * 4 + 2]) nz++;
            uint8_t *c = rbuf + (size_t)(360 * 1280 + 640) * 4;
            fprintf(stderr, "gltrace: readback f%d nonzero=%ld first=(%d,%d)=%02x,%02x,%02x center=%02x,%02x,%02x\n",
                    rn - 1, nz, fx, fy, fx >= 0 ? rbuf[(size_t)(fy * 1280 + fx) * 4] : 0,
                    fx >= 0 ? rbuf[(size_t)(fy * 1280 + fx) * 4 + 1] : 0,
                    fx >= 0 ? rbuf[(size_t)(fy * 1280 + fx) * 4 + 2] : 0, c[0], c[1], c[2]);
            const char *ppm = getenv("NOITAFORGE_GLPPM");
            if (ppm) {
                FILE *pf = fopen(ppm, "wb");
                if (pf) {
                    fprintf(pf, "P6\n1280 720\n255\n");
                    for (int y = 0; y < 720; y++)
                        for (int x = 0; x < 1280; x++) {
                            uint8_t *q = rbuf + (size_t)(y * 1280 + x) * 4;
                            uint8_t rgb[3] = {q[2], q[1], q[0]};
                            fwrite(rgb, 1, 3, pf);
                        }
                    fclose(pf);
                }
            }
            if (getenv("NOITAFORGE_GLASCII")) {
                static const char *ramp = " .:-=+*#%@";
                for (int by = 0; by < 36; by++) {
                    fputs("gltrace: ", stderr);
                    for (int bx = 0; bx < 64; bx++) {
                        long acc = 0;
                        for (int y = 0; y < 20; y += 2)
                            for (int x = 0; x < 20; x += 2) {
                                uint8_t *q = rbuf + (size_t)((by * 20 + y) * 1280 + bx * 20 + x) * 4;
                                long l = q[2] + q[1] + q[0];
                                if (l > acc) acc = l;
                            }
                        int lvl = (int)(acc / 765 * 10);
                        fputc(ramp[lvl > 9 ? 9 : lvl], stderr);
                    }
                    fputc('\n', stderr);
                }
            }
        }
    }
    if (ST.drawable) {
        if (GLTRACE && pn < 44)
            TRACE("present drawable %lux%lu layer %0.0fx%0.0f scale=%.1f", ST.drawable.texture.width,
                  ST.drawable.texture.height, ST.layer.frame.size.width, ST.layer.frame.size.height,
                  ST.layer.contentsScale);
        [ST.drawable present];
    }
    ST.cb = nil, ST.enc = nil, ST.drawable = nil;
    ST.frame_draws = 0;
}

// Generator-guard probe (engine/genGl.swift): address of the symbol inside OpenGL.framework.
// Each generated thunk compares its own linked &name against this: glmetal's strong definition
// (if any) wins at link time and differs; otherwise &name binds libGL and equals this. (RTLD_DEFAULT
// cannot be used: this executable's symbols are not in the dynamic symbol table.)
void *gl_host_fn(const char *name) { return GGL ? dlsym(GGL, name) : NULL; }

int gl_metal_current(void) {
    static int p;
    if (!p) {
        p = 1;
        fprintf(stderr, "glmetal: gl_metal_current first call, layer=%p dev=%p\n", (void *)ST.layer,
                (void *)ST.dev);
    }
    return ST.layer != nil;
}

// ---- matrices --------------------------------------------------------------------------
static void mat_ident(float *m) {
    memset(m, 0, 64);
    for (int c = 0; c < 4; c++) m[c * 4 + c] = 1;
}
static void mat_mul(float *out, const float *a, const float *b) {  // out = a * b, column-major
    float t[16];
    for (int c = 0; c < 4; c++)
        for (int r = 0; r < 4; r++) {
            double s = 0;
            for (int k = 0; k < 4; k++) s += a[k * 4 + r] * b[c * 4 + k];
            t[c * 4 + r] = (float)s;
        }
    memcpy(out, t, 64);
}

// ---- textures ------------------------------------------------------------------------------
static void tex_upload(Tex *t, GLsizei w, GLsizei h, const uint8_t *px, GLint xoff, GLint yoff, int sub) {
    if (w <= 0 || h <= 0) return;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                 width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    if (!sub || !t->t) {
        t->t = [ST.dev newTextureWithDescriptor:d];
        if (!t->t) return;
    }
    // Single-copy upload: replaceRegion reads withBytes synchronously, so a malloc+memcpy
    // staging buffer is pure overhead. px goes straight to the blit; only the no-pixels
    // (zero-fill) case still needs a buffer of its own.
    uint8_t *flip = NULL;
    const uint8_t *src = px;
    if (px) {
        static int upn;  // EMBER-POSTCHAIN probe: per-channel upload stats (incl. alpha) for large textures
        if (GLTRACE && w >= 256 && upn++ < 200) {
            double m[4] = {0};
            long nzc[4] = {0};
            long tot = 0;
            for (size_t k = 0; k < (size_t)w * h; k += 64) {
                for (int c = 0; c < 4; c++)
                    m[c] += px[k * 4 + c], nzc[c] += px[k * 4 + c] != 0;
                tot++;
            }
            fprintf(stderr,
                    "glmetal: texupload %dx%d sub=%d align=%d rowlen=%d skippx=%d skiprows=%d "
                    "mean=%.1f,%.1f,%.1f,%.1f nzfrac=%.3f,%.3f,%.3f,%.3f\n",
                    w, h, sub, ST.unpack_align, ST.unpack_rowlen, ST.unpack_skip_px, ST.unpack_skip_rows, tot ? m[0] / tot : 0,
                    tot ? m[1] / tot : 0, tot ? m[2] / tot : 0, tot ? m[3] / tot : 0, tot ? (double)nzc[0] / tot : 0,
                    tot ? (double)nzc[1] / tot : 0, tot ? (double)nzc[2] / tot : 0, tot ? (double)nzc[3] / tot : 0);
        }
        // No row flip (ember-texflip A/B): shaders pass GL UVs unchanged to Metal samplers, where
        // v=1 is the last memory row — so memory row 0 must hold GL data row 0. Flipping here made
        // sampled content upside-down within correctly placed quads (logo/buttons/text).
    } else {
        flip = malloc((size_t)w * h * 4);
        if (!flip) return;
        memset(flip, 0, (size_t)w * h * 4);
        src = flip;
    }
    [t->t replaceRegion:MTLRegionMake2D(xoff, yoff, w, h) mipmapLevel:0 slice:0 withBytes:src
               bytesPerRow:(size_t)w * 4 bytesPerImage:(size_t)w * h * 4];
    free(flip);
    t->w = w, t->h = h;
}

// GL_LUMINANCE[_ALPHA] UNSIGNED_BYTE uploads become RGBA8 (r=g=b=luminance, a=255/alpha)
static uint8_t *px_expand(const uint8_t *px, GLenum fmt, GLsizei w, GLsizei h) {
    if (!px || (fmt != GL_LUMINANCE && fmt != GL_LUMINANCE_ALPHA)) return NULL;
    int spp = fmt == GL_LUMINANCE ? 1 : 2;
    uint8_t *out = malloc((size_t)w * h * 4);
    if (!out) return NULL;
    for (GLsizei i = 0; i < w * h; i++) {
        out[i * 4] = px[i * spp];
        out[i * 4 + 1] = px[i * spp];
        out[i * 4 + 2] = px[i * spp];
        out[i * 4 + 3] = spp > 1 ? px[i * spp + 1] : 255;
    }
    return out;
}
static const uint8_t *pixel_ptr(const void *px, GLuint pbo) {
    if ((uintptr_t)px < 0x100000000ull && pbo) {
        Buf *b = buf_of(pbo);
        if (b) return (const uint8_t *)b->b.contents + (uintptr_t)px;
    }
    return (const uint8_t *)px;
}

// ---- GL wrappers: metal path, then GL-mode forwarding ---------------------------------------
void glClear(GLbitfield m) {
    if (gl_backend_metal) {
        if (m & GL_COLOR_BUFFER_BIT) {  // record pending clear for the CURRENTLY bound target, colour snapshotted now
            int slot = -1;
            for (int i = 0; i < ST.npclr; i++)
                if (ST.pclr[i].fbo == ST.cur_fbo) slot = i;
            if (slot < 0 && ST.npclr < 32) {
                slot = ST.npclr++;
                ST.pclr[slot].fbo = ST.cur_fbo;
            }
            if (slot >= 0) {
                ST.pclr[slot].pending = 1;
                memcpy(ST.pclr[slot].c, ST.clr, sizeof ST.pclr[slot].c);
            }
        }
        {  // EMBER-POSTCHAIN probe: intended clear target (bound FBO at glClear time)
            static int cln;
            if (GLTRACE && (cln++ % 37) == 0)
                fprintf(stderr, "glmetal: glClear mask=%x cur_fbo=%u clr=%.3f,%.3f,%.3f,%.3f\n", m, ST.cur_fbo,
                        ST.clr[0], ST.clr[1], ST.clr[2], ST.clr[3]);
        }
        return;
    }
    GLFv(glClear, p_glClear, (m));
}
void glClearColor(GLfloat r, GLfloat g, GLfloat b, GLfloat a) {
    if (gl_backend_metal) {
        ST.clr[0] = r, ST.clr[1] = g, ST.clr[2] = b, ST.clr[3] = a;
        return;
    }
    GLFv(glClearColor, p_glClearColor, (r, g, b, a));
}
void glEnable(GLenum c) {
    if (gl_backend_metal) {
        if (c == GL_BLEND) ST.blend_on = 1;
        if (c == GL_TEXTURE_2D) ST.tex2d_on[ST.cur_bind] = 1;  // per-unit: active texture unit
        if (c == GL_TEXTURE_2D && gl_dbg_ffmulti) {  // QWEN-PERF2 carryover (b): multi-unit enable census
            int m = 0, nn = 0;
            for (int i = 0; i < MAXUNITS; i++)
                if (ST.tex2d_on[i]) m |= 1 << i, nn++;
            if (nn > 1) {
                g_fm_multi++;
                static int fmn;
                if (fmn++ < 32)
                    fprintf(stderr, "glmetal: ffmulti frame=%ld unit=%u mask=%#x\n", ST.present_n, ST.cur_bind, m);
            }
        }
        if (c == GL_SCISSOR_TEST) ST.sc_on = 1;
        if (c == GL_TEXTURE_2D && fflog_on())  // EMBER-FRESH1: toggle-event log for star census correlation
            fprintf(stderr, "glmetal: tex2d event frame=%ld unit=%u on=1 binds=%u,%u,%u\n", ST.present_n, ST.cur_bind,
                    ST.tex_bind[0], ST.tex_bind[1], ST.tex_bind[2]);
        return;
    }
    GLFv(glEnable, p_glEnable, (c));
}
void glDisable(GLenum c) {
    if (gl_backend_metal) {
        if (c == GL_BLEND) ST.blend_on = 0;
        if (c == GL_TEXTURE_2D) ST.tex2d_on[ST.cur_bind] = 0;
        if (c == GL_SCISSOR_TEST) ST.sc_on = 0;
        if (c == GL_TEXTURE_2D && fflog_on())
            fprintf(stderr, "glmetal: tex2d event frame=%ld unit=%u on=0 binds=%u,%u,%u\n", ST.present_n, ST.cur_bind,
                    ST.tex_bind[0], ST.tex_bind[1], ST.tex_bind[2]);
        return;
    }
    GLFv(glDisable, p_glDisable, (c));
}
// EMBER-TCSTATE probe: ring buffer of client-state calls, dumped around big fg287 batches.
// Kinds: 0 enableClient(a=cap) 1 disableClient(a) 2 clientActive(a=resolved cur) 3 texCoordPtr(a=unit,b=stride,p=ptr)
//        4 vertexPtr(a=size,b=stride,p) 5 colorPtr 6 bindTexture(a=unit,b=id) 7 activeTexture(a=resolved cur_bind)
static int tcprobe_on(void) {
    static int v = -1;
    if (v < 0) v = getenv("NOITAFORGE_TCLOG") != NULL;
    return v;
}
static int fflog_on(void) {  // EMBER-FRESH1: per-frame FF/star-draw probe (NOITAFORGE_FFLOG)
    static int v = -1;
    if (v < 0) v = getenv("NOITAFORGE_FFLOG") != NULL;
    return v;
}
typedef struct {
    int seq, kind, a, b;
    const void *p;
    int cur, tc0, tc1, vao, ca;
    unsigned bind;
} TcEv;
static TcEv tc_ring[4096];
static int tc_seq, tc_head;
static void tc_log(int kind, int a, int b, const void *p) {
    if (!tcprobe_on()) return;
    TcEv *e = &tc_ring[tc_head & 4095];
    tc_head++;
    *e = (TcEv){tc_seq++, kind, a, b, p, ST.cur_client, ST.tc[0].on, ST.tc[1].on, ST.vao.on, ST.ca.on, ST.arr_buf};
}
static void tc_dump(void) {
    int n = tc_head < 4096 ? tc_head : 4096;
    for (int i = tc_head - n; i < tc_head; i++) {
        TcEv *e = &tc_ring[i & 4095];
        fprintf(stderr, "glmetal: tcev seq=%d kind=%d a=%d b=%d p=%p cur=%d tc=%d,%d vao=%d ca=%d bind=%u\n", e->seq,
                e->kind, e->a, e->b, e->p, e->cur, e->tc0, e->tc1, e->vao, e->ca, e->bind);
    }
}

void glBindTexture(GLenum t, GLuint id) {
    if (gl_backend_metal) {
        ST.tex_bind[ST.cur_bind] = id;
        tc_log(6, ST.cur_bind, (int)id, NULL);
        if (fflog_on())  // EMBER-FRESH1: bind trace for star-batch tex_bind[0]==0 audit
            fprintf(stderr, "glmetal: bindtex frame=%ld unit=%u id=%u target=%#x\n", ST.present_n, ST.cur_bind, id, t);
        return;
    }
    GLFv(glBindTexture, p_glBindTexture, (t, id));
}
void glTexParameteri(GLenum t, GLenum pn, GLint v) {
    if (gl_backend_metal) {
        int u = ST.cur_bind;
        if (pn == GL_TEXTURE_MIN_FILTER) ST.minf[u] = v;
        else if (pn == GL_TEXTURE_MAG_FILTER) ST.magf[u] = v;
        else if (pn == GL_TEXTURE_WRAP_S) ST.ws[u] = v;
        else if (pn == GL_TEXTURE_WRAP_T) ST.wt[u] = v;
        // EMBER-FRESH1: also record on the bound texture object (GL-correct home for these params;
        // menu layers tex5-9 are texparam'd while bound on unit0 but sampled from unit2)
        Tex *bt = ST.tex_bind[u] ? tab_find(TB.tex, sizeof(Tex), ST.tex_bind[u], 1) : NULL;
        if (bt) {
            if (pn == GL_TEXTURE_MIN_FILTER) bt->minf = v, bt->smin = 1;
            else if (pn == GL_TEXTURE_MAG_FILTER) bt->magf = v, bt->smag = 1;
            else if (pn == GL_TEXTURE_WRAP_S) bt->ws = v, bt->sws = 1;
            else if (pn == GL_TEXTURE_WRAP_T) bt->wt = v, bt->swt = 1;
        }
        if (fflog_on())  // EMBER-FRESH1 probe (defined above via tcprobe section)
            fprintf(stderr, "glmetal: texparam frame=%ld unit=%d tex=%u pn=%#x v=%#x\n", ST.present_n, u,
                    ST.tex_bind[u], pn, v);
        return;
    }
    GLFv(glTexParameteri, p_glTexParameteri, (t, pn, v));
}
void glTexImage2D(GLenum t, GLint lv, GLint ifmt, GLsizei w, GLsizei h, GLint bd, GLenum fmt, GLenum ty,
                  const void *px) {
    if (gl_backend_metal) {
        const uint8_t *src = px ? pixel_ptr(px, ST.unpack_buf) : NULL;
        uint8_t *exp = src ? px_expand(src, fmt, w, h) : NULL;
        if (!exp && fmt != GL_RGBA) {
            fprintf(stderr, "glmetal: unsupported glTexImage2D format %#x/%#x/%#x\n", ifmt, fmt, ty);
            return;
        }
        Tex *e = ST.tex_bind[ST.cur_bind] ? tab_find(TB.tex, sizeof(Tex), ST.tex_bind[ST.cur_bind], 1) : NULL;
        if (e) {
            static int un_;
            if (GLTRACE && un_++ < 10 && src) {
                long sum = 0;
                for (int i = 0; i < 256 && i < w * h * 4; i++) sum += src[i];
                TRACE("upload %dx%d fmt=%#x unit=%d src=%p sum256=%ld head=%02x %02x %02x %02x", w, h, fmt,
                      ST.cur_bind, src, sum, src[0], src[1], src[2], src[3]);
            }
            tex_upload(e, w, h, exp ? exp : src, 0, 0, 0);
        }
        free(exp);
        return;
    }
    GLFv(glTexImage2D, p_glTexImage2D, (t, lv, ifmt, w, h, bd, fmt, ty, px));
}
void glTexSubImage2D(GLenum t, GLint lv, GLint xo, GLint yo, GLsizei w, GLsizei h, GLenum fmt, GLenum ty,
                     const void *px) {
    if (gl_backend_metal) {
        const uint8_t *src = pixel_ptr(px, ST.unpack_buf);
        uint8_t *exp = px_expand(src, fmt, w, h);
        if (!exp && fmt != GL_RGBA) return;
        Tex *e = ST.tex_bind[ST.cur_bind] ? tab_find(TB.tex, sizeof(Tex), ST.tex_bind[ST.cur_bind], 1) : NULL;
        if (gl_dbg_subimg) {  // qwen-subq Stage 2: exposure census for the tex_upload sub-dim latent
            g_subimg_total++;
            if (e) {
                int shrink = (w < e->w || h < e->h);                    // would overwrite t->w/t->h smaller
                int offreg = (xo != 0 || yo != 0 || shrink);            // partial (non full-size, non-origin) region
                if (offreg) g_subimg_offreg++;
                if (shrink) {
                    g_subimg_shrink++;
                    static int sin_shown;
                    if (sin_shown++ < 40)
                        fprintf(stderr, "glmetal: subimg SHRINK tex=%u cur=%dx%d sub=%dx%d off=%d,%d\n",
                                ST.tex_bind[ST.cur_bind], e->w, e->h, w, h, xo, yo);
                }
            }
        }
        if (e) tex_upload(e, w, h, exp ? exp : src, xo, yo, 1);
        free(exp);
        return;
    }
    GLFv(glTexSubImage2D, p_glTexSubImage2D, (t, lv, xo, yo, w, h, fmt, ty, px));
}
void glGenTextures(GLsizei n, GLuint *ids) {
    if (gl_backend_metal) {
        for (GLsizei i = 0; i < n; i++) ids[i] = new_id();
        return;
    }
    GLFv(glGenTextures, p_glGenTextures, (n, ids));
}
void glDeleteTextures(GLsizei n, const GLuint *ids) {
    if (gl_backend_metal) {
        for (GLsizei i = 0; i < n; i++) {
            Tex *e = tex_of(ids[i]);
            if (e) e->t = nil, e->w = e->h = 0;
        }
        return;
    }
    GLFv(glDeleteTextures, p_glDeleteTextures, (n, ids));
}
void glActiveTexture(GLenum u) {
    if (gl_backend_metal) {
        ST.cur_bind = (GLenum)(u - GL_TEXTURE0) < MAXUNITS ? u - GL_TEXTURE0 : 0;
        tc_log(7, ST.cur_bind, 0, NULL);
        if (fflog_on()) fprintf(stderr, "glmetal: activetex frame=%ld unit=%u\n", ST.present_n, ST.cur_bind);
        return;
    }
    GLFv(glActiveTexture, p_glActiveTexture, (u));
}
void glClientActiveTexture(GLenum u) {
    if (gl_backend_metal) {
        ST.cur_client = u - GL_TEXTURE0 < MAXUNITS ? u - GL_TEXTURE0 : 0;
        tc_log(2, ST.cur_client, 0, NULL);
        static int cc;  // EMBER-FG287 probe: client-state call sequence (sampled)
        if (GLTRACE && (cc++ % 37) == 0)
            fprintf(stderr, "glmetal: clientActive u=%#x -> cur=%d tc0.on=%d tc1.on=%d\n", u, ST.cur_client, ST.tc[0].on,
                    ST.tc[1].on);
        return;
    }
    GLFv(glClientActiveTexture, p_glClientActiveTexture, (u));
}
void glEnableClientState(GLenum a) {
    if (gl_backend_metal) {
        if (a == GL_VERTEX_ARRAY) ST.vao.on = 1;
        else if (a == GL_COLOR_ARRAY) ST.ca.on = 1;
        else if (a == GL_TEXTURE_COORD_ARRAY) ST.tc[ST.cur_client].on = 1;
        tc_log(0, (int)a, 0, NULL);
        static int ec;  // EMBER-FG287 probe
        if (GLTRACE && (ec++ % 37) == 0)
            fprintf(stderr, "glmetal: enableClient %#x cur=%d tc0.on=%d tc1.on=%d vao=%d ca=%d\n", a, ST.cur_client,
                    ST.tc[0].on, ST.tc[1].on, ST.vao.on, ST.ca.on);
        return;
    }
    GLFv(glEnableClientState, p_glEnableClientState, (a));
}
void glDisableClientState(GLenum a) {
    if (gl_backend_metal) {
        if (a == GL_VERTEX_ARRAY) ST.vao.on = 0;
        else if (a == GL_COLOR_ARRAY) ST.ca.on = 0;
        else if (a == GL_TEXTURE_COORD_ARRAY) ST.tc[ST.cur_client].on = 0;
        tc_log(1, (int)a, 0, NULL);
        static int dc;  // EMBER-FG287 probe
        if (GLTRACE && (dc++ % 37) == 0)
            fprintf(stderr, "glmetal: disableClient %#x cur=%d tc0.on=%d tc1.on=%d vao=%d ca=%d\n", a, ST.cur_client,
                    ST.tc[0].on, ST.tc[1].on, ST.vao.on, ST.ca.on);
        return;
    }
    GLFv(glDisableClientState, p_glDisableClientState, (a));
}
void glVertexPointer(GLint s, GLenum ty, GLsizei st, const void *p) {
    if (gl_backend_metal) {
        ST.vao = (Arr){s, ty, st, p, ST.vao.on, ST.arr_buf};  // spec_buf: QWEN-PERF2 H5 census
        tc_log(4, s, st, p);
        static int pv;  // EMBER-FG287 probe: spec-time binding snapshot (sampled)
        if (GLTRACE && (pv++ % 997) == 0)
            fprintf(stderr, "glmetal: ptrspec vertex size=%d ty=%#x stride=%d ptr=%p bind=%u\n", s, ty, st, p, ST.arr_buf);
        return;
    }
    GLFv(glVertexPointer, p_glVertexPointer, (s, ty, st, p));
}
void glColorPointer(GLint s, GLenum ty, GLsizei st, const void *p) {
    if (gl_backend_metal) {
        ST.ca = (Arr){s, ty, st, p, ST.ca.on, ST.arr_buf};  // spec_buf: QWEN-PERF2 H5 census
        tc_log(5, s, st, p);
        static int pc;  // EMBER-FG287 probe
        if (GLTRACE && (pc++ % 997) == 0)
            fprintf(stderr, "glmetal: ptrspec color size=%d ty=%#x stride=%d ptr=%p bind=%u\n", s, ty, st, p, ST.arr_buf);
        return;
    }
    GLFv(glColorPointer, p_glColorPointer, (s, ty, st, p));
}
void glTexCoordPointer(GLint s, GLenum ty, GLsizei st, const void *p) {
    if (gl_backend_metal) {
        ST.tc[ST.cur_client] = (Arr){s, ty, st, p, ST.tc[ST.cur_client].on, ST.arr_buf};  // spec_buf: QWEN-PERF2 H5 census
        tc_log(3, ST.cur_client, st, p);
        static int pt;  // EMBER-FG287 probe
        if (GLTRACE && (pt++ % 997) == 0)
            fprintf(stderr, "glmetal: ptrspec tc%u size=%d ty=%#x stride=%d ptr=%p bind=%u\n", ST.cur_client, s, ty, st, p,
                    ST.arr_buf);
        return;
    }
    GLFv(glTexCoordPointer, p_glTexCoordPointer, (s, ty, st, p));
}
void glBlendFunc(GLenum a, GLenum b) {
    if (gl_backend_metal) {
        ST.sf = a, ST.df = b, ST.sb = a, ST.db = b;
        return;
    }
    GLFv(glBlendFunc, p_glBlendFunc, (a, b));
}
void glBlendFuncSeparate(GLenum a, GLenum b, GLenum c, GLenum d) {
    if (gl_backend_metal) {
        ST.sf = a, ST.df = b, ST.sb = c, ST.db = d;
        return;
    }
    GLFv(glBlendFuncSeparate, p_glBlendFuncSeparate, (a, b, c, d));
}
void glDrawArrays(GLenum mode, GLint first, GLsizei count) {
    if (gl_backend_metal) {
        static int tn;
        if (GLTRACE && tn++ < 60) TRACE("glDrawArrays mode=%#x first=%d count=%d prog=%u", mode, first, count, ST.cur_prog);
        draw_prims(mode, first, count);
        return;
    }
    GLFv(glDrawArrays, p_glDrawArrays, (mode, first, count));
}
void glUseProgram(GLuint p) {
    if (gl_backend_metal) {
        ST.cur_prog = p;
        return;
    }
    GLFv(glUseProgram, p_glUseProgram, (p));
}
GLuint glCreateShader(GLenum t) {
    if (gl_backend_metal) {
        Shader *s = tab_find(TB.sh, sizeof(Shader), new_id(), 1);
        s->type = t;
        TRACE("glCreateShader type=%#x -> %u", t, s->id);
        return s->id;
    }
    return GLFx(glCreateShader, p_glCreateShader, (t), 0);
}
void glShaderSource(GLuint sh, GLsizei n, const GLchar *const *v, const GLint *len) {
    if (gl_backend_metal) {
        Shader *s = sh_of(sh);
        if (!s) return;
        size_t cap = 1024, off = 0;
        char *buf = malloc(cap);
        for (GLsizei i = 0; i < n && i < 64; i++) {
            const char *s2 = v[i];
            size_t l = len && len[i] >= 0 ? (size_t)len[i] : strlen(s2);
            if (off + l + 2 > cap) {
                cap = (off + l + 2) * 2;
                buf = realloc(buf, cap);
            }
            memcpy(buf + off, s2, l), off += l;
            buf[off++] = '\n';
        }
        buf[off ? off - 1 : 0] = 0;
        free(s->src), s->src = buf;
        TRACE("glShaderSource sh=%u len=%zu head='%.40s'", sh, off, buf);
        return;
    }
    GLFv(glShaderSource, p_glShaderSource, (sh, n, v, len));
}
void glCompileShader(GLuint sh) {
    if (gl_backend_metal) {
        TRACE("glCompileShader sh=%u src=%s", sh, sh_of(sh) && sh_of(sh)->src ? "yes" : "NO");
        return;  // validated at link
    }
    GLFv(glCompileShader, p_glCompileShader, (sh));
}
void glGetShaderiv(GLuint sh, GLenum pn, GLint *out) {
    if (gl_backend_metal) {
        if (pn == GL_COMPILE_STATUS) *out = 1;
        else *out = 0;
        TRACE("glGetShaderiv sh=%u pn=%#x -> %d", sh, pn, *out);
        return;
    }
    GLFv(glGetShaderiv, p_glGetShaderiv, (sh, pn, out));
}
void glDeleteShader(GLuint sh) {
    if (gl_backend_metal) {
        Shader *s = sh_of(sh);
        if (s) free(s->src), s->src = NULL;
        return;
    }
    GLFv(glDeleteShader, p_glDeleteShader, (sh));
}
void glAttachShader(GLuint pr, GLuint sh) {
    if (gl_backend_metal) {
        Prog *p = prog_of(pr);
        Shader *s = sh_of(sh);
        TRACE("glAttachShader pr=%u sh=%u found=%d/%d type=%#x", pr, sh, p != 0, s != 0, s ? s->type : 0);
        if (!p || !s) return;
        if (s->type == GL_VERTEX_SHADER) p->vs = sh;
        else p->fs = sh;
        return;
    }
    GLFv(glAttachShader, p_glAttachShader, (pr, sh));
}
GLuint glCreateProgram(void) {
    if (gl_backend_metal) {
        Prog *p = tab_find(TB.prog, sizeof(Prog), new_id(), 1);
        memset(p->uval, 0, sizeof p->uval);
        for (int i = 0; i < 64; i++) p->usamp[i] = 0;
        TRACE("glCreateProgram -> %u", p->id);
        return p->id;
    }
    return GLFx(glCreateProgram, p_glCreateProgram, (), 0);
}
void glLinkProgram(GLuint pr) {
    if (gl_backend_metal) {
        Prog *p = prog_of(pr);
        TRACE("glLinkProgram pr=%u found=%d vs=%u fs=%u", pr, p != 0, p ? p->vs : 0, p ? p->fs : 0);
        if (!p) return;
        Shader *vs = sh_of(p->vs), *fs = sh_of(p->fs);
        if (!vs || !fs || !vs->src || !fs->src) {
            fprintf(stderr, "glmetal: program %u linked without both shaders\n", pr);
            TRACE("glLinkProgram pr=%u FAIL: missing shader src", pr);
            p->linked = 0;
            return;
        }
        char *mv = NULL, *mf = NULL;
        GlProgramIr ir = {0};
        if (gltrans_translate(vs->src, fs->src, &mv, &mf, &ir) < 0) {
            fprintf(stderr, "glmetal: program %u translation failed: %s\n", pr, ir.err ? ir.err : "?");
            TRACE("glLinkProgram pr=%u FAIL: translate", pr);
            p->linked = 0;
            return;
        }
        if (getenv("NOITAFORGE_GLDUMP")) {
            static int dg;
            if (dg++ < 3) {
                char path[128];
                snprintf(path, sizeof path, "/tmp/gldump_%d_v.msl", dg);
                FILE *df = fopen(path, "w");
                if (df) fputs(mv, df), fclose(df);
                snprintf(path, sizeof path, "/tmp/gldump_%d_f.msl", dg);
                df = fopen(path, "w");
                if (df) fputs(mf, df), fclose(df);
            }
        }
        const char *fname = "nf_main";
        if (getenv("NOITAFORGE_GLSELFV")) {
            static const char *dbg =
                "vertex VOut nf_dbgv(VIn in [[stage_in]]) { VOut o; o.pos = float4(in.pos.xy / 640.0 - 1.0, 0, "
                "1); "
                "o.vtex_0 = in.uv0; o.vcol = in.col; return o; }\n";
            size_t l = strlen(mv);
            mv = realloc(mv, l + strlen(dbg) + 1);
            memcpy(mv + l, dbg, strlen(dbg) + 1);
            fname = "nf_main";  // vertex replaced below; fragment stays nf_main unless CONSTFRAG overrides
            extern void gl_dbg_use_selfv(void);
        }
        if (getenv("NOITAFORGE_GLCONSTFRAG")) {
            static const char *dbg =
                "fragment FOut nf_dbg(FIn in [[stage_in]]) { FOut o; o.color = float4(1, 0, 0, 1); return o; }\n";
            size_t l = strlen(mf);
            mf = realloc(mf, l + strlen(dbg) + 1);
            memcpy(mf + l, dbg, strlen(dbg) + 1);
            fname = "nf_dbg";
        }
        const char *vname = getenv("NOITAFORGE_GLSELFV") ? "nf_dbgv" : "nf_main";
        id<MTLFunction> v = msl_fn(mv, vname), f = msl_fn(mf, fname);
        if (!v || !f) {
            FILE *df = fopen("/tmp/gl_fail_v.msl", "w");
            if (df) fputs(mv, df), fclose(df);
            df = fopen("/tmp/gl_fail_f.msl", "w");
            if (df) fputs(mf, df), fclose(df);
        }
        free(mv), free(mf);
        if (!v || !f) {
            p->linked = 0;
            TRACE("glLinkProgram pr=%u FAIL: MSL compile", pr);
            return;
        }
        gltrans_free_ir(&p->ir);
        p->ir = ir, p->vfun = v, p->ffun = f, p->linked = 1;
        TRACE("glLinkProgram pr=%u linked OK", pr);
        return;
    }
    GLFv(glLinkProgram, p_glLinkProgram, (pr));
}
void glGetProgramiv(GLuint pr, GLenum pn, GLint *out) {
    if (gl_backend_metal) {
        Prog *p = prog_of(pr);
        if (pn == GL_LINK_STATUS) *out = p && p->linked;
        else *out = 0;
        TRACE("glGetProgramiv pr=%u pn=%#x -> %d", pr, pn, *out);
        return;
    }
    GLFv(glGetProgramiv, p_glGetProgramiv, (pr, pn, out));
}
void glDeleteProgram(GLuint pr) {
    if (gl_backend_metal) {
        Prog *p = prog_of(pr);
        if (!p) return;
        gltrans_free_ir(&p->ir);
        free(p->psos);
        p->psos = NULL, p->npso = p->caps = 0;
        return;
    }
    GLFv(glDeleteProgram, p_glDeleteProgram, (pr));
}
GLint glGetUniformLocation(GLuint pr, const GLchar *name) {
    if (gl_backend_metal) {
        Prog *p = prog_of(pr);
        if (!p || !p->linked) return -1;
        for (int i = 0; i < p->ir.n_uniforms; i++)
            if (!strcmp(p->ir.uniforms[i].name, name)) return p->ir.uniforms[i].loc;
        return -1;
    }
    return GLFx(glGetUniformLocation, p_glGetUniformLocation, (pr, name), 0);
}
void glUniform1i(GLint loc, GLint v) {
    if (gl_backend_metal) {
        Prog *p = prog_of(ST.cur_prog);
        if (!p || loc < 0 || loc >= 64) return;
        for (int i = 0; i < p->ir.n_uniforms; i++) {
            GlUniform *u = &p->ir.uniforms[i];
            if (u->loc != loc) continue;
            if (u->type == TY_SAMP) {
                p->usamp[loc] = v < MAXUNITS ? v : 0;
                return;
            }
            // int/bool uniforms are declared int/bool in MSL, so the blob must hold the integer
            // bit pattern (vec_bytes copies 4 B for int, 1 B for bool), not a float conversion.
            if (u->type == TY_INT) {
                memcpy(&p->uval[loc][0], &v, 4);
                return;
            }
            if (u->type == TY_BOOL) {
                GLint b = v ? 1 : 0;
                memcpy(&p->uval[loc][0], &b, 4);
                return;
            }
            break;  // float (or other): store as float below
        }
        p->uval[loc][0] = (float)v;
        return;
    }
    GLFv(glUniform1i, p_glUniform1i, (loc, v));
}
void glUniform1f(GLint loc, GLfloat v) {
    if (gl_backend_metal) {
        Prog *p = prog_of(ST.cur_prog);
        if (p && loc >= 0 && loc < 64) p->uval[loc][0] = v;
        return;
    }
    GLFv(glUniform1f, p_glUniform1f, (loc, v));
}
void glUniform2f(GLint loc, GLfloat x, GLfloat y) {
    if (gl_backend_metal) {
        Prog *p = prog_of(ST.cur_prog);
        if (p && loc >= 0 && loc < 64) p->uval[loc][0] = x, p->uval[loc][1] = y;
        return;
    }
    GLFv(glUniform2f, p_glUniform2f, (loc, x, y));
}
void glUniform4f(GLint loc, GLfloat x, GLfloat y, GLfloat z, GLfloat w) {
    if (gl_backend_metal) {
        Prog *p = prog_of(ST.cur_prog);
        if (p && loc >= 0 && loc < 64) p->uval[loc][0] = x, p->uval[loc][1] = y, p->uval[loc][2] = z,
                                  p->uval[loc][3] = w;
        return;
    }
    GLFv(glUniform4f, p_glUniform4f, (loc, x, y, z, w));
}
void glUniform4fv(GLint loc, GLsizei n, const GLfloat *v) {
    if (gl_backend_metal) {
        Prog *p = prog_of(ST.cur_prog);
        if (p && loc >= 0 && loc < 64 && n >= 1) memcpy(p->uval[loc], v, 16);  // one vec4 (16B); was n*4B — truncated components 1..3 (post_final white-out)
        return;
    }
    GLFv(glUniform4fv, p_glUniform4fv, (loc, n, v));
}
void glBindFramebuffer(GLenum t, GLuint id) {
    if (gl_backend_metal) {
        ST.cur_fbo = id;
        return;
    }
    GLFv(glBindFramebuffer, p_glBindFramebuffer, (t, id));
}
void glGenFramebuffers(GLsizei n, GLuint *ids) {
    if (gl_backend_metal) {
        for (GLsizei i = 0; i < n; i++) {
            Fbo *f = tab_find(TB.fbo, sizeof(Fbo), new_id(), 1);
            ids[i] = f->id, f->tex = 0;
        }
        return;
    }
    GLFv(glGenFramebuffers, p_glGenFramebuffers, (n, ids));
}
GLenum glCheckFramebufferStatus(GLenum t) {
    if (gl_backend_metal) {
        Fbo *f = fbo_of(ST.cur_fbo);
        return f && f->tex ? GL_FRAMEBUFFER_COMPLETE : GL_FRAMEBUFFER_INCOMPLETE_ATTACHMENT;
    }
    return GLFx(glCheckFramebufferStatus, p_glCheckFramebufferStatus, (t), 0);
}
void glFramebufferTexture2D(GLenum t, GLenum at, GLenum tt, GLuint tex, GLint lv) {
    if (gl_backend_metal) {
        Fbo *f = fbo_of(ST.cur_fbo);
        if (f) f->tex = tex;
        return;
    }
    GLFv(glFramebufferTexture2D, p_glFramebufferTexture2D, (t, at, tt, tex, lv));
}
void glBindBuffer(GLenum t, GLuint id) {
    if (gl_backend_metal) {
        if (t == GL_ARRAY_BUFFER) ST.arr_buf = id;
        else if (t == GL_ELEMENT_ARRAY_BUFFER) ST.elem_buf = id;
        else if (t == GL_PIXEL_UNPACK_BUFFER) ST.unpack_buf = id;
        else if (t == GL_PIXEL_PACK_BUFFER) ST.pack_buf = id;
        return;
    }
    GLFv(glBindBuffer, p_glBindBuffer, (t, id));
}
void glGenBuffers(GLsizei n, GLuint *ids) {
    if (gl_backend_metal) {
        for (GLsizei i = 0; i < n; i++) {
            Buf *b = tab_find(TB.buf, sizeof(Buf), new_id(), 1);
            ids[i] = b->id;
        }
        return;
    }
    GLFv(glGenBuffers, p_glGenBuffers, (n, ids));
}
static GLuint bound_buffer(GLenum t) {
    if (t == GL_ARRAY_BUFFER) return ST.arr_buf;
    if (t == GL_ELEMENT_ARRAY_BUFFER) return ST.elem_buf;
    if (t == GL_PIXEL_UNPACK_BUFFER) return ST.unpack_buf;
    if (t == GL_PIXEL_PACK_BUFFER) return ST.pack_buf;
    return 0;
}
void glGetIntegerv(GLenum pn, GLint *out) {
    if (gl_backend_metal) {
        if (!out) return;
        if (pn == GL_ARRAY_BUFFER_BINDING) *out = ST.arr_buf;
        else if (pn == GL_ELEMENT_ARRAY_BUFFER_BINDING) *out = ST.elem_buf;
        else if (pn == GL_PIXEL_UNPACK_BUFFER_BINDING) *out = ST.unpack_buf;
        else if (pn == GL_PIXEL_PACK_BUFFER_BINDING) *out = ST.pack_buf;
        else if (pn == GL_VIEWPORT) memcpy(out, ST.vp, sizeof ST.vp);
        else if (pn == GL_SCISSOR_BOX) memcpy(out, ST.sc, sizeof ST.sc);
        else if (pn == GL_SCISSOR_TEST) *out = ST.sc_on;
        else if (pn == GL_BLEND) *out = ST.blend_on;
        else if (pn == GL_TEXTURE_2D) *out = ST.tex2d_on[ST.cur_bind];
        else *out = 0;
        return;
    }
    GLFv(glGetIntegerv, p_glGetIntegerv, (pn, out));
}
void glGetBufferParameteriv(GLenum t, GLenum pn, GLint *out) {
    if (gl_backend_metal) {
        if (!out) return;
        Buf *b = buf_of(bound_buffer(t));
        *out = pn == GL_BUFFER_SIZE && b ? b->size : 0;
        return;
    }
    GLFv(glGetBufferParameteriv, p_glGetBufferParameteriv, (t, pn, out));
}
void glBufferData(GLenum t, GLintptr size, const void *data, GLenum usage) {
    if (gl_backend_metal) {
        Buf *b = buf_of(bound_buffer(t));
        if (!b) return;
        if (!b->b || b->size < size) {
            b->b = [ST.dev newBufferWithLength:size ? size : 1 options:MTLResourceStorageModeShared];
            b->size = size;
        }
        if (data && size > 0) memcpy(b->b.contents, data, (size_t)size);
        return;
    }
    GLFv(glBufferData, p_glBufferData, (t, size, data, usage));
}
void *glMapBuffer(GLenum t, GLenum access) {
    if (gl_backend_metal) {
        Buf *b = buf_of(bound_buffer(t));
        return b ? b->b.contents : NULL;
    }
    return GLFx(glMapBuffer, p_glMapBuffer, (t, access), NULL);
}
GLboolean glUnmapBuffer(GLenum t) {
    if (gl_backend_metal) {
        Buf *b = buf_of(bound_buffer(t));
        if (b) [b->b didModifyRange:NSMakeRange(0, b->size)];
        return GL_TRUE;
    }
    return GLFx(glUnmapBuffer, p_glUnmapBuffer, (t), 0);
}
void glGetBufferPointerv(GLenum t, GLenum pn, void **out) {
    if (gl_backend_metal) {
        *out = glMapBuffer(t, GL_READ_WRITE);
        return;
    }
    GLFv(glGetBufferPointerv, p_glGetBufferPointerv, (t, pn, out));
}
void glMultiDrawElements(GLenum mode, const GLsizei *counts, GLenum type, const void *const *idx, GLsizei n) {
    if (gl_backend_metal) {
        for (GLsizei i = 0; i < n; i++) draw_elements(mode, counts[i], type, idx[i], 0);
        return;
    }
    GLFv(glMultiDrawElements, p_glMultiDrawElements, (mode, counts, type, idx, n));
}
void glMultiDrawElementsBaseVertex(GLenum mode, const GLsizei *counts, GLenum type, const void *const *idx,
                                   GLsizei n, const GLint *base) {
    if (gl_backend_metal) {
        (void)base;
        for (GLsizei i = 0; i < n; i++) draw_elements(mode, counts[i], type, idx[i], base ? base[i] : 0);
        return;
    }
    GLFv(glMultiDrawElementsBaseVertex, p_glMultiDrawElementsBaseVertex, (mode, counts, type, idx, n, base));
}
// ---- scissor + fallthrough guard stubs ----
// Entries with no glmetal definition resolve straight to libGL and crash on a null CGL context in
// Metal mode (observed: glScissor from world-transition code). Every entry below therefore has a
// strong definition here: real behaviour where cheap, log-once no-op otherwise. GL mode forwards.
#define STUB_LOG(name)                                                                                  \
    do {                                                                                               \
        static int once_##name;                                                                        \
        if (!once_##name) {                                                                            \
            once_##name = 1;                                                                           \
            fprintf(stderr, "glmetal: %s has no Metal implementation (stub)\n", #name);                \
        }                                                                                              \
    } while (0)

static int metal_state_values(GLenum pn, GLint *out4) {
    switch (pn) {
    case GL_VIEWPORT: memcpy(out4, ST.vp, sizeof ST.vp); return 4;
    case GL_SCISSOR_BOX: memcpy(out4, ST.sc, sizeof ST.sc); return 4;
    case GL_SCISSOR_TEST: out4[0] = ST.sc_on; return 1;
    case GL_BLEND: out4[0] = ST.blend_on; return 1;
    case GL_TEXTURE_2D: out4[0] = ST.tex2d_on[ST.cur_bind]; return 1;
    default: return 0;
    }
}

void glScissor(GLint x, GLint y, GLsizei w, GLsizei h) {
    if (gl_backend_metal) {
        ST.sc[0] = x, ST.sc[1] = y, ST.sc[2] = w, ST.sc[3] = h;
        return;
    }
    GLFv(glScissor, p_glScissor, (x, y, w, h));
}
void glGetBooleanv(GLenum pn, GLboolean *out) {
    if (gl_backend_metal) {
        if (!out) return;
        GLint v[4] = {0};
        int n = metal_state_values(pn, v);
        if (!n) STUB_LOG(glGetBooleanv);
        for (int i = 0; i < (n ? n : 4); i++) out[i] = v[i] ? GL_TRUE : GL_FALSE;
        return;
    }
    GLFv(glGetBooleanv, p_glGetBooleanv, (pn, out));
}
void glGetFloatv(GLenum pn, GLfloat *out) {
    if (gl_backend_metal) {
        if (!out) return;
        GLint v[4] = {0};
        int n = metal_state_values(pn, v);
        if (!n) STUB_LOG(glGetFloatv);
        for (int i = 0; i < (n ? n : 4); i++) out[i] = (GLfloat)v[i];
        return;
    }
    GLFv(glGetFloatv, p_glGetFloatv, (pn, out));
}
void glGetDoublev(GLenum pn, GLdouble *out) {
    if (gl_backend_metal) {
        if (!out) return;
        GLint v[4] = {0};
        int n = metal_state_values(pn, v);
        if (!n) STUB_LOG(glGetDoublev);
        for (int i = 0; i < (n ? n : 4); i++) out[i] = (GLdouble)v[i];
        return;
    }
    GLFv(glGetDoublev, p_glGetDoublev, (pn, out));
}
GLboolean glIsEnabled(GLenum c) {
    if (gl_backend_metal) {
        GLint v[4] = {0};
        if (metal_state_values(c, v)) return v[0] ? GL_TRUE : GL_FALSE;
        STUB_LOG(glIsEnabled);
        return GL_FALSE;
    }
    return GLFx(glIsEnabled, p_glIsEnabled, (c), 0);
}
GLboolean glIsTexture(GLuint id) {
    if (gl_backend_metal) {
        Tex *t = tex_of(id);
        return t && t->t ? GL_TRUE : GL_FALSE;
    }
    return GLFx(glIsTexture, p_glIsTexture, (id), 0);
}
GLboolean glIsBuffer(GLuint id) {
    if (gl_backend_metal) {
        Buf *b = buf_of(id);
        return b && b->b ? GL_TRUE : GL_FALSE;
    }
    return GLFx(glIsBuffer, p_glIsBuffer, (id), 0);
}
GLboolean glIsFramebuffer(GLuint id) {
    if (gl_backend_metal) {
        Fbo *f = fbo_of(id);
        return f && f->tex ? GL_TRUE : GL_FALSE;
    }
    return GLFx(glIsFramebuffer, p_glIsFramebuffer, (id), 0);
}
GLboolean glIsProgram(GLuint id) {
    if (gl_backend_metal) return prog_of(id) ? GL_TRUE : GL_FALSE;
    return GLFx(glIsProgram, p_glIsProgram, (id), 0);
}
GLboolean glIsShader(GLuint id) {
    if (gl_backend_metal) {
        Shader *s = sh_of(id);
        return s && s->src ? GL_TRUE : GL_FALSE;
    }
    return GLFx(glIsShader, p_glIsShader, (id), 0);
}
GLenum glGetError(void) {
    if (gl_backend_metal) return GL_NO_ERROR;
    return GLFx(glGetError, p_glGetError, (), 0);
}
void glGetPointerv(GLenum pn, void **out) {
    if (gl_backend_metal) {
        if (!out) return;
        switch (pn) {
        case GL_VERTEX_ARRAY_POINTER: *out = (void *)ST.vao.ptr; return;
        case GL_COLOR_ARRAY_POINTER: *out = (void *)ST.ca.ptr; return;
        case GL_TEXTURE_COORD_ARRAY_POINTER: *out = (void *)ST.tc[ST.cur_client].ptr; return;
        default: STUB_LOG(glGetPointerv); *out = NULL; return;
        }
    }
    GLFv(glGetPointerv, p_glGetPointerv, (pn, out));
}
void glPixelStorei(GLenum pn, GLint v) {
    if (gl_backend_metal) {
        switch (pn) {  // EMBER-POSTCHAIN: track unpack state (applied in tex_upload when proven needed)
        case GL_UNPACK_ALIGNMENT: ST.unpack_align = v; break;
        case GL_UNPACK_ROW_LENGTH: ST.unpack_rowlen = v; break;
        case GL_UNPACK_SKIP_PIXELS: ST.unpack_skip_px = v; break;
        case GL_UNPACK_SKIP_ROWS: ST.unpack_skip_rows = v; break;
        default: STUB_LOG(glPixelStorei); return;
        }
        static int psn;
        if (GLTRACE && psn++ < 200) fprintf(stderr, "glmetal: glPixelStorei pn=%#x v=%d align=%d rowlen=%d skippx=%d skiprows=%d\n", pn, v, ST.unpack_align, ST.unpack_rowlen, ST.unpack_skip_px, ST.unpack_skip_rows);
        return;
    }
    GLFv(glPixelStorei, p_glPixelStorei, (pn, v));
}
void glPixelStoref(GLenum pn, GLfloat v) {
    if (gl_backend_metal) { STUB_LOG(glPixelStoref); return; }
    GLFv(glPixelStoref, p_glPixelStoref, (pn, v));
}
void glColorMask(GLboolean r, GLboolean g, GLboolean b, GLboolean a) {
    if (gl_backend_metal) { STUB_LOG(glColorMask); return; }
    GLFv(glColorMask, p_glColorMask, (r, g, b, a));
}
void glDepthFunc(GLenum f) {
    if (gl_backend_metal) { STUB_LOG(glDepthFunc); return; }
    GLFv(glDepthFunc, p_glDepthFunc, (f));
}
void glDepthMask(GLboolean f) {
    if (gl_backend_metal) { STUB_LOG(glDepthMask); return; }
    GLFv(glDepthMask, p_glDepthMask, (f));
}
void glDepthRange(GLclampd zn, GLclampd zf) {
    if (gl_backend_metal) { STUB_LOG(glDepthRange); return; }
    GLFv(glDepthRange, p_glDepthRange, (zn, zf));
}
void glClearDepth(GLclampd d) {
    if (gl_backend_metal) { STUB_LOG(glClearDepth); return; }
    GLFv(glClearDepth, p_glClearDepth, (d));
}
void glClearStencil(GLint s) {
    if (gl_backend_metal) { STUB_LOG(glClearStencil); return; }
    GLFv(glClearStencil, p_glClearStencil, (s));
}
void glStencilFunc(GLenum f, GLint r, GLuint m) {
    if (gl_backend_metal) { STUB_LOG(glStencilFunc); return; }
    GLFv(glStencilFunc, p_glStencilFunc, (f, r, m));
}
void glStencilMask(GLuint m) {
    if (gl_backend_metal) { STUB_LOG(glStencilMask); return; }
    GLFv(glStencilMask, p_glStencilMask, (m));
}
void glStencilOp(GLenum f, GLenum z, GLenum p) {
    if (gl_backend_metal) { STUB_LOG(glStencilOp); return; }
    GLFv(glStencilOp, p_glStencilOp, (f, z, p));
}
void glAlphaFunc(GLenum f, GLclampf r) {
    if (gl_backend_metal) { STUB_LOG(glAlphaFunc); return; }
    GLFv(glAlphaFunc, p_glAlphaFunc, (f, r));
}
void glFrontFace(GLenum m) {
    if (gl_backend_metal) { STUB_LOG(glFrontFace); return; }
    GLFv(glFrontFace, p_glFrontFace, (m));
}
void glCullFace(GLenum m) {
    if (gl_backend_metal) { STUB_LOG(glCullFace); return; }
    GLFv(glCullFace, p_glCullFace, (m));
}
void glPolygonMode(GLenum f, GLenum m) {
    if (gl_backend_metal) { STUB_LOG(glPolygonMode); return; }
    GLFv(glPolygonMode, p_glPolygonMode, (f, m));
}
void glLineWidth(GLfloat w) {
    if (gl_backend_metal) { STUB_LOG(glLineWidth); return; }
    GLFv(glLineWidth, p_glLineWidth, (w));
}
void glPointSize(GLfloat s) {
    if (gl_backend_metal) { STUB_LOG(glPointSize); return; }
    GLFv(glPointSize, p_glPointSize, (s));
}
void glHint(GLenum t, GLenum h) {
    if (gl_backend_metal) { STUB_LOG(glHint); return; }
    GLFv(glHint, p_glHint, (t, h));
}
void glLogicOp(GLenum op) {
    if (gl_backend_metal) { STUB_LOG(glLogicOp); return; }
    GLFv(glLogicOp, p_glLogicOp, (op));
}
void glShadeModel(GLenum m) {
    if (gl_backend_metal) { STUB_LOG(glShadeModel); return; }
    GLFv(glShadeModel, p_glShadeModel, (m));
}
void glDrawBuffer(GLenum m) {
    if (gl_backend_metal) { STUB_LOG(glDrawBuffer); return; }
    GLFv(glDrawBuffer, p_glDrawBuffer, (m));
}
void glReadBuffer(GLenum m) {
    if (gl_backend_metal) { STUB_LOG(glReadBuffer); return; }
    GLFv(glReadBuffer, p_glReadBuffer, (m));
}
void glFinish(void) {
    if (gl_backend_metal) return;  // Metal command buffers are implicitly ordered; nothing to flush to
    GLFv(glFinish, p_glFinish, ());
}
void glFlush(void) {
    if (gl_backend_metal) return;
    GLFv(glFlush, p_glFlush, ());
}
void glReadPixels(GLint x, GLint y, GLsizei w, GLsizei h, GLenum fmt, GLenum ty, void *pixels) {
    if (gl_backend_metal) {
        STUB_LOG(glReadPixels);
        if (pixels && ty == GL_UNSIGNED_BYTE && w > 0 && h > 0) {
            size_t bpp = fmt == GL_RGBA || fmt == GL_BGRA ? 4 : fmt == GL_RGB ? 3 : fmt == GL_LUMINANCE_ALPHA ? 2 : 1;
            memset(pixels, 0, (size_t)w * h * bpp);
        }
        return;
    }
    GLFv(glReadPixels, p_glReadPixels, (x, y, w, h, fmt, ty, pixels));
}
void glGetTexParameteriv(GLenum t, GLenum pn, GLint *out) {
    if (gl_backend_metal) {
        if (out) *out = 0;
        STUB_LOG(glGetTexParameteriv);
        return;
    }
    GLFv(glGetTexParameteriv, p_glGetTexParameteriv, (t, pn, out));
}
void glGetTexParameterfv(GLenum t, GLenum pn, GLfloat *out) {
    if (gl_backend_metal) {
        if (out) *out = 0;
        STUB_LOG(glGetTexParameterfv);
        return;
    }
    GLFv(glGetTexParameterfv, p_glGetTexParameterfv, (t, pn, out));
}
void glGetTexLevelParameteriv(GLenum t, GLint lv, GLenum pn, GLint *out) {
    if (gl_backend_metal) {
        if (out) *out = 0;
        STUB_LOG(glGetTexLevelParameteriv);
        return;
    }
    GLFv(glGetTexLevelParameteriv, p_glGetTexLevelParameteriv, (t, lv, pn, out));
}
void glGetTexLevelParameterfv(GLenum t, GLint lv, GLenum pn, GLfloat *out) {
    if (gl_backend_metal) {
        if (out) *out = 0;
        STUB_LOG(glGetTexLevelParameterfv);
        return;
    }
    GLFv(glGetTexLevelParameterfv, p_glGetTexLevelParameterfv, (t, lv, pn, out));
}
void glGetBufferSubData(GLenum t, GLintptr off, GLsizeiptr size, void *out) {
    if (gl_backend_metal) {
        Buf *b = buf_of(bound_buffer(t));
        if (!b || !b->b || !out || off < 0 || off >= b->size) return;
        size_t n = (size_t)size;
        if (off + (GLintptr)n > b->size) n = (size_t)(b->size - off);
        memcpy(out, (const char *)b->b.contents + off, n);
        return;
    }
    GLFv(glGetBufferSubData, p_glGetBufferSubData, (t, off, size, out));
}
void glBlendEquation(GLenum m) {
    if (gl_backend_metal) {
        ST.eq_rgb = ST.eq_alpha = m;
        return;
    }
    GLFv(glBlendEquation, p_glBlendEquation, (m));
}
void glBlendEquationSeparate(GLenum rgb, GLenum alpha) {
    if (gl_backend_metal) {
        ST.eq_rgb = rgb, ST.eq_alpha = alpha;
        return;
    }
    GLFv(glBlendEquationSeparate, p_glBlendEquationSeparate, (rgb, alpha));
}
void glBlendColor(GLclampf r, GLclampf g, GLclampf b, GLclampf a) {
    if (gl_backend_metal) {
        ST.bcol[0] = r, ST.bcol[1] = g, ST.bcol[2] = b, ST.bcol[3] = a;
        return;
    }
    GLFv(glBlendColor, p_glBlendColor, (r, g, b, a));
}
void glBufferSubData(GLenum t, GLintptr off, GLsizeiptr size, const void *data) {
    if (gl_backend_metal) {
        Buf *b = buf_of(bound_buffer(t));
        if (!b || !b->b || !data || off < 0 || off >= b->size) return;
        size_t n = (size_t)size;
        if (off + (GLintptr)n > b->size) n = (size_t)(b->size - off);
        memcpy((char *)b->b.contents + off, data, n);
        return;
    }
    GLFv(glBufferSubData, p_glBufferSubData, (t, off, size, data));
}
void glDrawElements(GLenum mode, GLsizei count, GLenum type, const void *indices) {
    if (gl_backend_metal) {
        draw_elements(mode, count, type, indices, 0);  // indexed path (vertex staging gap noted in audit)
        return;
    }
    GLFv(glDrawElements, p_glDrawElements, (mode, count, type, indices));
}

void glDeleteBuffers(GLsizei n, const GLuint *ids) {
    if (gl_backend_metal) {
        for (GLsizei i = 0; i < n; i++) {
            Buf *b = buf_of(ids[i]);
            if (b) b->b = nil, b->size = 0;
            if (ST.arr_buf == ids[i]) ST.arr_buf = 0;
            if (ST.elem_buf == ids[i]) ST.elem_buf = 0;
            if (ST.unpack_buf == ids[i]) ST.unpack_buf = 0;
            if (ST.pack_buf == ids[i]) ST.pack_buf = 0;
        }
        return;
    }
    GLFv(glDeleteBuffers, p_glDeleteBuffers, (n, ids));
}
void glDeleteFramebuffers(GLsizei n, const GLuint *ids) {
    if (gl_backend_metal) {
        for (GLsizei i = 0; i < n; i++) {
            Fbo *f = fbo_of(ids[i]);
            if (f) f->tex = 0;
        }
        return;
    }
    GLFv(glDeleteFramebuffers, p_glDeleteFramebuffers, (n, ids));
}
void glDeleteRenderbuffers(GLsizei n, const GLuint *ids) {
    if (gl_backend_metal) { STUB_LOG(glDeleteRenderbuffers); return; }  // no renderbuffers modelled (measured surface: none)
    GLFv(glDeleteRenderbuffers, p_glDeleteRenderbuffers, (n, ids));
}
void glGenRenderbuffers(GLsizei n, GLuint *ids) {
    if (gl_backend_metal) {
        STUB_LOG(glGenRenderbuffers);
        for (GLsizei i = 0; i < n; i++) ids[i] = new_id();
        return;
    }
    GLFv(glGenRenderbuffers, p_glGenRenderbuffers, (n, ids));
}
void glBindRenderbuffer(GLenum t, GLuint id) {
    if (gl_backend_metal) { STUB_LOG(glBindRenderbuffer); return; }
    GLFv(glBindRenderbuffer, p_glBindRenderbuffer, (t, id));
}
void glRenderbufferStorage(GLenum t, GLenum fmt, GLsizei w, GLsizei h) {
    if (gl_backend_metal) { STUB_LOG(glRenderbufferStorage); return; }
    GLFv(glRenderbufferStorage, p_glRenderbufferStorage, (t, fmt, w, h));
}
GLboolean glIsRenderbuffer(GLuint id) {
    if (gl_backend_metal) return GL_FALSE;  // none modelled
    return GLFx(glIsRenderbuffer, p_glIsRenderbuffer, (id), 0);
}
void glGetRenderbufferParameteriv(GLenum t, GLenum pn, GLint *out) {
    if (gl_backend_metal) {
        if (out) *out = 0;
        STUB_LOG(glGetRenderbufferParameteriv);
        return;
    }
    GLFv(glGetRenderbufferParameteriv, p_glGetRenderbufferParameteriv, (t, pn, out));
}
void glFramebufferRenderbuffer(GLenum tg, GLenum at, GLenum rt, GLuint rb) {
    if (gl_backend_metal) { STUB_LOG(glFramebufferRenderbuffer); return; }
    GLFv(glFramebufferRenderbuffer, p_glFramebufferRenderbuffer, (tg, at, rt, rb));
}
void glGenerateMipmap(GLenum t) {
    if (gl_backend_metal) { STUB_LOG(glGenerateMipmap); return; }  // textures are mipmapped:NO
    GLFv(glGenerateMipmap, p_glGenerateMipmap, (t));
}
void glDeleteQueries(GLsizei n, const GLuint *ids) {
    if (gl_backend_metal) { STUB_LOG(glDeleteQueries); return; }
    GLFv(glDeleteQueries, p_glDeleteQueries, (n, ids));
}
void glGenQueries(GLsizei n, GLuint *ids) {
    if (gl_backend_metal) {
        STUB_LOG(glGenQueries);
        for (GLsizei i = 0; i < n; i++) ids[i] = new_id();
        return;
    }
    GLFv(glGenQueries, p_glGenQueries, (n, ids));
}
void glBindAttribLocation(GLuint p, GLuint idx, const GLchar *name) {
    if (gl_backend_metal) { STUB_LOG(glBindAttribLocation); return; }  // translator fixes attribute indices
    GLFv(glBindAttribLocation, p_glBindAttribLocation, (p, idx, name));
}
GLuint glGenLists(GLsizei n) {
    if (gl_backend_metal) {
        STUB_LOG(glGenLists);
        return new_id();
    }
    return GLFx(glGenLists, p_glGenLists, (n), 0);
}
void glDeleteLists(GLuint list, GLsizei n) {
    if (gl_backend_metal) { STUB_LOG(glDeleteLists); return; }
    GLFv(glDeleteLists, p_glDeleteLists, (list, n));
}

void glViewport(GLint x, GLint y, GLsizei w, GLsizei h) {
    if (gl_backend_metal) {
        ST.vp[0] = x, ST.vp[1] = y, ST.vp[2] = w, ST.vp[3] = h;
        return;
    }
    GLFv(glViewport, p_glViewport, (x, y, w, h));
}
void glPushAttrib(GLbitfield m) {
    if (gl_backend_metal) {
        if (ST.attrib_nmask < 16) ST.attrib_mask[ST.attrib_nmask++] = m;
        if (m & GL_VIEWPORT_BIT && ST.attrib_sp <= 60)
            for (int i = 0; i < 4; i++) ST.attrib_stack[ST.attrib_sp++] = ST.vp[i];
        if ((m & GL_SCISSOR_BIT) && ST.attrib_sc_sp <= 75) {
            ST.attrib_sc[ST.attrib_sc_sp++] = ST.sc[0];
            ST.attrib_sc[ST.attrib_sc_sp++] = ST.sc[1];
            ST.attrib_sc[ST.attrib_sc_sp++] = ST.sc[2];
            ST.attrib_sc[ST.attrib_sc_sp++] = ST.sc[3];
            ST.attrib_sc[ST.attrib_sc_sp++] = ST.sc_on;
        }
        if ((m & GL_TEXTURE_BIT) && ST.attrib_tex_sp < 16) ST.attrib_tex[ST.attrib_tex_sp++] = ff_unit_mask();
        return;
    }
    GLFv(glPushAttrib, p_glPushAttrib, (m));
}
void glPopAttrib(void) {
    if (gl_backend_metal) {
        GLbitfield m = ST.attrib_nmask ? ST.attrib_mask[--ST.attrib_nmask] : 0;
        if ((m & GL_SCISSOR_BIT) && ST.attrib_sc_sp >= 5) {
            ST.sc_on = ST.attrib_sc[--ST.attrib_sc_sp];
            ST.sc[3] = ST.attrib_sc[--ST.attrib_sc_sp];
            ST.sc[2] = ST.attrib_sc[--ST.attrib_sc_sp];
            ST.sc[1] = ST.attrib_sc[--ST.attrib_sc_sp];
            ST.sc[0] = ST.attrib_sc[--ST.attrib_sc_sp];
        }
        if ((m & GL_VIEWPORT_BIT) && ST.attrib_sp >= 4)
            for (int i = 3; i >= 0; i--) ST.vp[i] = ST.attrib_stack[--ST.attrib_sp];  // restore [x,y,w,h] order
        if ((m & GL_TEXTURE_BIT) && ST.attrib_tex_sp >= 1) {
            int mask = ST.attrib_tex[--ST.attrib_tex_sp];
            for (int i = 0; i < MAXUNITS; i++) ST.tex2d_on[i] = (mask >> i) & 1;
        }
        return;
    }
    GLFv(glPopAttrib, p_glPopAttrib, ());
}
void glMatrixMode(GLenum m) {
    if (gl_backend_metal) {
        static int mn;
        if (GLTRACE && mn++ < 60) TRACE("glMatrixMode %#x (was %d)", m, ST.matrix_mode);
        ST.matrix_mode = m;
        return;
    }
    GLFv(glMatrixMode, p_glMatrixMode, (m));
}
void glLoadIdentity(void) {
    if (gl_backend_metal) {
        static int ln;
        if (GLTRACE && ln++ < 60) TRACE("glLoadIdentity mode=%d", ST.matrix_mode);
        mat_ident(ST.matrix_mode == GL_PROJECTION ? ST.proj : ST.mv);
        return;
    }
    GLFv(glLoadIdentity, p_glLoadIdentity, ());
}
void glOrtho(GLdouble l, GLdouble r, GLdouble b, GLdouble t, GLdouble n, GLdouble f) {
    if (gl_backend_metal) {
        static int on;
        if (GLTRACE && on++ < 40)
            TRACE("glOrtho mode=%d l=%.1f r=%.1f b=%.1f t=%.1f n=%.1f f=%.1f", ST.matrix_mode, l, r, b, t, n, f);
        float *m = ST.matrix_mode == GL_PROJECTION ? ST.proj : ST.mv;
        float o[16] = {0};
        o[0] = (float)(2 / (r - l));
        o[5] = (float)(2 / (t - b));
        o[10] = (float)(-2 / (f - n));
        o[12] = (float)(-(r + l) / (r - l));
        o[13] = (float)(-(t + b) / (t - b));
        o[14] = (float)(-(f + n) / (f - n));
        o[15] = 1;
        float res[16];
        mat_mul(res, m, o);
        memcpy(m, res, 64);
        return;
    }
    GLFv(glOrtho, p_glOrtho, (l, r, b, t, n, f));
}
void glScalef(GLfloat x, GLfloat y, GLfloat z) {
    if (gl_backend_metal) {
        static int sn;
        if (GLTRACE && sn++ < 40) TRACE("glScalef mode=%d %.2f %.2f %.2f", ST.matrix_mode, x, y, z);
        float *m = ST.matrix_mode == GL_PROJECTION ? ST.proj : ST.mv;
        float s[16] = {0};
        s[0] = x, s[5] = y, s[10] = z, s[15] = 1;
        float res[16];
        mat_mul(res, m, s);
        memcpy(m, res, 64);
        return;
    }
    GLFv(glScalef, p_glScalef, (x, y, z));
}
const GLubyte *glGetString(GLenum name) {
    if (gl_backend_metal) {
        switch (name) {
        case GL_VENDOR: return (const GLubyte *)"NoitaForge";
        case GL_RENDERER: return (const GLubyte *)"Metal";
        case GL_VERSION: return (const GLubyte *)"2.1 NoitaForge (Metal)";
        case GL_SHADING_LANGUAGE_VERSION: return (const GLubyte *)"1.20 NoitaForge (Metal)";
        case GL_EXTENSIONS: return (const GLubyte *)"GL_EXT_framebuffer_object GL_ARB_vertex_shader "
                                                   "GL_ARB_fragment_shader";
        }
        return NULL;
    }
    return GLFx(glGetString, p_glGetString, (name), NULL);
}
GLsync glFenceSync(GLenum c, GLbitfield f) {
    if (gl_backend_metal) {
        (void)c, (void)f;
        return (GLsync)0x1;  // never waited on in any measured session
    }
    return GLFx(glFenceSync, p_glFenceSync, (c, f), NULL);
}
GLenum glClientWaitSync(GLsync s, GLbitfield f, GLuint64 t) {
    if (gl_backend_metal) {
        (void)f, (void)t;
        return s ? GL_ALREADY_SIGNALED : GL_CONDITION_SATISFIED;
    }
    return GLFx(glClientWaitSync, p_glClientWaitSync, (s, f, t), 0);
}
GLboolean glIsSync(GLsync s) {
    if (gl_backend_metal) return s ? GL_TRUE : GL_FALSE;
    return GLFx(glIsSync, p_glIsSync, (s), 0);
}
void glDeleteSync(GLsync s) {
    if (gl_backend_metal) {
        (void)s;
        return;
    }
    GLFv(glDeleteSync, p_glDeleteSync, (s));
}
