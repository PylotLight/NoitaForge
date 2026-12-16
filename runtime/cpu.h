#pragma once
#include <float.h>
#include <math.h>
#include <stdint.h>
#include <string.h>

typedef union {
    uint8_t b[16];
    int8_t i8[16];
    uint16_t u16[8];
    int16_t i16[8];
    uint32_t u32[4];
    int32_t i32[4];
    uint64_t u64[2];
    float f32[4];
    double f64[2];
} Xmm;

typedef struct CPU {
    uint32_t eax, ecx, edx, ebx, esp, ebp, esi, edi;
    uint32_t fs_base;  // guest address of the TEB
    Xmm xmm[8];
    uint64_t k[8];     // AVX-512 opmask registers k0-k7 (cont34 lifter support; per-CPU guest state)
    double st[8];      // x87 stack, modelled in double precision
    int st_top;
    uint16_t fpu_cw;   // x87 control word (rounding mode used by fist/fistp)
    uint16_t fpu_sw;   // x87 condition bits C0/C2/C3 from fcom*
    uint32_t mxcsr;    // guest MXCSR (reset 0x1f80; lift spike, per-CPU, never host-global)
} CPU;

// The guest window: 4 GiB mapped by rt_init at guest_mem, which defaults to
// MEM_HOST_BASE_DEFAULT. NOITAFORGE_GUEST_BASE (parsed and validated in
// rt_init) may override it for sanitizer test builds only: ThreadSanitizer
// remaps a fixed mmap hint to an address of its own choosing, so a TSan
// build needs the runtime to ask for that address instead. Production never
// sets the variable and the default path is unchanged. Lifted code reaches
// guest memory only through MEM/P/rd*/wr* below, so it follows the variable.
#define MEM_HOST_BASE_DEFAULT 0x200000004000ull
extern uint8_t *guest_mem;
#define MEM (guest_mem)
#define MEM_HOST_BASE ((uintptr_t)guest_mem)

typedef uint32_t __attribute__((aligned(1), may_alias)) u32u;
typedef uint16_t __attribute__((aligned(1), may_alias)) u16u;
typedef uint64_t __attribute__((aligned(1), may_alias)) u64u;
typedef float __attribute__((aligned(1), may_alias)) f32u;
typedef double __attribute__((aligned(1), may_alias)) f64u;

#define SEL_CS 0x23
#define SEL_DS 0x2b
#define SEL_FS 0x53

#define P(a) (MEM + (uint32_t)(a))
static inline uint8_t rd8(uint32_t a) { return *P(a); }
static inline uint16_t rd16(uint32_t a) { return *(u16u *)P(a); }
static inline uint32_t rd32(uint32_t a) { return *(u32u *)P(a); }
static inline uint64_t rd64(uint32_t a) { return *(u64u *)P(a); }
static inline void wr8(uint32_t a, uint8_t v) { *P(a) = v; }
static inline void wr16(uint32_t a, uint16_t v) { *(u16u *)P(a) = v; }
static inline void wr32(uint32_t a, uint32_t v) { *(u32u *)P(a) = v; }
static inline void wr64(uint32_t a, uint64_t v) { *(u64u *)P(a) = v; }
static inline float rdf32(uint32_t a) { return *(f32u *)P(a); }
static inline double rdf64(uint32_t a) { return *(f64u *)P(a); }
static inline void wrf32(uint32_t a, float v) { *(f32u *)P(a) = v; }
static inline void wrf64(uint32_t a, double v) { *(f64u *)P(a) = v; }

/* Cont78/79: x87 80-bit extended (m80/tbyte) <-> double conversions for
 * the lifter's fld/fstp m80 forms (FMOD's long-double->int conversion
 * helper at guest 0x185ed640 spills ST(0) as m80 to [esp] and re-reads
 * exponent/mantissa fields; the guest x87 stack is modelled in double,
 * so these convert at the memory boundary only). Little-endian layout:
 * u64 mantissa (explicit integer bit at bit63) + u16 sign/exponent
 * (bias 16383). PRECISION LIMITS (honest): the guest x87 stack is
 * double-backed (53-bit significand), NOT true 80-bit arithmetic.
 * Loads decode in long double then narrow to double: m80 values
 * outside double range flush to 0/Inf and significands round to 53
 * bits. On x86 hosts long double is true 80-bit so the decode range
 * matches extended exactly; on Darwin arm64 long double is
 * double-sized (verified sizeof=8), so out-of-double-range decodes
 * (incl. all E==0 subnormals, < 2^-16381) flush to signed 0 there —
 * the narrowed double result is identical either way. Stores are
 * exact for every
 * finite double (incl. double subnormals, normal in extended range).
 * Decode: value = mant * 2^(E-16446) for E>=1 (incl. pseudo-normals
 * E>=1 with integer bit 0 — formula decode, matching x87's treatment
 * of unnormal/pseudo-denormal loads as the plain significand value);
 * E==0 subnormals use effective exponent 1: mant * 2^-16445 (cont79
 * fix: cont78 used E-16446 uniformly, halving ALL E==0 encodings).
 * E==0x7fff: Inf when fraction bits are zero, else NaN (payload
 * preserved into the double NaN, quiet bit set). */
