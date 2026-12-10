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
#include "gltrans.h"
#include "opengl32.h"

// ---- framework forwarding (GL mode) ----------------------------------------
static void *GGL;
#define GLSYM(ret, name, args) static ret (*p_##name) args;
#define GLBIND(name)                                                                                   \
    if (!p_##name) {                                                                                   \
        *(void **)&p_##name = dlsym(GGL, #name);                                                       \
        if (!p_##name) {                                                                               \
            fprintf(stderr, "glmetal: OpenGL framework has no %s\n", #name);                            \
            exit(2);                                                                                    \
        }                                                                                              \
    }

GLSYM(void, glClear, (GLbitfield))
GLSYM(void, glClearColor, (GLfloat, GLfloat, GLfloat, GLfloat))
GLSYM(void, glEnable, (GLenum))
GLSYM(void, glDisable, (GLenum))
GLSYM(void, glBindTexture, (GLenum, GLuint))
GLSYM(void, glTexParameteri, (GLenum, GLenum, GLint))
GLSYM(void, glTexImage2D, (GLenum, GLint, GLint, GLsizei, GLsizei, GLint, GLenum, GLenum, const void *))
GLSYM(void, glTexSubImage2D, (GLenum, GLint, GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, const void *))
GLSYM(void, glGenTextures, (GLsizei, GLuint *))
GLSYM(void, glDeleteTextures, (GLsizei, const GLuint *))
GLSYM(void, glActiveTexture, (GLenum))
GLSYM(void, glClientActiveTexture, (GLenum))
GLSYM(void, glEnableClientState, (GLenum))
GLSYM(void, glDisableClientState, (GLenum))
GLSYM(void, glVertexPointer, (GLint, GLenum, GLsizei, const void *))
GLSYM(void, glColorPointer, (GLint, GLenum, GLsizei, const void *))
GLSYM(void, glTexCoordPointer, (GLint, GLenum, GLsizei, const void *))
GLSYM(void, glBlendFunc, (GLenum, GLenum))
GLSYM(void, glBlendFuncSeparate, (GLenum, GLenum, GLenum, GLenum))
GLSYM(void, glDrawArrays, (GLenum, GLint, GLsizei))
GLSYM(void, glUseProgram, (GLuint))
GLSYM(GLuint, glCreateShader, (GLenum))
GLSYM(void, glShaderSource, (GLuint, GLsizei, const GLchar *const *, const GLint *))
GLSYM(void, glCompileShader, (GLuint))
GLSYM(void, glGetShaderiv, (GLuint, GLenum, GLint *))
GLSYM(void, glDeleteShader, (GLuint))
GLSYM(void, glAttachShader, (GLuint, GLuint))
GLSYM(GLuint, glCreateProgram, (void))
GLSYM(void, glLinkProgram, (GLuint))
GLSYM(void, glGetProgramiv, (GLuint, GLenum, GLint *))
GLSYM(void, glDeleteProgram, (GLuint))
GLSYM(GLint, glGetUniformLocation, (GLuint, const GLchar *))
GLSYM(void, glUniform1i, (GLint, GLint))
GLSYM(void, glUniform1f, (GLint, GLfloat))
GLSYM(void, glUniform2f, (GLint, GLfloat, GLfloat))
GLSYM(void, glUniform4f, (GLint, GLfloat, GLfloat, GLfloat, GLfloat))
GLSYM(void, glUniform4fv, (GLint, GLsizei, const GLfloat *))
GLSYM(void, glBindFramebuffer, (GLenum, GLuint))
GLSYM(void, glGenFramebuffers, (GLsizei, GLuint *))
GLSYM(GLenum, glCheckFramebufferStatus, (GLenum))
GLSYM(void, glFramebufferTexture2D, (GLenum, GLenum, GLenum, GLuint, GLint))
GLSYM(void, glBindBuffer, (GLenum, GLuint))
GLSYM(void, glGenBuffers, (GLsizei, GLuint *))
GLSYM(void, glBufferData, (GLenum, GLintptr, const void *, GLenum))
GLSYM(void *, glMapBuffer, (GLenum, GLenum))
GLSYM(GLboolean, glUnmapBuffer, (GLenum))
GLSYM(void, glGetBufferPointerv, (GLenum, GLenum, void **))
GLSYM(void, glMultiDrawElements, (GLenum, const GLsizei *, GLenum, const void *const *, GLsizei))
GLSYM(void, glMultiDrawElementsBaseVertex, (GLenum, const GLsizei *, GLenum, const void *const *, GLsizei,
                                            const GLint *))
GLSYM(void, glViewport, (GLint, GLint, GLsizei, GLsizei))
GLSYM(void, glPushAttrib, (GLbitfield))
GLSYM(void, glPopAttrib, (void))
GLSYM(void, glMatrixMode, (GLenum))
GLSYM(void, glLoadIdentity, (void))
GLSYM(void, glOrtho, (GLdouble, GLdouble, GLdouble, GLdouble, GLdouble, GLdouble))
GLSYM(void, glScalef, (GLfloat, GLfloat, GLfloat))
GLSYM(const GLubyte *, glGetString, (GLenum))
GLSYM(GLsync, glFenceSync, (GLenum, GLbitfield))
GLSYM(GLenum, glClientWaitSync, (GLsync, GLbitfield, GLuint64))
GLSYM(GLboolean, glIsSync, (GLsync))
GLSYM(void, glDeleteSync, (GLsync))
GLSYM(void, glGetIntegerv, (GLenum, GLint *))
GLSYM(void, glGetBufferParameteriv, (GLenum, GLenum, GLint *))

__attribute__((constructor)) static void glmetal_bind(void) {
    GGL = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_NOW);
    if (!GGL) {
        fprintf(stderr, "glmetal: cannot open OpenGL.framework: %s\n", dlerror());
        exit(2);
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
}

// ---- objects ------------------------------------------------------------------
enum { TSLOTS = 1 << 14 };
typedef struct {
    GLuint id;
    id<MTLTexture> t;
    GLsizei w, h;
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
} Arr;

typedef struct {
    id<MTLDevice> dev;
    id<MTLCommandQueue> queue;
    CAMetalLayer *layer;
    NSView *view;
    id<MTLTexture> dummy;
    id<MTLFunction> ff_v, ff_f;
    id<MTLBuffer> stage, idx;
    GLsizei stage_cap, idx_cap;
    id<MTLCommandBuffer> cb;
    id<MTLRenderCommandEncoder> enc;
    id<CAMetalDrawable> drawable;
    GLuint cur_prog, cur_fbo, cur_bind, cur_client;
    GLuint arr_buf, elem_buf, unpack_buf, pack_buf;
    GLuint tex_bind[MAXUNITS];
    GLint minf[MAXUNITS], magf[MAXUNITS], ws[MAXUNITS], wt[MAXUNITS];
    Arr tc[MAXUNITS];
    Arr vao, ca;
    int blend_on, tex2d_on;
    GLenum sf, df, sb, db;
    GLfloat clr[4];
    GLint vp[4];
    int attrib_stack[64], attrib_sp;
    float mv[16], proj[16];
    int matrix_mode;
    int cleared, frame_draws;
    GLuint next_id;
} State;
static State ST;
static id<MTLTexture> gl_dbg_rt;
static int gl_dbg_noblend;
long gl_dbg_ndraw, gl_dbg_npso;
static int gl_dbg_err;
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
    default: return MTLBlendFactorZero;
    }
}

