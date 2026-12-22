#include "msvcr120.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "heap.h"
#include "hle.h"
#include "joblog.h"
#include "host.h"
#include "crash.h"
#include "kernel32.h"
#include "proc.h"
#include "sched.h"
#include "undname.h"

HOST_CDECL(msvcr120, malloc) { ret_i32(c, heap_alloc(ARG(0))); }
HOST_CDECL(msvcr120, _malloc_crt) { ret_i32(c, heap_alloc(ARG(0))); }
HOST_CDECL(msvcr120, calloc) { ret_i32(c, heap_calloc(ARG(0), ARG(1))); }
HOST_CDECL(msvcr120, _calloc_crt) { ret_i32(c, heap_calloc(ARG(0), ARG(1))); }
HOST_CDECL(msvcr120, free) { heap_free(ARG(0)); }
HOST_CDECL(msvcr120, _msize) { ret_i32(c, heap_size(ARG(0))); }

static uint32_t crt_realloc(uint32_t p, uint32_t size) {  // realloc(p, 0) frees p and returns NULL
    if (p && !size) { heap_free(p); return 0; }
    return heap_realloc(p, size);
}
HOST_CDECL(msvcr120, realloc) { ret_i32(c, crt_realloc(ARG(0), ARG(1))); }
HOST_CDECL(msvcr120, _realloc_crt) { ret_i32(c, crt_realloc(ARG(0), ARG(1))); }

HOST_CDECL(msvcr120, _aligned_malloc) { ret_i32(c, heap_aligned_alloc(ARG(0), ARG(1))); }
HOST_CDECL(msvcr120, _aligned_free) { heap_aligned_free(ARG(0)); }

static uint32_t op_new(CPU *c, uint32_t size) {
    uint32_t p = heap_alloc(size);
    if (!p) {
        fprintf(stderr, "operator new(%u): out of guest heap\n", size);
        if (rt_crash_hook) {
            char msg[128];
            snprintf(msg, sizeof msg, "operator new(%u): out of guest heap (the guest's new_handler is never called)", size);
            rt_crash_hook(msg, c, rd32(c->esp));
        }
        exit(6);
    }
    return p;
}
HOST(msvcr120, op_new, "??2@YAPAXI@Z", 0) { ret_i32(c, op_new(c, ARG(0))); }
HOST(msvcr120, op_delete, "??3@YAXPAX@Z", 0) { heap_free(ARG(0)); }
HOST(msvcr120, op_new_array, "??_U@YAPAXI@Z", 0) { ret_i32(c, op_new(c, ARG(0))); }
HOST(msvcr120, op_delete_array, "??_V@YAXPAX@Z", 0) { heap_free(ARG(0)); }
HOST(msvcr120, concrt_alloc, "?Alloc@Concurrency@@YAPAXI@Z", 0) { ret_i32(c, op_new(c, ARG(0))); }
HOST(msvcr120, concrt_free, "?Free@Concurrency@@YAXPAX@Z", 0) { heap_free(ARG(0)); }

HOST_CDECL(msvcr120, _setjmp3) {
    uint32_t b = ARG(0);
    uint32_t v[9] = {c->ebp, c->ebx, c->edi, c->esi, argp, rd32(argp - 4), rd32(c->fs_base + TEB_EXCEPTION_LIST),
                     0xffffffff, 0x56433230};
    for (int i = 0; i < 9; i++) wr32(b + 4 * i, v[i]);
    ret_i32(c, 0);
}
HOST_CDECL(msvcr120, longjmp) {
    fprintf(stderr, "longjmp(%#x, %d) called from %#x back to the setjmp at %#x: not supported yet\n", ARG(0),
            (int)ARG(1), rd32(argp - 4), rd32(ARG(0) + 20));
    if (rt_crash_hook) {
        char msg[128];
        snprintf(msg, sizeof msg, "longjmp(%#x, %d): guest longjmp is not supported", ARG(0), (int)ARG(1));
        rt_crash_hook(msg, c, rd32(argp - 4));
    }
    exit(11);
}

#define MSVCR "MSVCR120.dll"
static uint32_t ARGC, ARGV, ENVP, CMDLINE_W;