static inline long double rdf80_ld(uint32_t a) {
    uint64_t m = rd64(a);
    uint16_t se = rd16(a + 8);
    int sign = (se >> 15) & 1;
    int eraw = se & 0x7fff;
    if (eraw == 0x7fff) {
        if ((m & 0x7fffffffffffffffull) == 0) return sign ? -INFINITY : INFINITY;
        uint64_t frac = ((m >> 11) & 0x000fffffffffffffull) | (1ull << 51);  // quiet, payload preserved
        uint64_t bits = ((uint64_t)sign << 63) | 0x7ff0000000000000ull | frac;
        double v; memcpy(&v, &bits, 8); return (long double)v;
    }
    if (m == 0 && eraw == 0) return sign ? -0.0L : 0.0L;
    long double v = ldexpl((long double)m, eraw == 0 ? -16445 : eraw - 16446);
    return sign ? -v : v;
}
static inline double rdf80(uint32_t a) { return (double)rdf80_ld(a); }
static inline void wrf80(uint32_t a, double v) {
    uint64_t bits; memcpy(&bits, &v, 8);
    uint64_t sign = bits >> 63;
    uint64_t frac = bits & 0x000fffffffffffffull;
    uint64_t mant;
    uint16_t se;
    if (isnan(v)) {
        se = (uint16_t)((sign << 15) | 0x7fff);
        mant = 0x8000000000000000ull | (1ull << 62) | (frac << 11);  // x87 indefinite-QNaN shape
    } else if (isinf(v)) {
        se = (uint16_t)((sign << 15) | 0x7fff);
        mant = 0x8000000000000000ull;
    } else if (v == 0) {
        se = (uint16_t)(sign << 15);
        mant = 0;
    } else {
        int e;
        double f = frexp(fabs(v), &e);  // v = f * 2^e, f in [0.5, 1); significand 2f in [1, 2)
        mant = (uint64_t)ldexp(f, 64);  // exact: <=53 significant bits, trailing 11 bits zero
        se = (uint16_t)((sign << 15) | (uint64_t)(e - 1 + 16383));
    }
    wr64(a, mant);
    wr16(a + 8, se);
}

#define ORDERED_OPS(N, T)                                                                          \
    static inline T rd##N##_acq(uint32_t a) {                                                        \
        if (a & (sizeof(T) - 1)) { T v = rd##N(a); __atomic_thread_fence(__ATOMIC_ACQUIRE); return v; } \
        return __atomic_load_n((T *)P(a), __ATOMIC_ACQUIRE);                                        \
    }                                                                                                \
    static inline void wr##N##_rel(uint32_t a, T v) {                                                \
        if (a & (sizeof(T) - 1)) { __atomic_thread_fence(__ATOMIC_RELEASE); wr##N(a, v); return; }   \
        __atomic_store_n((T *)P(a), v, __ATOMIC_RELEASE);                                           \
    }
ORDERED_OPS(8, uint8_t)
ORDERED_OPS(16, uint16_t)
ORDERED_OPS(32, uint32_t)
ORDERED_OPS(64, uint64_t)

static inline int16_t sat16(int32_t v) { return v > 32767 ? 32767 : v < -32768 ? -32768 : (int16_t)v; }
static inline int8_t sat8(int32_t v) { return v > 127 ? 127 : v < -128 ? -128 : (int8_t)v; }
static inline uint8_t usat8(int16_t v) { return v > 255 ? 255 : v < 0 ? 0 : (uint8_t)v; }

static inline int parity8(uint32_t v) { return !__builtin_parity(v & 0xff); }

