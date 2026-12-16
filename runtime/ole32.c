/* Lift spike: minimal notification-only COM surface for lifted FMOD.
 * FMOD Core first-create probes IMMDeviceEnumerator via
 * CoCreateInstance and calls slot 6 (RegisterEndpointNotification-
 * Callback) before any output selection. This object satisfies
 * registration only: no endpoint enumeration, no callbacks fired,
 * no device activation. Slots 3-5 fail with an explicit
 * no-device HRESULT and a cleared out-pointer (never a fake live
 * object). Apartment tracking is per guest thread (CPU block). */
#include <string.h>

#include "heap.h"
#include "hle.h"
#include "host.h"
#include "rt.h"

enum {
    S_OK = 0, S_FALSE = 1, E_FAIL_ = (int32_t)0x80004005u, E_NOINTERFACE = (int32_t)0x80004002u, E_INVALIDARG = (int32_t)0x80070057u,
    CO_E_NOTINITIALIZED = (int32_t)0x800401f0u, REGDB_E_CLASSNOTREG = (int32_t)0x80040154u,
    RPC_E_CHANGED_MODE = (int32_t)0x80010106u, E_NOTFOUND_HR = (int32_t)0x80070490u,
};

static int guid_is(uint32_t g, uint32_t d1, uint16_t d2, uint16_t d3, const uint8_t *d4) {
    return g && rd32(g) == d1 && rd16(g + 4) == d2 && rd16(g + 6) == d3 &&
           !memcmp(P(g + 8), d4, 8);
}
static const uint8_t CLSID_MMDevEnum_tail[8] = {0x8e, 0x3d, 0xc4, 0x57, 0x92, 0x91, 0x69, 0x2e};
static const uint8_t IID_IMMDevEnum_tail[8] = {0xa7, 0x46, 0xde, 0x8d, 0xb6, 0x36, 0x17, 0xe6};
static const uint8_t IID_IUnknown_tail[8] = {0xc0, 0, 0, 0, 0, 0, 0, 0x46};
static int is_enumerator_clsid(uint32_t g) { return guid_is(g, 0xbcde0395u, 0xe52f, 0x467c, CLSID_MMDevEnum_tail); }
static int is_enumerator_iid(uint32_t g) { return guid_is(g, 0xa95664d2u, 0x9614, 0x4f35, IID_IMMDevEnum_tail); }
static int is_iunknown_iid(uint32_t g) { return guid_is(g, 0, 0, 0, IID_IUnknown_tail); }

/* per-thread apartment state */
typedef struct { CPU *cpu; int mode; int count; } AptEntry;
static AptEntry APTS[64];
static int NAPTS;
static AptEntry *apt_find(CPU *c, int create) {
    for (int i = 0; i < NAPTS; i++)
        if (APTS[i].cpu == c) return &APTS[i];
    if (!create || NAPTS >= 64) return NULL;
    APTS[NAPTS].cpu = c;
    APTS[NAPTS].mode = -1;
    APTS[NAPTS].count = 0;
    return &APTS[NAPTS++];
}

HOST_STDCALL(ole32, CoInitializeEx, 8) {  // (reserved, coinit)
    int mode = (int)ARG(1) & 3;  // COINIT_MULTITHREADED=0 / APARTMENTTHREADED=2
    AptEntry *a = apt_find(c, 1);
    if (!a) return ret_i32(c, (uint32_t)E_FAIL_);
    if (a->count == 0) { a->mode = mode; a->count = 1; return ret_i32(c, S_OK); }
    if (a->mode != mode) return ret_i32(c, (uint32_t)RPC_E_CHANGED_MODE);
    a->count++;
    return ret_i32(c, S_FALSE);
}

HOST_STDCALL(ole32, CoUninitialize, 0) {
    AptEntry *a = apt_find(c, 0);
    if (a && a->count > 0 && --a->count == 0) a->mode = -1;
}

/* IMMDeviceEnumerator notification-only object (guest vtable of
 * host thunks; slots: 0 QI, 1 AddRef, 2 Release, 3 EnumAudioEndpoints,
 * 4 GetDefaultAudioEndpoint, 5 GetDevice, 6 Register, 7 Unregister). */
