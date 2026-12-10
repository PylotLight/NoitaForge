#include "host.h"
#include "proc.h"

enum { WSASYSNOTREADY = 10091, WSANOTINITIALISED = 10093, SOCKET_ERROR = 0xffffffffu };

static void fail(CPU *c, uint32_t err, uint32_t ret) {
    wr32(c->fs_base + TEB_LAST_ERROR, err);
    ret_i32(c, ret);
}
HOST_STDCALL(ws2_32, WSAStartup, 8) { ret_i32(c, WSASYSNOTREADY); }  // returns the error; doesn't set it
HOST_STDCALL(ws2_32, WSACleanup, 0) { fail(c, WSANOTINITIALISED, SOCKET_ERROR); }
HOST_STDCALL(ws2_32, WSAGetLastError, 0) { ret_i32(c, rd32(c->fs_base + TEB_LAST_ERROR)); }
HOST_STDCALL(ws2_32, socket, 12) { fail(c, WSANOTINITIALISED, SOCKET_ERROR); }  // INVALID_SOCKET
HOST_STDCALL(ws2_32, closesocket, 4) { fail(c, WSANOTINITIALISED, SOCKET_ERROR); }
HOST_STDCALL(ws2_32, setsockopt, 20) { fail(c, WSANOTINITIALISED, SOCKET_ERROR); }
HOST_STDCALL(ws2_32, ioctlsocket, 12) { fail(c, WSANOTINITIALISED, SOCKET_ERROR); }
HOST_STDCALL(ws2_32, connect, 12) { fail(c, WSANOTINITIALISED, SOCKET_ERROR); }
HOST_STDCALL(ws2_32, send, 16) { fail(c, WSANOTINITIALISED, SOCKET_ERROR); }
HOST_STDCALL(ws2_32, recv, 16) { fail(c, WSANOTINITIALISED, SOCKET_ERROR); }
HOST_STDCALL(ws2_32, gethostbyname, 4) { fail(c, WSANOTINITIALISED, 0); }
HOST_STDCALL(ws2_32, htons, 4) { ret_i32(c, (uint16_t)(ARG(0) << 8 | (ARG(0) >> 8 & 0xff))); }

// noita.exe imports every ws2_32 function by ordinal -- its PE import table carries no names
// (the raw INT/IAT show 19, 3, 23, 16, 116, 21, 9, 111, 115, 4, 10, 52) -- and rt.c thunks
// ordinal imports as "#N", which the name-keyed table above cannot answer: any real call would
// exit(4) instead of the documented offline failure. Bind the same handlers under the ordinals.
// The mapping is the standard ws2_32 ordinal table (engine/ordlookup.swift carries the same one);
// runtime/env_test.c calls all twelve by ordinal so the pair cannot drift apart silently.
__attribute__((constructor)) static void ws2_32_ordinals(void) {
    static const struct { const char *ord; GuestFn fn; } ORDS[] = {
        {"#3", hostcall_ws2_32_closesocket},     {"#4", hostcall_ws2_32_connect},
        {"#9", hostcall_ws2_32_htons},           {"#10", hostcall_ws2_32_ioctlsocket},
        {"#16", hostcall_ws2_32_recv},           {"#19", hostcall_ws2_32_send},
        {"#21", hostcall_ws2_32_setsockopt},     {"#23", hostcall_ws2_32_socket},
        {"#52", hostcall_ws2_32_gethostbyname},  {"#111", hostcall_ws2_32_WSAGetLastError},
        {"#115", hostcall_ws2_32_WSAStartup},    {"#116", hostcall_ws2_32_WSACleanup},
    };
    for (size_t i = 0; i < sizeof ORDS / sizeof *ORDS; i++)
        rt_register_import("ws2_32.dll", ORDS[i].ord, ORDS[i].fn);
}