static inline uint32_t cvtt_f32_i32(float f) {
    return (f != f || f >= 2147483648.0f || f < -2147483648.0f) ? 0x80000000u : (uint32_t)(int32_t)f;
}
static inline uint32_t cvtt_f64_i32(double f) {
    /* trunc: valid iff trunc(f) in [-2^31, 2^31-1], i.e. f in (-2147483649, 2147483648) */
    return (f != f || f >= 2147483648.0 || f <= -2147483649.0) ? 0x80000000u : (uint32_t)(int32_t)f;
}

/* Lift spike (Pass 63 WP7): MXCSR-aware conversions. *mx is the guest
 * CPU's mxcsr; sticky invalid(bit0)/inexact(bit5) accumulate there.
 * trunc!=0 forces truncation (CVTT*); else RC bits 13-14 of *mx select
 * rounding (00 nearest-even, 01 floor, 10 ceil, 11 trunc). Rounds in
 * double before range check; masked invalid -> 0x80000000 + invalid.
 * DAZ (bit6): subnormal inputs treated as zero. Never touches host
 * FP rounding state. */
static inline double mx_round_d(double d, uint32_t mx, int trunc_mode) {
    if (trunc_mode) return trunc(d);
    switch ((mx >> 13) & 3) {
    case 1: return floor(d);
    case 2: return ceil(d);
    case 3: return trunc(d);
    default: {
        double fl = floor(d), frac = d - fl;
        if (frac > 0.5) return fl + 1;
        if (frac < 0.5) return fl;
        return fmod(fl, 2.0) == 0.0 ? fl : fl + 1;  // ties to even
    }
    }
}
static inline uint32_t cvt_d_i32_mx(double d, uint32_t *mx, int trunc_mode) {
    if (d != d) { *mx |= 1; return 0x80000000u; }
    if ((*mx & 0x40) && d != 0 && fabs(d) < DBL_MIN) d = 0;  // DAZ
    double r = mx_round_d(d, *mx, trunc_mode);
    if (r > 2147483647.0 || r < -2147483648.0) { *mx |= 1; return 0x80000000u; }
    if (r != d) *mx |= 0x20;  // inexact (valid results only)
    return (uint32_t)(int32_t)r;
}
/* Cont36/37 (Terra-S3, felixcloutier/SDM): exact opmask test flags.
 * KTEST: CF=1 iff (src2 & ~src1)==0 (width-masked, subset test);
 *        ZF=1 iff (src1 & src2)==0 — INDEPENDENT of CF (cont37 fix;
 *        cont36's ZF=NOT CF was wrong).
 * KORTEST: CF=1 iff (src1|src2)==all-ones(width), ZF=1 iff (src1|src2)==0.
 * OF/SF/PF are cleared by the lifter emission. */
static inline void ktest_flags(uint64_t src1, uint64_t src2, uint64_t width_mask, uint32_t *cf, uint32_t *zf) {
    *cf = (((src2 & ~src1) & width_mask) == 0);
    *zf = (((src1 & src2) & width_mask) == 0);
}
static inline void kortest_flags(uint64_t src1, uint64_t src2, uint64_t width_mask, uint32_t *cf, uint32_t *zf) {
    uint64_t t = (src1 | src2) & width_mask;
    *cf = (t == width_mask);
    *zf = (t == 0);
}
static inline uint32_t cvt_f32_i32_mx(float f, uint32_t *mx, int trunc_mode) {
    if ((*mx & 0x40) && f != 0 && fabsf(f) < FLT_MIN) f = 0;  // DAZ
    return cvt_d_i32_mx((double)f, mx, trunc_mode);
}
static inline uint32_t cvt_f64_i32_mx(double f, uint32_t *mx, int trunc_mode) { return cvt_d_i32_mx(f, mx, trunc_mode); }
static inline uint32_t cvt_i32_f32_mx(int32_t v, uint32_t *mx) {  // int32 -> float bits, RC-honoring
    double d = (double)v;
    float f = (float)d;  // host RN cast is exact for rc=0 path
    uint32_t rc = (*mx >> 13) & 3;
    if (rc == 1 && (double)f > d) f = nextafterf(f, -INFINITY);
    else if (rc == 2 && (double)f < d) f = nextafterf(f, INFINITY);
    else if (rc == 3 && ((d > 0 && (double)f > d) || (d < 0 && (double)f < d))) f = nextafterf(f, d > 0 ? -INFINITY : INFINITY);
    if ((double)f != d) *mx |= 0x20;
    uint32_t bits;
    memcpy(&bits, &f, 4);
    return bits;
}
/* Lift spike #32 (Terra-2 fence): signed i64 -> double with MXCSR RC.
 * Rounds the exact integer magnitude to 53-bit significand manually
 * (host cast alone is nearest-even only, wrong for directed modes
 * beyond 2^53). Inexact bit5 set when remainder nonzero. */
