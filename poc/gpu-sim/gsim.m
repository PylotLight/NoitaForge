/*
 * gsim.m — the GPU falling-sand engine: a Metal compute kernel running the
 * liquid sim at Noita scale, bit-exactly, against a CPU reference of the
 * same engine. (Was a two-stage POC; this is the engine the MVP rides on.)
 *
 * WHAT THE STAGE-2 POC ANSWERED (kept):
 *   - DETERMINISM: the game's sim consumes a shared LCG in cell-update order;
 *     a GPU has no such order. The engine uses a POSITION-SEEDED hash: a
 *     cell's roll depends only on (x, y, pass), never on execution order.
 *     CPU and GPU run the identical rule and must agree bit-exactly (grid
 *     AND wake state). If they do, the determinism blocker is answered.
 *   - THE PERF CEILING: one pass == one of the game's checkerboard passes.
 *
 * THE RULES (spec — CPU and MSL mirror each other exactly):
 *   materials (density): 0 air, 0.25 fire (gas), 1.0 water, 1.5 lava,
 *   3.0 stone (solid). The world is a closed box: out-of-bounds reads as
 *   stone, so mass is exactly conserved (no leak at any edge).
 *
 *   Phase 1 — PROPOSE (once per cell, into a side buffer M):
 *     a sleeping cell (wake bit 0) proposes STAY.
 *     water/lava FALL when the cell below is lighter (out-of-bounds = stone).
 *       Lava is viscous: its fall only fires on a 3-in-4 roll.
 *     else a liquid DRIFTS sideways on a 1-in-N roll (water N=3 — the game's
 *       1-in-3; lava N=5, viscous) into a GAS cell only (air or fire). Drift
 *       into another liquid is off. (The old claim — that this is what makes
 *       a settled lava/water interface come to rest instead of shimmering
 *       forever — is NOT established: the sensitivity replay admitting water
 *       to lava's side test ALSO settles at the same pass (reviews 3/4), so
 *       the settling time can't be attributed to the gas-only rule.)
 *     fire (0.25, a gas) takes the SAME liquid rules: it FALLS when the
 *       cell below is lighter (air or fire) and DRIFTS 1-in-3 into gas,
 *       like water. (move_of carries a fire-rises branch, but the liquid
 *       test AIR < d < STONE makes it unreachable — fire is never outside
 *       the liquid set. Dead code, kept; GSIM_BL mirrors the live path.)
 *     Rolls: r = hash3(x, y, pass); the direction bit and the 1-in-N test
 *     both come from r.
 *
 *   Phase 2 — RESOLVE + APPLY (read state + M, write B and the new wake):
 *     A proposed move EXECUTES when its target doesn't outbid it:
 *       - target STAY            -> swap executes;
 *       - target proposes the same swap back (mutual) -> executes;
 *       - target proposes DOWN under a DOWN (or UP under UP) -> both execute
 *         as one CHAIN (a falling column shifts as a unit);
 *       - otherwise the mover cancels and falls back to stayer behaviour.
 *     Claim priority on a target cell: above > below > left > right. Only
 *     executed proposals claim. A stayer claimed from above by a DOWN chain
 *     receives the chain's HEAD (the cascade's densest top plunges to the
 *     bottom of the run, the middle cells shift up one) — the same for an
 *     UP chain from below (its tail). That is the mass-conserving cascade:
 *     every executed pass is a permutation of the read state, so the total
 *     density is exactly conserved (the harness checks it: drift 0 at every
 *     size). Lava over water over air displaces cleanly; nothing sheds.
 *     WAKE: a cell wakes next pass iff its own move executed or any
 *     neighbour's move executed. A fully settled region proposes nothing,
 *     executes nothing, and sleeps — liquid comes to rest, no jitter.
 *
 * FIDELITY NOTES (from the disassembly, tools/fninfo + discover.pkl):
 *   - The game's LCG is seed*215069+2531299, roll = ((seed>>16)&0x7fff), and
 *     its can-move test (F_00709961 region, 0x70a5a0) gates a swap on
 *     rand()%101 >= 75 (a ~25% pass) plus a density compare at
 *     material+0x15c (self.dens > neighbour.dens). Our position-seeded hash
 *     folds those gates into the 1-in-N drift rolls; water's fall stays
 *     ungated (stage-1 behaviour, crisp falls) and lava's 3-in-4 fall +
 *     1-in-5 drift are the viscous-material reading of the game's
 *     per-material threshold bytes (material+0x194..0x197).
 *   - The game's drift uses a PERSISTENT per-cell direction (cell+0x18) that
 *     flips on every successful move; order-dependent state, so the engine
 *     uses the position-seeded direction bit instead. Same shape, no order.
 *   - The game's settle is a stuck counter (cell+0x28, capped 100) with
 *     wakes via vtable slot 0x14; the engine's binary wake bit is the
 *     parallel-sim equivalent (a cell that can't move stops being proposed).
 *   - GetCellPtr (512x512 chunk table) and the pointer-swap (F_0070b360)
 *     have no GPU analogue we need: the engine is a density field, and a
 *     move is a copy, not a pointer shuffle.
 *
 * KNOWN APPROXIMATIONS, STATED PLAINLY:
 *   - One pass is one full-grid double-buffered step; the game's four
 *     checkerboard passes over 512x512 chunks would be four engine passes.
 *   - Fire has no lifetime/burn (the game's F_0070d020 burn rolls are out
 *     of scope); fire is a gas marker that moves by the liquid rules
 *     (falls into air, drifts 1-in-3 — it never rises; see Phase 1).
 *   - The density field carries material identity exactly (densities are
 *     exact constants and moves copy them), so multi-material behaviour
 *     (water/lava/fire/stone) is exercised, but per-material reactions
 *     (cooling, vaporising) are not.
 *
 * Build (from worktree root):
 *   clang -O2 -fobjc-arc -framework Metal -framework Foundation \
 *         -o build/native/gsim poc/gpu-sim/gsim.m
 * Run:
 *   build/native/gsim [W] [H] [passes]        (default 512 512 60; CPU vs GPU)
 *   build/native/gsim sweep                    (size sweep 256..2048)
 *   build/native/gsim dump W H passes out.ppm [scene]  (simulate + PPM)
 *   build/native/gsim world W H out.ppm [scene]        (world-gen only)
 *   build/native/gsim grid W H passes in.f32 out.f32   (raw density grid)
 *   scenes: basin (default), rain, cascade, columns
 *   env: GSIM_BL=1 — the branchless propose kernel (gsim_step_bl); it is
 *        bit-exact with the branchy path on every scene (harness --bl).
 *        The threadgroup tile is 16x16, baked into the kernel.
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <math.h>
#import <time.h>

#define AIR   0.0f
#define FIRE  0.25f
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

#define MOVE_STAY  0
#define MOVE_DOWN  1
#define MOVE_LEFT  2
#define MOVE_RIGHT 3
#define MOVE_UP    4

/* ---- phase 1: the proposal (move_of ONCE per cell) ----
 * Mirrors the MSL move_of exactly. Sleeping cells are skipped entirely (the
 * M buffer is sparse: only awake cells write it; apply masks stale bytes by
 * the wake bit, so a stale M never leaks into a decision).
 * move_of_s additionally records the gate outcomes for the interface probe
 * (review 2 item 4, review 3 §4): the fall/drift attempts, the roll
 * acceptances, the early-outs, and the DIRECTED drift targets (mover class x
 * side class) — stratified so an absent move is never misattributed to the
 * gas-only rule, and so the discriminating pair (lava->water: gas-only
 * rejects, strictly-lighter admits) is countable on its own. */
enum { MC_LAVA = 0, MC_WATER = 1, MC_FIRE = 2, MC_OTHER = 3,
       SC_AIR = 0, SC_WATER = 1, SC_LAVA = 2, SC_FIRE = 3 };
struct move_stats {
    long long fallAtt;    /* density gate passed: a fall candidate exists */
    long long fallOK;     /* the fall executed (lava's 3-in-4 viscosity roll passed) */
    long long fallRej;    /* the lava viscosity roll rejected the fall */
    long long driftAtt;   /* consumed the 1-in-N drift roll */
    long long driftOK;    /* r % den == 0 */
    long long driftRej;   /* r % den != 0 */
    long long driftGas;   /* roll OK, in range, side is gas: a drift proposed */
    long long driftGeo;   /* roll OK but geometry/side rejected (incl. the gas-only rule) */
    long long earlyOut;   /* awake, proposed WITHOUT consuming a roll (air/stone/rise) */
    long long driftPair[16]; /* [moverCls*4 + sideCls], successful drift rolls only */
    long long driftCand[16]; /* [moverCls*4 + sideCls], IN-RANGE SIDES of awake
                                movers that reached drift, BEFORE the random
                                choice (review 4 §F: Astra's independent
                                tally — W->air 1659 / L->air 121 / L->W 48 —
                                the candidate column the mixed-axis rates
                                lacked) */
};
static int move_of_s(const float *A, int x, int y, int W, int H, unsigned pass,
                     struct move_stats *st) {
    int i = y * W + x;
    float me = A[i];
    if (!(me > AIR && me < STONE)) {
        /* Air and stone never move. NOTE: fire never reaches here — its
         * 0.25 is inside (AIR, STONE), so fire takes the liquid path below
         * (falls into air, drifts 1-in-3 into gas). The rise rule is dead
         * for the current material set; kept, and the header says so. */
        if (me > AIR && me < WATER) {
            float up = (y > 0) ? A[i - W] : STONE;   /* closed box */
            if (st) st->earlyOut++;
            return (up < me) ? MOVE_UP : MOVE_STAY;
        }
        if (st) st->earlyOut++;
        return MOVE_STAY;
    }
    unsigned r = hash3((unsigned) x, (unsigned) y, pass);
    float down = (y + 1 < H) ? A[i + W] : STONE;     /* closed box */
    if (down < me) {
        if (st) st->fallAtt++;
        /* Lava is viscous: 3-in-4 of its fall attempts fire. */
        if (me == LAVA && (r % 4u) >= 3u) {
            if (st) st->fallRej++;
            return MOVE_STAY;
        }
        if (st) st->fallOK++;
        return MOVE_DOWN;
    }
    /* Sideways drift: 1-in-N (water 1-in-3 — the game's; lava 1-in-5,
     * viscous) into a GAS cell only. side < WATER means air or fire; any
     * liquid is denser than any gas, so the density test is implied.
     * (Review 4 §F: the old "drift-into-gas-only is what makes a settled
     * interface come to rest instead of shimmering forever" explanation is
     * NOT established — the sensitivity replay admitting water to lava's
     * side test settles at the same pass, so the settling can't be
     * attributed to this rule. The rule itself stands.) */
    unsigned den = (me == LAVA) ? 5u : 3u;
    if (st) st->driftAtt++;
    /* Review 4 §F: the CANDIDATE count — every in-range side of an awake
     * mover that reached the drift branch, BEFORE the random choice. This
     * is the denominator Astra's independent tally used (W->air 1659 /
     * L->air 121 / L->W 48); the mixed-axis rates lacked it (both-axis
     * numerators over horizontal-only denominators). */
    if (st) {
        int mc = (me == LAVA) ? MC_LAVA : (me == WATER) ? MC_WATER
               : (me == FIRE) ? MC_FIRE : MC_OTHER;
        for (int d = -1; d <= 1; d += 2) {
            int nx2 = x + d;
            if (nx2 < 0 || nx2 >= W) continue;
            float side2 = A[y * W + nx2];
            int sc = (side2 == AIR) ? SC_AIR : (side2 == WATER) ? SC_WATER
                   : (side2 == LAVA) ? SC_LAVA : SC_FIRE;
            st->driftCand[mc * 4 + sc]++;
        }
    }
    if ((r % den) != 0u) {
        if (st) st->driftRej++;
        return MOVE_STAY;
    }
    if (st) st->driftOK++;
    int dir = ((r >> 8) & 1u) ? 1 : -1;
    int nx = x + dir;
    if (nx < 0 || nx >= W) {
        if (st) st->driftGeo++;
        return MOVE_STAY;
    }
    float side = A[y * W + nx];
    if (st) {
        /* the DIRECTED target class (mover x side) — every in-range roll,
         * gas or liquid: the discriminating pair (lava->water) is countable */
        int mc = (me == LAVA) ? MC_LAVA : (me == WATER) ? MC_WATER
               : (me == FIRE) ? MC_FIRE : MC_OTHER;
        int sc = (side == AIR) ? SC_AIR : (side == WATER) ? SC_WATER
               : (side == LAVA) ? SC_LAVA : SC_FIRE;
        st->driftPair[mc * 4 + sc]++;
    }
    if (side < WATER) {
        if (st) st->driftGas++;
        return (dir > 0) ? MOVE_RIGHT : MOVE_LEFT;
    }
    if (st) st->driftGeo++;
    return MOVE_STAY;
}

static int move_of(const float *A, int x, int y, int W, int H, unsigned pass) {
    return move_of_s(A, x, y, W, H, pass, NULL);
}

/* Masked M read: a sleeping cell's M byte is stale (sparse M buffer);
 * its wake bit says so, and a stale byte must never enter a decision. */
static inline int mg(const unsigned char *M, const unsigned char *wk, int i) {
    return wk[i] ? M[i] : 0;
}

/* ---- phase 2: resolve + apply ----
 * exec_of: does the proposal at (x,y) execute? Reads only the M buffer
 * (masked) and the wake bits, so CPU and GPU compute it identically with no
 * ordering. */
static int exec_of(const unsigned char *M, const unsigned char *wk, int x, int y, int W, int H) {
    int i = y * W + x;
    int m = mg(M, wk, i);
    if (m == MOVE_STAY) return 0;
    if (m == MOVE_DOWN) {
        /* The mover is the target's above-neighbour: top claim rank, never
         * outbid. Executes when the target stays, falls too (a chain), or
         * rises (the mutual pair — the same swap). */
        int t = (y + 1 < H) ? mg(M, wk, i + W) : MOVE_STAY;
        return (t == MOVE_STAY || t == MOVE_DOWN || t == MOVE_UP);
    }
    if (m == MOVE_UP) {
        int t = (y > 0) ? mg(M, wk, i - W) : MOVE_STAY;
        if (t == MOVE_DOWN || t == MOVE_UP) return 1;   /* mutual / chain */
        if (t != MOVE_STAY) return 0;                   /* target moves */
        /* Rank-1 claim: outbid by the target's above-neighbour (rank 0). */
        int ab = (y >= 2) ? mg(M, wk, i - 2 * W) : MOVE_STAY;
        return (ab != MOVE_DOWN);
    }
    if (m == MOVE_LEFT) {
        int t = (x > 0) ? mg(M, wk, i - 1) : MOVE_STAY;
        if (t == MOVE_RIGHT) return 1;                  /* mutual */
        if (t != MOVE_STAY) return 0;
        int a = (y > 0)     ? mg(M, wk, i - 1 - W) : MOVE_STAY; /* above(t) */
        int b = (y + 1 < H) ? mg(M, wk, i - 1 + W) : MOVE_STAY; /* below(t) */
        int l = (x >= 2)    ? mg(M, wk, i - 2)     : MOVE_STAY; /* left(t)  */
        return (a != MOVE_DOWN && b != MOVE_UP && l != MOVE_RIGHT);
    }
    /* MOVE_RIGHT */
    int t = (x + 1 < W) ? mg(M, wk, i + 1) : MOVE_STAY;
    if (t == MOVE_LEFT) return 1;                       /* mutual */
    if (t != MOVE_STAY) return 0;
    int a = (y > 0)     ? mg(M, wk, i + 1 - W) : MOVE_STAY;
    int b = (y + 1 < H) ? mg(M, wk, i + 1 + W) : MOVE_STAY;
    return (a != MOVE_DOWN && b != MOVE_UP);
}

/* One cell's new density + new wake bit, from the read state and M.
 * Mirrors the MSL gsim_apply exactly. */
