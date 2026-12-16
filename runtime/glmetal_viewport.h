#pragma once
/* Cont80: pure viewport-rect math for glmetal.m set_viewport, factored
 * into a header so the scale/zero/FBO matrix is unit-testable without a
 * Metal encoder (scratch test includes this header directly).
 *
 * Guest glViewport args are window-point GL coords (origin bottom-left);
 * the Metal target is in pixels (origin top-left). Scale s =
 * drawable/window ratio (layer.contentsScale) for the default
 * framebuffer, 1 for FBO targets (already texture pixels).
 * Cont80 zero-size rule (Terra-S3 cont79 review): guest w/h <= 0 maps
 * to a ZERO-AREA Metal viewport (nothing rasterizes, exactly like GL
 * with a zero viewport) — NOT a full-target substitution. (Negative
 * sizes are GL_INVALID_VALUE on host GL and leave state unchanged;
 * the shim stores raw args, so <=0 is treated zero-area here.) */
typedef struct { double x, y, w, h; } NFMetalRect;

static inline void nf_metal_viewport(const int vp[4], int target_h, double scale,
                                     NFMetalRect *out, int *zero_area) {
    if (vp[2] > 0 && vp[3] > 0) {
        out->x = vp[0] * scale;
        out->y = target_h - (vp[1] + vp[3]) * scale;
        out->w = vp[2] * scale;
        out->h = vp[3] * scale;
        *zero_area = 0;
    } else {
        out->x = 0; out->y = 0; out->w = 0; out->h = 0;
        *zero_area = 1;
    }
}