void crt_init(int argc, char **argv) {
    size_t len = 12;
    for (int i = 1; i < argc; i++) len += strlen(argv[i]) + 3;
    char *cmdline = malloc(len);
    strcpy(cmdline, "\"noita.exe\"");
    ARGC = argc;
    ARGV = heap_calloc(argc + 1, 4);
    wr32(ARGV, guest_strdup("noita.exe"));
    for (int i = 1; i < argc; i++) {  // quoted when needed; embedded quotes are not escaped
        int q = argv[i][0] == 0 || strpbrk(argv[i], " \t");
        strcat(cmdline, q ? " \"" : " ");
        strcat(cmdline, argv[i]);
        if (q) strcat(cmdline, "\"");
        wr32(ARGV + 4 * i, guest_strdup(argv[i]));
    }
    ENVP = heap_calloc(1, 4);  // an empty environment
    wr32(rt_thunk(MSVCR, "_acmdln"), guest_strdup(cmdline));
    uint32_t need = utf8_to_utf16(cmdline, 0, 0);  // measure (cap 0 never fits), then convert
    CMDLINE_W = heap_alloc(2 * need);
    utf8_to_utf16(cmdline, CMDLINE_W, need);
    free(cmdline);
    wr32(rt_thunk(MSVCR, "_fmode"), 0);    // _O_TEXT
    wr32(rt_thunk(MSVCR, "_commode"), 0);
}

HOST_STDCALL(kernel32, GetCommandLineA, 0) { ret_i32(c, rd32(rt_thunk(MSVCR, "_acmdln"))); }
HOST_STDCALL(kernel32, GetCommandLineW, 0) { ret_i32(c, CMDLINE_W); }

HOST_CDECL(msvcr120, __getmainargs) {
    wr32(ARG(0), ARGC);
    wr32(ARG(1), ARGV);
    wr32(ARG(2), ENVP);
    ret_i32(c, 0);
}

HOST_CDECL(msvcr120, __set_app_type) {}
HOST_CDECL(msvcr120, __setusermatherr) {}  // math errors are not reported to the guest
// The guest's unhandled-exception filter; runtime/crash.c names it in every report so a crash
// never again loses the game's own crash handler in silence.
uint32_t crt_ue_filter;
// The game's crash-filter registration: accepted, remembered, logged once. The engine has no
// SEH/EH to dispatch it through, so the filter never runs; every crash report names it instead
// of dropping it in silence. Windows returns the previous filter.
HOST_CDECL(msvcr120, __crtSetUnhandledExceptionFilter) {
    uint32_t old = crt_ue_filter;
    crt_ue_filter = ARG(0);
    if (crt_ue_filter && !old)
        fprintf(stderr, "unhandled-exception filter %#x registered; the engine does not invoke it "
                        "(no SEH/EH unwinding)\n", crt_ue_filter);
    ret_i32(c, old);
}
HOST_CDECL(msvcr120, __crtGetShowWindowMode) { ret_i32(c, 10); }  // SW_SHOWDEFAULT
HOST_CDECL(msvcr120, _configthreadlocale) { ret_i32(c, 2); }  // previous mode: _DISABLE_PER_THREAD_LOCALE
HOST_CDECL(msvcr120, _ismbblead) { ret_i32(c, 0); }  // the "C" locale's code page has no lead bytes

HOST_CDECL(msvcr120, _initterm) {
    for (uint32_t p = ARG(0); p < ARG(1); p += 4)
        if (rd32(p)) call_guest(c, rd32(p), 0, NULL);
}
HOST_CDECL(msvcr120, _initterm_e) {
    uint32_t r = 0;
    for (uint32_t p = ARG(0); p < ARG(1) && !r; p += 4)
        if (rd32(p)) r = call_guest(c, rd32(p), 0, NULL);
    ret_i32(c, r);
}