static void apply_cell(const float *A, const unsigned char *M,
                       const unsigned char *wk, int W, int H,
                       int x, int y, float *outp, int *nwp, unsigned char *recp) {
    int i = y * W + x;
    int mi = mg(M, wk, i);
    int has_u = (y > 0), has_d = (y + 1 < H);
    int has_j = (x > 0), has_k = (x + 1 < W);
    int mu = has_u ? mg(M, wk, i - W) : MOVE_STAY;
    int md = has_d ? mg(M, wk, i + W) : MOVE_STAY;
    int mj = has_j ? mg(M, wk, i - 1) : MOVE_STAY;
    int mk = has_k ? mg(M, wk, i + 1) : MOVE_STAY;
    /* Fast path: a fully static neighbourhood (the settled bulk of the grid)
     * has nothing to resolve — no exec, no claim, no wake. */
    if (mi == MOVE_STAY && mu == MOVE_STAY && md == MOVE_STAY &&
        mj == MOVE_STAY && mk == MOVE_STAY) {
        *outp = A[i];
        *nwp = 0;
        *recp = 0;
        return;
    }
    int ex = exec_of(M, wk, x, y, W, H);
    int u_down = (has_u && mu == MOVE_DOWN);
    int d_up   = (has_d && md == MOVE_UP);
    int j_right = (has_j && mj == MOVE_RIGHT);
    int k_left  = (has_k && mk == MOVE_LEFT);

    /* Valid claims on this cell (the neighbour's proposal executes). */
    int eu = u_down  ? (mi == MOVE_STAY || mi == MOVE_DOWN || mi == MOVE_UP) : 0;
    int ed = d_up && ((mi == MOVE_DOWN || mi == MOVE_UP) ||
                      (mi == MOVE_STAY && !u_down)) ? 1 : 0;
    int ej = j_right && ((mi == MOVE_LEFT) ||
            (mi == MOVE_STAY && !u_down && !d_up)) ? 1 : 0;
    int ek = k_left && ((mi == MOVE_RIGHT) ||
            (mi == MOVE_STAY && !u_down && !d_up && !j_right)) ? 1 : 0;

    float out;
    if (ex) {
        /* The move executes: this cell receives the density of its swap
         * partner (the cell the move points at). */
        int src = (mi == MOVE_DOWN) ? i + W : (mi == MOVE_LEFT) ? i - 1 :
                  (mi == MOVE_RIGHT) ? i + 1 : i - W;
        out = A[src];
    } else if (eu) {
        /* Claimed from above by a DOWN chain: receive the chain's HEAD.
         * The walk clamps at cell distance 3 — the tile halo the GPU kernel
         * sees — so CPU and GPU clamp identically. With the current material
         * set a fall chain needs strictly decreasing density (only
         * lava->water qualifies), so chains are <= 2 and the clamp never
         * fires; a longer-chain material set would need a wider halo. */
        int yy = y - 1;
        while (yy > 0 && yy - 1 >= y - 3 && mg(M, wk, (yy - 1) * W + x) == MOVE_DOWN) yy--;
        out = A[yy * W + x];
    } else if (ed) {
        /* Claimed from below by an UP chain: receive the chain's TAIL
         * (same distance-3 clamp, mirrored). */
        int yy = y + 1;
        while (yy + 1 <= y + 3 && yy + 1 < H && mg(M, wk, (yy + 1) * W + x) == MOVE_UP) yy++;
        out = A[yy * W + x];
    } else if (ej) out = A[i - 1];
    else if (ek)   out = A[i + 1];
    else           out = A[i];

    /* Wake: own move executed, or any neighbour's move executed (the game's
     * swap wakes the neighbour; this is the generous parallel form — every
     * cell whose contents or neighbourhood changed is awake next pass). */
    int nw = ex;
    if (!nw && has_u && mu) nw = exec_of(M, wk, x, y - 1, W, H);
    if (!nw && has_d && md) nw = exec_of(M, wk, x, y + 1, W, H);
    if (!nw && has_j && mj) nw = exec_of(M, wk, x - 1, y, W, H);
    if (!nw && has_k && mk) nw = exec_of(M, wk, x + 1, y, W, H);

    *outp = out;
    *nwp = nw ? 1 : 0;
    *recp = (unsigned char) (ex ? mi : 0);  /* the accepted move record (0 = none) */
}

static void propose_pass(const float *A, const unsigned char *wk,
                         unsigned char *M, int W, int H, unsigned pass) {
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++) {
            int i = y * W + x;
            if (wk[i]) M[i] = (unsigned char) move_of(A, x, y, W, H, pass);
        }
}

static void apply_pass(const float *A, const unsigned char *M,
                       const unsigned char *wkCur, const unsigned char *wkPrev,
                       int W, int H, float *B, unsigned char *wkN, unsigned char *mv) {
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++) {
            int i = y * W + x;
            /* The triple-static skip: this cell's neighbourhood proposed
             * nothing (all five masked M bytes STAY) AND the wake bits say
             * the cell was untouched by any executed move for the two
             * previous passes (wkCur[i] == wkPrev[i] == 0). Then the cell
             * is unchanged for a third pass running — and because the grid
             * and wake buffers are double-buffered, their slots for this
             * cell were written two passes ago with exactly this value:
             * nothing to read, nothing to write. The settled bulk of the
             * grid then costs ~zero DRAM traffic per pass. (wkPrev for
             * pass 0 is the all-zero initial wake buffer, so pass 0 never
             * skips — correct: nothing has been written to the slots yet.)
             * The GPU folds the five M reads into a 3x3 tile-flag lookup;
             * same decision, same order, byte-identical result. */
            if (wkCur[i] == 0 && wkPrev[i] == 0 &&
                mg(M, wkCur, i) == MOVE_STAY &&
                (y == 0     || mg(M, wkCur, i - W) == MOVE_STAY) &&
                (y + 1 >= H || mg(M, wkCur, i + W) == MOVE_STAY) &&
                (x == 0     || mg(M, wkCur, i - 1) == MOVE_STAY) &&
                (x + 1 >= W || mg(M, wkCur, i + 1) == MOVE_STAY))
                continue;
            float out; int nw; unsigned char rec;
            apply_cell(A, M, wkCur, W, H, x, y, &out, &nw, &rec);
            B[i] = out;
            wkN[i] = (unsigned char) nw;
            if (mv) mv[i] = rec;  /* the skipped cells leave their zeroed record */
        }
}

/* ---- the MSL kernel (inline, like glmetal.m). Mirror the C above exactly.
 *
 * ONE dispatch per pass (gsim_step): a fused threadgroup-tile kernel. The
 * measurement that drove this: two kernels per pass (moves, then apply) cost
 * ~9.5us/pass of pure dispatch overhead at 512^2 even with both kernels as
 * no-ops, and alternating two pipeline states per dispatch was the bigger
 * half of it (the old single-kernel POC: ~1us/pass). So the tile's proposals
 * now live in threadgroup memory:
 *   phase A — every thread computes move_of for its own cell AND its share
 *     of the 3-cell halo ring (22x22 = 484 cells per 16x16 tile, ~1.9x
 *     proposal work, only for awake cells), into smM, OR-ing a shared
 *     "any proposal" flag. Sleeping cells write 0 — smM is pre-masked, the
 *     CPU's mg() equivalent.
 *   barrier.
 *   phase B — each thread resolves its own cell from smM: exec check, claim
 *     priority, chain walks (clamped at cell distance 3 — the halo edge),
 *     wake bits. Triple-static skip: cold two passes AND no proposal in the
 *     whole tile+halo -> the cell is unchanged for a third pass; the B slot
 *     already holds this pass's value (double-buffered), and the DISTINCT
 *     WkN buffer's stale bit is cleared explicitly (review 2: the old
 *     WkPrev/WkN alias made the stale bit sound by construction; three
 *     buffers + explicit writes retire it). A settled grid costs a handful
 *     of instructions per cell per pass.
 * The halo covers every read phase B makes (exec reaches Chebyshev 2, wake
 * reads neighbours' execs reach 3); chain walks clamp at the same 3 the CPU
 * mirrors. GSIM_BL=1 swaps in the branchless proposal (gsim_step_bl).
 * ---- */
