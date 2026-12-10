#include <stdio.h>
#include <string.h>
#include <strings.h>

#include "heap.h"
#include "hle.h"
#include "host.h"

enum { SDL_MAIN = 0x80b6f0 };

HOST_CDECL(SDL2, SDL_malloc) { ret_i32(c, heap_alloc(ARG(0) ? ARG(0) : 1)); }  // SDL_malloc(0) is non-NULL
HOST_CDECL(SDL2, SDL_free) { heap_free(ARG(0)); }

HOST_CDECL(SDL2, SDL_isspace) {
    uint32_t x = ARG(0);
    ret_i32(c, x == ' ' || x == '\t' || x == '\n' || x == '\f' || x == '\r' || x == '\v');
}

HOST_CDECL(SDL2, SDL_wcslen) {
    uint32_t n = 0;
    while (rd16(ARG(0) + 2 * n)) n++;
    ret_i32(c, n);
}

HOST_CDECL(SDL2, SDL_iconv_string) {
    const char *to = ARG_STR(0), *from = ARG_STR(1);
    char buf[65536];
    if (strcasecmp(to, "UTF-8") || (strcasecmp(from, "UTF-16LE") && strcasecmp(from, "UCS-2-INTERNAL"))) {
        fprintf(stderr, "SDL_iconv_string: %s -> %s not supported\n", from, to);
        return ret_i32(c, 0);
    }
    if (!utf16_to_utf8(ARG(2), buf, sizeof buf)) return ret_i32(c, 0);
    ret_i32(c, guest_strdup(buf));
}

HOST_CDECL(SDL2, SDL_SetMainReady) {
    if (!rt_trace) return;
    fprintf(stderr, "[noitaforge] entering SDL_main %#x (argc %u", SDL_MAIN, c->ebx);
    for (uint32_t i = 0; i < c->ebx; i++) fprintf(stderr, ", \"%s\"", (char *)P(rd32(c->edi + 4 * i)));
    fprintf(stderr, ")\n");
}