enum { MCW_EM = 0x8001f, MCW_RC = 0x300, MCW_PC = 0x30000 };
static const struct { uint32_t crt, x87; } FP_BITS[] = {
    {0x10, 0x01}, {0x80000, 0x02}, {0x08, 0x04}, {0x04, 0x08}, {0x02, 0x10}, {0x01, 0x20},  // masks
    {0x100, 0x400}, {0x200, 0x800},  // _RC_DOWN, _RC_UP (both: _RC_CHOP)
};
static uint32_t crt_cw(uint16_t cw) {
    uint32_t r = 0;
    for (size_t i = 0; i < sizeof FP_BITS / sizeof *FP_BITS; i++) if (cw & FP_BITS[i].x87) r |= FP_BITS[i].crt;
    int pc = (cw >> 8) & 3;
    return r | (pc == 0 ? 0x20000 : pc == 2 ? 0x10000 : 0);  // _PC_24, _PC_53, _PC_64 (0)
}
static uint16_t x87_cw(uint32_t crt, uint16_t cw) {
    cw &= ~0x0f3f;
    for (size_t i = 0; i < sizeof FP_BITS / sizeof *FP_BITS; i++) if (crt & FP_BITS[i].crt) cw |= FP_BITS[i].x87;
    uint32_t pc = crt & MCW_PC;
    return cw | (pc == 0x20000 ? 0 : pc == 0x10000 ? 0x200 : 0x300);
}
HOST_CDECL(msvcr120, _controlfp_s) {
    uint32_t mask = ARG(2) & (MCW_EM | MCW_RC | MCW_PC);
    if (mask) c->fpu_cw = x87_cw((crt_cw(c->fpu_cw) & ~mask) | (ARG(1) & mask), c->fpu_cw);
    if (ARG(0)) wr32(ARG(0), crt_cw(c->fpu_cw));
    ret_i32(c, 0);
}

enum { NLOCKS = 64 };
static pthread_mutex_t LOCKS[NLOCKS];
__attribute__((constructor)) static void init_locks(void) {
    pthread_mutexattr_t a;
    pthread_mutexattr_init(&a);
    pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE);
    for (int i = 0; i < NLOCKS; i++) pthread_mutex_init(&LOCKS[i], &a);
}
static pthread_mutex_t *crt_lock(uint32_t n) {
    if (n >= NLOCKS) { fprintf(stderr, "_lock(%u): no such CRT lock\n", n); exit(6); }
    return &LOCKS[n];
}
HOST_CDECL(msvcr120, _lock) { pthread_mutex_lock(crt_lock(ARG(0))); }
HOST_CDECL(msvcr120, _unlock) { pthread_mutex_unlock(crt_lock(ARG(0))); }

enum { MAX_ONEXIT = 1024 };
static uint32_t ONEXIT[MAX_ONEXIT];
static int NONEXIT;
static pthread_mutex_t ONEXIT_LOCK = PTHREAD_MUTEX_INITIALIZER;

HOST_CDECL(msvcr120, _onexit) {
    pthread_mutex_lock(&ONEXIT_LOCK);
    uint32_t f = NONEXIT < MAX_ONEXIT ? (ONEXIT[NONEXIT++] = ARG(0)) : 0;
    pthread_mutex_unlock(&ONEXIT_LOCK);
    ret_i32(c, f);
}

static void run_onexit(CPU *c) {
    for (;;) {
        pthread_mutex_lock(&ONEXIT_LOCK);
        uint32_t f = NONEXIT ? ONEXIT[--NONEXIT] : 0;
        pthread_mutex_unlock(&ONEXIT_LOCK);
        if (!f) break;
        call_guest(c, f, 0, NULL);
    }
}
HOST_CDECL(msvcr120, _cexit) { run_onexit(c); }
HOST_CDECL(msvcr120, exit) {
    run_onexit(c);
    fflush(NULL);
    exit((int)ARG(0));
}
HOST_CDECL(msvcr120, _exit) {
    fflush(NULL);
    _Exit((int)ARG(0));
}
HOST_CDECL(msvcr120, _amsg_exit) {  // fatal CRT runtime error _RT_<n>
    fprintf(stderr, "guest runtime error R60%02u\n", ARG(0));
    _Exit(255);
}

// The C++ EH / SEH / termination cluster. The recompiler has no unwinding -- the lifter knows
// these imports only as never-returning hints (tools/lift.py) -- so reaching one is an honest
// terminal exit, not an unimplemented import: it says what happened, feeds the crash reporter,
// and exits 14. Every name below was unregistered before (the survey's ~30-member cluster;
// these 24 are the ones noita.exe and the lifted msvcp120 actually import), so a call used to
// exit(4) as "unimplemented import". Any of them firing means guest failure-handling code ran:
// a C++ throw, an SEH dispatch, a pure virtual call, an assert, or std::bad_alloc after heap
// exhaustion. The decorated ctors/dtors are thiscall and the rest cdecl; it does not matter --
// terminal() never returns.
enum { EXIT_TERMINAL = 14 };