static const char *MSL =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "constant float AIR = 0.0, FIRE = 0.25, WATER = 1.0, LAVA = 1.5, STONE = 3.0;\n"
    "uint hash3(uint x, uint y, uint p) {\n"
    "  uint h = x * 0x9E3779B1u + y * 0x85EBCA6Bu + p * 0xC2B2AE35u;\n"
    "  h ^= h >> 15; h *= 0x2545F491u; h ^= h >> 13;\n"
    "  return h;\n"
    "}\n"
    "int move_of(device const float *A, uint x, uint y, uint W, uint H, uint pass) {\n"
    "  uint i = y * W + x;\n"
    "  float me = A[i];\n"
    "  if (!(me > AIR && me < STONE)) {\n"
    "    if (me > AIR && me < WATER) {\n"
    "      float up = (y > 0) ? A[i - W] : STONE;\n"
    "      return (up < me) ? 4 : 0;\n"
    "    }\n"
    "    return 0;\n"
    "  }\n"
    "  uint r = hash3(x, y, pass);\n"
    "  float down = (y + 1 < H) ? A[i + W] : STONE;\n"
    "  if (down < me) {\n"
    "    if (me == LAVA && (r % 4u) >= 3u) return 0;\n"
    "    return 1;\n"
    "  }\n"
    "  uint den = (me == LAVA) ? 5u : 3u;\n"
    "  if ((r % den) != 0u) return 0;\n"
    "  int dir = ((r >> 8) & 1u) ? 1 : -1;\n"
    "  int nx = int(x) + dir;\n"
    "  if (nx < 0 || nx >= int(W)) return 0;\n"
    "  float side = A[y * W + uint(nx)];\n"
    "  if (side < WATER) return (dir > 0) ? 3 : 2;\n"
    "  return 0;\n"
    "}\n"
    "/* Branchless mirror of move_of: the same LIVE path, select-folded.\n"
    " * Fire takes the liquid path here exactly as in move_of (its 0.25 is\n"
    " * inside (AIR, STONE)): it falls into air and drifts 1-in-3 into gas.\n"
    " * There is no rise, because move_of's gas-rise branch is unreachable\n"
    " * (the liquid test already claims every AIR < d < STONE material).\n"
    " * An earlier BL carried a gas-rise line; that made fire rise where the\n"
    " * branchy path stays, and the four fire scenes diverged (maxdiff 1.5). */\n"
    "int move_of_bl(device const float *A, uint x, uint y, uint W, uint H, uint pass) {\n"
    "  uint i = y * W + x;\n"
    "  float me = A[i];\n"
    "  if (me <= AIR || me >= STONE) return 0;   /* air/stone: warp-uniform skip */\n"
    "  uint r = hash3(x, y, pass);\n"
    "  float down = (y + 1 < H) ? A[i + W] : STONE;\n"
    "  int dir = ((r >> 8) & 1u) ? 1 : -1;\n"
    "  int nx = int(x) + dir;\n"
    "  bool inr = (nx >= 0) && (nx < int(W));\n"
    "  float side = inr ? A[y * W + uint(nx)] : STONE;\n"
    "  bool fall = (down < me) && (me != LAVA || (r % 4u) < 3u);\n"
    "  uint den = (me == LAVA) ? 5u : 3u;\n"
    "  bool drift = !(down < me) && (r % den) == 0u && inr && (side < WATER);\n"
    "  int m = 0;\n"
    "  m = fall ? 1 : m;\n"
    "  m = drift ? ((dir > 0) ? 3 : 2) : m;\n"
    "  return m;\n"
    "}\n"
    "/* exec_of over the tile's shared proposals. (lc, ly) is always within\n"
    " * [2, 19]^2 (own cell [3, 18]^2, callers pass a Chebyshev-1 neighbour),\n"
    " * so every read below stays inside the 22x22 ring. */\n"
    "int exec_of_sm(const threadgroup uchar *sm, int lc, int ly) {\n"
    "  int m = sm[ly * 22 + lc];\n"
    "  if (m == 0) return 0;\n"
    "  if (m == 1) {\n"
    "    int t = sm[(ly + 1) * 22 + lc];\n"
    "    return (t == 0 || t == 1 || t == 4);\n"
    "  }\n"
    "  if (m == 4) {\n"
    "    int t = sm[(ly - 1) * 22 + lc];\n"
    "    if (t == 1 || t == 4) return 1;\n"
    "    if (t != 0) return 0;\n"
    "    int ab = sm[(ly - 2) * 22 + lc];\n"
    "    return (ab != 1);\n"
    "  }\n"
    "  if (m == 2) {\n"
    "    int t = sm[ly * 22 + (lc - 1)];\n"
    "    if (t == 3) return 1;\n"
    "    if (t != 0) return 0;\n"
    "    int a = sm[(ly - 1) * 22 + (lc - 1)];\n"
    "    int b = sm[(ly + 1) * 22 + (lc - 1)];\n"
    "    int l = sm[ly * 22 + (lc - 2)];\n"
    "    return (a != 1 && b != 4 && l != 3);\n"
    "  }\n"
    "  int t = sm[ly * 22 + (lc + 1)];\n"
    "  if (t == 2) return 1;\n"
    "  if (t != 0) return 0;\n"
    "  int a = sm[(ly - 1) * 22 + (lc + 1)];\n"
    "  int b = sm[(ly + 1) * 22 + (lc + 1)];\n"
    "  return (a != 1 && b != 4);\n"
    "}\n"
    "kernel void gsim_step(device const float *A [[buffer(0)]],\n"
    "                      device const uint *WkCur [[buffer(1)]],\n"
    "                      device const uint *WkPrev [[buffer(2)]],\n"
    "                      device atomic_uint *WkN [[buffer(3)]],\n"
    "                      device float *B [[buffer(4)]],\n"
    "                      constant uint4 &dims [[buffer(5)]],\n"
    "                      constant uint &pass [[buffer(6)]],\n"
    "                      device uchar *Mv [[buffer(7)]],\n"
    "                      device atomic_uint *EvCnt [[buffer(8)]],\n"
    "                      device uint64_t *EvList [[buffer(9)]],\n"
    "                      uint2 gid [[thread_position_in_grid]],\n"
    "                      uint2 lid [[thread_position_in_threadgroup]]) {\n"
    "  uint W = dims.x, H = dims.y;\n"
    "  uint x = gid.x, y = gid.y;\n"
    "  uint x0 = (x / 16u) * 16u, y0 = (y / 16u) * 16u;\n"
    "  threadgroup uchar smM[484];\n"
    "  threadgroup atomic_uint smAny;\n"
    "  if (lid.x == 0u && lid.y == 0u) atomic_store(&smAny, 0u);  /* atomic: no RMW race (review 2) */\n"
    "  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "  for (uint k = lid.y * 16u + lid.x; k < 484u; k += 256u) {\n"
    "    uint lc = k % 22u, ly = k / 22u;\n"
    "    int gx = int(x0) - 3 + int(lc), gy = int(y0) - 3 + int(ly);\n"
    "    uchar m = 0u;\n"
    "    if (gx >= 0 && gx < int(W) && gy >= 0 && gy < int(H)) {\n"
    "      uint gi = uint(gy) * W + uint(gx);\n"
    "      if ((WkCur[gi >> 5] >> (gi & 31u)) & 1u)\n"
    "        m = (uchar) move_of(A, uint(gx), uint(gy), W, H, pass);\n"
    "    }\n"
    "    smM[ly * 22u + lc] = m;\n"
    "    if (m != 0u) atomic_fetch_or(&smAny, 1u);\n"
    "  }\n"
    "  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "  if (x >= W || y >= H) return;\n"
    "  uint i = y * W + x;\n"
    "  int lc = int(lid.x) + 3, ly = int(lid.y) + 3;\n"
    "  uint bitc = (WkCur[i >> 5] >> (i & 31u)) & 1u;\n"
    "  uint bitp = (WkPrev[i >> 5] >> (i & 31u)) & 1u;\n"
    "  if (bitc == 0u && bitp == 0u && atomic_load(&smAny) == 0u) {\n"
    "    if (dims.z != 0u) Mv[pass * W * H + i] = 0;  /* every rec slot is written each pass: no stale records */\n"
    "    /* The WkN buffer is DISTINCT now (no read/write alias): a skipped\n"
    "     * cell's bit was last written three passes ago and may still be 1 —\n"
    "     * clear it, so every cell's next-pass bit is explicitly set or\n"
    "     * cleared (review 2: retire the alias, not just the race). */\n"
    "    if (atomic_load(&WkN[i >> 5]) & (1u << (i & 31u)))\n"
    "      atomic_fetch_and(&WkN[i >> 5], ~(1u << (i & 31u)));\n"
    "    return;\n"
    "  }\n"
    "  int mi = smM[ly * 22 + lc];\n"
    "  int mu = smM[(ly - 1) * 22 + lc];\n"
    "  int md = smM[(ly + 1) * 22 + lc];\n"
    "  int mj = smM[ly * 22 + (lc - 1)];\n"
    "  int mk = smM[ly * 22 + (lc + 1)];\n"
    "  if (mi == 0 && mu == 0 && md == 0 && mj == 0 && mk == 0) {\n"
    "    B[i] = A[i];\n"
    "    if (dims.z != 0u) Mv[pass * W * H + i] = 0;\n"
    "    atomic_fetch_and(&WkN[i >> 5], ~(1u << (i & 31u)));\n"
    "    return;\n"
    "  }\n"
    "  int ex = exec_of_sm(smM, lc, ly);\n"
    "  bool u_down = (mu == 1), d_up = (md == 4);\n"
    "  bool j_right = (mj == 3), k_left = (mk == 2);\n"
    "  int eu = u_down ? (mi == 0 || mi == 1 || mi == 4) : 0;\n"
    "  int ed = (d_up && ((mi == 1 || mi == 4) || (mi == 0 && !u_down))) ? 1 : 0;\n"
    "  int ej = (j_right && (mi == 2 || (mi == 0 && !u_down && !d_up))) ? 1 : 0;\n"
    "  int ek = (k_left && (mi == 3 || (mi == 0 && !u_down && !d_up && !j_right))) ? 1 : 0;\n"
    "  float out;\n"
    "  if (ex) {\n"
    "    uint src = (mi == 1) ? i + W : (mi == 2) ? i - 1 :\n"
    "               (mi == 3) ? i + 1 : i - W;\n"
    "    out = A[src];\n"
    "  } else if (eu) {\n"
    "    int wr = ly - 1;\n"
    "    while (wr - 1 >= ly - 3 && smM[(wr - 1) * 22 + lc] == 1) wr--;\n"
    "    out = A[uint(int(y0) - 3 + wr) * W + x];\n"
    "  } else if (ed) {\n"
    "    int wr = ly + 1;\n"
    "    while (wr + 1 <= ly + 3 && smM[(wr + 1) * 22 + lc] == 4) wr++;\n"
    "    out = A[uint(int(y0) - 3 + wr) * W + x];\n"
    "  } else if (ej) out = A[i - 1];\n"
    "  else if (ek)   out = A[i + 1];\n"
    "  else           out = A[i];\n"
    "  int nw = ex;\n"
    "  if (!nw && mu) nw = exec_of_sm(smM, lc, ly - 1);\n"
    "  if (!nw && md) nw = exec_of_sm(smM, lc, ly + 1);\n"
    "  if (!nw && mj) nw = exec_of_sm(smM, lc - 1, ly);\n"
    "  if (!nw && mk) nw = exec_of_sm(smM, lc + 1, ly);\n"
    "  B[i] = out;\n"
    "  if (dims.z != 0u) Mv[pass * W * H + i] = ex ? (uchar)mi : 0;  /* the accepted move record */\n"
    "  if (dims.w != 0u && ex) {\n"
    "    uint k = atomic_fetch_add(&EvCnt[pass], 1u);  /* the sparse mover list (host sorts it) */\n"
    "    if (k < 65536u) EvList[pass * 65536u + k] = (uint)i | ((uint64_t)mi << 40);  /* 40-bit index: any capped field */\n"
    "  }\n"
    "  uint bit = 1u << (i & 31u);\n"
    "  if (nw) atomic_fetch_or(&WkN[i >> 5], bit);\n"
    "  else atomic_fetch_and(&WkN[i >> 5], ~bit);\n"
    "}\n"
    "kernel void gsim_step_bl(device const float *A [[buffer(0)]],\n"
    "                      device const uint *WkCur [[buffer(1)]],\n"
    "                      device const uint *WkPrev [[buffer(2)]],\n"
    "                      device atomic_uint *WkN [[buffer(3)]],\n"
    "                      device float *B [[buffer(4)]],\n"
    "                      constant uint4 &dims [[buffer(5)]],\n"
    "                      constant uint &pass [[buffer(6)]],\n"
    "                      device uchar *Mv [[buffer(7)]],\n"
    "                      device atomic_uint *EvCnt [[buffer(8)]],\n"
    "                      device uint64_t *EvList [[buffer(9)]],\n"
    "                      uint2 gid [[thread_position_in_grid]],\n"
    "                      uint2 lid [[thread_position_in_threadgroup]]) {\n"
    "  uint W = dims.x, H = dims.y;\n"
    "  uint x = gid.x, y = gid.y;\n"
    "  uint x0 = (x / 16u) * 16u, y0 = (y / 16u) * 16u;\n"
    "  threadgroup uchar smM[484];\n"
    "  threadgroup atomic_uint smAny;\n"
    "  if (lid.x == 0u && lid.y == 0u) atomic_store(&smAny, 0u);  /* atomic: no RMW race (review 2) */\n"
    "  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "  for (uint k = lid.y * 16u + lid.x; k < 484u; k += 256u) {\n"
    "    uint lc = k % 22u, ly = k / 22u;\n"
    "    int gx = int(x0) - 3 + int(lc), gy = int(y0) - 3 + int(ly);\n"
    "    uchar m = 0u;\n"
    "    if (gx >= 0 && gx < int(W) && gy >= 0 && gy < int(H)) {\n"
    "      uint gi = uint(gy) * W + uint(gx);\n"
    "      if ((WkCur[gi >> 5] >> (gi & 31u)) & 1u)\n"
    "        m = (uchar) move_of_bl(A, uint(gx), uint(gy), W, H, pass);\n"
    "    }\n"
    "    smM[ly * 22u + lc] = m;\n"
    "    if (m != 0u) atomic_fetch_or(&smAny, 1u);\n"
    "  }\n"
    "  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "  if (x >= W || y >= H) return;\n"
    "  uint i = y * W + x;\n"
    "  int lc = int(lid.x) + 3, ly = int(lid.y) + 3;\n"
    "  uint bitc = (WkCur[i >> 5] >> (i & 31u)) & 1u;\n"
    "  uint bitp = (WkPrev[i >> 5] >> (i & 31u)) & 1u;\n"
    "  if (bitc == 0u && bitp == 0u && atomic_load(&smAny) == 0u) {\n"
    "    if (dims.z != 0u) Mv[pass * W * H + i] = 0;\n"
    "    /* The WkN buffer is DISTINCT now (no read/write alias): a skipped\n"
    "     * cell's bit was last written three passes ago and may still be 1 —\n"
    "     * clear it, so every cell's next-pass bit is explicitly set or\n"
    "     * cleared (review 2: retire the alias, not just the race). */\n"
    "    if (atomic_load(&WkN[i >> 5]) & (1u << (i & 31u)))\n"
    "      atomic_fetch_and(&WkN[i >> 5], ~(1u << (i & 31u)));\n"
    "    return;\n"
    "  }\n"
    "  int mi = smM[ly * 22 + lc];\n"
    "  int mu = smM[(ly - 1) * 22 + lc];\n"
    "  int md = smM[(ly + 1) * 22 + lc];\n"
    "  int mj = smM[ly * 22 + (lc - 1)];\n"
    "  int mk = smM[ly * 22 + (lc + 1)];\n"
    "  if (mi == 0 && mu == 0 && md == 0 && mj == 0 && mk == 0) {\n"
    "    B[i] = A[i];\n"
    "    if (dims.z != 0u) Mv[pass * W * H + i] = 0;\n"
    "    atomic_fetch_and(&WkN[i >> 5], ~(1u << (i & 31u)));\n"
    "    return;\n"
    "  }\n"
    "  int ex = exec_of_sm(smM, lc, ly);\n"
    "  bool u_down = (mu == 1), d_up = (md == 4);\n"
    "  bool j_right = (mj == 3), k_left = (mk == 2);\n"
    "  int eu = u_down ? (mi == 0 || mi == 1 || mi == 4) : 0;\n"
    "  int ed = (d_up && ((mi == 1 || mi == 4) || (mi == 0 && !u_down))) ? 1 : 0;\n"
    "  int ej = (j_right && (mi == 2 || (mi == 0 && !u_down && !d_up))) ? 1 : 0;\n"
    "  int ek = (k_left && (mi == 3 || (mi == 0 && !u_down && !d_up && !j_right))) ? 1 : 0;\n"
    "  float out;\n"
    "  if (ex) {\n"
    "    uint src = (mi == 1) ? i + W : (mi == 2) ? i - 1 :\n"
    "               (mi == 3) ? i + 1 : i - W;\n"
    "    out = A[src];\n"
    "  } else if (eu) {\n"
    "    int wr = ly - 1;\n"
    "    while (wr - 1 >= ly - 3 && smM[(wr - 1) * 22 + lc] == 1) wr--;\n"
    "    out = A[uint(int(y0) - 3 + wr) * W + x];\n"
    "  } else if (ed) {\n"
    "    int wr = ly + 1;\n"
    "    while (wr + 1 <= ly + 3 && smM[(wr + 1) * 22 + lc] == 4) wr++;\n"
    "    out = A[uint(int(y0) - 3 + wr) * W + x];\n"
    "  } else if (ej) out = A[i - 1];\n"
    "  else if (ek)   out = A[i + 1];\n"
    "  else           out = A[i];\n"
    "  int nw = ex;\n"
    "  if (!nw && mu) nw = exec_of_sm(smM, lc, ly - 1);\n"
    "  if (!nw && md) nw = exec_of_sm(smM, lc, ly + 1);\n"
    "  if (!nw && mj) nw = exec_of_sm(smM, lc - 1, ly);\n"
    "  if (!nw && mk) nw = exec_of_sm(smM, lc + 1, ly);\n"
    "  B[i] = out;\n"
    "  if (dims.z != 0u) Mv[pass * W * H + i] = ex ? (uchar)mi : 0;  /* the accepted move record */\n"
    "  if (dims.w != 0u && ex) {\n"
    "    uint k = atomic_fetch_add(&EvCnt[pass], 1u);  /* the sparse mover list (host sorts it) */\n"
    "    if (k < 65536u) EvList[pass * 65536u + k] = (uint)i | ((uint64_t)mi << 40);  /* 40-bit index: any capped field */\n"
    "  }\n"
    "  uint bit = 1u << (i & 31u);\n"
    "  if (nw) atomic_fetch_or(&WkN[i >> 5], bit);\n"
    "  else atomic_fetch_and(&WkN[i >> 5], ~bit);\n"
    "}\n";

/* ---- runners. Both are the two-phase engine (propose into M, then
 * resolve+apply); the GPU batches all passes into one command buffer, the
 * way the stage-2 POC did (dispatches in one encoder execute in order). ---- */

static double run_cpu(float *A, float *B, unsigned char *wkOut,
                      unsigned char *mvOut, int W, int H, int passes) {
    size_t n = (size_t) W * H;
    unsigned char *M = malloc(n), *W0 = malloc(n), *W1 = malloc(n);
    memset(W0, 1, n);                                   /* everything starts awake */
    memset(W1, 0, n);                                   /* W_{-1}: pass 0 never skips */
    float *src = A, *dst = B;
    unsigned char *wk = W0, *wkN = W1;
    double t0 = now_ms();
    for (int p = 0; p < passes; p++) {
        propose_pass(src, wk, M, W, H, (unsigned) p);
        /* wkN doubles as wkPrev (the W_{p-1} slot, read before it is
         * overwritten with W_{p+1}) — the triple-static skip reads it. */
        apply_pass(src, M, wk, wkN, W, H, dst, wkN,
                   mvOut ? mvOut + (size_t) p * n : NULL);
        float *ts = src; src = dst; dst = ts;
        unsigned char *tw = wk; wk = wkN; wkN = tw;
    }
    double t1 = now_ms();
    if (passes % 2 == 1) memcpy(A, B, sizeof(float) * n);
    memcpy(wkOut, (passes % 2 == 0) ? W0 : W1, n);
    free(M); free(W0); free(W1);
    return t1 - t0;
}

/* env knob: GSIM_BL=1 -> the branchless proposal kernel (gsim_step_bl). */

static double run_gpu(id <MTLDevice> dev, float *Ahost, float *Bhost,
                      unsigned char *wkOut, unsigned char *mvOut,
                      uint32_t *evCntOut, uint64_t *evListOut, int W, int H, int passes) {
    size_t n = (size_t) W * H;
    size_t words = (n + 31) / 32;
    id <MTLBuffer> bufA = [dev newBufferWithBytes:Ahost length:sizeof(float) * n
                                          options:MTLResourceStorageModeShared];
    id <MTLBuffer> bufB = [dev newBufferWithBytes:Bhost length:sizeof(float) * n
                                          options:MTLResourceStorageModeShared];
    /* Wake buffers are bit-packed (1 bit/cell). W_0 = all awake;
     * W_{-1} = all zero (pass 0's wkPrev — nothing was written yet, so no
     * skip may fire there). */
    uint *w1s = calloc(words, sizeof(uint));
    uint *w0s = malloc(words * sizeof(uint));
    uint *w2s = calloc(words, sizeof(uint));
    if (!w0s || !w1s || !w2s) { free(w0s); free(w1s); free(w2s); return -1; }
    for (size_t k = 0; k < words; k++) w0s[k] = ~0u;
    id <MTLBuffer> bufW0 = [dev newBufferWithBytes:w0s length:words * sizeof(uint)
                                          options:MTLResourceStorageModeShared];
    id <MTLBuffer> bufW1 = [dev newBufferWithBytes:w1s length:words * sizeof(uint)
                                          options:MTLResourceStorageModeShared];
    id <MTLBuffer> bufW2 = [dev newBufferWithBytes:w2s length:words * sizeof(uint)
                                          options:MTLResourceStorageModeShared];
    free(w0s); free(w1s); free(w2s);
    /* The sparse mover lists (buffers 8/9): the CLI checks them against the
     * dense rec replay pass-by-pass (sparse_dense_check). */
    int sparse = mvOut && evCntOut && evListOut && passes >= 1 && passes <= 1024;
    struct { unsigned x, y, rec, sparse; } dims = { (unsigned) W, (unsigned) H, mvOut != NULL,
                                                    (unsigned) sparse };
    id <MTLBuffer> bufD = [dev newBufferWithBytes:&dims length:sizeof(dims)
                                          options:MTLResourceStorageModeShared];
    /* The move-record buffer (Slice B): passes*W*H bytes, one direction byte
     * per cell per pass. The kernel writes EVERY slot every pass (including
     * the zero records), so uninitialized contents are fine; a no-rec run
     * binds a dummy and the dims.z gate skips the writes. (The 16-byte floor:
     * Metal rejects zero-length buffers — the p0 harness row.) */
    size_t mvBytes = mvOut ? (size_t) passes * n : 0;
    id <MTLBuffer> bufMv = [dev newBufferWithLength:(mvBytes > 16 ? mvBytes : 16)
                                           options:MTLResourceStorageModeShared];
    id <MTLBuffer> bufEvCnt = [dev newBufferWithLength:(sparse ? (size_t) passes * sizeof(uint32_t) : 16)
                                             options:MTLResourceStorageModeShared];
    id <MTLBuffer> bufEvList = [dev newBufferWithLength:(sparse ? (size_t) passes * 65536 * sizeof(uint64_t) : 16)
                                                options:MTLResourceStorageModeShared];
    if (sparse) {
        uint32_t *cnts = (uint32_t *) [bufEvCnt contents];
        for (int p = 0; p < passes; p++) cnts[p] = 0;
    }
    if (!bufA || !bufB || !bufW0 || !bufW1 || !bufW2 || !bufD || !bufMv || !bufEvCnt || !bufEvList) {
        fprintf(stderr, "gsim: Metal buffer allocation failed\n"); return -1;
    }
    NSError *e = nil;
    id <MTLLibrary> lib = [dev newLibraryWithSource:@(MSL) options:nil error:&e];
    if (!lib) { fprintf(stderr, "gsim: MSL compile: %s\n", [[e localizedDescription] UTF8String]); return -1; }
    const char *stepName = getenv("GSIM_BL") ? "gsim_step_bl" : "gsim_step";
    id <MTLFunction> fs = [lib newFunctionWithName:@(stepName)];
    if (!fs) { fprintf(stderr, "gsim: MSL function lookup failed\n"); return -1; }
    id <MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fs error:&e];
    if (!pso) { fprintf(stderr, "gsim: PSO: %s\n", [[e localizedDescription] UTF8String]); return -1; }
    id <MTLCommandQueue> q = [dev newCommandQueue];
    if (!q) { fprintf(stderr, "gsim: Metal queue creation failed\n"); return -1; }

    /* The tile IS the threadgroup: 16x16 (the halo geometry is baked into
     * the kernel), so GSIM_TG has nothing to say here. */
    MTLSize tg = MTLSizeMake(16, 16, 1);
    MTLSize grid = MTLSizeMake((W + 15) / 16 * 16, (H + 15) / 16 * 16, 1);

    {   /* warmup: one step (the timed loop re-runs pass 0 over the same
         * state; the writes are idempotent). */
        id <MTLCommandBuffer> cb = [q commandBuffer];
        id <MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        if (!cb || !enc) { fprintf(stderr, "gsim: Metal warmup encoding failed\n"); return -1; }
        unsigned pz = 0;
        [enc setComputePipelineState:pso];
        [enc setBuffer:bufA offset:0 atIndex:0];
        [enc setBuffer:bufW0 offset:0 atIndex:1];
        [enc setBuffer:bufW2 offset:0 atIndex:2];  /* WkPrev: a THIRD buffer — no read/write alias (review 2) */
        [enc setBuffer:bufW1 offset:0 atIndex:3];
        [enc setBuffer:bufB offset:0 atIndex:4];
        [enc setBuffer:bufD offset:0 atIndex:5];
        [enc setBytes:&pz length:sizeof(pz) atIndex:6];
        [enc setBuffer:bufMv offset:0 atIndex:7];
        [enc setBuffer:bufEvCnt offset:0 atIndex:8];
        [enc setBuffer:bufEvList offset:0 atIndex:9];
        [enc dispatchThreads:grid threadsPerThreadgroup:tg];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "gsim: Metal warmup failed\n"); return -1;
        }
    }
    /* The warmup dispatched pass 0 (idempotent for B/Wk) — but EvCnt is an
     * atomic COUNT: re-zero it, so the timed loop's pass-0 appends are the
     * only ones the run reports. */
    if (sparse) {
        uint32_t *cnts = (uint32_t *) [bufEvCnt contents];
        for (int p = 0; p < passes; p++) cnts[p] = 0;
    }

    double t0 = now_ms();
    id <MTLCommandBuffer> cb = [q commandBuffer];
    id <MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (!cb || !enc) { fprintf(stderr, "gsim: Metal encoding failed\n"); return -1; }
    [enc setComputePipelineState:pso];
    /* Three wake buffers, no alias (as gsim_gpu_run): WkCur = WB[p%3],
     * WkPrev = WB[(p+2)%3], WkN = WB[(p+1)%3]. */
    id <MTLBuffer> wbuf[3] = { bufW0, bufW1, bufW2 };
    for (int p = 0; p < passes; p++) {
        id <MTLBuffer> rd  = (p % 2 == 0) ? bufA : bufB;
        id <MTLBuffer> wr  = (p % 2 == 0) ? bufB : bufA;
        unsigned pv = (unsigned) p;
        [enc setBuffer:rd offset:0 atIndex:0];
        [enc setBuffer:wbuf[p % 3] offset:0 atIndex:1];
        [enc setBuffer:wbuf[(p + 2) % 3] offset:0 atIndex:2];   /* WkPrev = S_{p-1} */
        [enc setBuffer:wbuf[(p + 1) % 3] offset:0 atIndex:3];   /* WkN    = S_{p+1} */
        [enc setBuffer:wr offset:0 atIndex:4];
        [enc setBuffer:bufD offset:0 atIndex:5];
        [enc setBytes:&pv length:sizeof(pv) atIndex:6];
        [enc setBuffer:bufMv offset:0 atIndex:7];
        [enc setBuffer:bufEvCnt offset:0 atIndex:8];
        [enc setBuffer:bufEvList offset:0 atIndex:9];
        [enc dispatchThreads:grid threadsPerThreadgroup:tg];
    }
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        fprintf(stderr, "gsim: Metal execution failed\n"); return -1;
    }
    double t1 = now_ms();
    if (mvOut) memcpy(mvOut, [bufMv contents], (size_t) passes * n);
    if (sparse) {
        memcpy(evCntOut, [bufEvCnt contents], (size_t) passes * sizeof(uint32_t));
        memcpy(evListOut, [bufEvList contents], (size_t) passes * 65536 * sizeof(uint64_t));
    }

    id <MTLBuffer> finalGPU = (passes % 2 == 0) ? bufA : bufB;
    memcpy(Ahost, [finalGPU contents], sizeof(float) * n);
    id <MTLBuffer> finalWk = wbuf[passes % 3];   /* S_passes: the last pass wrote it */
    const uint *fw = [finalWk contents];
    for (size_t k = 0; k < n; k++)
        wkOut[k] = (unsigned char)((fw[k >> 5] >> (k & 31u)) & 1u);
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

