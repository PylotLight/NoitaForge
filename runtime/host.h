#pragma once
#include "rt.h"

#define HOST(dll, id, name, argbytes)                                                               \
    static void host_##dll##_##id(CPU *c, uint32_t argp);                                            \
    static void hostcall_##dll##_##id(CPU *c) {                                                      \
        uint32_t sp = c->esp;                                                                        \
        host_##dll##_##id(c, sp + 4);                                                                \
        c->esp = sp + 4 + (argbytes);                                                                \
    }                                                                                                \
    __attribute__((constructor)) static void hostreg_##dll##_##id(void) {                            \
        rt_register_import(#dll ".dll", name, hostcall_##dll##_##id);                                \
    }                                                                                                \
    static void host_##dll##_##id(__attribute__((unused)) CPU *c, __attribute__((unused)) uint32_t argp)
#define HOST_CDECL(dll, name) HOST(dll, name, #name, 0)
#define HOST_STDCALL(dll, name, argbytes) HOST(dll, name, #name, argbytes)

#define ARG_ADDR(n) (argp + 4 * (n))
#define ARG(n) rd32(ARG_ADDR(n))
#define ARG_I64(n) rd64(ARG_ADDR(n))
#define ARG_F32(n) rdf32(ARG_ADDR(n))
#define ARG_F64(n) rdf64(ARG_ADDR(n))
#define ARG_PTR(n) host_ptr(ARG(n))                // guest pointer as a host pointer (NULL stays NULL)
#define ARG_STR(n) ((const char *)ARG_PTR(n))

static inline void *host_ptr(uint32_t a) { return a ? P(a) : NULL; }

static inline void ret_i32(CPU *c, uint32_t v) { c->eax = v; }
static inline void ret_i64(CPU *c, uint64_t v) { c->eax = (uint32_t)v; c->edx = (uint32_t)(v >> 32); }
static inline void ret_f64(CPU *c, double v) { st_push(c, v); }
static inline void ret_f32(CPU *c, float v) { st_push(c, v); }
static inline void ret_xmm0_f64(CPU *c, double v) { c->xmm[0] = (Xmm){.f64 = {v, 0}}; }
static inline void ret_xmm0_f32(CPU *c, float v) { c->xmm[0] = (Xmm){.f32 = {v, 0, 0, 0}}; }

#define GUEST_RET 0x0badc0deu
static inline uint32_t call_guest(CPU *c, uint32_t fn, int n, const uint32_t *args) {
    uint32_t sp = c->esp, ebx = c->ebx, esi = c->esi, edi = c->edi, ebp = c->ebp;
    for (int i = n - 1; i >= 0; i--) { c->esp -= 4; wr32(c->esp, args[i]); }
    c->esp -= 4;
    wr32(c->esp, GUEST_RET);
    guest_call(c, fn);
    c->esp = sp, c->ebx = ebx, c->esi = esi, c->edi = edi, c->ebp = ebp;
    return c->eax;
}