static void terminal(const char *what, CPU *c) {
    uint32_t caller = rd32(c->esp);
    fprintf(stderr, "%s: unwinding not supported -- terminal path, called from %#x\n", what, caller);
    if (rt_crash_hook) {
        char msg[192];
        snprintf(msg, sizeof msg, "%s: unwinding not supported", what);
        rt_crash_hook(msg, c, caller);
    }
    exit(EXIT_TERMINAL);
}

HOST_CDECL(msvcr120, abort) { terminal("abort", c); }
HOST_CDECL(msvcr120, _purecall) { terminal("_purecall (pure virtual call)", c); }
HOST_CDECL(msvcr120, _CxxThrowException) { terminal("_CxxThrowException (a C++ throw)", c); }
HOST_CDECL(msvcr120, __CxxFrameHandler3) { terminal("__CxxFrameHandler3 (C++ exception dispatch)", c); }
HOST_CDECL(msvcr120, _except_handler4_common) { terminal("_except_handler4_common (SEH dispatch)", c); }
// MSVC numeric conversions call _except1(flags, op, operand, result, saved_cw).
// The caller temporarily changes the x87 control word and pops our double return.
HOST_CDECL(msvcr120, _except1) {
    uint32_t flags = ARG(0);
    uint16_t cw = ARG(6);
    // CRT overflow, underflow, divide-by-zero, invalid and inexact -> x87 bits.
    uint16_t status = ((flags & 3) << 3) | (flags & 4) | ((flags & 8) >> 3) | ((flags & 16) << 1);
    if (!flags || (flags & ~31u) || (status & ~cw)) {
        char reason[96];
        snprintf(reason, sizeof reason, "_except1 flags=%#x op=%u cw=%#x", flags, ARG(1), cw);
        terminal(reason, c);
    }
    c->fpu_cw = cw;
    c->fpu_sw |= status;
    ret_f64(c, ARG_F64(4));
}
HOST_CDECL(msvcr120, _XcptFilter) { terminal("_XcptFilter (SEH filter)", c); }
HOST_CDECL(msvcr120, __CppXcptFilter) { terminal("__CppXcptFilter (C++ SEH filter)", c); }
HOST_CDECL(msvcr120, _crt_debugger_hook) { terminal("_crt_debugger_hook (CRT debugger hook)", c); }
HOST_CDECL(msvcr120, __crtTerminateProcess) { terminal("__crtTerminateProcess (CRT process termination)", c); }
HOST_CDECL(msvcr120, __crtUnhandledException) { terminal("__crtUnhandledException (unhandled exception)", c); }
HOST_CDECL(msvcr120, _invoke_watson) { terminal("_invoke_watson (CRT crash reporting)", c); }
HOST(msvcr120, terminate, "?terminate@@YAXXZ", 0) { terminal("std::terminate", c); }
HOST(msvcr120, what_exception, "?what@exception@std@@UBEPBDXZ", 0) { terminal("std::exception::what", c); }
HOST(msvcr120, bad_cast_ctor_copy, "??0bad_cast@std@@QAE@ABV01@@Z", 0) { terminal("std::bad_cast constructor (copy)", c); }
HOST(msvcr120, bad_cast_ctor_msg, "??0bad_cast@std@@QAE@PBD@Z", 0) { terminal("std::bad_cast constructor (message)", c); }
HOST(msvcr120, bad_cast_dtor, "??1bad_cast@std@@UAE@XZ", 0) { terminal("std::bad_cast destructor", c); }
HOST(msvcr120, exception_ctor_copy, "??0exception@std@@QAE@ABV01@@Z", 0) { terminal("std::exception constructor (copy)", c); }
HOST(msvcr120, exception_ctor, "??0exception@std@@QAE@XZ", 0) { terminal("std::exception constructor", c); }
HOST(msvcr120, exception_ctor_msg, "??0exception@std@@QAE@ABQBD@Z", 0) { terminal("std::exception constructor (message)", c); }
HOST(msvcr120, exception_ctor_msg_code, "??0exception@std@@QAE@ABQBDH@Z", 0) { terminal("std::exception constructor (message, code)", c); }
HOST(msvcr120, exception_dtor, "??1exception@std@@UAE@XZ", 0) { terminal("std::exception destructor", c); }
HOST(msvcr120, eptr_copy_exception, "?__ExceptionPtrCopyException@@YAXPAXPBX1@Z", 0) { terminal("__ExceptionPtrCopyException (EH plumbing)", c); }
HOST(msvcr120, eptr_rethrow, "?__ExceptionPtrRethrow@@YAXPBX@Z", 0) { terminal("__ExceptionPtrRethrow (EH plumbing)", c); }