static int wake_mismatch(const unsigned char *a, const unsigned char *b, int n) {
    int bad = 0;
    for (int i = 0; i < n; i++) if (!!a[i] != !!b[i]) bad++;
    return bad;
}

static int awake_count(const unsigned char *a, int n) {
    int c = 0;
    for (int i = 0; i < n; i++) c += a[i] ? 1 : 0;
    return c;
}

/* Raster-order sum. Every executed pass is a permutation of the read state
 * (a copy of each density, no arithmetic), so the sum of the same multiset
 * in the same order is bit-identical: mass drift is exactly 0 or a bug. */
static double raster_mass(const float *g, int n) {
    double s = 0;
    for (int i = 0; i < n; i++) s += g[i];
    return s;
}

/* ---- the move log (Slice B's writeback contract) --------------------------
 * The kernel records, per pass, every cell's accepted move direction
 * (Mv[pass*W*H + i] = the mover's direction byte, 0 = no move) — every slot
 * written every pass, so no record is ever stale. The WRITEBACK replays the
 * log against the initial slot table; this is the same replay on densities,
 * the offline proof that the log encodes the permutation.
 *
 * The event rule: one exchange per unordered slot pair. A mover's record and
 * its partner's record both exist for a head-on (mutual) pair — the two
 * proposals point at each other — and that pair is ONE exchange: the
 * lower-index mover emits it, so the swap happens exactly once. Fall chains
 * (A->B, B->C) are distinct directed pairs and emit in raster order; the
 * sequential swap replay then reproduces the kernel's simultaneous
 * resolution exactly (the CLI checks it: replay == result, every scene). */
#define GSIM_KERNEL_VERSION 3  /* v1: result+wake. v2: the Mv move record. v3: the sparse mover list (u64 entries). */

static int mv_opposite(int m) {
    return m == MOVE_DOWN ? MOVE_UP : m == MOVE_UP ? MOVE_DOWN :
           m == MOVE_LEFT ? MOVE_RIGHT : MOVE_LEFT;
}

/* Replay the move log against the initial grid *g (mutated in place);
 * returns the number of exchange events emitted. */
static long long replay_moves(float *g, const unsigned char *mv, int passes, int W, int H) {
    long long events = 0;
    int n = W * H;
    for (int p = 0; p < passes; p++) {
        const unsigned char *rec = mv + (size_t) p * n;
        for (int i = 0; i < n; i++) {
            int m = rec[i];
            if (!m) continue;
            int j = (m == MOVE_DOWN) ? i + W : (m == MOVE_LEFT) ? i - 1 :
                    (m == MOVE_RIGHT) ? i + 1 : i - W;
            if (j < 0 || j >= n) continue;  /* safety net: proposals stay in-box */
            if (rec[j] == mv_opposite(m) && j < i) continue;  /* mutual: emitted at j */
            float t = g[i]; g[i] = g[j]; g[j] = t;
            events++;
        }
    }
    return events;
}

/* The sparse lists must replay to the dense log's table at EVERY pass — the
 * sort + dedup + partner derivation are the same moves, pass by pass
 * (cross-chunk chains and equal-density identities included). The comparison
 * is RECORDS AND SLOT TAGS (review 2 §2): every initial slot carries its own
 * unique tag, and both paths replay the permutation on the tags — the density
 * tables alone passed a deliberately corrupted equal-density replay (a
 * duplicated disjoint fire/fire pair), because fire/fire is density-identical.
 * Each sparse entry must also agree with the dense record (rec[i] == m): the
 * sparse source is not trusted. Returns the first differing pass, or -1 when
 * all passes agree (or -2 on allocation failure); the two event totals come
 * back via the out params. */
static int cmp_u64_key(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *) a & 0xFFFFFFFFFFull;
    uint64_t y = *(const uint64_t *) b & 0xFFFFFFFFFFull;
    return (x > y) - (x < y);
}

/* The event validator, SHARED by the CLI check and the runtime preflight
 * (review 4 §2): the WIDE key is validated FIRST — the 40-bit source index
 * must be in range and the direction 1-4 with the row boundaries held,
 * BEFORE anything narrows it to 32 bits. Astra's feed exposed the hole: a
 * pass-0 entry changed to entry 76 + 1<<32 (source 2777832 with bit 32
 * set) narrowed to the SAME source as entry 76 — one dense source missing,
 * the other duplicated after narrowing — and the permutation survived the
 * whole suite (rc=0, EXACT 180357/180357, all controls green). Returns the
 * source index, or -1 when the entry is invalid. */
int gsim_ev_validate(uint64_t e, int W, int H) {
    uint64_t wide = e & 0xFFFFFFFFFFull;
    int ni = W * H;
    if (wide >= (uint64_t) ni) return -1;
    int i = (int) wide;
    int m = (int) (e >> 40);
    if (m < MOVE_DOWN || m > MOVE_UP) return -1;
    if ((m == MOVE_LEFT && (i % W) == 0) ||
        (m == MOVE_RIGHT && (i % W) == W - 1) ||
        (m == MOVE_DOWN && i + W >= ni) ||
        (m == MOVE_UP && i < W)) return -1;
    return i;
}

static int sparse_dense_check(const float *g0, const unsigned char *mv,
                              const uint32_t *evCnt, const uint64_t *evList,
                              int passes, int W, int H,
                              long long *eventsD, long long *eventsS) {
    size_t n = (size_t) W * H;
    int ni = (int) n;
    float *gd = malloc(n * sizeof(float)), *gs = malloc(n * sizeof(float));
    uint32_t *td = malloc(n * sizeof(uint32_t)), *ts = malloc(n * sizeof(uint32_t));
    uint64_t *tmp = malloc(65536 * sizeof(uint64_t));
    if (!gd || !gs || !td || !ts || !tmp) { free(gd); free(gs); free(td); free(ts); free(tmp); return -2; }
    memcpy(gd, g0, n * sizeof(float));
    memcpy(gs, g0, n * sizeof(float));
    for (int i = 0; i < ni; i++) td[i] = ts[i] = (uint32_t) i;
    long long ed = 0, es = 0;
    int bad = -1;
    for (int p = 0; p < passes && bad < 0; p++) {
        const unsigned char *rec = mv + (size_t) p * n;
        for (int i = 0; i < ni; i++) {
            int m = rec[i];
            if (!m) continue;
            int j = (m == MOVE_DOWN) ? i + W : (m == MOVE_LEFT) ? i - 1 :
                    (m == MOVE_RIGHT) ? i + 1 : i - W;
            if (j < 0 || j >= ni) continue;
            if (rec[j] == mv_opposite(m) && j < i) continue;
            float t = gd[i]; gd[i] = gd[j]; gd[j] = t;
            uint32_t tg = td[i]; td[i] = td[j]; td[j] = tg;
            ed++;
        }
        uint32_t cnt = evCnt[p];
        if (cnt > 65536u) { bad = p; break; }
        memcpy(tmp, evList + (size_t) p * 65536, cnt * sizeof(uint64_t));
        qsort(tmp, cnt, sizeof(uint64_t), cmp_u64_key);
        for (uint32_t k = 0; k < cnt; k++) {
            uint64_t e = tmp[k];
            /* the WIDE key first (review 4 §2): an invalid entry fails the
             * suite — narrowing without validation let a bit-32 source
             * duplicate another entry's slot */
            int i = gsim_ev_validate(e, W, H);
            if (i < 0) { bad = p; break; }
            int m = (int) (e >> 40);
            int j = (m == MOVE_DOWN) ? i + W : (m == MOVE_LEFT) ? i - 1 :
                    (m == MOVE_RIGHT) ? i + 1 : i - W;
            if (rec[i] != (unsigned char) m) {  /* the sparse source and the dense record disagree */
                bad = p;
                break;
            }
            if (rec[j] == mv_opposite(m) && j < i) continue;
            float t = gs[i]; gs[i] = gs[j]; gs[j] = t;
            uint32_t tg = ts[i]; ts[i] = ts[j]; ts[j] = tg;
            es++;
        }
        if (bad >= 0) break;
        if (ed != es || memcmp(gd, gs, n * sizeof(float)) != 0 ||
            memcmp(td, ts, n * sizeof(uint32_t)) != 0) bad = p;
    }
    *eventsD = ed;
    *eventsS = es;
    free(gd); free(gs); free(td); free(ts); free(tmp);
    return bad;
}

/* ---- worlds ----
 * init_grid is the stage-2 POC world, byte-identical layout, so the sweep's
 * before/after numbers compare the same scene. The dump/world scenes are the
 * visual test-bed (the user's mode). All deterministic: pure functions of
 * (W, H) and hash3 — no RNG state. */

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

static void rect(float *g, int W, int H, int x0, int y0, int x1, int y1, float m) {
    if (x0 < 0) x0 = 0; if (y0 < 0) y0 = 0;
    if (x1 > W) x1 = W; if (y1 > H) y1 = H;
    for (int y = y0; y < y1; y++)
        for (int x = x0; x < x1; x++) g[y * W + x] = m;
}

static int scene_index(const char *name) {
    static const char *names[] = { "basin", "rain", "cascade", "columns" };
    for (int i = 0; i < 4; i++) if (!strcmp(name, names[i])) return i;
    return -1;
}

static void gen_world(float *g, int W, int H, const char *scene) {
    memset(g, 0, sizeof(float) * (size_t) W * H);
    int s = scene_index(scene);
    if (s < 0) s = 0;
    int floor_h = H / 8;
    if (s == 0) {
        /* basin: floor, a water lake on a left shelf, a lava pit with fire on
         * the right, a stone pillar between, and a waterfall feeding the lake. */
        rect(g, W, H, 0, H - floor_h, W, H, STONE);
        rect(g, W, H, W / 16, H / 2, 3 * W / 8, H / 2 + H / 32, STONE);        /* shelf */
        rect(g, W, H, W / 16, H / 2 - H / 5, 3 * W / 8, H / 2, WATER);        /* lake  */
        rect(g, W, H, 5 * W / 8, H - floor_h - H / 12, 7 * W / 8, H - floor_h, LAVA);
        rect(g, W, H, 5 * W / 8, H - floor_h - H / 12 - H / 16, 7 * W / 8,
             H - floor_h - H / 12, FIRE);                                       /* fire  */
        rect(g, W, H, W / 2 - W / 64, H / 4, W / 2 + W / 64, H - floor_h, STONE); /* pillar */
        rect(g, W, H, W / 8, H / 16, W / 8 + W / 32, H / 2, WATER);            /* waterfall */
    } else if (s == 1) {
        /* rain: a shallow pool, droplets scattered by hash3, a lava corner. */
        rect(g, W, H, 0, H - H / 16, W, H, STONE);
        rect(g, W, H, W / 8, H - H / 8, 7 * W / 8, H - H / 16, WATER);
        for (int y = 0; y < H / 2; y++)
            for (int x = 0; x < W; x++)
                if (hash3((unsigned) x, (unsigned) y, 7u) % 89u == 0u) g[y * W + x] = WATER;
        rect(g, W, H, 7 * W / 8, H - H / 16 - H / 10, W, H - H / 16, LAVA);
        rect(g, W, H, 7 * W / 8, H - H / 16 - H / 10 - H / 16, W, H - H / 16 - H / 10, FIRE);
    } else if (s == 2) {
        /* cascade: a top lake overflows a shelf into a walled basin whose
         * floor has a hole; below the hole, a lava pool — the water/lava
         * separation cascade, end to end. */
        rect(g, W, H, 0, H / 4, 2 * W / 3, H / 4 + H / 24, STONE);             /* shelf */
        rect(g, W, H, W / 24, H / 4 - H / 6, 2 * W / 3, H / 4, WATER);         /* lake  */
        rect(g, W, H, W / 8, H / 2, 3 * W / 4, H / 2 + H / 24, STONE);         /* basin floor */
        rect(g, W, H, W / 2 - W / 16, H / 2, W / 2 + W / 16, H / 2 + H / 24, AIR); /* the hole */
        rect(g, W, H, W / 8, H / 2 - H / 8, W / 8 + W / 24, H / 2, STONE);     /* wall L */
        rect(g, W, H, 3 * W / 4 - W / 24, H / 2 - H / 8, 3 * W / 4, H / 2, STONE); /* wall R */
        rect(g, W, H, W / 2 - W / 8, H - H / 10, W / 2 + W / 8, H, LAVA);      /* lava  */
        rect(g, W, H, W / 2 - W / 8, H - H / 10 - H / 16, W / 2 + W / 8, H - H / 10, FIRE);
    } else {
        /* columns: alternating water / lava / fire-capped columns of different
         * heights on a floor — immediate density separation on collapse. */
        rect(g, W, H, 0, H - H / 16, W, H, STONE);
        int cw = W / 12;
        for (int c = 0; c * cw < W; c++) {
            int x0 = c * cw, x1 = x0 + cw / 2;
            int kind = c % 4;
            if (kind == 0)      rect(g, W, H, x0, H / 3, x1, H - H / 16, WATER);
            else if (kind == 1) rect(g, W, H, x0, H / 4, x1, H - H / 16, LAVA);
            else if (kind == 2) {
                rect(g, W, H, x0, H / 2, x1, H - H / 16, WATER);
                rect(g, W, H, x0, H / 2 - H / 12, x1, H / 2, FIRE);
            } else              rect(g, W, H, x0, H / 6, x1, H - H / 16, STONE);
        }
    }
}