static inline double cvt_i64_f64_mx(int64_t v, uint32_t *mx) {
    uint64_t m = v < 0 ? 0ull - (uint64_t)v : (uint64_t)v;
    if (m < (1ull << 53)) return (double)v;
    int bits = 64 - __builtin_clzll(m);  // 54..64 here
    int shift = bits - 53;
    uint64_t kept = m >> shift;
    uint64_t rem = m & ((1ull << shift) - 1);
    if (rem) {
        *mx |= 0x20;  // inexact
        uint64_t half = 1ull << (shift - 1);
        int up;
        switch ((*mx >> 13) & 3) {
        case 1: up = v < 0; break;                        // floor: magnitude up for negatives
        case 2: up = v > 0; break;                        // ceil: magnitude up for positives
        case 3: up = 0; break;                            // trunc toward zero
        default: up = rem > half || (rem == half && (kept & 1)); break;  // nearest-even
        }
        if (up) kept++;
    }
    double r = ldexp((double)kept, shift);
    return v < 0 ? -r : r;
}
/* Lift spike #33 (M1, function-scoped): FXSAVE store for the single
 * reached site (Core fn 0x183a2e40 reads only MXCSR(+0x18)/MASK(+0x1C)
 * from a stack-local 512B area). Writes the architectural 32-bit
 * FXSAVE layout (FCW/FSW+TOP/FTW/FOP/FIP/FDP zeroed-metadata noted
 * below, MXCSR, MXCSR_MASK=0x0000ffff (all low-16 bits supported by
 * our helpers incl DAZ/FTZ), ST logical-order m80 from double state,
 * XMM0-7 exact, reserved zero). NOT a general fxsave: FTW/FOP/FIP/FDP
 * are zeroed (tags/opcode/pointers not modeled in double state);
 * fxrstor is deliberately not implemented (census: zero sites). */
static inline void f64_to_m80(double d, uint8_t out[10]) {
    uint64_t bits;
    memcpy(&bits, &d, 8);
    uint32_t sign = (uint32_t)(bits >> 63) << 15;
    int e = (int)((bits >> 52) & 0x7ff) - 1023;
    uint64_t frac = bits & ((1ull << 52) - 1);
    uint64_t mant;
    uint32_t expf;
    if (e == 1024) {  // Inf/NaN
        expf = 0x7fff;
        mant = frac ? (0xc000000000000000ull | (frac << 11)) : 0x8000000000000000ull;
    } else if (d == 0) {
        expf = 0;
        mant = 0;
    } else {
        int bexp;
        double f = frexp(fabs(d), &bexp);  // f in [0.5,1), value = f * 2^bexp
        expf = (uint32_t)(bexp - 1 + 16383);
        mant = (uint64_t)(f * 18446744073709551616.0);  // exact: f has <=53 significand bits
    }
    memcpy(out, &mant, 8);
    uint16_t se = (uint16_t)(expf | sign);
    memcpy(out + 8, &se, 2);
}
static inline void fxsave_store(CPU *c, uint32_t addr) {
    uint8_t *a = P(addr);
    memset(a, 0, 512);
    uint16_t fcw = c->fpu_cw, fsw = (uint16_t)((c->fpu_sw & ~0x3800u) | ((c->st_top & 7) << 11));
    memcpy(a + 0, &fcw, 2);
    memcpy(a + 2, &fsw, 2);
    /* FTW@4, FOP@6, FIP@8, CS@12, FDP@16, DS@20 stay zero (not modeled) */
    memcpy(a + 24, &c->mxcsr, 4);
    uint32_t mask = 0x0000ffffu;
    memcpy(a + 28, &mask, 4);
    for (int i = 0; i < 8; i++) f64_to_m80(c->st[(c->st_top + i) & 7], a + 32 + 10 * i);
    for (int i = 0; i < 8; i++) memcpy(a + 160 + 16 * i, &c->xmm[i], 16);
}
/* Lift spike #35: unsigned conversions (EVEX scalar forms). Returns
 * zero-extended u32/u64 result; masked invalid -> indefinite pattern
 * (cont35 Terra-S3: unsigned indefinite is ALL ONES, unlike signed
 * 0x8000...). UE overflow/underflow-class and PE handling per helpers. */
