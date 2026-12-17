/*
 * gsim.m — POC: can a Metal compute kernel run the falling-sand liquid sim
 * faster than a CPU scalar loop, at Noita scale, with identical output?
 *
 * The execution-model question (option 3 from the ceiling analysis): the frame
 * is CPU-bound on the lifted cell simulation (88% of busy samples), the GPU is
 * ~90% idle (4.4-5..3 ms busy vs an ~8.7 ms frame, METAL-POC.md), and guest
 * memory is one host mmap (zero-copy). The checkerboard-pass structure already
 * exists in the game. So: express the liquid update as a Metal compute kernel
 * and measure it against the same update as a CPU scalar loop.
 *
 * The CA (double-buffered, conflict-free, deterministic — no RNG, so CPU and
 * GPU trivially agree):
 *   - cells are densities: 0 = air, 1 = water, 3 = stone (solid floor).
 *   - a water cell falls into the cell below when that cell is lighter (air);
 *     the cell below receives it. Water on water / water on stone stays.
 *   - one thread per cell, ping-pong A/B each pass. One pass == one of the
 *     game's checkerboard passes (a vertical flow step).
 *
 * This is the faithful-but-minimal core of CLiquidCell::Update (fall + receive,
 * density compare). Noita's LCG sideways drift, multi-material cascades and
 * wake/swap logic are refinements the real tranche would add; this POC answers
 * the execution-model question (GPU parallelism vs CPU scalar) cleanly.
 *
 * Build (from worktree root):
 *   clang -O2 -fobjc-arc -framework Metal -framework Foundation \
 *         -o build/native/gsim poc/gpu-sim/gsim.m
 * Run:
 *   build/native/gsim [W] [H] [passes]        (default 512 512 60)
 *   build/native/gsim sweep                    (a size sweep)
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <math.h>
#import <time.h>

#define STONE 3.0f
#define WATER 1.0f

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

/* ---- the CA, as a CPU scalar reference ---- */
/* One pass A->B. Mirrors the MSL kernel exactly. */
static void cpu_pass(const float *A, float *B, int W, int H) {
    for (int y = 0; y < H; y++) {
        for (int x = 0; x < W; x++) {
            int i = y * W + x;
            float me = A[i];
            float up   = (y > 0)     ? A[i - W] : STONE;
            float down = (y + 1 < H) ? A[i + W] : STONE;
            int is_liq = (me > 0.0f && me < STONE);
            int i_falls = is_liq && (down < me);
            int up_falls_in = (up > 0.0f && up < STONE) && (me < up);
            float out;
            if (i_falls)        out = down;
            else if (up_falls_in) out = up;
            else                out = me;
            B[i] = out;
        }
    }
}

/* ---- init: stone floor + a falling water block + a second basin ---- */
static void init_grid(float *g, int W, int H) {
    memset(g, 0, sizeof(float) * (size_t)W * H);          /* air */
    int floor_y = H - 64;
    for (int y = floor_y; y < H; y++)
        for (int x = 0; x < W; x++)
            g[y * W + x] = STONE;                          /* floor */
    /* a water column high up (falls a long way) */
    for (int y = 16; y < 16 + 96; y++)
        for (int x = W/4; x < W/4 + 48; x++)
            if (y < H && x < W) g[y * W + x] = WATER;
    /* a second, wider but shorter block (pools differently) */
    for (int y = 40; y < 40 + 40; y++)
        for (int x = W/2; x < W/2 + 120; x++)
            if (y < H && x < W) g[y * W + x] = WATER;
}

/* ---- the MSL kernel (inline, like glmetal.m). Mirrors cpu_pass exactly. ---- */
static const char *MSL_FULL =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "constant float STONE = 3.0;\n"
    "kernel void gsim_pass(device const float *A [[buffer(0)]],\n"
    "                      device float *B [[buffer(1)]],\n"
    "                      constant uint2 &dims [[buffer(2)]],\n"
    "                      uint2 gid [[thread_position_in_grid]]) {\n"
    "  uint W = dims.x, H = dims.y;\n"
    "  uint x = gid.x, y = gid.y;\n"
    "  if (x >= W || y >= H) return;\n"
    "  uint i = y * W + x;\n"
    "  float me = A[i];\n"
    "  float up   = (y > 0)     ? A[i - W] : STONE;\n"
    "  float down = (y + 1 < H) ? A[i + W] : STONE;\n"
    "  bool is_liq = (me > 0.0 && me < STONE);\n"
    "  bool i_falls = is_liq && (down < me);\n"
    "  bool up_falls_in = (up > 0.0 && up < STONE) && (me < up);\n"
    "  float out;\n"
    "  if (i_falls)          out = down;\n"
    "  else if (up_falls_in) out = up;\n"
    "  else                  out = me;\n"
    "  B[i] = out;\n"
    "}\n";

static double run_cpu(float *A, float *B, int W, int H, int passes) {
    double t0 = now_ms();
    float *src = A, *dst = B;
    for (int p = 0; p < passes; p++) {
        cpu_pass(src, dst, W, H);
        float *tmp = src; src = dst; dst = tmp;
    }
    double t1 = now_ms();
    /* leave the result in A (copy back if passes was odd) */
    if (passes % 2 == 1) memcpy(A, B, sizeof(float) * (size_t)W * H);
    return t1 - t0;
}