/* ---- PPM out (the visual mode) ---- */
static void cell_rgb(float d, unsigned char *r, unsigned char *g, unsigned char *b) {
    if (d == AIR)        { *r = 14;  *g = 14;  *b = 22;  }   /* dark air      */
    else if (d == FIRE)  { *r = 252; *g = 196; *b = 64;  }   /* fire          */
    else if (d == WATER) { *r = 44;  *g = 110; *b = 224; }   /* water         */
    else if (d == LAVA)  { *r = 236; *g = 96;  *b = 24;  }   /* lava          */
    else if (d == STONE) { *r = 126; *g = 126; *b = 134; }   /* stone         */
    else                 { *r = 255; *g = 0;   *b = 255; }   /* off-spec: bug */
}

static int write_ppm(const char *path, const float *g, int W, int H) {
    FILE *f = fopen(path, "wb");
    if (!f) return 0;
    fprintf(f, "P6\n%d %d\n255\n", W, H);
    unsigned char *row = malloc((size_t) W * 3);
    for (int y = 0; y < H; y++) {
        for (int x = 0; x < W; x++) {
            unsigned char r, gg, b;
            cell_rgb(g[y * W + x], &r, &gg, &b);
            row[x * 3] = r; row[x * 3 + 1] = gg; row[x * 3 + 2] = b;
        }
        fwrite(row, 1, (size_t) W * 3, f);
    }
    free(row);
    fclose(f);
    return 1;
}

/* ---- one size: CPU vs GPU, exactness, mass, settling ---- */
static void one_size(int W, int H, int passes, int verbose) {
    size_t n = (size_t) W * H;
    float *A = malloc(n * sizeof(float));
    float *B = malloc(n * sizeof(float));
    float *Ac = malloc(n * sizeof(float));
    float *Bg = malloc(n * sizeof(float));
    unsigned char *WkC = malloc(n), *WkG = malloc(n);
    int recOn = (size_t) passes * n <= ((size_t) 1 << 31);
    unsigned char *mvC = recOn ? calloc((size_t) passes * n, 1) : NULL;
    unsigned char *mvG = recOn ? calloc((size_t) passes * n, 1) : NULL;
    int spOn = passes >= 1 && passes <= 1024;
    uint32_t *evC = spOn ? malloc((size_t) passes * sizeof(uint32_t)) : NULL;
    uint64_t *evL = spOn ? malloc((size_t) passes * 65536 * sizeof(uint64_t)) : NULL;
    init_grid(A, W, H);
    memcpy(B, A, n * sizeof(float));
    memcpy(Ac, A, n * sizeof(float));
    memcpy(Bg, A, n * sizeof(float));
    float *A0 = malloc(n * sizeof(float));   /* the initial grid: the replay's start */
    memcpy(A0, A, n * sizeof(float));
    double mass0 = raster_mass(A, (int) n);

    id <MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) { fprintf(stderr, "gsim: no Metal device\n"); return; }

    double tc = run_cpu(Ac, Bg, WkC, mvC, W, H, passes);
    double tg = run_gpu(dev, A, B, WkG, mvG, evC, evL, W, H, passes);

    double maxdiff = 0;
    int badc = compare(Ac, A, W, H, &maxdiff);
    int wakebad = wake_mismatch(WkC, WkG, (int) n);
    int exact = (badc == 0 && wakebad == 0);
    double massC = raster_mass(Ac, (int) n), massG = raster_mass(A, (int) n);
    double md = fabs(massC - mass0); double mdg = fabs(massG - mass0);
    if (mdg > md) md = mdg;
    int awakeC = awake_count(WkC, (int) n), awakeG = awake_count(WkG, (int) n);

    /* Slice B: the move log must be byte-identical CPU vs GPU, and replaying
     * it against the initial grid must reproduce the result exactly. */
    int logBad = 0, replayBad = 0;
    long long events = 0;
    if (mvC && mvG) {
        logBad = memcmp(mvC, mvG, (size_t) passes * n) != 0;
        float *rg = malloc(n * sizeof(float));
        memcpy(rg, A0, n * sizeof(float));
        events = replay_moves(rg, mvG, passes, W, H);
        double rmd;
        replayBad = compare(rg, A, W, H, &rmd);
        free(rg);
    }
    /* The sparse lists must replay to the dense log's table at EVERY pass. */
    int sparseBad = -1;
    long long eventsD = -1, eventsS = 0;
    if (evC && evL) {
        sparseBad = sparse_dense_check(A0, mvG, evC, evL, passes, W, H, &eventsD, &eventsS);
    }

    if (verbose) {
        printf("  %4dx%-4d  cpu %8.2f ms   gpu %8.2f ms   speedup %5.2fx   "
               "match %s (maxdiff %.1e)\n",
               W, H, tc, tg, tc / tg, exact ? "EXACT" : "DIFF", maxdiff);
        printf("          mass drift %.1e | awake %d/%d (cpu/gpu) | wake %s\n",
               md, awakeC, awakeG, wakebad == 0 ? "EXACT" : "DIFF");
        printf("          move log %s (%lld events) | replay %s | sparse==dense %s\n",
               recOn ? (logBad ? "DIFF" : "EXACT") : "off", events,
               recOn ? (replayBad ? "DIFF" : "EXACT") : "-",
               sparseBad < 0 ? "EXACT" : (sparseBad == -2 ? "alloc" : "DIFF"));
    } else {
        printf("%4dx%-4d passes=%d  cpu %8.2f ms  gpu %8.2f ms  speedup %5.2fx  "
               "match=%s maxdiff=%.1e\n",
               W, H, passes, tc, tg, tc / tg, exact ? "EXACT" : "DIFF", maxdiff);
        printf("      mass drift %.1e | awake %d/%d (cpu/gpu) | wake %s\n",
               md, awakeC, awakeG, wakebad == 0 ? "EXACT" : "DIFF");
        printf("      move log %s (%lld events) | replay %s | sparse==dense %s\n",
               recOn ? (logBad ? "DIFF" : "EXACT") : "off", events,
               recOn ? (replayBad ? "DIFF" : "EXACT") : "-",
               sparseBad < 0 ? "EXACT" : (sparseBad == -2 ? "alloc" : "DIFF"));
    }
    free(A); free(B); free(Ac); free(Bg); free(WkC); free(WkG);
    free(mvC); free(mvG); free(A0); free(evC); free(evL);
}

/* ---- dump / world modes ---- */
static int do_world(int W, int H, int passes, const char *out, const char *scene) {
    size_t n = (size_t) W * H;
    float *A = malloc(n * sizeof(float));
    gen_world(A, W, H, scene);
    if (passes == 0) {
        if (!write_ppm(out, A, W, H)) { fprintf(stderr, "gsim: cannot write %s\n", out); return 1; }
        printf("world: %dx%d scene=%s -> %s (0 passes)\n", W, H, scene, out);
        free(A);
        return 0;
    }
    float *B = malloc(n * sizeof(float));
    float *Ac = malloc(n * sizeof(float));
    float *Bg = malloc(n * sizeof(float));
    unsigned char *WkC = malloc(n), *WkG = malloc(n);
    int recOn = (size_t) passes * n <= ((size_t) 1 << 31);
    unsigned char *mvC = recOn ? calloc((size_t) passes * n, 1) : NULL;
    unsigned char *mvG = recOn ? calloc((size_t) passes * n, 1) : NULL;
    int spOn = passes >= 1 && passes <= 1024;
    uint32_t *evC = spOn ? malloc((size_t) passes * sizeof(uint32_t)) : NULL;
    uint64_t *evL = spOn ? malloc((size_t) passes * 65536 * sizeof(uint64_t)) : NULL;
    memcpy(B, A, n * sizeof(float));
    memcpy(Ac, A, n * sizeof(float));
    memcpy(Bg, A, n * sizeof(float));
    float *A0 = malloc(n * sizeof(float));   /* the initial grid: the replay's start */
    memcpy(A0, A, n * sizeof(float));
    id <MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) { fprintf(stderr, "gsim: no Metal device\n"); return 1; }
    double tc = run_cpu(Ac, Bg, WkC, mvC, W, H, passes);
    double tg = run_gpu(dev, A, B, WkG, mvG, evC, evL, W, H, passes);
    double maxdiff = 0;
    int badc = compare(Ac, A, W, H, &maxdiff);
    int wakebad = wake_mismatch(WkC, WkG, (int) n);
    int logBad = 0, replayBad = 0;
    long long events = 0;
    if (mvC && mvG) {
        logBad = memcmp(mvC, mvG, (size_t) passes * n) != 0;
        float *rg = malloc(n * sizeof(float));
        memcpy(rg, A0, n * sizeof(float));
        events = replay_moves(rg, mvG, passes, W, H);
        double rmd;
        replayBad = compare(rg, A, W, H, &rmd);
        free(rg);
    }
    int sparseBad = -1;
    long long eventsD = -1, eventsS = 0;
    if (evC && evL) {
        sparseBad = sparse_dense_check(A0, mvG, evC, evL, passes, W, H, &eventsD, &eventsS);
    }
    if (!write_ppm(out, A, W, H)) { fprintf(stderr, "gsim: cannot write %s\n", out); return 1; }
    printf("dump: %dx%d passes=%d scene=%s  cpu %.2f ms  gpu %.2f ms  "
           "match %s (maxdiff %.1e, wake %s)  awake %d -> %s  "
           "move log %s (%lld events, replay %s, sparse==dense %s)\n",
           W, H, passes, scene, tc, tg,
           (badc == 0 && wakebad == 0) ? "EXACT" : "DIFF", maxdiff,
           wakebad == 0 ? "EXACT" : "DIFF",
           awake_count(WkC, (int) n), out,
           recOn ? (logBad ? "DIFF" : "EXACT") : "off", events,
           recOn ? (replayBad ? "DIFF" : "EXACT") : "-",
           sparseBad < 0 ? "EXACT" : (sparseBad == -2 ? "alloc" : "DIFF"));
    free(A); free(B); free(Ac); free(Bg); free(WkC); free(WkG);
    free(mvC); free(mvG); free(A0); free(evC); free(evL);
    return 0;
}

/* Offline bridge probe. Files are exactly W*H native-endian IEEE float32
 * densities in raster order. This is NOT a cell-object snapshot: density
 * alone cannot identify equal-density materials or preserve per-cell state.
 * Do not publish output unless CPU and GPU agree bit-for-bit, including wake. */
static int do_grid(int W, int H, int passes, const char *input, const char *output) {
    if (W <= 0 || H <= 0 || W > 16384 || H > 16384 || passes < 1 ||
        passes > 100000 || (size_t)W * (size_t)H > 16777216 ||
        !strcmp(input, output)) {
        fprintf(stderr, "gsim: invalid grid dimensions, passes, or identical paths\n");
        return 1;
    }
    size_t n = (size_t)W * H, bytes = n * sizeof(float);
    float *a = malloc(bytes), *b = malloc(bytes), *cpu = malloc(bytes), *scratch = malloc(bytes);
    unsigned char *wg = malloc(n), *wc = malloc(n);
    int recOn = (size_t) passes * n <= ((size_t) 1 << 31);
    unsigned char *mvC = recOn ? calloc((size_t) passes * n, 1) : NULL;
    unsigned char *mvG = recOn ? calloc((size_t) passes * n, 1) : NULL;
    int spOn = passes >= 1 && passes <= 1024;
    uint32_t *evC = spOn ? malloc((size_t) passes * sizeof(uint32_t)) : NULL;
    uint64_t *evL = spOn ? malloc((size_t) passes * 65536 * sizeof(uint64_t)) : NULL;
    FILE *f = NULL;
    id <MTLDevice> dev = nil;
    int rc = 1;
    if (!a || !b || !cpu || !scratch || !wg || !wc || (recOn && (!mvC || !mvG))) {
        fprintf(stderr, "gsim: grid allocation failed\n");
        goto done;
    }
    f = fopen(input, "rb");
    if (!f || fread(a, 1, bytes, f) != bytes || fgetc(f) != EOF || ferror(f)) {
        fprintf(stderr, "gsim: input must contain exactly %zu bytes\n", bytes);
        goto done;
    }
    fclose(f); f = NULL;
    for (size_t i = 0; i < n; i++) {
        if (!isfinite(a[i]) || a[i] < 0) {
            fprintf(stderr, "gsim: invalid density at %zu\n", i);
            goto done;
        }
    }
    memcpy(b, a, bytes);
    memcpy(cpu, a, bytes);
    memcpy(scratch, a, bytes);
    float *a0 = malloc(bytes);   /* the initial grid: the replay's start */
    memcpy(a0, a, bytes);
    dev = MTLCreateSystemDefaultDevice();
    if (!dev) { fprintf(stderr, "gsim: no Metal device\n"); goto done; }
    double tc = run_cpu(cpu, scratch, wc, mvC, W, H, passes);
    double tg = run_gpu(dev, a, b, wg, mvG, evC, evL, W, H, passes);
    int logBad = 0, replayBad = 0;
    long long events = 0;
    if (mvC && mvG) {
        logBad = memcmp(mvC, mvG, (size_t) passes * n) != 0;
        float *rg = malloc(bytes);
        memcpy(rg, a0, bytes);
        events = replay_moves(rg, mvG, passes, W, H);
        double rmd;
        replayBad = compare(rg, a, W, H, &rmd);
        free(rg);
    }
    int sparseBad = -1;
    long long eventsD = -1, eventsS = 0;
    if (evC && evL) {
        sparseBad = sparse_dense_check(a0, mvG, evC, evL, passes, W, H, &eventsD, &eventsS);
    }
    if (tg < 0 || memcmp(a, cpu, bytes) || memcmp(wg, wc, n) || logBad || replayBad ||
        sparseBad != -1) {
        fprintf(stderr, "gsim: grid CPU/GPU mismatch or Metal failure; no output\n");
        goto done;
    }
    f = fopen(output, "wb");
    if (!f || fwrite(a, 1, bytes, f) != bytes) {
        fprintf(stderr, "gsim: cannot write grid output\n");
        goto done;
    }
    if (fclose(f)) {
        f = NULL;
        fprintf(stderr, "gsim: cannot finish grid output\n");
        goto done;
    }
    f = NULL;
    printf("grid: %dx%d passes=%d cpu %.2f ms gpu %.2f ms grid+wake+log+sparse EXACT (%lld events, replay EXACT) -> %s\n",
           W, H, passes, tc, tg, events, output);
    rc = 0;
done:
    if (f) fclose(f);
    free(a); free(b); free(cpu); free(scratch); free(wg); free(wc);
    free(mvC); free(mvG); free(a0); free(evC); free(evL);
    return rc;
}

/* ---- hook-facing entries -------------------------------------------------
 * The runtime links this file into the launcher with GSIM_LIB (engine/build.swift;
 * main() is excluded there, the CLI build keeps it). runtime/gsimrt.m drives the
 * SAME kernel the CLI drives at the game's frame boundary: one cached sim per
 * grid size, the live density field in, N passes, the held result out. The MSL
 * library and the compute pipeline are the expensive part and compile once per
 * process; a size change re-allocates buffers only. run() mirrors run_gpu's
 * semantics exactly: W_0 all-awake / W_-1 zero, pass indices 0..N-1, every pass
 * in one command buffer, ping-pong A/B, final density + wake copied out. */

typedef struct GsimGpu {
    id<MTLDevice> dev;
    id<MTLCommandQueue> queue;
    int w, h;
    id<MTLBuffer> bufA, bufB, bufW0, bufW1, bufW2, bufD;
    float *result;      /* w*h floats: the final density field */
    unsigned char *wk;  /* w*h bytes: the final wake bits (0/1 per cell) */
    /* Slice B's move record: passes*W*H direction bytes (the kernel writes
     * every slot every pass). Allocated lazily at the first run that needs
     * it; gsim_gpu_mv exposes it. rec = requested at create (dims.z). */
    id<MTLBuffer> bufMv;
    unsigned char *mv;  /* host view of bufMv (NULL when !rec or alloc failed) */
    int mvCap;          /* the passes the mv buffer is sized for */
    int rec;
    /* The sparse mover lists: per-pass counts + entries (i | dir<<40, a
     * 40-bit index covering any capped field), 65536 entries per pass, appended atomically (the runtime sorts each
     * pass's list into raster order). The runtime's walk input — the rec
     * scan is 252M iterations at 2048^2, the lists are ~10^4. */
    id<MTLBuffer> bufEvCnt, bufEvList;
    const uint32_t *evCnt;     /* host views (valid when evOk) */
    const uint64_t *evList;    /* entries: i | dir<<40 (40-bit index) */
    unsigned evCap;
    int evOk;
    double last_ms;
} GsimGpu;