static inline uint64_t cvt_d_u_mx(double d, uint32_t *mx, int trunc_mode, int bits64) {
    uint64_t indef = bits64 ? 0xffffffffffffffffull : 0xffffffffull;
    if (d != d) { *mx |= 1; return indef; }
    if ((*mx & 0x40) && d != 0 && fabs(d) < DBL_MIN) d = 0;  // DAZ
    double r = mx_round_d(d, *mx, trunc_mode);
    double hi = bits64 ? 18446744073709551616.0 : 4294967296.0;
    if (r < 0 || r >= hi) { *mx |= 1; return indef; }
    if (r != d) *mx |= 0x20;
    return (uint64_t)r;
}
/* Cont35 (Terra-S3): f32 -> unsigned with DAZ applied in f32 precision
 * BEFORE widening (a widened f32 subnormal is far above DBL_MIN, so the
 * double-domain DAZ check in cvt_d_u_mx would miss it). */
static inline uint64_t cvt_f32_u_mx(float f, uint32_t *mx, int trunc_mode, int bits64) {
    if ((*mx & 0x40) && f != 0 && fabsf(f) < FLT_MIN) f = copysignf(0.0f, f);  // DAZ (f32 domain)
    return cvt_d_u_mx((double)f, mx, trunc_mode, bits64);
}
/* Cont34: signed f64/f32 -> i64 with MXCSR (VCVTTPS2QQ/VCVTTPD2QQ).
 * Truncating forms pass trunc_mode=1 (CVTT*); masked invalid (NaN or
 * out of i64 range after rounding) returns the indefinite pattern
 * 0x8000000000000000 + IE (bit0); valid inexact results set PE (bit5).
 * DAZ flushes subnormal inputs to signed zero (sign preserved). */
static inline uint64_t cvt_d_i64_mx(double d, uint32_t *mx, int trunc_mode) {
    if (d != d) { *mx |= 1; return 0x8000000000000000ull; }
    if ((*mx & 0x40) && d != 0 && fabs(d) < DBL_MIN) d = copysign(0.0, d);  // DAZ
    double r = mx_round_d(d, *mx, trunc_mode);
    if (r >= 9223372036854775808.0 || r < -9223372036854775808.0) { *mx |= 1; return 0x8000000000000000ull; }
    if (r != d) *mx |= 0x20;
    return (uint64_t)(int64_t)r;
}
static inline uint64_t cvt_f32_i64_mx(float f, uint32_t *mx, int trunc_mode) {
    if ((*mx & 0x40) && f != 0 && fabsf(f) < FLT_MIN) f = copysignf(0.0f, f);  // DAZ
    return cvt_d_i64_mx((double)f, mx, trunc_mode);
}
static inline uint64_t cvt_f64_i64_mx(double d, uint32_t *mx, int trunc_mode) {
    return cvt_d_i64_mx(d, mx, trunc_mode);
}
/* Lift spike #37: unsigned u64 -> double with MXCSR RC (VCVTUQQ2PD). */
static inline double cvt_u64_f64_mx(uint64_t m, uint32_t *mx) {
    if (m < (1ull << 53)) return (double)m;
    int bits = 64 - __builtin_clzll(m);
    int shift = bits - 53;
    uint64_t kept = m >> shift;
    uint64_t rem = m & ((1ull << shift) - 1);
    if (rem) {
        *mx |= 0x20;
        uint64_t half = 1ull << (shift - 1);
        int up;
        switch ((*mx >> 13) & 3) {
        case 1: up = 0; break;              // floor (positive)
        case 2: up = 1; break;              // ceil (positive)
        case 3: up = 0; break;              // trunc
        default: up = rem > half || (rem == half && (kept & 1)); break;
        }
        if (up) kept++;
    }
    return ldexp((double)kept, shift);
}
static inline uint32_t cvt_f64_f32_mx(double d, uint32_t *mx) {  // narrowing double -> float bits, RC + FTZ
    { uint64_t dbits; memcpy(&dbits, &d, 8);
      if (isnan(d)) {  // A3: QNaN -> quiet float NaN, no PE/IE; SNaN -> IE + quieted. Payload = top mantissa bits.
          if (!(dbits & 0x0008000000000000ull)) *mx |= 1;  // SNaN (quiet bit clear)
          return ((uint32_t)(dbits >> 32) & 0x80000000u) | 0x7fc00000u |
                 (uint32_t)((dbits & 0x0007ffffffffffffull) >> 29);
      } }
    if ((*mx & 0x40) && d != 0 && fabs(d) < DBL_MIN) d = copysign(0.0, d);  // DAZ, sign preserved (A2)
    float f = (float)d;
    uint32_t rc = (*mx >> 13) & 3;
    if (rc == 1 && (double)f > d) f = nextafterf(f, -INFINITY);
    else if (rc == 2 && (double)f < d) f = nextafterf(f, INFINITY);
    else if (rc == 3 && ((d > 0 && (double)f > d) || (d < 0 && (double)f < d))) f = nextafterf(f, d > 0 ? -INFINITY : INFINITY);
    if ((double)f != d) {
        *mx |= 0x20;                     // inexact (PE, bit5)
        if (isinf(f) && !isinf(d)) *mx |= 0x08;  // overflow (OE, bit3) — A1 fix (was UE bit4)
        else if (fabsf(f) < FLT_MIN) *mx |= 0x10;  // underflow (UE, bit4): tiny result (subnormal or zero)
    }
    if ((*mx & 0x8000) && f != 0 && fabsf(f) < FLT_MIN) f = copysignf(0.0f, f);  // FTZ (bit15), sign preserved (A2)
    uint32_t bits;
    memcpy(&bits, &f, 4);
    return bits;
}
static inline float f32_from_bits(uint32_t v) { float f; memcpy(&f, &v, 4); return f; }
static inline uint32_t f32_bits(float f) { uint32_t v; memcpy(&v, &f, 4); return v; }