static Pso FFPSO[16];
static int NFFPSO;

static id<MTLRenderPipelineState> pso_for(Prog *p, MTLPixelFormat fmt) {
    GLuint key = 1;
    key = key * 31 + (p ? p->id : 0);
    key = key * 31 + (ST.blend_on ? 1 : 0) * 7 + ST.sf * 3 + ST.df * 5 + ST.sb * 11 + ST.db * 13;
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
        d.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
        d.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
        d.colorAttachments[0].sourceRGBBlendFactor = blend_factor(ST.sf);
        d.colorAttachments[0].destinationRGBBlendFactor = blend_factor(ST.df);
        d.colorAttachments[0].sourceAlphaBlendFactor = blend_factor(ST.sb);
        d.colorAttachments[0].destinationAlphaBlendFactor = blend_factor(ST.db);
    }
    NSError *e = nil;
    id<MTLRenderPipelineState> pso = [ST.dev newRenderPipelineStateWithDescriptor:d error:&e];
    log_mtl("pipeline state", e);
    {
        extern long gl_dbg_ndraw, gl_dbg_npso;
        gl_dbg_npso++;
    }
    if (!pso) return nil;
    int slot = *n < 16 ? *n : 15;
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
    const uint8_t *v = (const uint8_t *)a->ptr + (size_t)i * a->stride;
    if ((uintptr_t)a->ptr < 0x100000000ull && buf) {
        Buf *b = buf_of(buf);
        if (b) v = (const uint8_t *)b->b.contents + (uintptr_t)a->ptr + (size_t)i * a->stride;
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

static void begin_pass(id<MTLTexture> target, int clear) {
    if (ST.enc) [ST.enc endEncoding], ST.enc = nil;
    if (!ST.cb) {
        ST.cb = [ST.queue commandBuffer];
        ST.drawable = [ST.layer nextDrawable];
    }
    MTLRenderPassDescriptor *pd = [MTLRenderPassDescriptor renderPassDescriptor];
    pd.colorAttachments[0].texture = target ? target : ST.drawable.texture;
    if (gl_dbg_rt && !target) pd.colorAttachments[0].texture = gl_dbg_rt;
    pd.colorAttachments[0].loadAction = clear ? MTLLoadActionClear : MTLLoadActionLoad;
    pd.colorAttachments[0].storeAction = MTLStoreActionStore;
    if (clear) {
        extern int gl_dbg_clr[4];
        MTLClearColor cc = gl_dbg_clr[0] >= 0
                               ? MTLClearColorMake(gl_dbg_clr[0], gl_dbg_clr[1], gl_dbg_clr[2], gl_dbg_clr[3])
                               : MTLClearColorMake(ST.clr[0], ST.clr[1], ST.clr[2], ST.clr[3]);
        pd.colorAttachments[0].clearColor = cc;
    }
    ST.enc = [ST.cb renderCommandEncoderWithDescriptor:pd];
    ST.cleared = 0, ST.frame_draws++;
    static int bp;
    if (GLTRACE && bp++ < 40) TRACE("begin_pass target=%p clear=%d", target, clear);
}

static Tex *cur_target(void) {
    Fbo *f = fbo_of(ST.cur_fbo);
    return f ? tex_of(f->tex) : NULL;
}

static GLsizei vec_bytes(int ty) {
    switch (ty) {
    case TY_FLOAT: return 4;
    case TY_VEC2: return 8;
    case TY_VEC3: return 12;
    default: return 16;
    }
}

static void set_viewport(void) {
    Tex *ft = cur_target();
    int w = ft ? ft->w : gl_dbg_rt ? (int)gl_dbg_rt.width : (int)ST.layer.drawableSize.width;
    int h = ft ? ft->h : gl_dbg_rt ? (int)gl_dbg_rt.height : (int)ST.layer.drawableSize.height;
    float sx = ST.vp[2] > 0 ? (float)w / ST.vp[2] : 1, sy = ST.vp[3] > 0 ? (float)h / ST.vp[3] : 1;
    MTLViewport v = {ST.vp[0] * sx, h - (ST.vp[1] + ST.vp[3]) * sy, ST.vp[2] * sx, ST.vp[3] * sy, 0, 1};
    [ST.enc setViewport:v];
}

static void draw_prims(GLenum mode, GLint first, GLsizei count) {
    if (!ST.layer || count <= 0) return;
    Prog *p = prog_of(ST.cur_prog);
    Tex *ft = cur_target();
    id<MTLRenderPipelineState> pso = pso_for(p, ft ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatBGRA8Unorm);
    if (!pso) return;
    GLsizei need = count * 16;
    if (ST.stage_cap < need) {
        ST.stage = [ST.dev newBufferWithLength:need * sizeof(float) options:MTLResourceStorageModeShared];
        ST.stage_cap = need;
    }
    float *st = ST.stage.contents;
    for (GLsizei i = 0; i < count; i++) {
        float *d = st + (size_t)i * 16;
        read_attr(&ST.vao, ST.arr_buf, first + i, d);
        read_attr(&ST.ca, ST.arr_buf, first + i, d + 4);
        read_attr(&ST.tc[0], ST.arr_buf, first + i, d + 8);
        read_attr(&ST.tc[1], ST.arr_buf, first + i, d + 12);
    }
    static int dn;
    if (GLTRACE && dn++ < 24) {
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
        TRACE("draw v0=(%.1f %.1f) prog=%u mode=%#x n=%d fbo=%d ndc=(%.2f %.2f %.2f) w=%.2f", st[0], st[1],
              ST.cur_prog, mode, count, ft != 0, cp[0] / (cp[3] ? cp[3] : 1), cp[1] / (cp[3] ? cp[3] : 1),
              cp[2] / (cp[3] ? cp[3] : 1), cp[3]);
    }
    begin_pass(ft ? ft->t : nil, ST.cleared);
    [ST.enc setRenderPipelineState:pso];
    [ST.enc setVertexBuffer:ST.stage offset:0 atIndex:0];
    // uniform blobs laid out by the translator's IR offsets
    GLsizei vsz = p ? p->ir.blob_v : 128;
    float vb[1024] = {0};
    if (p) {
        for (int i = 0; i < p->ir.n_uniforms; i++) {
            GlUniform *u = &p->ir.uniforms[i];
            if (u->off[0] < 0) continue;
            memcpy((char *)vb + u->off[0], p->uval[u->loc], vec_bytes(u->type));
        }
        memcpy((char *)vb + p->ir.off_proj, ST.proj, 64);
        memcpy((char *)vb + p->ir.off_mv, ST.mv, 64);
        for (int c = 0; c < 4; c++)  // Metal y is down, GL y is up
            *(float *)((char *)vb + p->ir.off_proj + c * 16 + 4) *= -1;
    } else {
        memcpy(vb, ST.proj, 64);
        memcpy(vb + 16, ST.mv, 64);
    }
    [ST.enc setVertexBytes:vb length:vsz atIndex:1];
    set_viewport();
    if (p) {
        GLsizei fsz = p->ir.blob_f;
        float fb[1024] = {0};
        for (int i = 0; i < p->ir.n_uniforms; i++) {
            GlUniform *u = &p->ir.uniforms[i];
            if (u->off[1] < 0) continue;
            memcpy((char *)fb + u->off[1], p->uval[u->loc], vec_bytes(u->type));
        }
        [ST.enc setFragmentBytes:fb length:fsz atIndex:1];
        for (int i = 0; i < p->ir.n_uniforms; i++) {
            GlUniform *u = &p->ir.uniforms[i];
            if (u->type != TY_SAMP) continue;
            Tex *t = tex_of(ST.tex_bind[p->usamp[u->loc]]);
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
            [ST.enc setFragmentTexture:t ? t->t : ST.dummy atIndex:u->slot];
            [ST.enc setFragmentSamplerState:
                       sampler_of(ST.minf[p->usamp[u->loc]], ST.magf[p->usamp[u->loc]],
                                  ST.ws[p->usamp[u->loc]], ST.wt[p->usamp[u->loc]])
                                  atIndex:u->slot];
        }
    } else {
        Tex *t = tex_of(ST.tex_bind[0]);
        [ST.enc setFragmentTexture:t ? t->t : ST.dummy atIndex:0];
        [ST.enc setFragmentSamplerState:sampler_of(ST.minf[0], ST.magf[0], ST.ws[0], ST.wt[0]) atIndex:0];
    }
    {
        extern long gl_dbg_ndraw, gl_dbg_npso;
        gl_dbg_ndraw++;
    }
    switch (mode) {
    case GL_TRIANGLES:
        [ST.enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:first vertexCount:count];
        break;
    case GL_TRIANGLE_STRIP:
        [ST.enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:first vertexCount:count];
        break;
    default:  // GL_TRIANGLE_FAN: Metal has no fan; emit the triangle list
        if (count < 3) break;
        GLsizei in = (count - 2) * 3;
        if (ST.idx_cap < in) {
            ST.idx = [ST.dev newBufferWithLength:in * sizeof(uint32_t) options:MTLResourceStorageModeShared];
            ST.idx_cap = in;
        }
        uint32_t *ix = ST.idx.contents;
        for (GLsizei i = 0; i < count - 2; i++) ix[i * 3] = first, ix[i * 3 + 1] = first + i + 1, ix[i * 3 + 2] = first + i + 2;
        [ST.enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:in indexType:MTLIndexTypeUInt32
                          indexBuffer:ST.idx indexBufferOffset:0];
        break;
    }
}

static void draw_elements(GLenum mode, GLsizei count, GLenum type, const void *indices, GLint base) {
    (void)mode;
    (void)base;
    if (!ST.layer || count <= 0) return;
    GLsizei isz = type == GL_UNSIGNED_SHORT ? 2 : 4;
    const uint8_t *ix = (const uint8_t *)indices;
    if ((uintptr_t)indices < 0x100000000ull && (ST.elem_buf || ST.arr_buf)) {
        Buf *b = buf_of(ST.elem_buf ? ST.elem_buf : ST.arr_buf);
        if (b) ix = (const uint8_t *)b->b.contents + (uintptr_t)indices;
    }
    if (ST.idx_cap < count) {
        ST.idx = [ST.dev newBufferWithLength:count * sizeof(uint32_t) options:MTLResourceStorageModeShared];
        ST.idx_cap = count;
    }
    uint32_t *dst = ST.idx.contents;
    for (GLsizei i = 0; i < count; i++) dst[i] = type == GL_UNSIGNED_SHORT ? ((const uint16_t *)ix)[i] : ((const uint32_t *)ix)[i];
    (void)isz;
    Prog *p = prog_of(ST.cur_prog);
    Tex *ft = cur_target();
    id<MTLRenderPipelineState> pso = pso_for(p, ft ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatBGRA8Unorm);
    if (!pso) return;
    begin_pass(ft ? ft->t : nil, ST.cleared);
    [ST.enc setRenderPipelineState:pso];
    set_viewport();
    [ST.enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:count indexType:MTLIndexTypeUInt32
                      indexBuffer:ST.idx indexBufferOffset:0];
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
    if (!TB.tex || !TB.fbo || !TB.buf || !TB.sh || !TB.prog) exit(2);
    ST.dev = MTLCreateSystemDefaultDevice();
    if (!ST.dev) {
        fprintf(stderr, "glmetal: no Metal device\n");
        return 0;
    }
    ST.queue = [ST.dev newCommandQueue];
    gl_dbg_noblend = getenv("NOITAFORGE_GLNOBLEND") != NULL;
    gl_dbg_err = getenv("NOITAFORGE_GLERR") != NULL;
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
    id<MTLFunction> v = msl_fn(FF_SRC, "ff_vert"), f = msl_fn(FF_SRC, "ff_frag");
    if (!v || !f) return 0;
    ST.ff_v = v, ST.ff_f = f;
    for (int i = 0; i < MAXUNITS; i++) ST.minf[i] = ST.magf[i] = GL_NEAREST, ST.ws[i] = ST.wt[i] = GL_CLAMP_TO_EDGE;
    ST.sf = GL_ONE, ST.df = GL_ZERO, ST.sb = GL_ONE, ST.db = GL_ZERO;
    ST.clr[0] = ST.clr[1] = ST.clr[2] = 0, ST.clr[3] = 1;
    ST.vp[2] = ST.vp[3] = 0;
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
    static int pn;
    if (GLTRACE && pn++ < 40)
        TRACE("present frame_draws=%d cb=%p layer=%p draws=%ld psos=%ld", ST.frame_draws, ST.cb, ST.layer,
              gl_dbg_ndraw, gl_dbg_npso);
    if (ST.view && ST.layer) {
        NSRect b = [ST.view bounds];
        if (!NSEqualRects([ST.layer frame], b)) [ST.layer setFrame:b];
    }
    if (!ST.frame_draws && !ST.cleared) return;
    if (!ST.layer) return;
    if (!ST.cb) begin_pass(nil, 1);
    if (ST.enc) [ST.enc endEncoding];
    [ST.cb commit];
    if (gl_dbg_err) {
        [ST.cb waitUntilCompleted];
        if (ST.cb.error) fprintf(stderr, "glmetal: cb error: %s\n", [[ST.cb.error localizedDescription] UTF8String]);
    }
    if (gl_dbg_rt) {
        static int rn;
        static uint8_t *rbuf;
        int rr = rn++;
        if (rr >= 100 && rr < 130) {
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
    ST.frame_draws = 0, ST.cleared = 0;
}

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
    uint8_t *flip = malloc((size_t)w * h * 4);
    if (!flip) return;
    if (px) {
        for (int y = 0; y < h; y++)  // GL row 0 is v=0 (bottom); Metal row 0 is the top
            memcpy(flip + (size_t)(h - 1 - y) * w * 4, px + (size_t)y * w * 4, (size_t)w * 4);
    } else {
        memset(flip, 0, (size_t)w * h * 4);
    }
    [t->t replaceRegion:MTLRegionMake2D(xoff, yoff, w, h) mipmapLevel:0 slice:0 withBytes:flip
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
        if (m & GL_COLOR_BUFFER_BIT) ST.cleared = 1;
        return;
    }
    p_glClear(m);
}
void glClearColor(GLfloat r, GLfloat g, GLfloat b, GLfloat a) {
    if (gl_backend_metal) {
        ST.clr[0] = r, ST.clr[1] = g, ST.clr[2] = b, ST.clr[3] = a;
        return;
    }
    p_glClearColor(r, g, b, a);
}
void glEnable(GLenum c) {
    if (gl_backend_metal) {
        if (c == GL_BLEND) ST.blend_on = 1;
        if (c == GL_TEXTURE_2D) ST.tex2d_on = 1;
        return;
    }
    p_glEnable(c);
}
void glDisable(GLenum c) {
    if (gl_backend_metal) {
        if (c == GL_BLEND) ST.blend_on = 0;
        if (c == GL_TEXTURE_2D) ST.tex2d_on = 0;
        return;
    }
    p_glDisable(c);
}
void glBindTexture(GLenum t, GLuint id) {
    if (gl_backend_metal) {
        ST.tex_bind[ST.cur_bind] = id;
        return;
    }
    p_glBindTexture(t, id);
}
void glTexParameteri(GLenum t, GLenum pn, GLint v) {
    if (gl_backend_metal) {
        int u = ST.cur_bind;
        if (pn == GL_TEXTURE_MIN_FILTER) ST.minf[u] = v;
        else if (pn == GL_TEXTURE_MAG_FILTER) ST.magf[u] = v;
        else if (pn == GL_TEXTURE_WRAP_S) ST.ws[u] = v;
        else if (pn == GL_TEXTURE_WRAP_T) ST.wt[u] = v;
        return;
    }
    p_glTexParameteri(t, pn, v);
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
    p_glTexImage2D(t, lv, ifmt, w, h, bd, fmt, ty, px);
}
void glTexSubImage2D(GLenum t, GLint lv, GLint xo, GLint yo, GLsizei w, GLsizei h, GLenum fmt, GLenum ty,
                     const void *px) {
    if (gl_backend_metal) {
        const uint8_t *src = pixel_ptr(px, ST.unpack_buf);
        uint8_t *exp = px_expand(src, fmt, w, h);
        if (!exp && fmt != GL_RGBA) return;
        Tex *e = ST.tex_bind[ST.cur_bind] ? tab_find(TB.tex, sizeof(Tex), ST.tex_bind[ST.cur_bind], 1) : NULL;
        if (e) tex_upload(e, w, h, exp ? exp : src, xo, yo, 1);
        free(exp);
        return;
    }
    p_glTexSubImage2D(t, lv, xo, yo, w, h, fmt, ty, px);
}
void glGenTextures(GLsizei n, GLuint *ids) {
    if (gl_backend_metal) {
        for (GLsizei i = 0; i < n; i++) ids[i] = new_id();
        return;
    }
    p_glGenTextures(n, ids);
}
void glDeleteTextures(GLsizei n, const GLuint *ids) {
    if (gl_backend_metal) {
        for (GLsizei i = 0; i < n; i++) {
            Tex *e = tex_of(ids[i]);
            if (e) e->t = nil, e->w = e->h = 0;
        }
        return;
    }
    p_glDeleteTextures(n, ids);
}
void glActiveTexture(GLenum u) {
    if (gl_backend_metal) {
        ST.cur_bind = (GLenum)(u - GL_TEXTURE0) < MAXUNITS ? u - GL_TEXTURE0 : 0;
        return;
    }
    p_glActiveTexture(u);
}
void glClientActiveTexture(GLenum u) {
    if (gl_backend_metal) {
        ST.cur_client = u - GL_TEXTURE0 < MAXUNITS ? u - GL_TEXTURE0 : 0;
        return;
    }
    p_glClientActiveTexture(u);
}
void glEnableClientState(GLenum a) {
    if (gl_backend_metal) {
        if (a == GL_VERTEX_ARRAY) ST.vao.on = 1;
        else if (a == GL_COLOR_ARRAY) ST.ca.on = 1;
        else if (a == GL_TEXTURE_COORD_ARRAY) ST.tc[ST.cur_client].on = 1;
        return;
    }
    p_glEnableClientState(a);
}
void glDisableClientState(GLenum a) {
    if (gl_backend_metal) {
        if (a == GL_VERTEX_ARRAY) ST.vao.on = 0;
        else if (a == GL_COLOR_ARRAY) ST.ca.on = 0;
        else if (a == GL_TEXTURE_COORD_ARRAY) ST.tc[ST.cur_client].on = 0;
        return;
    }
    p_glDisableClientState(a);
}
void glVertexPointer(GLint s, GLenum ty, GLsizei st, const void *p) {
    if (gl_backend_metal) {
        ST.vao = (Arr){s, ty, st, p, ST.vao.on};
        return;
    }
    p_glVertexPointer(s, ty, st, p);
}
void glColorPointer(GLint s, GLenum ty, GLsizei st, const void *p) {
    if (gl_backend_metal) {
        ST.ca = (Arr){s, ty, st, p, ST.ca.on};
        return;
    }
    p_glColorPointer(s, ty, st, p);
}
void glTexCoordPointer(GLint s, GLenum ty, GLsizei st, const void *p) {
    if (gl_backend_metal) {
        ST.tc[ST.cur_client] = (Arr){s, ty, st, p, ST.tc[ST.cur_client].on};
        return;
    }
    p_glTexCoordPointer(s, ty, st, p);
}
void glBlendFunc(GLenum a, GLenum b) {
    if (gl_backend_metal) {
        ST.sf = a, ST.df = b, ST.sb = a, ST.db = b;
        return;
    }
    p_glBlendFunc(a, b);
}
void glBlendFuncSeparate(GLenum a, GLenum b, GLenum c, GLenum d) {
    if (gl_backend_metal) {
        ST.sf = a, ST.df = b, ST.sb = c, ST.db = d;
        return;
    }
    p_glBlendFuncSeparate(a, b, c, d);
}
void glDrawArrays(GLenum mode, GLint first, GLsizei count) {
    if (gl_backend_metal) {
        static int tn;
        if (GLTRACE && tn++ < 60) TRACE("glDrawArrays mode=%#x first=%d count=%d prog=%u", mode, first, count, ST.cur_prog);
        draw_prims(mode, first, count);
        return;
    }
    p_glDrawArrays(mode, first, count);
}
void glUseProgram(GLuint p) {
    if (gl_backend_metal) {
        ST.cur_prog = p;
        return;
    }
    p_glUseProgram(p);
}
GLuint glCreateShader(GLenum t) {
    if (gl_backend_metal) {
        Shader *s = tab_find(TB.sh, sizeof(Shader), new_id(), 1);
        s->type = t;
        TRACE("glCreateShader type=%#x -> %u", t, s->id);
        return s->id;
    }
    return p_glCreateShader(t);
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
    p_glShaderSource(sh, n, v, len);
}
void glCompileShader(GLuint sh) {
    if (gl_backend_metal) {
        TRACE("glCompileShader sh=%u src=%s", sh, sh_of(sh) && sh_of(sh)->src ? "yes" : "NO");
        return;  // validated at link
    }
    p_glCompileShader(sh);
}
void glGetShaderiv(GLuint sh, GLenum pn, GLint *out) {
    if (gl_backend_metal) {
        if (pn == GL_COMPILE_STATUS) *out = 1;
        else *out = 0;
        TRACE("glGetShaderiv sh=%u pn=%#x -> %d", sh, pn, *out);
        return;
    }
    p_glGetShaderiv(sh, pn, out);
}
void glDeleteShader(GLuint sh) {
    if (gl_backend_metal) {
        Shader *s = sh_of(sh);
        if (s) free(s->src), s->src = NULL;
        return;
    }
    p_glDeleteShader(sh);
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
    p_glAttachShader(pr, sh);
}
GLuint glCreateProgram(void) {
    if (gl_backend_metal) {
        Prog *p = tab_find(TB.prog, sizeof(Prog), new_id(), 1);
        memset(p->uval, 0, sizeof p->uval);
        for (int i = 0; i < 64; i++) p->usamp[i] = 0;
        TRACE("glCreateProgram -> %u", p->id);
        return p->id;
    }
    return p_glCreateProgram();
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
            fname = 0;  // vertex replaced below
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
    p_glLinkProgram(pr);
}
void glGetProgramiv(GLuint pr, GLenum pn, GLint *out) {
    if (gl_backend_metal) {
        Prog *p = prog_of(pr);
        if (pn == GL_LINK_STATUS) *out = p && p->linked;
        else *out = 0;
        TRACE("glGetProgramiv pr=%u pn=%#x -> %d", pr, pn, *out);
        return;
    }
    p_glGetProgramiv(pr, pn, out);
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
    p_glDeleteProgram(pr);
}
GLint glGetUniformLocation(GLuint pr, const GLchar *name) {
    if (gl_backend_metal) {
        Prog *p = prog_of(pr);
        if (!p || !p->linked) return -1;
        for (int i = 0; i < p->ir.n_uniforms; i++)
            if (!strcmp(p->ir.uniforms[i].name, name)) return p->ir.uniforms[i].loc;
        return -1;
    }
    return p_glGetUniformLocation(pr, name);
}
void glUniform1i(GLint loc, GLint v) {
    if (gl_backend_metal) {
        Prog *p = prog_of(ST.cur_prog);
        if (!p || loc < 0 || loc >= 64) return;
        for (int i = 0; i < p->ir.n_uniforms; i++)
            if (p->ir.uniforms[i].loc == loc && p->ir.uniforms[i].type == TY_SAMP) {
                p->usamp[loc] = v < MAXUNITS ? v : 0;
                return;
            }
        p->uval[loc][0] = (float)v;
        return;
    }
    p_glUniform1i(loc, v);
}
void glUniform1f(GLint loc, GLfloat v) {
    if (gl_backend_metal) {
        Prog *p = prog_of(ST.cur_prog);
        if (p && loc >= 0 && loc < 64) p->uval[loc][0] = v;
        return;
    }
    p_glUniform1f(loc, v);
}
void glUniform2f(GLint loc, GLfloat x, GLfloat y) {
    if (gl_backend_metal) {
        Prog *p = prog_of(ST.cur_prog);
        if (p && loc >= 0 && loc < 64) p->uval[loc][0] = x, p->uval[loc][1] = y;
        return;
    }
    p_glUniform2f(loc, x, y);
}
void glUniform4f(GLint loc, GLfloat x, GLfloat y, GLfloat z, GLfloat w) {
    if (gl_backend_metal) {
        Prog *p = prog_of(ST.cur_prog);
        if (p && loc >= 0 && loc < 64) p->uval[loc][0] = x, p->uval[loc][1] = y, p->uval[loc][2] = z,
                                  p->uval[loc][3] = w;
        return;
    }
    p_glUniform4f(loc, x, y, z, w);
}
void glUniform4fv(GLint loc, GLsizei n, const GLfloat *v) {
    if (gl_backend_metal) {
        Prog *p = prog_of(ST.cur_prog);
        if (p && loc >= 0 && loc < 64 && n <= 4) memcpy(p->uval[loc], v, (size_t)n * 4);
        return;
    }
    p_glUniform4fv(loc, n, v);
}
void glBindFramebuffer(GLenum t, GLuint id) {
    if (gl_backend_metal) {
        ST.cur_fbo = id;
        return;
    }
    p_glBindFramebuffer(t, id);
}
void glGenFramebuffers(GLsizei n, GLuint *ids) {
    if (gl_backend_metal) {
        for (GLsizei i = 0; i < n; i++) {
            Fbo *f = tab_find(TB.fbo, sizeof(Fbo), new_id(), 1);
            ids[i] = f->id, f->tex = 0;
        }
        return;
    }
    p_glGenFramebuffers(n, ids);
}
GLenum glCheckFramebufferStatus(GLenum t) {
    if (gl_backend_metal) {
        Fbo *f = fbo_of(ST.cur_fbo);
        return f && f->tex ? GL_FRAMEBUFFER_COMPLETE : GL_FRAMEBUFFER_INCOMPLETE_ATTACHMENT;
    }
    return p_glCheckFramebufferStatus(t);
}
void glFramebufferTexture2D(GLenum t, GLenum at, GLenum tt, GLuint tex, GLint lv) {
    if (gl_backend_metal) {
        Fbo *f = fbo_of(ST.cur_fbo);
        if (f) f->tex = tex;
        return;
    }
    p_glFramebufferTexture2D(t, at, tt, tex, lv);
}
void glBindBuffer(GLenum t, GLuint id) {
    if (gl_backend_metal) {
        if (t == GL_ARRAY_BUFFER) ST.arr_buf = id;
        else if (t == GL_ELEMENT_ARRAY_BUFFER) ST.elem_buf = id;
        else if (t == GL_PIXEL_UNPACK_BUFFER) ST.unpack_buf = id;
        else if (t == GL_PIXEL_PACK_BUFFER) ST.pack_buf = id;
        return;
    }
    p_glBindBuffer(t, id);
}
void glGenBuffers(GLsizei n, GLuint *ids) {
    if (gl_backend_metal) {
        for (GLsizei i = 0; i < n; i++) {
            Buf *b = tab_find(TB.buf, sizeof(Buf), new_id(), 1);
            ids[i] = b->id;
        }
        return;
    }
    p_glGenBuffers(n, ids);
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
        else *out = 0;
        return;
    }
    p_glGetIntegerv(pn, out);
}
void glGetBufferParameteriv(GLenum t, GLenum pn, GLint *out) {
    if (gl_backend_metal) {
        if (!out) return;
        Buf *b = buf_of(bound_buffer(t));
        *out = pn == GL_BUFFER_SIZE && b ? b->size : 0;
        return;
    }
    p_glGetBufferParameteriv(t, pn, out);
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
    p_glBufferData(t, size, data, usage);
}
void *glMapBuffer(GLenum t, GLenum access) {
    if (gl_backend_metal) {
        Buf *b = buf_of(bound_buffer(t));
        return b ? b->b.contents : NULL;
    }
    return p_glMapBuffer(t, access);
}
GLboolean glUnmapBuffer(GLenum t) {
    if (gl_backend_metal) {
        Buf *b = buf_of(bound_buffer(t));
        if (b) [b->b didModifyRange:NSMakeRange(0, b->size)];
        return GL_TRUE;
    }
    return p_glUnmapBuffer(t);
}
void glGetBufferPointerv(GLenum t, GLenum pn, void **out) {
    if (gl_backend_metal) {
        *out = glMapBuffer(t, GL_READ_WRITE);
        return;
    }
    p_glGetBufferPointerv(t, pn, out);
}
void glMultiDrawElements(GLenum mode, const GLsizei *counts, GLenum type, const void *const *idx, GLsizei n) {
    if (gl_backend_metal) {
        for (GLsizei i = 0; i < n; i++) draw_elements(mode, counts[i], type, idx[i], 0);
        return;
    }
    p_glMultiDrawElements(mode, counts, type, idx, n);
}
void glMultiDrawElementsBaseVertex(GLenum mode, const GLsizei *counts, GLenum type, const void *const *idx,
                                   GLsizei n, const GLint *base) {
    if (gl_backend_metal) {
        (void)base;
        for (GLsizei i = 0; i < n; i++) draw_elements(mode, counts[i], type, idx[i], base ? base[i] : 0);
        return;
    }
    p_glMultiDrawElementsBaseVertex(mode, counts, type, idx, n, base);
}
void glViewport(GLint x, GLint y, GLsizei w, GLsizei h) {
    if (gl_backend_metal) {
        ST.vp[0] = x, ST.vp[1] = y, ST.vp[2] = w, ST.vp[3] = h;
        return;
    }
    p_glViewport(x, y, w, h);
}
void glPushAttrib(GLbitfield m) {
    if (gl_backend_metal) {
        if (m & GL_VIEWPORT_BIT && ST.attrib_sp < 64)
            for (int i = 0; i < 4; i++) ST.attrib_stack[ST.attrib_sp++] = ST.vp[i];
        return;
    }
    p_glPushAttrib(m);
}
void glPopAttrib(void) {
    if (gl_backend_metal) {
        if (ST.attrib_sp)
            for (int i = 0; i < 4; i++) ST.vp[i] = ST.attrib_stack[--ST.attrib_sp];
        return;
    }
    p_glPopAttrib();
}
void glMatrixMode(GLenum m) {
    if (gl_backend_metal) {
        static int mn;
        if (GLTRACE && mn++ < 60) TRACE("glMatrixMode %#x (was %d)", m, ST.matrix_mode);
        ST.matrix_mode = m;
        return;
    }
    p_glMatrixMode(m);
}
void glLoadIdentity(void) {
    if (gl_backend_metal) {
        static int ln;
        if (GLTRACE && ln++ < 60) TRACE("glLoadIdentity mode=%d", ST.matrix_mode);
        mat_ident(ST.matrix_mode == GL_PROJECTION ? ST.proj : ST.mv);
        return;
    }
    p_glLoadIdentity();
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
    p_glOrtho(l, r, b, t, n, f);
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
    p_glScalef(x, y, z);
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
    return p_glGetString(name);
}
GLsync glFenceSync(GLenum c, GLbitfield f) {
    if (gl_backend_metal) {
        (void)c, (void)f;
        return (GLsync)0x1;  // never waited on in any measured session
    }
    return p_glFenceSync(c, f);
}
GLenum glClientWaitSync(GLsync s, GLbitfield f, GLuint64 t) {
    if (gl_backend_metal) {
        (void)f, (void)t;
        return s ? GL_ALREADY_SIGNALED : GL_CONDITION_SATISFIED;
    }
    return p_glClientWaitSync(s, f, t);
}
GLboolean glIsSync(GLsync s) {
    if (gl_backend_metal) return s ? GL_TRUE : GL_FALSE;
    return p_glIsSync(s);
}
void glDeleteSync(GLsync s) {
    if (gl_backend_metal) {
        (void)s;
        return;
    }
    p_glDeleteSync(s);
}