/* Process-wide cache: device-bound library + pipeline. One device in practice;
 * a different device re-compiles (the old cache is simply replaced). */
static id<MTLDevice> GSIM_CACHE_DEV;
static id<MTLLibrary> GSIM_CACHE_LIB;
static id<MTLFunction> GSIM_CACHE_FN;
static id<MTLComputePipelineState> GSIM_CACHE_PSO;

static int gsim_cache_pso(id<MTLDevice> dev) {
    if (GSIM_CACHE_DEV == dev && GSIM_CACHE_PSO) return 1;
    NSError *e = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:@(MSL) options:nil error:&e];
    if (!lib) { fprintf(stderr, "gsim: MSL compile: %s\n", [[e localizedDescription] UTF8String]); return 0; }
    /* env knob: GSIM_BL=1 -> the branchless proposal kernel (gsim_step_bl). */
    const char *stepName = getenv("GSIM_BL") ? "gsim_step_bl" : "gsim_step";
    id<MTLFunction> fn = [lib newFunctionWithName:@(stepName)];
    if (!fn) { fprintf(stderr, "gsim: MSL function lookup failed\n"); return 0; }
    id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fn error:&e];
    if (!pso) { fprintf(stderr, "gsim: PSO: %s\n", [[e localizedDescription] UTF8String]); return 0; }
    GSIM_CACHE_DEV = dev, GSIM_CACHE_LIB = lib, GSIM_CACHE_FN = fn, GSIM_CACHE_PSO = pso;
    return 1;
}

GsimGpu *gsim_gpu_create(id<MTLDevice> dev, int w, int h, int rec);
void gsim_gpu_destroy(GsimGpu *g);

GsimGpu *gsim_gpu_create(id<MTLDevice> dev, int w, int h, int rec) {
    /* The area cap IS the 5120x5120 default field (cap 10 chunks/side): the
     * sparse log's 40-bit index covered 5120^2, but this cap (2^24) rejected
     * the sim itself (review 2 §1.4). Allocation failure degrades honestly
     * (NULL -> hold-only). */
    if (!dev || w <= 0 || h <= 0 || (size_t) w * h > 26214400) return NULL;
    if (!gsim_cache_pso(dev)) return NULL;
    GsimGpu *g = calloc(1, sizeof *g);
    size_t n = (size_t) w * h, words = (n + 31) / 32;
    if (!g) return NULL;
    g->dev = dev, g->w = w, g->h = h, g->rec = rec ? 1 : 0;
    g->bufA = [dev newBufferWithLength:sizeof(float) * n options:MTLResourceStorageModeShared];
    g->bufB = [dev newBufferWithLength:sizeof(float) * n options:MTLResourceStorageModeShared];
    /* Wake buffers bit-packed like run_gpu: W_0 = all awake, W_-1 = all zero
     * (pass 0's wkPrev — nothing was written yet, so no skip may fire there). */
    uint *w0 = calloc(words, sizeof(uint)), *w1 = calloc(words, sizeof(uint)),
         *w2 = calloc(words, sizeof(uint));
    if (!g->bufA || !g->bufB || !w0 || !w1 || !w2) { free(w0); free(w1); free(w2); gsim_gpu_destroy(g); return NULL; }
    for (size_t k = 0; k < words; k++) w0[k] = ~0u;
    g->bufW0 = [dev newBufferWithBytes:w0 length:words * sizeof(uint) options:MTLResourceStorageModeShared];
    g->bufW1 = [dev newBufferWithBytes:w1 length:words * sizeof(uint) options:MTLResourceStorageModeShared];
    g->bufW2 = [dev newBufferWithBytes:w2 length:words * sizeof(uint) options:MTLResourceStorageModeShared];
    struct { unsigned x, y, rec, sparse; } dims = { (unsigned) w, (unsigned) h,
                                                     (unsigned) g->rec, 0 };
    g->bufD = [dev newBufferWithBytes:&dims length:sizeof(dims) options:MTLResourceStorageModeShared];
    free(w0), free(w1), free(w2);
    g->result = calloc(n, sizeof(float));
    g->wk = calloc(n, 1);
    /* The warmup dispatch runs pass 0, so the rec buffer must exist (one
     * pass' worth); gsim_gpu_run grows it to the real pass count. */
    if (g->rec) {
        g->bufMv = [dev newBufferWithLength:n options:MTLResourceStorageModeShared];
        g->mvCap = 1;
        g->mv = g->bufMv ? (unsigned char *) [g->bufMv contents] : NULL;
        if (!g->mv) g->rec = 0;  /* fail closed: hold-only for this sim */
    }
    if (!g->bufW0 || !g->bufW1 || !g->bufW2 || !g->bufD || !g->result || !g->wk) { gsim_gpu_destroy(g); return NULL; }
    /* One warmup step (run_gpu's discipline: the first dispatch pays the PSO
     * state setup; the timed loop re-runs pass 0 over the same state — the
     * writes are idempotent). Buffers hold zeros here; that is fine. */
    g->queue = [dev newCommandQueue];
    id<MTLCommandQueue> q = g->queue;
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (!cb || !enc) { gsim_gpu_destroy(g); return NULL; }
    unsigned pz = 0;
    MTLSize tg = MTLSizeMake(16, 16, 1);
    MTLSize grid = MTLSizeMake(((unsigned) w + 15) / 16 * 16, ((unsigned) h + 15) / 16 * 16, 1);
    [enc setComputePipelineState:GSIM_CACHE_PSO];
    [enc setBuffer:g->bufA offset:0 atIndex:0];
    [enc setBuffer:g->bufW0 offset:0 atIndex:1];
    [enc setBuffer:g->bufW2 offset:0 atIndex:2];  /* WkPrev: a THIRD buffer — the read set and the write set never alias (review 2) */
    [enc setBuffer:g->bufW1 offset:0 atIndex:3];
    [enc setBuffer:g->bufB offset:0 atIndex:4];
    [enc setBuffer:g->bufD offset:0 atIndex:5];
    [enc setBytes:&pz length:sizeof(pz) atIndex:6];
    [enc setBuffer:(g->bufMv ?: g->bufD) offset:0 atIndex:7];  /* rec off: the gate skips the writes */
    [enc setBuffer:g->bufD offset:0 atIndex:8];  /* the sparse lists are per-run (dims.w = 0 here) */
    [enc setBuffer:g->bufD offset:0 atIndex:9];
    [enc dispatchThreads:grid threadsPerThreadgroup:tg];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) { gsim_gpu_destroy(g); return NULL; }
    return g;
}

int gsim_gpu_run(GsimGpu *g, const float *density, int passes) {
    if (!g || !density || passes < 1 || passes > 100000) return -1;
    size_t n = (size_t) g->w * g->h, words = (n + 31) / 32;
    memcpy([g->bufA contents], density, sizeof(float) * n);
    uint *w0 = [g->bufW0 contents], *w1 = [g->bufW1 contents], *w2 = [g->bufW2 contents];
    for (size_t k = 0; k < words; k++) w0[k] = ~0u, w1[k] = 0, w2[k] = 0;  /* fresh wake state per run */
    /* Grow the move record buffer to this run's pass count; on failure the
     * run degrades to hold-only (dims.z = 0) and gsim_gpu_mv reads NULL. */
    if (g->rec) {
        if (g->mvCap < passes) {
            id<MTLBuffer> nb = [g->dev newBufferWithLength:(size_t) passes * n
                                                   options:MTLResourceStorageModeShared];
            if (nb) { g->bufMv = nb; g->mvCap = passes; g->mv = (unsigned char *) [nb contents]; }
            else g->mv = NULL;
        }
        /* The sparse mover lists (buffers 8/9): per-pass counts + entries.
         * dims.w gates the kernel's appends; passes > 1024 keeps them off
         * (the list would exceed 256 MB). */
        int sparse = g->mv != NULL && passes <= 1024;
        if (sparse && ((unsigned) passes > g->evCap || !g->bufEvList)) {
            id<MTLBuffer> nc = [g->dev newBufferWithLength:(size_t) passes * sizeof(uint32_t)
                                                   options:MTLResourceStorageModeShared];
            id<MTLBuffer> nl = [g->dev newBufferWithLength:(size_t) passes * 65536 * sizeof(uint64_t)
                                                   options:MTLResourceStorageModeShared];
            if (nc && nl) {
                g->bufEvCnt = nc; g->bufEvList = nl; g->evCap = (unsigned) passes;
                g->evCnt = (const uint32_t *) [nc contents];
                g->evList = (const uint64_t *) [nl contents];
            } else sparse = 0;
        }
        if (sparse) {
            uint32_t *cnts = (uint32_t *) [g->bufEvCnt contents];
            for (int p = 0; p < passes; p++) cnts[p] = 0;  /* fresh counts per run */
        }
        g->evOk = sparse;
        struct { unsigned x, y, rec, sparse; } dims = {
            (unsigned) g->w, (unsigned) g->h,
            (unsigned) (g->rec && g->mv != NULL), (unsigned) sparse };
        memcpy([g->bufD contents], &dims, sizeof dims);
    }
    id<MTLCommandBuffer> cb = [g->queue commandBuffer];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (!cb || !enc) return -1;
    MTLSize tg = MTLSizeMake(16, 16, 1);
    MTLSize grid = MTLSizeMake(((unsigned) g->w + 15) / 16 * 16, ((unsigned) g->h + 15) / 16 * 16, 1);
    [enc setComputePipelineState:GSIM_CACHE_PSO];
    [enc setBuffer:(g->bufMv ?: g->bufD) offset:0 atIndex:7];
    if (g->evOk) {
        [enc setBuffer:g->bufEvCnt offset:0 atIndex:8];
        [enc setBuffer:g->bufEvList offset:0 atIndex:9];
    } else {
        [enc setBuffer:g->bufD offset:0 atIndex:8];
        [enc setBuffer:g->bufD offset:0 atIndex:9];
    }
    double t0 = now_ms();
    /* Three wake buffers, no alias: pass p reads WkCur = S_p (WB[p%3]) and
     * WkPrev = S_{p-1} (WB[(p+2)%3]) and writes WkN = S_{p+1} (WB[(p+1)%3]).
     * The old two-buffer rotation bound WkPrev and WkN to the SAME buffer —
     * a packed-word alias the review retired (review 2 §2). */
    id<MTLBuffer> wbuf[3] = { g->bufW0, g->bufW1, g->bufW2 };
    for (int p = 0; p < passes; p++) {
        id<MTLBuffer> rd = (p % 2 == 0) ? g->bufA : g->bufB;
        id<MTLBuffer> wr = (p % 2 == 0) ? g->bufB : g->bufA;
        [enc setBuffer:rd offset:0 atIndex:0];
        [enc setBuffer:wbuf[p % 3] offset:0 atIndex:1];
        [enc setBuffer:wbuf[(p + 2) % 3] offset:0 atIndex:2];   /* WkPrev = S_{p-1} */
        [enc setBuffer:wbuf[(p + 1) % 3] offset:0 atIndex:3];   /* WkN = S_{p+1} */
        [enc setBuffer:wr offset:0 atIndex:4];
        [enc setBuffer:g->bufD offset:0 atIndex:5];
        [enc setBytes:&p length:sizeof(p) atIndex:6];
        [enc dispatchThreads:grid threadsPerThreadgroup:tg];
    }
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    g->last_ms = now_ms() - t0;
    if (cb.status != MTLCommandBufferStatusCompleted) return -1;
    memcpy(g->result, (passes % 2 == 0) ? [g->bufA contents] : [g->bufB contents], sizeof(float) * n);
    const uint *fw = [wbuf[passes % 3] contents];  /* S_passes: the last pass wrote it */
    for (size_t k = 0; k < n; k++) g->wk[k] = (unsigned char) ((fw[k >> 5] >> (k & 31u)) & 1u);
    return 0;
}

const float *gsim_gpu_result(const GsimGpu *g) { return g ? g->result : NULL; }
const unsigned char *gsim_gpu_wake(const GsimGpu *g) { return g ? g->wk : NULL; }
const unsigned char *gsim_gpu_mv(const GsimGpu *g) { return g ? g->mv : NULL; }
const uint32_t *gsim_gpu_ev_counts(const GsimGpu *g) { return (g && g->evOk) ? g->evCnt : NULL; }
const uint64_t *gsim_gpu_ev_list(const GsimGpu *g) { return (g && g->evOk) ? g->evList : NULL; }
int gsim_ev_cap(void) { return 65536; }  /* the per-pass sparse-list capacity */
int gsim_gpu_w(const GsimGpu *g) { return g ? g->w : 0; }
int gsim_gpu_h(const GsimGpu *g) { return g ? g->h : 0; }
double gsim_gpu_last_ms(const GsimGpu *g) { return g ? g->last_ms : 0; }
int gsim_kernel_version(void) { return GSIM_KERNEL_VERSION; }

void gsim_gpu_destroy(GsimGpu *g) {
    if (!g) return;
    free(g->result), free(g->wk);
    g->result = NULL, g->wk = NULL;
    /* Drop the buffer refs explicitly: g is calloc'd, so free() alone would
     * leak the ARC-strong members. g->mv points into bufMv's shared storage. */
    g->bufA = nil, g->bufB = nil, g->bufW0 = nil, g->bufW1 = nil, g->bufW2 = nil, g->bufD = nil;
    g->bufMv = nil;
    g->mv = NULL;
    g->bufEvCnt = nil, g->bufEvList = nil;
    g->evCnt = NULL, g->evList = NULL;
    g->queue = nil;
    free(g);
}

/* Artifact helpers over the engine's own colouring, so the held result reads
 * exactly like the CLI's dump PPMs. */
void gsim_cell_rgb(float d, unsigned char *r, unsigned char *gg, unsigned char *b) {
    cell_rgb(d, r, gg, b);
}
int gsim_write_ppm(const char *path, const float *g, int w, int h) {
    return write_ppm(path, g, w, h);
}

#ifndef GSIM_LIB
/* checkdump FILE — the live scene dump (runtime NOITAFORGE_SIM_DUMP):
 * 1. the sparse lists vs the dense rec log, pass by pass (the live-scene
 *    version of sparse_dense_check);
 * 2. the KERNEL's own pass machinery (propose_pass + apply_pass — the CPU
 *    reference the harness proves bit-exact vs the GPU kernel) against a
 *    sequential raster-order replay of the rec log, EVERY pass. The CLI
 *    scenes only ever proved the FINAL tables equal; this is the per-pass
 *    proof on the live field (equal-density identities included). */