/* Widening float -> double (A2 DAZ sign + A3 SNaN IE/quieting). QNaN widens
 * payload-preserved with no flags; SNaN sets IE (bit0) and returns the
 * quieted widening. DAZ subnormals flush to signed zero. */
static inline double cvt_f32_f64_mx(float f, uint32_t *mx) {
    if (isnan(f)) {
        uint32_t fb = f32_bits(f);
        if (!(fb & 0x00400000u)) *mx |= 1;  // SNaN
        uint64_t db = ((uint64_t)(fb & 0x80000000u) << 32) | 0x7ff8000000000000ull |
                      ((uint64_t)(fb & 0x003fffffu) << 29);
        double r; memcpy(&r, &db, 8); return r;
    }
    if ((*mx & 0x40) && f != 0 && fabsf(f) < FLT_MIN) return copysign(0.0, (double)f);  // DAZ, sign preserved
    return (double)f;
}

/* A4: MXCSR-aware min/max/sqrt (scalar + packed lanes route here).
 * DAZ flushes subnormal operands to signed zero; an SNaN operand sets IE
 * (bit0); unordered/equal (incl. +-0 equality) returns the SECOND operand
 * (src2, quieted if NaN), matching x86. Sqrt of negative returns the x86
 * indefinite QNaN (sign set) + IE; sqrt applies FTZ to tiny results. */
static inline float mx_daz_f32(float v, uint32_t mx) {
    return ((mx & 0x40) && v != 0 && fabsf(v) < FLT_MIN) ? copysignf(0.0f, v) : v;
}
static inline double mx_daz_f64(double v, uint32_t mx) {
    return ((mx & 0x40) && v != 0 && fabs(v) < DBL_MIN) ? copysign(0.0, v) : v;
}
static inline float mx_quiet_f32(float v) {
    /* Quiet ONLY if NaN: bit22 is a mantissa bit for normal values. */
    return isnan(v) ? f32_from_bits(f32_bits(v) | 0x00400000u) : v;
}
static inline double mx_quiet_f64(double v) {
    if (!isnan(v)) return v;
    uint64_t b; memcpy(&b, &v, 8); b |= 0x0008000000000000ull;
    double r; memcpy(&r, &b, 8); return r;
}
/* Ordered-integer selects (avoid float ternaries: clang pattern-matches
 * those into ARM FMIN/FMAX whose NaN propagation differs from x86). */