HOST_STDCALL(ole32, FMODLIFT_QI, 12) {  // (this, riid, *ppv)
    uint32_t self = ARG(0), riid = ARG(1), ppv = ARG(2);
    if (!ppv) return ret_i32(c, (uint32_t)E_INVALIDARG);
    wr32(ppv, 0);
    if (is_iunknown_iid(riid) || is_enumerator_iid(riid)) {
        wr32(ppv, self);
        wr32(self + 4, rd32(self + 4) + 1);
        return ret_i32(c, S_OK);
    }
    return ret_i32(c, (uint32_t)E_NOINTERFACE);
}
HOST_STDCALL(ole32, FMODLIFT_AddRef, 4) {
    uint32_t r = rd32(ARG(0) + 4) + 1;
    wr32(ARG(0) + 4, r);
    ret_i32(c, r);
}
HOST_STDCALL(ole32, FMODLIFT_Release, 4) {
    uint32_t r = rd32(ARG(0) + 4);
    if (r) r--;
    wr32(ARG(0) + 4, r);
    ret_i32(c, r);  // object memory intentionally leaked at zero (spike scope)
}
static void enum_out_zero(uint32_t slotva) {
    if (slotva) wr32(slotva, 0);
}
HOST_STDCALL(ole32, FMODLIFT_EnumEndpoints, 16) { enum_out_zero(ARG(3)); ret_i32(c, (uint32_t)E_NOTFOUND_HR); }
HOST_STDCALL(ole32, FMODLIFT_GetDefaultEndpoint, 16) { enum_out_zero(ARG(3)); ret_i32(c, (uint32_t)E_NOTFOUND_HR); }
HOST_STDCALL(ole32, FMODLIFT_GetDevice, 12) { enum_out_zero(ARG(2)); ret_i32(c, (uint32_t)E_NOTFOUND_HR); }
HOST_STDCALL(ole32, FMODLIFT_RegisterNotify, 8) {  // (this, client)
    if (!ARG(1)) return ret_i32(c, (uint32_t)E_INVALIDARG);
    wr32(ARG(0) + 8, ARG(1));  // recorded identity only; no callbacks ever fired
    return ret_i32(c, S_OK);
}
HOST_STDCALL(ole32, FMODLIFT_UnregisterNotify, 8) {
    if (rd32(ARG(0) + 8) == ARG(1)) wr32(ARG(0) + 8, 0);
    return ret_i32(c, S_OK);
}

HOST_STDCALL(ole32, CoCreateInstance, 20) {  // (rclsid, outer, ctx, riid, *ppv)
    uint32_t ppv = ARG(4);
    if (ppv) wr32(ppv, 0);
    AptEntry *a = apt_find(c, 0);
    if (!a || a->count == 0) return ret_i32(c, (uint32_t)CO_E_NOTINITIALIZED);
    if (!ppv || ARG(1)) return ret_i32(c, (uint32_t)E_INVALIDARG);
    if (!is_enumerator_clsid(ARG(0))) return ret_i32(c, (uint32_t)REGDB_E_CLASSNOTREG);
    if (!is_enumerator_iid(ARG(3)) && !is_iunknown_iid(ARG(3)))
        return ret_i32(c, (uint32_t)E_NOINTERFACE);
    uint32_t vt = heap_calloc(1, 32), obj = heap_calloc(1, 16);
    if (!vt || !obj) return ret_i32(c, (uint32_t)E_FAIL_);
    static const char *const slots[8] = {"FMODLIFT_QI", "FMODLIFT_AddRef", "FMODLIFT_Release",
                                         "FMODLIFT_EnumEndpoints", "FMODLIFT_GetDefaultEndpoint",
                                         "FMODLIFT_GetDevice", "FMODLIFT_RegisterNotify",
                                         "FMODLIFT_UnregisterNotify"};
    for (int i = 0; i < 8; i++) wr32(vt + 4 * i, rt_thunk("ole32.dll", slots[i]));
    wr32(obj, vt);
    wr32(obj + 4, 1);
    wr32(ppv, obj);
    return ret_i32(c, S_OK);
}

HOST_STDCALL(ole32, CoTaskMemAlloc, 4) {  // pairs with shell32.c CoTaskMemFree (heap_free)
    ret_i32(c, heap_alloc(ARG(0)));
}