static int do_checkdump(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) { fprintf(stderr, "checkdump: cannot open %s\n", path); return 1; }
    int hdr[4];
    if (fread(hdr, sizeof hdr, 1, f) != 1) {
        fprintf(stderr, "checkdump: short header\n"); return 1;
    }
    int W = hdr[0], H = hdr[1], passes = hdr[2], sparse = hdr[3];
    size_t n = (size_t) W * H;
    int ni = (int) n;
    float *field = malloc(n * sizeof(float));
    unsigned char *mv = malloc((size_t) passes * n);
    uint32_t *evCnt = malloc((size_t) passes * sizeof(uint32_t));
    uint64_t *evList = malloc((size_t) passes * 65536 * sizeof(uint64_t));
    if (!field || !mv || !evCnt || !evList) {
        fprintf(stderr, "checkdump: alloc failed\n"); return 1;
    }
    if (fread(field, sizeof(float), n, f) != n ||
        fread(mv, 1, (size_t) passes * n, f) != (size_t) passes * n ||
        fread(evCnt, sizeof(uint32_t), (size_t) passes, f) != (size_t) passes ||
        fread(evList, sizeof(uint64_t), (size_t) passes * 65536, f) !=
            (size_t) passes * 65536) {
        fprintf(stderr, "checkdump: short file\n"); return 1;
    }
    fclose(f);
    printf("checkdump: %dx%d passes=%d\n", W, H, passes);
    /* GSIM_PROBE_CELL: trace one cell through the log — its rec values and
     * the sparse entries naming it, pass by pass. */
    {
        const char *pe = getenv("GSIM_PROBE_CELL");
        if (pe) {
            int pc = atoi(pe);
            printf("  probe cell %d:\n", pc);
            for (int p = 0; p < passes; p++) {
                const unsigned char *rec = mv + (size_t) p * n;
                uint32_t cnt = sparse ? evCnt[p] : 0;
                const uint64_t *el = sparse ? evList + (size_t) p * 65536 : NULL;
                int hit = 0;
                for (uint32_t k = 0; k < cnt; k++)
                    if ((int)(el[k] & 0xFFFFFFFFFFull) == pc) {
                        hit = 1;
                        printf("    pass %d entry: %016llx i=%d m=%d\n", p,
                               (unsigned long long) el[k],
                               (int)(el[k] & 0xFFFFFFFFFFull), (int)(el[k] >> 40));
                    }
                if (rec[pc] || hit)
                    printf("    pass %d: rec=%d sparse=%d field=%.2f\n",
                           p, (int) rec[pc], hit,
                           p == 0 ? field[pc] : -9.0f);
            }
        }
    }
    int sparseBad = -1;
    if (sparse) {
        long long ed = -1, es = 0;
        sparseBad = sparse_dense_check(field, mv, evCnt, evList, passes, W, H, &ed, &es);
        printf("  sparse==dense: %s (dense %lld events, sparse %lld)\n",
               sparseBad == -1 ? "EXACT" : (sparseBad == -2 ? "alloc" : "DIFF"), ed, es);
    }
    /* The negative controls (review 2 §2): ALL must fail. The density tables
     * alone passed a corrupted equal-density replay (a duplicated disjoint
     * fire/fire pair) and a zeroed pass-0 count printed DIFF yet returned 0 —
     * the tags + the record check + the rc close both holes. Review 3 §2: a
     * SKIPPED or ALLOCATION-FAILED control must not escape bit 4 either.
     * Review 4 §2: the old equal-density control replaced a fire->air entry
     * with entry 0 — losing the unequal exchange changed the density, so a
     * density-only checker could pass the suite. The new control omits ONE
     * density-neutral exchange and duplicates ANOTHER (disjoint): the
     * density grid is unchanged, only the tag permutation differs. */
    int ctrlZeroed = -1, ctrlDup = -3, ctrlEq = -3;
    if (sparse) {
        uint32_t savedCnt = evCnt[0];
        evCnt[0] = 0;
        long long a = 0, b = 0;
        ctrlZeroed = sparse_dense_check(field, mv, evCnt, evList, passes, W, H, &a, &b);
        evCnt[0] = savedCnt;
        if (savedCnt >= 2 && evList[1] != evList[0]) {
            uint64_t saved = evList[0];
            evList[0] = evList[1];  /* pass 0: the first entry becomes a duplicate of the second's */
            ctrlDup = sparse_dense_check(field, mv, evCnt, evList, passes, W, H, &a, &b);
            evList[0] = saved;
        }
        /* the equal-density case (review 4 §2): BOTH exchanges must be
         * density-neutral (mover and displaced share a density — fire/fire
         * on this dump) and DISJOINT (no shared slot): entry `a`'s exchange
         * is omitted, entry `b`'s is duplicated. The density grid is then
         * unchanged — a density-only checker can't see the corruption — and
         * only the tag permutation differs, so the tags must catch it. The
         * old control replaced entry 0 (fire->air): losing the unequal
         * exchange changed the density. The first valid pair on this dump is
         * (44, 51) — Astra's case (2738940->2738939 omitted, the duplicate
         * of 2693886->2693887; rc=2, DIFF 4880/4880). */
        for (uint32_t ka = 0; ctrlEq == -3 && ka < savedCnt; ka++) {
            int ia = gsim_ev_validate(evList[ka], W, H);
            if (ia < 0) continue;
            int ma = (int) (evList[ka] >> 40);
            int ja = (ma == 1) ? ia + W : (ma == 2) ? ia - 1 : (ma == 3) ? ia + 1 : ia - W;
            if (field[ia] != field[ja] || field[ia] == 0) continue;  /* density-neutral */
            for (uint32_t kb = ka + 1; kb < savedCnt; kb++) {
                int ib = gsim_ev_validate(evList[kb], W, H);
                if (ib < 0) continue;
                int mb = (int) (evList[kb] >> 40);
                int jb = (mb == 1) ? ib + W : (mb == 2) ? ib - 1 : (mb == 3) ? ib + 1 : ib - W;
                if (field[ib] != field[jb] || field[ib] == 0) continue;
                if (ia == ib || ia == jb || ja == ib || ja == jb) continue;  /* disjoint */
                uint64_t saved = evList[ka];
                evList[ka] = evList[kb];
                ctrlEq = sparse_dense_check(field, mv, evCnt, evList, passes, W, H, &a, &b);
                evList[ka] = saved;
                printf("  equal-density pair (%u, %u): %d->%d omitted, the duplicate of %d->%d\n",
                       ka, kb, ia, ja, ib, jb);
                break;
            }
        }
        printf("  controls: zeroed pass-0 count -> %s | duplicated entry -> %s | "
               "equal-density entry -> %s\n",
               ctrlZeroed == -1 ? "PASSED (blind!)" : (ctrlZeroed == -2 ? "alloc" : "failed as required"),
               ctrlDup == -3 ? "not run (pass 0 has <2 distinct entries)"
               : ctrlDup == -1 ? "PASSED (blind!)" : ctrlDup == -2 ? "alloc" : "failed as required",
               ctrlEq == -3 ? "not run (no equal-density move in pass 0)"
               : ctrlEq == -1 ? "PASSED (blind!)" : ctrlEq == -2 ? "alloc" : "failed as required");
    }
    float *k0 = malloc(n * sizeof(float)), *k1 = malloc(n * sizeof(float));
    float *replay = malloc(n * sizeof(float));
    unsigned char *M = malloc(n), *W0 = malloc(n), *W1 = malloc(n);
    unsigned char *cmv = calloc((size_t) passes * n, 1);  /* the CPU log: skipped cells keep their zeroed record */
    if (!k0 || !k1 || !replay || !M || !W0 || !W1 || !cmv) {
        fprintf(stderr, "checkdump: alloc failed\n"); return 1;
    }
    memcpy(k0, field, n * sizeof(float));
    memcpy(replay, field, n * sizeof(float));
    memset(W0, 1, n);                                   /* everything awake */
    memset(W1, 0, n);                                   /* W_{-1}: no skip */
    float *ks = k0, *kd = k1;
    unsigned char *wk = W0, *wkN = W1;
    int logBad = -1, kernelBad = -1;
    for (int p = 0; p < passes; p++) {
        propose_pass(ks, wk, M, W, H, (unsigned) p);
        apply_pass(ks, M, wk, wkN, W, H, kd, wkN, cmv + (size_t) p * n);
        /* the CPU kernel's own rec vs the GPU log: the log drives both the
         * replay and the writeback walk — a divergence here means the GPU
         * kernel recorded moves the CPU reference would not. */
        if (logBad < 0 && memcmp(cmv + (size_t) p * n, mv + (size_t) p * n, n) != 0) {
            logBad = p;
            for (int i = 0; i < ni; i++)
                if ((cmv + (size_t) p * n)[i] != (mv + (size_t) p * n)[i]) {
                    printf("  rec log pass %d: cell %d (x=%d y=%d) cpu=%d gpu=%d\n",
                           p, i, i % W, i / W, (cmv + (size_t) p * n)[i],
                           (mv + (size_t) p * n)[i]);
                    break;
                }
        }
        /* one pass of the sequential raster-order replay of the rec log */
        const unsigned char *rec = mv + (size_t) p * n;
        for (int i = 0; i < ni; i++) {
            int m = rec[i];
            if (!m) continue;
            int j = (m == MOVE_DOWN) ? i + W : (m == MOVE_LEFT) ? i - 1 :
                    (m == MOVE_RIGHT) ? i + 1 : i - W;
            if (j < 0 || j >= ni) continue;
            if (rec[j] == mv_opposite(m) && j < i) continue;  /* mutual: at j */
            float t = replay[i]; replay[i] = replay[j]; replay[j] = t;
        }
        for (int i = 0; i < ni; i++) {
            if (kd[i] != replay[i]) {
                int x = i % W, y = i / W;
                printf("  pass %d DIVERGES at %d (x=%d y=%d): kernel %.6f "
                       "replay %.6f\n", p, i, x, y, kd[i], replay[i]);
                const char *names[3] = { "kernel", "replay", "rec   " };
                const float *tab[2] = { kd, replay };
                for (int q = 0; q < 2; q++) {
                    printf("  %s 3x3:", names[q]);
                    for (int dy = -1; dy <= 1; dy++)
                        for (int dx = -1; dx <= 1; dx++) {
                            int xx = x + dx, yy = y + dy;
                            float v = (xx >= 0 && xx < W && yy >= 0 && yy < H)
                                          ? tab[q][yy * W + xx] : -1.0f;
                            printf(" %.2f", v);
                        }
                    printf("\n");
                }
                printf("  rec   3x3:");
                for (int dy = -1; dy <= 1; dy++)
                    for (int dx = -1; dx <= 1; dx++) {
                        int xx = x + dx, yy = y + dy;
                        printf(" %d", (xx >= 0 && xx < W && yy >= 0 && yy < H)
                                          ? (int) rec[yy * W + xx] : -1);
                    }
                printf("\n");
                kernelBad = p;
                break;
            }
        }
        if (kernelBad >= 0) break;
        float *ts = ks; ks = kd; kd = ts;
        unsigned char *tw = wk; wk = wkN; wkN = tw;
    }
    printf("  rec log cpu==gpu: %s\n",
           logBad < 0 ? "EXACT at ALL passes" : "DIFF (first above)");
    printf("  per-pass kernel == sequential replay: %s\n",
           kernelBad < 0 ? "EXACT at ALL passes" : "DIFF (first above)");
    /* rc: 0 only when EVERY gate held — the rec log, the per-pass replay, the
     * sparse==dense check AND both negative controls (review 2 §2: a DIFF
     * that returned 0 proved nothing). */
    int rc = 0;
    if (kernelBad >= 0 || logBad >= 0) rc |= 1;
    if (sparse && sparseBad != -1) rc |= 2;
    /* bit 4: a control holds ONLY by running and failing — skipped (-3),
     * alloc-failed (-2) or blind (-1) all escape it (review 3 §2) */
    if (sparse) {
        int zHeld = ctrlZeroed != -1 && ctrlZeroed != -2 && ctrlZeroed != -3;
        int dHeld = ctrlDup != -1 && ctrlDup != -2 && ctrlDup != -3;
        int eHeld = ctrlEq != -1 && ctrlEq != -2 && ctrlEq != -3;
        if (!zHeld || !dHeld || !eHeld) rc |= 4;
    }
    return rc;
}

/* ---- the interface probe (review 2 item 4, review 3 §4) ----
 * A crafted horizontal lava/water interface with supporting solids: a water
 * pool beside a lava pool on a stone floor. The pair classes the census
 * could not find in the live world (no lava row) live here:
 *   - lava|water: the vertical boundary between the pools — the interface
 *     itself (vertical exchange: lava sinks through water, water rises);
 *   - water|water: the pool interior — equal density, never a candidate;
 *   - water|air + lava|air: the pools' edges — the fall/drift controls.
 *
 * Counted per pass, on the CPU reference (the gates' semantics, not the
 * GPU's ordering):
 *   - opportunities: horizontal pair classes present with AT LEAST ONE
 *     AWAKE cell — a sleeping pair proposes nothing; counting it inflates
 *     the denominator (review 3 §4: the old 57,600 adjacencies included
 *     them). The all-pairs adjacency counts print too, for reference.
 *   - attempts/early-outs/rolls: move_of_s's gates — fall/drift attempts,
 *     roll acceptances, the air/stone no-roll cells (NOT Steam eligibility
 *     early-outs — review 4 §F), and the DIRECTED drift targets (mover x
 *     side): of the successful rolls only the lava->water class
 *     distinguishes gas-only from strictly-lighter drift (review 3: 7, not
 *     805, on the 128^2 fixture).
 *   - candidates (review 4 §F): every in-range side of an awake mover that
 *     reached the drift branch, BEFORE the random choice — Astra's
 *     independent tally's candidate column (W->air 1659 / L->air 121 /
 *     L->W 48). The MIXED-AXIS rates are DROPPED (both-axis numerators
 *     over horizontal-only denominators); the raw matrices + the
 *     candidate/roll/executed stratification stand. Falls stay separate.
 *   - swaps: accepted moves by DIRECTED pair (mover x displaced), split by
 *     axis; plus mover-identity x direction (the reproduction table's
 *     shape).
 *   - settling: the swap curve to a SUSTAINED zero tail.
 * The probe identifies the SCALAR SUBSET — the gates, the stratification,
 * the settling — NOT the interface rule: a sensitivity replay admitting
 * water to lava's side test still settles at the same pass (review 3), so
 * settling time alone can't identify the rule. The live guest experiment
 * (steam-grid-re.md: attempts, early-outs, rolls, flags, actual identity
 * swaps per eligible directed opportunity, matched ticks, interface flux)
 * stays open as the promotion prerequisite.
 * The GPU runs the same scene for the matched per-pass DIRECTION BYTES,
 * the final wake and the final grid. */