static inline uint32_t mx_ord32(uint32_t u) { return u ^ (((uint32_t)((int32_t)u >> 31)) | 0x80000000u); }
static inline uint64_t mx_ord64(uint64_t u) { return u ^ (((uint64_t)((int64_t)u >> 63)) | 0x8000000000000000ull); }
static inline float mx_minss(float a, float b, uint32_t *mx) {
    a = mx_daz_f32(a, *mx); b = mx_daz_f32(b, *mx);
    if ((isnan(a) && !(f32_bits(a) & 0x00400000u)) || (isnan(b) && !(f32_bits(b) & 0x00400000u))) *mx |= 1;
    if (isnan(a) || isnan(b)) return mx_quiet_f32(b);
    if (a == b) return b;  // src2 wins equal incl. +-0
    return f32_from_bits(mx_ord32(f32_bits(a)) < mx_ord32(f32_bits(b)) ? f32_bits(a) : f32_bits(b));
}
static inline float mx_maxss(float a, float b, uint32_t *mx) {
    a = mx_daz_f32(a, *mx); b = mx_daz_f32(b, *mx);
    if ((isnan(a) && !(f32_bits(a) & 0x00400000u)) || (isnan(b) && !(f32_bits(b) & 0x00400000u))) *mx |= 1;
    if (isnan(a) || isnan(b)) return mx_quiet_f32(b);
    if (a == b) return b;
    return f32_from_bits(mx_ord32(f32_bits(a)) > mx_ord32(f32_bits(b)) ? f32_bits(a) : f32_bits(b));
}
static inline double mx_minsd(double a, double b, uint32_t *mx) {
    uint64_t ab, bb; memcpy(&ab, &a, 8); memcpy(&bb, &b, 8);
    a = mx_daz_f64(a, *mx); b = mx_daz_f64(b, *mx);
    if ((isnan(a) && !(ab & 0x0008000000000000ull)) || (isnan(b) && !(bb & 0x0008000000000000ull))) *mx |= 1;
    if (isnan(a) || isnan(b)) return mx_quiet_f64(b);
    if (a == b) return b;
    uint64_t ua, ub; memcpy(&ua, &a, 8); memcpy(&ub, &b, 8);
    double r; uint64_t rb = mx_ord64(ua) < mx_ord64(ub) ? ua : ub; memcpy(&r, &rb, 8); return r;
}
static inline double mx_maxsd(double a, double b, uint32_t *mx) {
    uint64_t ab, bb; memcpy(&ab, &a, 8); memcpy(&bb, &b, 8);
    a = mx_daz_f64(a, *mx); b = mx_daz_f64(b, *mx);
    if ((isnan(a) && !(ab & 0x0008000000000000ull)) || (isnan(b) && !(bb & 0x0008000000000000ull))) *mx |= 1;
    if (isnan(a) || isnan(b)) return mx_quiet_f64(b);
    if (a == b) return b;
    uint64_t ua, ub; memcpy(&ua, &a, 8); memcpy(&ub, &b, 8);
    double r; uint64_t rb = mx_ord64(ua) > mx_ord64(ub) ? ua : ub; memcpy(&r, &rb, 8); return r;
}
static inline float mx_sqrtss(float b, uint32_t *mx) {
    b = mx_daz_f32(b, *mx);
    if (isnan(b)) {
        if (!(f32_bits(b) & 0x00400000u)) *mx |= 1;  // SNaN
        return mx_quiet_f32(b);
    }
    if (b < 0) { *mx |= 1; return f32_from_bits(0xffc00000u); }  // indefinite QNaN (sign set)
    float r = sqrtf(b);
    if (isfinite(b) && isfinite(r) && (double)r * (double)r != (double)b) *mx |= 0x20;  // PE: inexact finite only (sqrt(inf)=inf exact)
    if ((*mx & 0x8000) && r != 0 && fabsf(r) < FLT_MIN) r = copysignf(0.0f, r);  // FTZ, sign preserved
    return r;
}
static inline double mx_sqrtsd(double b, uint32_t *mx) {
    b = mx_daz_f64(b, *mx);
    if (isnan(b)) {
        uint64_t bb; memcpy(&bb, &b, 8);
        if (!(bb & 0x0008000000000000ull)) *mx |= 1;  // SNaN
        return mx_quiet_f64(b);
    }
    if (b < 0) { *mx |= 1; double r; uint64_t bits = 0xfff8000000000000ull; memcpy(&r, &bits, 8); return r; }
    double r = sqrt(b);
    if (isfinite(b) && isfinite(r) && fma(r, r, -b) != 0.0) *mx |= 0x20;  // PE: inexact finite only (fma(inf,inf,-inf)=NaN would false-positive)
    if ((*mx & 0x8000) && r != 0 && fabs(r) < DBL_MIN) r = copysign(0.0, r);  // FTZ, sign preserved
    return r;
}

