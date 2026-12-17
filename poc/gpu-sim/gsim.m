/*
 * gsim.m — POC: can a Metal compute kernel run the falling-sand liquid sim
 * faster than a CPU scalar loop, at Noita scale, with identical output?
 *
 * Extended (stage 2) to face the two high-risk blockers from the feasibility
 * read:
 *   - DETERMINISM: the game's sim consumes a shared LCG in cell-update order;
 *     a GPU has no such order. This POC uses a POSITION-SEEDED hash RNG (the
 *     sideways drift), which is order-independent by construction — so CPU and
 *     GPU must agree bit-exactly. If they do, the determinism blocker is
 *     answered: a parallel RNG scheme is reproducible and race-free.
 *   - MINIMAL CORE: the game's liquid does an LCG sideways drift (1-in-3, the
 *     "rand%3" in PROFILE.md) and has multiple materials. This adds the drift
 *     and a second, denser liquid (lava) over water, so the density cascade is
 *     exercised too.
 *
 * The CA (double-buffered; one pass == one of the game's checkerboard passes):
 *   materials: 0 air, 1.0 water, 1.5 lava, 3.0 stone (solid). is_liquid =
 *   0 < c < stone. Each cell decides a move from the READ state:
 *     1. fall  — a liquid cell moves down when the cell below is lighter;
 *     2. drift — else, with a 1-in-3 position-seeded roll, sideways into a
 *                lighter/air cell (the game's LCG drift, position-seeded);
 *     3. stay.
 *   Then B[i] = the density that ends at i: i's own move wins (a swap), else
 *   whichever neighbour moves into i (above, then left, then right), else i.
 *
 * Known approximation, stated plainly: with mixed densities a cascade can shed
 * a little density (lava over water is not perfectly conservative in one pass).
 * The real tranche would use Noita's wake/swap logic for exact conservation;
 * this POC's job is determinism + the perf ceiling, and CPU/GPU parity is
 * unaffected because both run the identical rule.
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

#define AIR   0.0f
#define WATER 1.0f
#define LAVA  1.5f
#define STONE 3.0f

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

/* Position-seeded 32-bit hash — identical in C and MSL. Order-independent:
 * a cell's roll depends only on (x, y, pass), never on execution order. */
static inline unsigned hash3(unsigned x, unsigned y, unsigned p) {
    unsigned h = x * 0x9E3779B1u + y * 0x85EBCA6Bu + p * 0xC2B2AE35u;
    h ^= h >> 15; h *= 0x2545F491u; h ^= h >> 13;
    return h;
}

#define MOVE_STAY 0
#define MOVE_DOWN 1
#define MOVE_LEFT 2
#define MOVE_RIGHT 3

/* One cell's move from the read state. Mirrors the MSL move_of exactly. */
static int move_of(const float *A, int x, int y, int W, int H, unsigned pass) {
    int i = y * W + x;
    float me = A[i];
    if (!(me > AIR && me < STONE)) return MOVE_STAY;          /* not liquid */
    float down = (y + 1 < H) ? A[i + W] : STONE;
    if (down < me) return MOVE_DOWN;                           /* fall */
    unsigned r = hash3((unsigned) x, (unsigned) y, pass);
    if ((r % 3u) == 0u) {                                      /* 1-in-3 drift */
        int dir = ((r >> 8) & 1u) ? 1 : -1;
        int nx = x + dir;
        if (nx >= 0 && nx < W) {
            float side = A[y * W + nx];
            if (side < me) return (dir > 0) ? MOVE_RIGHT : MOVE_LEFT;
        }
    }
    return MOVE_STAY;
}

static void cpu_pass(const float *A, float *B, int W, int H, unsigned pass) {
    for (int y = 0; y < H; y++) {
        for (int x = 0; x < W; x++) {
            int i = y * W + x;
            int my = move_of(A, x, y, W, H, pass);
            float out;
            if (my == MOVE_DOWN)       out = (y + 1 < H) ? A[i + W] : A[i];
            else if (my == MOVE_LEFT)  out = A[i - 1];
            else if (my == MOVE_RIGHT) out = A[i + 1];
            else {
                /* I stay: does a neighbour move into me? above, then left, then right. */
                if (y > 0     && move_of(A, x, y - 1, W, H, pass) == MOVE_DOWN) out = A[i - W];
                else if (x > 0     && move_of(A, x - 1, y, W, H, pass) == MOVE_RIGHT) out = A[i - 1];
                else if (x + 1 < W && move_of(A, x + 1, y, W, H, pass) == MOVE_LEFT)  out = A[i + 1];
                else out = A[i];
            }
            B[i] = out;
        }
    }
}