static double run_gpu(id <MTLDevice> dev, float *Ahost, float *Bhost,
                      int W, int H, int passes) {
    /* upload */
    id <MTLBuffer> bufA = [dev newBufferWithBytes:Ahost length:sizeof(float)*W*H
                                         options:MTLResourceStorageModeShared];
    id <MTLBuffer> bufB = [dev newBufferWithBytes:Bhost length:sizeof(float)*W*H
                                         options:MTLResourceStorageModeShared];
    struct { unsigned int x, y; } dims = { (unsigned)W, (unsigned)H };
    id <MTLBuffer> bufD = [dev newBufferWithBytes:&dims length:sizeof(dims)
                                         options:MTLResourceStorageModeShared];
    NSError *e = nil;
    id <MTLLibrary> lib = [dev newLibraryWithSource:@(MSL_FULL) options:nil error:&e];
    if (!lib) { fprintf(stderr, "gsim: MSL compile: %s\n", [[e localizedDescription] UTF8String]); return -1; }
    id <MTLFunction> fn = [lib newFunctionWithName:@"gsim_pass"];
    id <MTLComputePipelineState> pso =
        [dev newComputePipelineStateWithFunction:fn error:&e];
    if (!pso) { fprintf(stderr, "gsim: PSO: %s\n", [[e localizedDescription] UTF8String]); return -1; }
    id <MTLCommandQueue> q = [dev newCommandQueue];

    MTLSize tg = MTLSizeMake(16, 16, 1);
    MTLSize grid = MTLSizeMake((W + 15) / 16 * 16, (H + 15) / 16 * 16, 1);

    /* warmup (first dispatch compiles/sets up) */
    {
        id <MTLCommandBuffer> cb = [q commandBuffer];
        id <MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setComputePipelineState:pso];
        [enc setBuffer:bufA offset:0 atIndex:0];
        [enc setBuffer:bufB offset:0 atIndex:1];
        [enc setBuffer:bufD offset:0 atIndex:2];
        [enc dispatchThreads:grid threadsPerThreadgroup:tg];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
    }

    /* timed: one command buffer, `passes` dispatches, ping-pong A/B */
    double t0 = now_ms();
    id <MTLCommandBuffer> cb = [q commandBuffer];
    id <MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:pso];
    [enc setBuffer:bufD offset:0 atIndex:2];
    for (int p = 0; p < passes; p++) {
        id <MTLBuffer> rd = (p % 2 == 0) ? bufA : bufB;
        id <MTLBuffer> wr = (p % 2 == 0) ? bufB : bufA;
        [enc setBuffer:rd offset:0 atIndex:0];
        [enc setBuffer:wr offset:0 atIndex:1];
        [enc dispatchThreads:grid threadsPerThreadgroup:tg];
    }
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    double t1 = now_ms();

    /* read back the final state (which buffer holds it depends on pass parity:
     * even passes end in bufA, odd in bufB) */
    id <MTLBuffer> finalGPU = (passes % 2 == 0) ? bufA : bufB;
    memcpy(Ahost, [finalGPU contents], sizeof(float) * (size_t)W * H);
    return t1 - t0;
}

static int compare(const float *a, float *b, int W, int H, double *maxdiff) {
    int bad = 0;
    double md = 0;
    for (int i = 0; i < W * H; i++) {
        double d = fabs((double)a[i] - (double)b[i]);
        if (d > md) md = d;
        if (d > 1e-6) bad++;
    }
    *maxdiff = md;
    return bad;
}

static void one_size(int W, int H, int passes, int verbose) {
    size_t n = (size_t)W * H;
    float *A = malloc(n * sizeof(float));
    float *B = malloc(n * sizeof(float));
    float *Ac = malloc(n * sizeof(float));   /* CPU result */
    float *Bg = malloc(n * sizeof(float));   /* GPU scratch */
    init_grid(A, W, H);
    memcpy(B, A, n * sizeof(float));
    memcpy(Ac, A, n * sizeof(float));
    memcpy(Bg, A, n * sizeof(float));

    id <MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) { fprintf(stderr, "gsim: no Metal device\n"); return; }

    double tc = run_cpu(Ac, Bg, W, H, passes);
    double tg = run_gpu(dev, A, B, W, H, passes);

    double maxdiff = 0;
    int badc = compare(Ac, A, W, H, &maxdiff);

    if (verbose) {
        printf("  %4dx%-4d  cpu %8.2f ms   gpu %8.2f ms   speedup %5.2fx   "
               "match %s (maxdiff %.1e)\n",
               W, H, tc, tg, tc / tg, badc == 0 ? "EXACT" : "DIFF", maxdiff);
    } else {
        printf("%4dx%-4d passes=%d  cpu %8.2f ms  gpu %8.2f ms  speedup %5.2fx  "
               "match=%s maxdiff=%.1e\n",
               W, H, passes, tc, tg, tc / tg, badc == 0 ? "EXACT" : "DIFF", maxdiff);
    }
    free(A); free(B); free(Ac); free(Bg);
}

int main(int argc, char **argv) {
    if (argc >= 2 && !strcmp(argv[1], "sweep")) {
        printf("gpu-sim POC: falling-sand liquid CA, CPU scalar vs Metal compute\n");
        printf("(double-buffered, deterministic; one pass = one vertical flow step)\n\n");
        int passes = 60;
        int sizes[] = {256, 512, 1024, 2048};
        for (int s = 0; s < 4; s++) one_size(sizes[s], sizes[s], passes, 1);
        printf("\n(cells = W*H; speedup = cpu_ms / gpu_ms; match = CPU vs GPU output)\n");
        return 0;
    }
    int W = (argc > 2) ? atoi(argv[1]) : 512;
    int H = (argc > 3) ? atoi(argv[2]) : 512;
    int passes = (argc > 4) ? atoi(argv[3]) : 60;
    one_size(W, H, passes, 0);
    return 0;
}