#pragma once

// GLSL 1.10 (the dialect Noita's shaders use) to MSL translation; see docs/GL-SURFACE.md.
// The translator handles the measured dialect: #version/#define/#ifdef/#ifndef/#else/#endif,
// uniform/varying/attribute/const declarations of float/vecN/sampler2D, functions, if/else,
// simple for loops, return, swizzles, constructors and the math built-ins MSL already has,
// texture2D, and the fixed-function built-ins (gl_Position, gl_FrontColor, gl_Color, gl_Vertex,
// gl_MultiTexCoord0/1, gl_TexCoord[], gl_ProjectionMatrix, gl_ModelViewMatrix). Anything else
// fails the link loudly instead of compiling wrong.

enum { TY_FLOAT, TY_VEC2, TY_VEC3, TY_VEC4, TY_SAMP, TY_INT, TY_BOOL, TY_MAT4, TY_VOID, TY_MAT2, TY_MAT3 };

typedef struct {
    char *name;
    int type;    // TY_FLOAT..TY_MAT4 or TY_SAMP
    int loc;     // uniform location (all uniforms; samplers included)
    int slot;    // sampler2D: texture/sampler slot
    int stage;   // 1 vertex, 2 fragment
    int off[2];  // byte offset in the stage's uniform blob (-1: not in it)
} GlUniform;

typedef struct {
    char *name;
    int type;    // never sampler
    int user;    // stage_in/out index
    int stage;   // 1 vertex, 2 fragment
} GlVary;

typedef struct {
    GlUniform *uniforms;
    int n_uniforms;
    GlVary *varyings;
    int n_varyings;
    int n_samplers;          // sampler2D uniforms, in declaration order
    int uses_position;       // gl_Position written (vertex)
    int off_proj, off_mv;    // vertex blob: projection / modelview offsets
    int blob_v, blob_f;      // vertex / fragment blob sizes in bytes
    char *err;               // first failure, NULL on success
} GlProgramIr;

// Translate one vertex + one fragment source into MSL. Returns 0 on success (*err set on
// failure); the IR describes the program's uniforms/varyings for the object layer.
int gltrans_translate(const char *vert_src, const char *frag_src, char **msl_vert, char **msl_frag,
                      GlProgramIr *ir);
void gltrans_free_ir(GlProgramIr *ir);