/* init: stone floor + a tall water column + a lava pool beside it. */
static void init_grid(float *g, int W, int H) {
    memset(g, 0, sizeof(float) * (size_t) W * H);              /* air */
    int floor_y = H - 64;
    for (int y = floor_y; y < H; y++)
        for (int x = 0; x < W; x++) g[y * W + x] = STONE;       /* floor */
    for (int y = 16; y < 16 + 96; y++)                          /* water column */
        for (int x = W / 4; x < W / 4 + 48; x++)
            if (y < H && x < W) g[y * W + x] = WATER;
    for (int y = H / 3; y < H / 3 + 48; y++)                    /* lava pool */
        for (int x = W / 2; x < W / 2 + 120; x++)
            if (y < H && x < W) g[y * W + x] = LAVA;
}

/* ---- the MSL kernel (inline, like glmetal.m). Mirrors cpu_pass exactly. ---- */
static const char *MSL =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "constant float AIR = 0.0, WATER = 1.0, LAVA = 1.5, STONE = 3.0;\n"
    "uint hash3(uint x, uint y, uint p) {\n"
    "  uint h = x * 0x9E3779B1u + y * 0x85EBCA6Bu + p * 0xC2B2AE35u;\n"
    "  h ^= h >> 15; h *= 0x2545F491u; h ^= h >> 13;\n"
    "  return h;\n"
    "}\n"
    "int move_of(device const float *A, uint x, uint y, uint W, uint H, uint pass) {\n"
    "  uint i = y * W + x;\n"
    "  float me = A[i];\n"
    "  if (!(me > AIR && me < STONE)) return 0;\n"
    "  float down = (y + 1 < H) ? A[i + W] : STONE;\n"
    "  if (down < me) return 1;\n"
    "  uint r = hash3(x, y, pass);\n"
    "  if ((r % 3u) == 0u) {\n"
    "    int dir = ((r >> 8) & 1u) ? 1 : -1;\n"
    "    int nx = int(x) + dir;\n"
    "    if (nx >= 0 && nx < int(W)) {\n"
    "      float side = A[y * W + uint(nx)];\n"
    "      if (side < me) return (dir > 0) ? 3 : 2;\n"
    "    }\n"
    "  }\n"
    "  return 0;\n"
    "}\n"
    "kernel void gsim_pass(device const float *A [[buffer(0)]],\n"
    "                      device float *B [[buffer(1)]],\n"
    "                      constant uint2 &dims [[buffer(2)]],\n"
    "                      constant uint &pass [[buffer(3)]],\n"
    "                      uint2 gid [[thread_position_in_grid]]) {\n"
    "  uint W = dims.x, H = dims.y;\n"
    "  uint x = gid.x, y = gid.y;\n"
    "  if (x >= W || y >= H) return;\n"
    "  uint i = y * W + x;\n"
    "  int my = move_of(A, x, y, W, H, pass);\n"
    "  float out;\n"
    "  if (my == 1)      out = (y + 1 < H) ? A[i + W] : A[i];\n"
    "  else if (my == 2) out = A[i - 1];\n"
    "  else if (my == 3) out = A[i + 1];\n"
    "  else {\n"
    "    if (y > 0 && move_of(A, x, y - 1, W, H, pass) == 1) out = A[i - W];\n"
    "    else if (x > 0 && move_of(A, x - 1, y, W, H, pass) == 3) out = A[i - 1];\n"
    "    else if (x + 1 < W && move_of(A, x + 1, y, W, H, pass) == 2) out = A[i + 1];\n"
    "    else out = A[i];\n"
    "  }\n"
    "  B[i] = out;\n"
    "}\n";