// std::set_new_handler's CRT entry: remember the handler and return the previous one, like
// Windows. The engine never calls a registered handler -- guest heap exhaustion dies in
// operator new (exit 6, reported) -- so say so once instead of pretending it will run.
static uint32_t NEW_HANDLER, NEW_HANDLER_SAID;
HOST(msvcr120, set_new_handler, "?_set_new_handler@@YAP6AHI@ZP6AHI@Z@Z", 0) {
    uint32_t old = NEW_HANDLER;
    NEW_HANDLER = ARG(0);
    if (NEW_HANDLER && !NEW_HANDLER_SAID) {
        NEW_HANDLER_SAID = 1;
        fprintf(stderr, "std::set_new_handler(%#x): registered, but the engine never calls it "
                        "(guest OOM exits in operator new)\n", NEW_HANDLER);
    }
    ret_i32(c, old);
}

HOST_CDECL(msvcr120, __dllonexit) {
    uint32_t f = ARG(0), pbegin = ARG(1), pend = ARG(2);
    pthread_mutex_lock(&ONEXIT_LOCK);
    uint32_t begin = rd32(pbegin), end = rd32(pend), used = end - begin;
    if (!begin || used + 4 > heap_size(begin)) {  // grow by doubling (at least 32 entries)
        uint32_t size = used < 64 ? 128 : 2 * used, nb = heap_realloc(begin, size);
        if (!nb) f = 0;
        else begin = nb, end = nb + used;
    }
    if (f) {
        wr32(end, f);
        wr32(pbegin, begin);
        wr32(pend, end + 4);
    }
    pthread_mutex_unlock(&ONEXIT_LOCK);
    ret_i32(c, f);
}

HOST_CDECL(msvcr120, __crtInitializeCriticalSectionEx) { cs_init(ARG(0)); ret_i32(c, 1); }

HOST(msvcr120, type_info_name, "?name@type_info@@QBEPBDPAU__type_info_node@@@Z", 4) {
    uint32_t ti = c->ecx, cached = rd32(ti + 4);
    if (!cached) {  // undecorated once, then kept for the life of the process
        const char *dec = (const char *)P(ti + 8);
        char *u = undname_type(dec);
        uint32_t g = guest_strdup(u ? u : dec + 1);
        free(u);
        uint32_t zero = 0;
        cached = __atomic_compare_exchange_n((uint32_t *)P(ti + 4), &zero, g, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)
                     ? g : (heap_free(g), zero);
    }
    ret_i32(c, cached);
}
HOST(msvcr120, type_info_eq, "??8type_info@@QBE_NABV0@@Z", 4) {
    ret_i32(c, !strcmp((char *)P(c->ecx + 9), (char *)P(ARG(0) + 9)));
}
HOST(msvcr120, type_info_ne, "??9type_info@@QBE_NABV0@@Z", 4) {
    ret_i32(c, !!strcmp((char *)P(c->ecx + 9), (char *)P(ARG(0) + 9)));
}
HOST(msvcr120, type_info_dtor, "??1type_info@@UAE@XZ", 0) {}  // cached names are never freed

enum { CHD_MULTINH = 1, CHD_VIRTINH = 2, BCD_NOTVISIBLE = 1, BCD_AMBIGUOUS = 2 };

static uint32_t rtti_col(uint32_t obj) { return rd32(rd32(obj) - 4); }

static uint32_t rtti_complete(uint32_t obj) {
    uint32_t col = rtti_col(obj), p = obj - rd32(col + 4), cd = rd32(col + 8);
    return cd ? p + rd32(obj - cd) : p;
}

static int rtti_type_eq(uint32_t a, uint32_t b) { return a == b || !strcmp((char *)P(a + 8), (char *)P(b + 8)); }

static uint32_t rtti_pmd_offset(uint32_t complete, uint32_t bcd) {  // PMDtoOffset
    int32_t mdisp = rd32(bcd + 8), pdisp = rd32(bcd + 12), vdisp = rd32(bcd + 16), off = 0;
    if (pdisp >= 0) off = pdisp + (int32_t)rd32(rd32(complete + pdisp) + vdisp);
    return off + mdisp;
}