#define ST(i) c->st[(c->st_top + (i)) & 7]
static inline void st_push(CPU *c, double v) { c->st_top = (c->st_top - 1) & 7; c->st[c->st_top] = v; }
static inline void st_pop(CPU *c) { c->st_top = (c->st_top + 1) & 7; }
static inline double fpu_round(CPU *c, double v) {
    switch ((c->fpu_cw >> 10) & 3) {
    case 0: return __builtin_rint(v);
    case 1: return __builtin_floor(v);
    case 2: return __builtin_ceil(v);
    default: return __builtin_trunc(v);
    }
}
static inline int64_t fist64(double v, int bits) {
    double lim = bits == 64 ? 9223372036854775808.0 : bits == 32 ? 2147483648.0 : 32768.0;
    if (v != v || v >= lim || v < -lim) return bits == 64 ? INT64_MIN : bits == 32 ? INT32_MIN : INT16_MIN;
    return (int64_t)v;
}
static inline uint16_t fcom_bits(double a, double b) {
    if (a != a || b != b) return 0x4500;
    return a < b ? 0x0100 : a == b ? 0x4000 : 0;
}

static inline Xmm xmm_unpack(Xmm a, Xmm b, int esz, int hi) {
    Xmm r;
    int off = hi ? 8 : 0;
    for (int k = 0; k < 8 / esz; k++) {
        memcpy(&r.b[2 * k * esz], &a.b[off + k * esz], esz);
        memcpy(&r.b[(2 * k + 1) * esz], &b.b[off + k * esz], esz);
    }
    return r;
}

static inline void cpuid_fixed(uint32_t leaf, uint32_t *a, uint32_t *b, uint32_t *c, uint32_t *d) {
    switch (leaf) {
    case 0: *a = 1; *b = 0x756e6547; *d = 0x49656e69; *c = 0x6c65746e; break;
    case 1: *a = 0x000006f6; *b = 0x00000800; *c = 0; *d = 0x07808111; break;
    default: *a = *b = *c = *d = 0; break;
    }
}

#define LOCKED_OPS(N, T)                                                                           \
    static inline int lk_plain##N(uint32_t a) { return (a & (sizeof(T) - 1)) != 0; }                \
    static inline T lk_xchg##N(uint32_t a, T v) {                                                    \
        if (lk_plain##N(a)) { T o = rd##N(a); wr##N(a, v); return o; }                               \
        return __atomic_exchange_n((T *)P(a), v, __ATOMIC_SEQ_CST);                                 \
    }                                                                                                \
    static inline T lk_cas##N(uint32_t a, T e, T v) {                                                \
        if (lk_plain##N(a)) { T o = rd##N(a); if (o == e) wr##N(a, v); return o; }                   \
        __atomic_compare_exchange_n((T *)P(a), &e, v, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);       \
        return e;                                                                                    \
    }                                                                                                \
    LOCKED_FETCH(N, T, add, +) LOCKED_FETCH(N, T, sub, -) LOCKED_FETCH(N, T, and, &)                 \
    LOCKED_FETCH(N, T, or, |) LOCKED_FETCH(N, T, xor, ^)
#define LOCKED_FETCH(N, T, op, o)                                                                  \
    static inline T lk_##op##N(uint32_t a, T v) {                                                    \
        if (lk_plain##N(a)) { T old = rd##N(a); wr##N(a, (T)(old o v)); return old; }                \
        return __atomic_fetch_##op((T *)P(a), v, __ATOMIC_SEQ_CST);                                 \
    }
LOCKED_OPS(8, uint8_t)
LOCKED_OPS(16, uint16_t)
LOCKED_OPS(32, uint32_t)
LOCKED_OPS(64, uint64_t)

typedef void (*GuestFn)(CPU *);
void guest_call(CPU *c, uint32_t target);   // indirect call dispatch, including imports (runtime)
void guest_call_site(CPU *c, uint32_t target, uint32_t site);  // guest_call, counted per site (--icprof builds)
void sync_count(uint32_t reload, uint32_t n);
void sync_fail(uint32_t site, const char *reg, uint32_t actual, uint32_t expected);  // --sync check: a callee summary was wrong  // --icprof builds: a register sync of n stores (reload 0) or reloads
void guest_unimpl(CPU *c, uint32_t addr, const char *what);
void slot_fail(uint32_t site, uint32_t addr, uint32_t actual, uint32_t expected);
void slot_where(uint32_t site, uint32_t addr, uint32_t planned);
static inline void slot_at(uint32_t a, uint32_t planned, uint32_t site) {  // the access is where the plan put it
    if (a != planned) slot_where(site, a, planned);
}
#define SLOT_CHK(n, T) \
    static inline T slot_chk##n(T v, uint32_t a, uint32_t site) { \
        T m = rd##n(a); \
        if (m != v) slot_fail(site, a, m, v); \
        return v; \
    }
SLOT_CHK(8, uint8_t)
SLOT_CHK(16, uint16_t)
SLOT_CHK(32, uint32_t)