static double run_cpu(float *A, float *B, int W, int H, int passes) {
    double t0 = now_ms();
    float *src = A, *dst = B;
    for (int p = 0; p < passes; p++) {
        cpu_pass(src, dst, W, H, (unsigned) p);
        float *tmp = src; src = dst; dst = tmp;
    }
    double t1 = now_ms();
    if (passes % 2 == 1) memcpy(A, B, sizeof(float) * (size_t) W * H);
    return t1 - t0;
}

static double run_gpu(id <MTLDevice> dev, float *Ahost, float *Bhost,
                      int W, int H, int passes) {
    id <MTLBuffer> bufA = [dev newBufferWithBytes:Ahost length:sizeof(float) * W * H
                                         options:MTLResourceStorageModeShared];
    id <MTLBuffer> bufB = [dev newBufferWithBytes:Bhost length:sizeof(float) * W * H
                                         options:MTLResourceStorageModeShared];
    struct { unsigned x, y; } dims = { (unsigned) W, (unsigned) H };
    id <MTLBuffer> bufD = [dev newBufferWithBytes:&dims length:sizeof(dims)
                                         options:MTLResourceStorageModeShared];
    NSError *e = nil;
    id <MTLLibrary> lib = [dev newLibraryWithSource:@(MSL) options:nil error:&e];
    if (!lib) { fprintf(stderr, "gsim: MSL compile: %s\n", [[e localizedDescription] UTF8String]); return -1; }
    id <MTLFunction> fn = [lib newFunctionWithName:@"gsim_pass"];
    id <MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fn error:&e];
    if (!pso) { fprintf(stderr, "gsim: PSO: %s\n", [[e localizedDescription] UTF8String]); return -1; }
    id <MTLCommandQueue> q = [dev newCommandQueue];

    MTLSize tg = MTLSizeMake(16, 16, 1);
    MTLSize grid = MTLSizeMake((W + 15) / 16 * 16, (H + 15) / 16 * 16, 1);

    {   /* warmup */
        id <MTLCommandBuffer> cb = [q commandBuffer];
        id <MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setComputePipelineState:pso];
        [enc setBuffer:bufA offset:0 atIndex:0];
        [enc setBuffer:bufB offset:0 atIndex:1];
        [enc setBuffer:bufD offset:0 atIndex:2];
        unsigned pz = 0;
        [enc setBytes:&pz length:sizeof(pz) atIndex:3];
        [enc dispatchThreads:grid threadsPerThreadgroup:tg];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
    }

    double t0 = now_ms();
    id <MTLCommandBuffer> cb = [q commandBuffer];
    id <MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:pso];
    [enc setBuffer:bufD offset:0 atIndex:2];
    for (int p = 0; p < passes; p++) {
        id <MTLBuffer> rd = (p % 2 == 0) ? bufA : bufB;
        id <MTLBuffer> wr = (p % 2 == 0) ? bufB : bufA;
        unsigned pv = (unsigned) p;
        [enc setBuffer:rd offset:0 atIndex:0];
        [enc setBuffer:wr offset:0 atIndex:1];
        [enc setBytes:&pv length:sizeof(pv) atIndex:3];
        [enc dispatchThreads:grid threadsPerThreadgroup:tg];
    }
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    double t1 = now_ms();

    id <MTLBuffer> finalGPU = (passes % 2 == 0) ? bufA : bufB;
    memcpy(Ahost, [finalGPU contents], sizeof(float) * (size_t) W * H);
    return t1 - t0;
}

static int compare(const float *a, const float *b, int W, int H, double *maxdiff) {
    int bad = 0; double md = 0;
    for (int i = 0; i < W * H; i++) {
        double d = fabs((double) a[i] - (double) b[i]);
        if (d > md) md = d;
        if (d > 1e-6) bad++;
    }
    *maxdiff = md;
    return bad;
}

static void one_size(int W, int H, int passes, int verbose) {
    size_t n = (size_t) W * H;
    float *A = malloc(n * sizeof(float));
    float *B = malloc(n * sizeof(float));
    float *Ac = malloc(n * sizeof(float));
    float *Bg = malloc(n * sizeof(float));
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
        printf("gpu-sim POC (stage 2): falling-sand CA with LCG drift + lava, CPU vs Metal compute\n");
        printf("(position-seeded RNG; one pass = one checkerboard pass)\n\n");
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