// Lock-free (COL, target) -> delta cache for __RTDynamicCast (5.2M calls per
// measured jungle session, each walking the CHD base list with strcmp on
// decorated names). Both keys are immutable guest addresses and the delta
// depends only on them (same COL => same vtable => same PMD offsets), so
// entries never invalidate; negative results are cached too. Slot states:
// EMPTY -> WRITING -> FOUND/NOTFOUND. A miss on a WRITING slot computes
// uncached rather than blocking; a full table degrades to uncached compute.
enum { DC_SLOTS = 8192, DC_MASK = DC_SLOTS - 1, DC_EMPTY = 0, DC_WRITING = 1, DC_FOUND = 2, DC_NOTFOUND = 3 };
typedef struct { uint32_t col, target, state; int32_t delta; } DCE;
static DCE DC_TAB[DC_SLOTS];

static uint32_t dc_hash(uint32_t col, uint32_t target) { return (col * 2654435761u ^ target * 0x9e3779b1u) & DC_MASK; }

static int dc_get(uint32_t col, uint32_t target, int32_t *delta, int *found) {  // 1 = cache hit
    for (uint32_t h = dc_hash(col, target), probe = 0; probe < DC_SLOTS; probe++) {
        DCE *e = &DC_TAB[h];
        uint32_t st = __atomic_load_n(&e->state, __ATOMIC_ACQUIRE);
        if (st == DC_EMPTY) return 0;
        if (st == DC_WRITING) {
            for (int spin = 0; spin < 1000; spin++) __builtin_arm_yield();
            return 0;  // compute uncached rather than spin on a slow inserter
        }
        if (__atomic_load_n(&e->col, __ATOMIC_RELAXED) == col &&
            __atomic_load_n(&e->target, __ATOMIC_RELAXED) == target) {
            *found = st == DC_FOUND;
            *delta = __atomic_load_n(&e->delta, __ATOMIC_RELAXED);
            return 1;
        }
        h = (h + 1) & DC_MASK;
    }
    return 0;  // table full: compute uncached
}

