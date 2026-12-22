#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "gltrans.h"

static int fails;
#define CHECK(name, cond)                                                                             \
    do {                                                                                              \
        int ok_ = (cond) != 0;                                                                        \
        printf("%-64s %s\n", name, ok_ ? "ok  " : "FAIL");                                              \
        fails += !ok_;                                                                                \
    } while (0)

static int has_uniform(const GlProgramIr *ir, const char *name) {
    for (int i = 0; i < ir->n_uniforms; i++)
        if (!strcmp(ir->uniforms[i].name, name)) return 1;
    return 0;
}

int main(void) {
    const char *vs = "void main() {\n"
                     "  gl_Position = gl_ProjectionMatrix * gl_ModelViewMatrix * gl_Vertex;\n"
                     "}\n";
    // Mods inject helper functions before later global declarations. collect_decls must keep
    // scanning past function definitions/prototypes instead of mistaking the function name for a
    // variable and stopping at the '('.
    const char *fs = "uniform vec4 first;\n"
                     "vec3 helper(vec3 c) {\n"
                     "  return c * c;\n"
                     "}\n"
                     "uniform vec4 after_function;\n"
                     "void main() {\n"
                     "  gl_FragColor = after_function + first;\n"
                     "}\n";
    char *mv = NULL, *mf = NULL;
    GlProgramIr ir = {0};
    int rc = gltrans_translate(vs, fs, &mv, &mf, &ir);
    CHECK("translates declarations after injected functions", rc == 0);
    CHECK("collects uniform after function definition", has_uniform(&ir, "after_function"));
    // The uniform struct must include fields for the slots assigned after the earlier uniforms.
    CHECK("fragment MSL emits uniform struct field for later slot", mf && strstr(mf, "float4 u1;"));
    if (rc == 0) {
        free(mv);
        free(mf);
        gltrans_free_ir(&ir);
    }
    return fails ? 1 : 0;
}