static int do_probe(int W, int H, int passes) {
    if (W <= 0 || H <= 0 || passes < 1 || (size_t) W * H > (size_t) 1 << 24) {
        fprintf(stderr, "probe: bad dims or passes\n");
        return 1;
    }
    size_t n = (size_t) W * H;
    float *g = calloc(n, sizeof(float));
    unsigned char *mvC = calloc((size_t) passes * n, 1);
    unsigned char *mvG = calloc((size_t) passes * n, 1);
    unsigned char *wkC = malloc(n), *wkG = malloc(n);
    float *aC = malloc(n * sizeof(float)), *aG = malloc(n * sizeof(float));
    float *bG = malloc(n * sizeof(float));
    if (!g || !mvC || !mvG || !wkC || !wkG || !aC || !aG || !bG) {
        fprintf(stderr, "probe: alloc failed\n");
        return 1;
    }
    int floorH = H / 8;
    rect(g, W, H, 0, H - floorH, W, H, STONE);               /* floor   */
    rect(g, W, H, W / 4, H / 2, W / 2, H - floorH, WATER);   /* water   */
    rect(g, W, H, W / 2, H / 2, 3 * W / 4, H - floorH, LAVA); /* lava   */
    printf("probe: %dx%d passes=%d — crafted interface: water pool | lava pool on a stone floor\n",
           W, H, passes);
    printf("  opp = horizontal pair classes with >=1 AWAKE cell (lw/ww/wa/la); all-adjacencies too\n");
    printf("  drift = successful 1-in-N rolls by DIRECTED target; L->W alone distinguishes\n");
    printf("  gas-only from strictly-lighter drift. swaps = directed pairs, by axis.\n");
    printf("  candidates = in-range sides of awake movers that reached drift, pre-roll\n");
    printf("  (review 4 §F: the mixed-axis rates are dropped; candidate/roll/executed stands).\n");

    /* The CPU reference: the same propose/apply loop as run_cpu, counting.
     * The scratch is DEDICATED (review 3 §4: the old code aliased aC through
     * dst — odd counts freed it, even counts copied the penultimate grid
     * over the final). The final state is always in `src` after the loop;
     * the final wake is always in `wk`. */
    unsigned char *M = malloc(n), *W0 = malloc(n), *W1 = malloc(n);
    memset(W0, 1, n);
    memset(W1, 0, n);
    long long *swPerPass = calloc((size_t) passes, sizeof(long long));
    struct move_stats st;
    /* opportunities: awake pair classes (the rates' denominators) + the
     * all-pairs adjacencies (the old denominator, for reference) */
    long long oppLW = 0, oppWW = 0, oppWA = 0, oppLA = 0;
    long long adjLW = 0, adjWW = 0, adjWA = 0, adjLA = 0;
    /* directed drift matrix (mover x side, successful rolls): cumulative */
    long long driftPair[16];
    memset(driftPair, 0, sizeof driftPair);
    /* drift CANDIDATES (in-range sides, pre-roll): cumulative (review 4 §F) */
    long long driftCand[16];
    memset(driftCand, 0, sizeof driftCand);
    /* directed swaps: mover x displaced, vertical/horizontal */
    long long swV[16], swH[16];
    memset(swV, 0, sizeof swV);
    memset(swH, 0, sizeof swH);
    /* swap attribution to the opportunity classes (per pass + cumulative) */
    long long cSwLW = 0, cSwWW = 0, cSwWA = 0, cSwLA = 0;
    /* mover identity x direction (review 3's reproduction shape) */
    long long swMD[3][5];  /* [lava|water|fire][down|left|right|up] */
    memset(swMD, 0, sizeof swMD);
    long long totSwaps = 0;
    long long totEarly = 0;
    long long cFallAtt = 0, cFallOK = 0, cFallRej = 0;
    long long cDriftAtt = 0, cDriftOK = 0, cDriftRej = 0, cDriftGas = 0, cDriftGeo = 0;
    if (!swPerPass) { fprintf(stderr, "probe: alloc failed\n"); return 1; }
    int sampleStep = passes <= 12 ? 1 : passes / 12;
    int rc = 0;
    float *cpu = malloc(n * sizeof(float));
    float *scratch = malloc(n * sizeof(float));
    memcpy(cpu, g, n * sizeof(float));
    {
        float *src = cpu, *dst = scratch;
        unsigned char *wk = W0, *wkN = W1;
        if (!dst) { fprintf(stderr, "probe: alloc failed\n"); rc = 1; }
        for (int p = 0; p < passes && !rc; p++) {
            /* opportunities: the pair classes on this pass's pre-state, with
             * and without the awake requirement */
            long long pLW = 0, pWW = 0, pWA = 0, pLA = 0;
            long long aLW = 0, aWW = 0, aWA = 0, aLA = 0;
            for (int y = 0; y < H; y++)
                for (int x = 0; x + 1 < W; x++) {
                    size_t i = (size_t) y * W + x;
                    float a = src[i], b = src[i + 1];
                    int lw = (a == LAVA && b == WATER) || (a == WATER && b == LAVA);
                    int ww = !lw && a == WATER && b == WATER;
                    int wa = !lw && !ww && ((a == WATER && b == AIR) || (a == AIR && b == WATER));
                    int la = !lw && !ww && !wa &&
                             ((a == LAVA && b == AIR) || (a == AIR && b == LAVA));
                    if (lw) aLW++; else if (ww) aWW++; else if (wa) aWA++; else if (la) aLA++;
                    if (wk[i] || wk[i + 1]) {
                        if (lw) pLW++; else if (ww) pWW++; else if (wa) pWA++; else if (la) pLA++;
                    }
                }
            oppLW += pLW; oppWW += pWW; oppWA += pWA; oppLA += pLA;
            adjLW += aLW; adjWW += aWW; adjWA += aWA; adjLA += aLA;
            memset(M, 0, n);
            memset(&st, 0, sizeof st);
            for (int y = 0; y < H; y++)
                for (int x = 0; x < W; x++) {
                    int i = y * W + x;
                    if (wk[i]) M[i] = (unsigned char) move_of_s(src, x, y, W, H, (unsigned) p, &st);
                }
            totEarly += st.earlyOut;
            for (int k = 0; k < 16; k++) driftPair[k] += st.driftPair[k];
            for (int k = 0; k < 16; k++) driftCand[k] += st.driftCand[k];
            cFallAtt += st.fallAtt; cFallOK += st.fallOK; cFallRej += st.fallRej;
            cDriftAtt += st.driftAtt; cDriftOK += st.driftOK; cDriftRej += st.driftRej;
            cDriftGas += st.driftGas; cDriftGeo += st.driftGeo;
            apply_pass(src, M, wk, wkN, W, H, dst, wkN, mvC + (size_t) p * n);
            /* the accepted moves: the DIRECTED pairs (mover x displaced),
             * vertical or horizontal, attributed to the opportunity classes */
            long long swaps = 0, pSwLW = 0, pSwWW = 0, pSwWA = 0, pSwLA = 0;
            for (size_t i = 0; i < n; i++) {
                int m = mvC[(size_t) p * n + i];
                if (!m) continue;
                swaps++;
                size_t si = (m == MOVE_DOWN) ? i + W : (m == MOVE_LEFT) ? i - 1 :
                            (m == MOVE_RIGHT) ? i + 1 : i - W;
                float dm = src[i], dp = src[si];   /* the mover; the displaced */
                int mc = (dm == LAVA) ? MC_LAVA : (dm == WATER) ? MC_WATER
                       : (dm == FIRE) ? MC_FIRE : MC_OTHER;
                int sc = (dp == AIR) ? SC_AIR : (dp == WATER) ? SC_WATER
                       : (dp == LAVA) ? SC_LAVA : SC_FIRE;
                int vert = (m == MOVE_DOWN || m == MOVE_UP);
                (vert ? swV : swH)[mc * 4 + sc]++;
                if (mc == MC_LAVA)      swMD[0][m == MOVE_DOWN ? 0 : m == MOVE_LEFT ? 1 :
                                                 m == MOVE_RIGHT ? 2 : 3]++;
                else if (mc == MC_WATER) swMD[1][m == MOVE_DOWN ? 0 : m == MOVE_LEFT ? 1 :
                                                 m == MOVE_RIGHT ? 2 : 3]++;
                else if (mc == MC_FIRE)  swMD[2][m == MOVE_DOWN ? 0 : m == MOVE_LEFT ? 1 :
                                                 m == MOVE_RIGHT ? 2 : 3]++;
                if ((mc == MC_LAVA && sc == SC_WATER) || (mc == MC_WATER && sc == SC_LAVA)) {
                    pSwLW++; cSwLW++;
                } else if (mc == MC_WATER && sc == SC_WATER) { pSwWW++; cSwWW++; }
                else if (mc == MC_WATER && sc == SC_AIR)      { pSwWA++; cSwWA++; }
                else if (mc == MC_LAVA && sc == SC_AIR)       { pSwLA++; cSwLA++; }
            }
            totSwaps += swaps;
            swPerPass[p] = swaps;
            if (p < 12 || (p % sampleStep) == 0 || p == passes - 1)
                printf("  p=%-5d opp awake lw/ww/wa/la=%lld/%lld/%lld/%lld noroll=%lld | "
                       "fall a/o/r=%lld/%lld/%lld | drift a/o/r=%lld/%lld/%lld geo=%lld "
                       "disc(L->W)=%lld | swaps=%lld ->lw/ww/wa/la=%lld/%lld/%lld/%lld\n",
                       p, pLW, pWW, pWA, pLA, st.earlyOut,
                       st.fallAtt, st.fallOK, st.fallRej,
                       st.driftAtt, st.driftOK, st.driftRej, st.driftGeo,
                       st.driftPair[MC_LAVA * 4 + SC_WATER],
                       swaps, pSwLW, pSwWW, pSwWA, pSwLA);
            float *ts = src; src = dst; dst = ts;
            unsigned char *tw = wk; wk = wkN; wkN = tw;
        }
        /* the final state is ALWAYS in src (each pass writes dst, then
         * swaps); the final wake is ALWAYS in wk (review 3 §4) */
        memcpy(aC, src, n * sizeof(float));
        memcpy(wkC, wk, n);
    }
    free(scratch);
    free(cpu);
    free(M); free(W0); free(W1);

    /* The GPU on the same scene: the matched per-pass DIRECTION BYTES (not
     * just occupancy — review 3 §4), the final wake and the final grid. */
    {
        id <MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { fprintf(stderr, "probe: no Metal device\n"); rc = 1; }
        else {
            memcpy(aG, g, n * sizeof(float));
            memcpy(bG, aG, n * sizeof(float));
            double tg = run_gpu(dev, aG, bG, wkG, mvG, NULL, NULL, W, H, passes);
            if (tg < 0) { fprintf(stderr, "probe: GPU run failed\n"); rc = 1; }
            else {
                int mism = 0;
                for (int p = 0; p < passes && !mism; p++)
                    for (size_t i = 0; i < n; i++)
                        if (mvC[(size_t) p * n + i] != mvG[(size_t) p * n + i]) {
                            mism = 1;
                            fprintf(stderr, "probe: direction byte differs at pass %d cell %zu "
                                            "(cpu=%d gpu=%d)\n",
                                    p, i, mvC[(size_t) p * n + i], mvG[(size_t) p * n + i]);
                            break;
                        }
                int gridBad = memcmp(aC, aG, n * sizeof(float)) != 0;
                int wakeBad = memcmp(wkC, wkG, n) != 0;
                printf("  gpu matched ticks: per-pass direction bytes %s; final wake %s; "
                       "final grid %s (%.2fms)\n",
                       mism ? "DIFF" : "EXACT", wakeBad ? "DIFF" : "EXACT",
                       gridBad ? "DIFF" : "EXACT", tg);
                if (mism || gridBad || wakeBad) rc = 1;
            }
        }
    }

    /* Settled = a SUSTAINED zero tail: scan back from the last pass while
     * swaps stay 0 (a transient zero between waves is not settling). */
    int settledAt = -1;
    {
        int tail = 0;
        while (tail < passes && swPerPass[passes - 1 - tail] == 0) tail++;
        if (tail > 0) settledAt = passes - tail;
    }
    if (settledAt < 0)
        printf("  settled: NOT settled in the window\n");
    else if (settledAt == passes - 1)
        printf("  settled: swaps=0 only at the last pass\n");
    else
        printf("  settled: swaps=0 from pass %d through %d (tail %d passes)\n",
               settledAt, passes - 1, passes - settledAt);
    /* Totals: the directed drift matrix (the discriminating cell stands on
     * its own), the candidate stratification (review 4 §F — the mixed-axis
     * rates are DROPPED), the directed swaps, and the mover x direction
     * table. */
    long long driftIn = 0;
    for (int k = 0; k < 16; k++) driftIn += driftPair[k];
    printf("  drift directed (successful rolls): W->W=%lld L->L=%lld W->L=%lld "
           "L->W=%lld W->air=%lld L->air=%lld | discriminating L->W=%lld; "
           "out-of-range (no pair class)=%lld\n",
           driftPair[MC_WATER * 4 + SC_WATER], driftPair[MC_LAVA * 4 + SC_LAVA],
           driftPair[MC_WATER * 4 + SC_LAVA], driftPair[MC_LAVA * 4 + SC_WATER],
           driftPair[MC_WATER * 4 + SC_AIR], driftPair[MC_LAVA * 4 + SC_AIR],
           driftPair[MC_LAVA * 4 + SC_WATER], cDriftOK - driftIn);
    /* Review 4 §F: the CANDIDATE -> ROLL -> EXECUTED stratification (Astra's
     * independent tally): candidates are every in-range side of an awake
     * mover that reached the drift branch, BEFORE the random choice; the
     * roll column is the directed matrix above; the executed column is the
     * horizontal directed swaps below (a horizontal move IS a drift). */
    printf("  drift candidates (in-range sides, pre-roll): W->air=%lld L->air=%lld "
           "L->W=%lld | executed (horizontal swaps): W->air=%lld L->air=%lld "
           "L->W=%lld\n",
           driftCand[MC_WATER * 4 + SC_AIR], driftCand[MC_LAVA * 4 + SC_AIR],
           driftCand[MC_LAVA * 4 + SC_WATER],
           swH[MC_WATER * 4 + SC_AIR], swH[MC_LAVA * 4 + SC_AIR],
           swH[MC_LAVA * 4 + SC_WATER]);
    static const char *mcName[4] = { "lava", "water", "fire", "other" };
    static const char *scName[4] = { "air", "water", "lava", "fire" };
    for (int mc = 0; mc < 4; mc++)
        for (int sc = 0; sc < 4; sc++)
            if (swV[mc * 4 + sc] || swH[mc * 4 + sc])
                printf("  swap directed %s->%s: vertical=%lld horizontal=%lld\n",
                       mcName[mc], scName[sc], swV[mc * 4 + sc], swH[mc * 4 + sc]);
    printf("  swaps by mover x direction: lava down=%lld left=%lld right=%lld up=%lld | "
           "water down=%lld left=%lld right=%lld up=%lld | fire down=%lld left=%lld "
           "right=%lld up=%lld\n",
           swMD[0][0], swMD[0][1], swMD[0][2], swMD[0][3],
           swMD[1][0], swMD[1][1], swMD[1][2], swMD[1][3],
           swMD[2][0], swMD[2][1], swMD[2][2], swMD[2][3]);
    printf("  totals: opp awake lw/ww/wa/la=%lld/%lld/%lld/%lld; all-adjacencies "
           "lw/ww/wa/la=%lld/%lld/%lld/%lld; swaps=%lld (air/stone no-roll cells=%lld)\n",
           oppLW, oppWW, oppWA, oppLA, adjLW, adjWW, adjWA, adjLA, totSwaps, totEarly);
    printf("  gate totals: fall att/ok/rej=%lld/%lld/%lld; drift att/ok/rej=%lld/%lld/%lld "
           "gas/geo=%lld/%lld\n",
           cFallAtt, cFallOK, cFallRej,
           cDriftAtt, cDriftOK, cDriftRej, cDriftGas, cDriftGeo);
    /* Review 4 §F: the MIXED-AXIS rates are DROPPED — "attributed swaps per
     * awake X opportunity-pass" credited BOTH axes in the numerator over a
     * HORIZONTAL-ONLY denominator (0.4401 = (1359 down + 115 side)/3349;
     * lava 0.2589 = (40+11)/197). The raw matrices stand: the directed
     * drift matrix, the candidate stratification above, the directed swaps
     * by axis, and the mover x direction table. */
    printf("  note: this identifies the SCALAR SUBSET (the gates, the stratification,\n"
           "  the settling) — NOT the interface rule: a sensitivity replay admitting\n"
           "  water to lava's side test still settles at the same pass (review 3), so\n"
           "  settling time alone can't identify the rule. The sim's rolls are\n"
           "  hash3-position-seeded; the guest's own roll (0070b200: %%101 < 75\n"
           "  rejects) is NOT reproduced. The live guest experiment (steam-grid-re's\n"
           "  directed opportunities) stays the promotion prerequisite.\n");
    free(g); free(mvC); free(mvG); free(wkC); free(wkG);
    free(aC); free(aG); free(bG); free(swPerPass);
    return rc;
}

int main(int argc, char **argv) {
    if (argc >= 3 && !strcmp(argv[1], "checkdump")) return do_checkdump(argv[2]);
    if (argc >= 2 && !strcmp(argv[1], "probe")) {
        int W = argc >= 3 ? atoi(argv[2]) : 128;
        int H = argc >= 4 ? atoi(argv[3]) : 128;
        int passes = argc >= 5 ? atoi(argv[4]) : 1200;
        return do_probe(W, H, passes);
    }
    if (argc >= 2 && !strcmp(argv[1], "grid")) {
        if (argc != 7) {
            fprintf(stderr, "usage: gsim grid W H passes in.f32 out.f32\n");
            return 1;
        }
        return do_grid(atoi(argv[2]), atoi(argv[3]), atoi(argv[4]), argv[5], argv[6]);
    }
    if (argc >= 2 && !strcmp(argv[1], "sweep")) {
        printf("gpu-sim engine: falling-sand liquid CA (fall / 1-in-N gas drift /\n");
        printf("wake-settle, mass-conserving cascade), CPU vs Metal compute\n");
        printf("(position-seeded RNG; one pass = one checkerboard pass; sweep world = the\n");
        printf("stage-2 POC world, kept identical so before/after numbers compare)\n\n");
        int passes = 60;
        int sizes[] = {256, 512, 1024, 2048};
        for (int s = 0; s < 4; s++) one_size(sizes[s], sizes[s], passes, 1);
        printf("\n(cells = W*H; speedup = cpu_ms / gpu_ms; match = CPU vs GPU grid AND wake)\n");
        printf("mass drift = |final raster sum - initial| per pass-set (0 = exactly conserved);\n");
        printf("awake = cells still awake at the end (0 = the liquid came to rest).\n");
        return 0;
    }
    int is_dump = (argc >= 2 && !strcmp(argv[1], "dump"));
    int is_world = (argc >= 2 && !strcmp(argv[1], "world"));
    if ((is_dump && argc >= 6) || (is_world && argc >= 5)) {
        int W = atoi(argv[2]), H = atoi(argv[3]);
        int passes = !strcmp(argv[1], "dump") ? atoi(argv[4]) : 0;
        const char *out = !strcmp(argv[1], "dump") ? argv[5] : argv[4];
        const char *scene = "basin";
        if (!strcmp(argv[1], "dump") && argc > 6) scene = argv[6];
        if (!strcmp(argv[1], "world") && argc > 5) scene = argv[5];
        if (W <= 0 || H <= 0) { fprintf(stderr, "gsim: bad dims\n"); return 1; }
        if (scene_index(scene) < 0) {
            fprintf(stderr, "gsim: scene '%s' (want basin|rain|cascade|columns)\n", scene);
            return 1;
        }
        return do_world(W, H, passes, out, scene);
    }
    int W = (argc > 2) ? atoi(argv[1]) : 512;
    int H = (argc > 3) ? atoi(argv[2]) : 512;
    int passes = (argc > 3) ? atoi(argv[3]) : 60;
    one_size(W, H, passes, 0);
    return 0;
}
#endif /* GSIM_LIB: the runtime build links this file without the CLI main */