static void dc_put(uint32_t col, uint32_t target, int found, int32_t delta) {
    for (uint32_t h = dc_hash(col, target), probe = 0; probe < DC_SLOTS; probe++) {
        DCE *e = &DC_TAB[h];
        uint32_t st = __atomic_load_n(&e->state, __ATOMIC_ACQUIRE);
        if (st == DC_EMPTY) {
            uint32_t zero = DC_EMPTY;
            if (!__atomic_compare_exchange_n(&e->state, &zero, DC_WRITING, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
                continue;
            __atomic_store_n(&e->col, col, __ATOMIC_RELAXED);
            __atomic_store_n(&e->target, target, __ATOMIC_RELAXED);
            __atomic_store_n(&e->delta, delta, __ATOMIC_RELAXED);
            __atomic_store_n(&e->state, found ? DC_FOUND : DC_NOTFOUND, __ATOMIC_RELEASE);
            return;
        }
        if (st == DC_WRITING) return;  // another thread is inserting (maybe this key); skip
        if (__atomic_load_n(&e->col, __ATOMIC_RELAXED) == col &&
            __atomic_load_n(&e->target, __ATOMIC_RELAXED) == target)
            return;  // already cached
        h = (h + 1) & DC_MASK;
    }
}

HOST_CDECL(msvcr120, __RTDynamicCast) {
    uint32_t in = ARG(0), target = ARG(3), result = 0;
    if (!in) return ret_i32(c, 0);
    uint32_t col = rtti_col(in);
    int32_t delta = 0;
    int found = 0;
    if (dc_get(col, target, &delta, &found)) {
        result = found ? in + (uint32_t)delta : 0;
    } else {
        uint32_t complete = rtti_complete(in), chd = rd32(col + 16), n = rd32(chd + 8), bases = rd32(chd + 12);
        for (uint32_t i = 0; i < n && !result; i++) {
            uint32_t bcd = rd32(bases + 4 * i), attr = rd32(bcd + 20);
            if (!rtti_type_eq(rd32(bcd), target) || (attr & BCD_NOTVISIBLE)) continue;
            if ((rd32(chd + 4) & (CHD_MULTINH | CHD_VIRTINH)) && (attr & BCD_AMBIGUOUS)) continue;
            result = complete + rtti_pmd_offset(complete, bcd);
        }
        dc_put(col, target, result != 0, (int32_t)(result - in));
    }
    if (!result && ARG(4)) {
        fprintf(stderr, "__RTDynamicCast: bad_cast of %#x to %s (exceptions unsupported)\n", in, (char *)P(target + 8));
        if (rt_crash_hook) rt_crash_hook("__RTDynamicCast: std::bad_cast (exceptions unsupported)", c, rd32(c->esp));
        exit(7);
    }
    ret_i32(c, result);
}

HOST_CDECL(msvcr120, __RTtypeid) {
    if (!ARG(0)) {
        fprintf(stderr, "__RTtypeid: NULL (std::bad_typeid; exceptions unsupported)\n");
        if (rt_crash_hook) rt_crash_hook("__RTtypeid: NULL (std::bad_typeid; exceptions unsupported)", c, rd32(c->esp));
        exit(7);
    }
    ret_i32(c, rd32(rtti_col(ARG(0)) + 12));
}
HOST_CDECL(msvcr120, __clean_type_info_names_internal) {}

HOST_CDECL(msvcr120, __crtSleep) {
    uint64_t t0 = joblog_on ? joblog_now() : 0;
    if (ARG(0)) usleep(ARG(0) * 1000);
    else sched_sleep0();
    if (joblog_on) joblog_sleep(t0, joblog_now());
}
HOST_CDECL(msvcr120, _errno) { ret_i32(c, c->fs_base + TEB_CRT_ERRNO); }

HOST_CDECL(msvcr120, _time64) {
    int64_t t = time(NULL);
    if (ARG(0)) wr64(ARG(0), (uint64_t)t);
    ret_i64(c, (uint64_t)t);
}
static void wr_tm(uint32_t g, const struct tm *t) {  // struct tm: nine ints, the same on both sides
    const int v[9] = {t->tm_sec, t->tm_min, t->tm_hour, t->tm_mday, t->tm_mon, t->tm_year,
                      t->tm_wday, t->tm_yday, t->tm_isdst};
    for (int i = 0; i < 9; i++) wr32(g + 4 * i, (uint32_t)v[i]);
}
static _Thread_local uint32_t TM;  // the per-thread buffer localtime returns
HOST_CDECL(msvcr120, _localtime64) {
    time_t t = (time_t)(int64_t)rd64(ARG(0));
    struct tm tm;
    if (!localtime_r(&t, &tm)) return ret_i32(c, 0);
    if (!TM) TM = heap_calloc(1, 36);
    wr_tm(TM, &tm);
    ret_i32(c, TM);
}
HOST_CDECL(msvcr120, strftime) {
    uint32_t g = ARG(3);
    struct tm t = {.tm_sec = rd32(g), .tm_min = rd32(g + 4), .tm_hour = rd32(g + 8), .tm_mday = rd32(g + 12),
                   .tm_mon = rd32(g + 16), .tm_year = rd32(g + 20), .tm_wday = rd32(g + 24),
                   .tm_yday = rd32(g + 28), .tm_isdst = rd32(g + 32)};
    char out[4096];
    size_t n = strftime(out, sizeof out, ARG_STR(2), &t);
    if (!n || n >= ARG(1)) return ret_i32(c, 0);
    memcpy(ARG_PTR(0), out, n + 1);
    ret_i32(c, n);
}

HOST_CDECL(msvcr120, __uncaught_exception) { ret_i32(c, 0); }

HOST(msvcr120, eptr_create, "?__ExceptionPtrCreate@@YAXPAX@Z", 0) { wr64(ARG(0), 0); }
HOST(msvcr120, eptr_destroy, "?__ExceptionPtrDestroy@@YAXPAX@Z", 0) {}
HOST(msvcr120, eptr_copy, "?__ExceptionPtrCopy@@YAXPAXPBX@Z", 0) { wr64(ARG(0), rd64(ARG(1))); }
HOST(msvcr120, eptr_assign, "?__ExceptionPtrAssign@@YAXPAXPBX@Z", 0) { wr64(ARG(0), rd64(ARG(1))); }
HOST(msvcr120, eptr_to_bool, "?__ExceptionPtrToBool@@YA_NPBX@Z", 0) { ret_i32(c, rd32(ARG(0)) != 0); }
HOST(msvcr120, eptr_current, "?__ExceptionPtrCurrentException@@YAXPAX@Z", 0) { wr64(ARG(0), 0); }
