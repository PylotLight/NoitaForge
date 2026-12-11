#include "sdl2.h"

#include <CoreVideo/CoreVideo.h>
#include <OpenGL/OpenGL.h>  // CGLGetCurrentContext, for the display link's display
#include <math.h>
#include <pthread.h>
#include <fcntl.h>
#include <os/lock.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "glmetal.h"
#include "heap.h"
#include "hle.h"
#include "joblog.h"

__attribute__((weak)) void gl_ctx_set(int);  // GLECTX cache in opengl32.c; stubbed for the test links

enum { HDR = 16, MAGIC = 0x484c4453 /* "SDLH" */ };
enum { K_OPAQUE, K_SURFACE, K_FORMAT, K_PALETTE };

static os_unfair_lock LOCK = OS_UNFAIR_LOCK_INIT;

typedef struct { uintptr_t key; uint32_t val; } Slot;
static Slot *MAP;
static size_t MAP_CAP, MAP_USED;

static Slot *slot_of(uintptr_t key) {
    size_t i = (key >> 4) * 0x9e3779b97f4a7c15ull >> 20;
    for (;; i++) {
        Slot *s = &MAP[i & (MAP_CAP - 1)];
        if (!s->key || s->key == key) return s;
    }
}

static uint32_t map_get(uintptr_t key) { return MAP ? slot_of(key)->val : 0; }  // lock held

static uint32_t lookup(void *h) {
    os_unfair_lock_lock(&LOCK);
    uint32_t g = map_get((uintptr_t)h);
    os_unfair_lock_unlock(&LOCK);
    return g;
}

static void map_put(uintptr_t key, uint32_t val) {
    if (2 * (MAP_USED + 1) > MAP_CAP) {
        Slot *old = MAP;
        size_t n = MAP_CAP;
        MAP_CAP = n ? 2 * n : 1024;
        MAP = calloc(MAP_CAP, sizeof *MAP);
        MAP_USED = 0;
        for (size_t i = 0; i < n; i++)
            if (old[i].val) *slot_of(old[i].key) = old[i], MAP_USED++;
        free(old);
    }
    Slot *s = slot_of(key);
    if (!s->key) MAP_USED++;
    *s = (Slot){key, val};
}

static uint32_t handle_of(void *h, int kind, uint32_t size, int *made) {
    if (!h) return 0;
    os_unfair_lock_lock(&LOCK);
    uint32_t g = map_get((uintptr_t)h);
    *made = !g;
    if (!g) {
        uint32_t b = heap_calloc(1, HDR + size);
        if (!b) { fprintf(stderr, "sdl2: guest heap exhausted\n"); exit(6); }
        wr32(b, MAGIC), wr32(b + 4, kind), wr64(b + 8, (uintptr_t)h);
        g = b + HDR;
        map_put((uintptr_t)h, g);
    }
    os_unfair_lock_unlock(&LOCK);
    return g;
}

static int is_handle(uint32_t g, int kind) {  // kind -1: any
    return g >= HEAP_LO + HDR && heap_owns(g - HDR) && rd32(g - HDR) == MAGIC && (kind < 0 || (int)rd32(g - 12) == kind);
}

uint32_t sdl_handle(void *h) {
    int made;
    return handle_of(h, K_OPAQUE, 0, &made);
}

void *sdl_host_or_null(uint32_t g) { return is_handle(g, -1) ? (void *)(uintptr_t)rd64(g - 8) : NULL; }

void *sdl_host(uint32_t g) {
    if (g && !is_handle(g, -1)) { fprintf(stderr, "sdl2: %#x is not an SDL handle\n", g); exit(5); }
    return sdl_host_or_null(g);
}

uint32_t sdl_guest_str(uint32_t *buf, const char *s) {
    if (!s) return 0;
    uint32_t n = strlen(s) + 1;
    if (!*buf || heap_size(*buf) < n) *buf = heap_realloc(*buf, n);
    memcpy(P(*buf), s, n);
    return *buf;
}

static uint32_t gaddr(const void *p) {  // guest address of a host pointer into guest memory (NULL: 0)
    return p ? (uint32_t)((const uint8_t *)p - MEM) : 0;
}
static int in_guest(const void *p) { return (const uint8_t *)p >= MEM && (const uint8_t *)p < MEM + (1ull << 32); }

static uint32_t palette_guest(SDL_Palette *p) {
    int made;
    uint32_t g = handle_of(p, K_PALETTE, G_SDL_Palette_SIZE, &made);
    if (!g) return 0;
    uint32_t colors = rd32(g + G_SDL_Palette_colors);
    if ((int)rd32(g + G_SDL_Palette_ncolors) != p->ncolors || !colors)
        colors = heap_realloc(colors, 4 * p->ncolors);  // SDL_Color: 4 bytes on both sides
    memcpy(P(colors), p->colors, 4 * p->ncolors);
    wr32(g + G_SDL_Palette_ncolors, p->ncolors);
    wr32(g + G_SDL_Palette_colors, colors);
    wr32(g + G_SDL_Palette_version, p->version);
    wr32(g + G_SDL_Palette_refcount, p->refcount);
    return g;
}

static uint32_t format_guest(SDL_PixelFormat *f) {
    int made;
    uint32_t g = handle_of(f, K_FORMAT, G_SDL_PixelFormat_SIZE, &made);
    if (!g) return 0;
    wr32(g + G_SDL_PixelFormat_format, f->format);
    wr32(g + G_SDL_PixelFormat_palette, palette_guest(f->palette));
    _Static_assert(G_SDL_PixelFormat_refcount - G_SDL_PixelFormat_BitsPerPixel ==
                   offsetof(SDL_PixelFormat, refcount) - offsetof(SDL_PixelFormat, BitsPerPixel), "SDL_PixelFormat");
    memcpy(P(g + G_SDL_PixelFormat_BitsPerPixel), &f->BitsPerPixel,
           G_SDL_PixelFormat_refcount - G_SDL_PixelFormat_BitsPerPixel);
    wr32(g + G_SDL_PixelFormat_refcount, f->refcount);
    return g;
}

void sdl_surface_sync(SDL_Surface *s) {
    if (!s) return;
    uint32_t g = lookup(s);
    if (!g) return;
    wr32(g + G_SDL_Surface_flags, s->flags);
    wr32(g + G_SDL_Surface_format, format_guest(s->format));
    wr32(g + G_SDL_Surface_w, s->w);
    wr32(g + G_SDL_Surface_h, s->h);
    wr32(g + G_SDL_Surface_pitch, s->pitch);
    wr32(g + G_SDL_Surface_pixels, gaddr(s->pixels));
    wr32(g + G_SDL_Surface_locked, s->locked);
    memcpy(P(g + G_SDL_Surface_clip_rect), &s->clip_rect, sizeof s->clip_rect);
    wr32(g + G_SDL_Surface_refcount, s->refcount);
}

static SDL_Surface *to_guest_pixels(SDL_Surface *s) {
    if (!s->pixels || in_guest(s->pixels)) return s;
    uint32_t n = (uint32_t)s->pitch * s->h, px = heap_alloc(n);
    SDL_Surface *d = px ? SDL_CreateRGBSurfaceWithFormatFrom(P(px), s->w, s->h, s->format->BitsPerPixel, s->pitch,
                                                              s->format->format) : NULL;
    if (!d) { fprintf(stderr, "sdl2: can't move a %dx%d surface to guest memory: %s\n", s->w, s->h, SDL_GetError()); exit(6); }
    SDL_LockSurface(s);
    memcpy(P(px), s->pixels, n);
    SDL_UnlockSurface(s);
    if (s->format->palette) SDL_SetSurfacePalette(d, s->format->palette);
    Uint32 key;
    if (!SDL_GetColorKey(s, &key)) SDL_SetColorKey(d, SDL_TRUE, key);
    SDL_BlendMode blend;
    Uint8 r, gr, b, a;
    SDL_GetSurfaceBlendMode(s, &blend), SDL_SetSurfaceBlendMode(d, blend);
    SDL_GetSurfaceColorMod(s, &r, &gr, &b), SDL_SetSurfaceColorMod(d, r, gr, b);
    SDL_GetSurfaceAlphaMod(s, &a), SDL_SetSurfaceAlphaMod(d, a);
    SDL_SetClipRect(d, &s->clip_rect);
    d->userdata = (void *)(uintptr_t)px;
    SDL_FreeSurface(s);
    return d;
}

uint32_t sdl_surface_guest(SDL_Surface *s) {
    if (!s) return 0;
    s = to_guest_pixels(s);
    int made;
    uint32_t g = handle_of(s, K_SURFACE, G_SDL_Surface_SIZE, &made);
    sdl_surface_sync(s);
    return g;
}

SDL_Surface *sdl_surface_host(uint32_t g) {
    if (g && !is_handle(g, K_SURFACE)) { fprintf(stderr, "sdl2: %#x is not an SDL_Surface\n", g); exit(5); }
    return sdl_host_or_null(g);
}

HOST_CDECL(SDL2, SDL_FreeSurface) {  // void SDL_FreeSurface(SDL_Surface *surface)
    uint32_t g = ARG(0);
    SDL_Surface *s = sdl_surface_host(g);
    if (!s) return;
    if (s->refcount > 1) {
        SDL_FreeSurface(s);
        return sdl_surface_sync(s);
    }
    uint32_t px = (uint32_t)(uintptr_t)s->userdata;
    os_unfair_lock_lock(&LOCK);
    map_put((uintptr_t)s, 0);
    os_unfair_lock_unlock(&LOCK);
    wr32(g - HDR, 0);
    heap_free(g - HDR);
    SDL_FreeSurface(s);
    heap_free(px);
}

__attribute__((constructor)) static void sdl_hints(void) {
    SDL_SetHintWithPriority(SDL_HINT_VIDEO_MAC_FULLSCREEN_SPACES, "0", SDL_HINT_DEFAULT);
    SDL_SetHintWithPriority("SDL_MAC_PRESS_AND_HOLD", "0", SDL_HINT_DEFAULT);
}

HOST_CDECL(SDL2, SDL_SetWindowFullscreen) {  // int SDL_SetWindowFullscreen(SDL_Window *window, Uint32 flags)
    SDL_Window *w = sdl_host(ARG(0));
    uint32_t flags = ARG(1);
    if (flags & SDL_WINDOW_FULLSCREEN) {
        flags |= SDL_WINDOW_FULLSCREEN_DESKTOP;
        int ww, wh, cur = SDL_GetWindowDisplayIndex(w);
        SDL_DisplayMode m;
        SDL_GetWindowSize(w, &ww, &wh);
        if (SDL_GetDesktopDisplayMode(cur, &m) == 0 && (m.w != ww || m.h != wh))
            for (int d = 0; d < SDL_GetNumVideoDisplays(); d++)
                if (SDL_GetDesktopDisplayMode(d, &m) == 0 && m.w == ww && m.h == wh) {
                    SDL_SetWindowPosition(w, SDL_WINDOWPOS_CENTERED_DISPLAY(d), SDL_WINDOWPOS_CENTERED_DISPLAY(d));
                    break;
                }
    }
    ret_i32(c, (uint32_t)SDL_SetWindowFullscreen(w, flags));
}

static int fitting_mode(int display, int i, SDL_DisplayMode *out) {  // host index of guest mode i, or -1
    SDL_DisplayMode desk, m;
    if (SDL_GetDesktopDisplayMode(display, &desk) < 0) return SDL_GetDisplayMode(display, i, out) < 0 ? -1 : i;
    for (int j = 0, n = SDL_GetNumDisplayModes(display); j < n; j++)
        if (SDL_GetDisplayMode(display, j, &m) == 0 && m.w <= desk.w && m.h <= desk.h && i-- == 0)
            return *out = m, j;
    return -1;
}

HOST_CDECL(SDL2, SDL_GetNumDisplayModes) {  // int SDL_GetNumDisplayModes(int displayIndex)
    int d = (int)ARG(0), n = SDL_GetNumDisplayModes(d), count = 0;
    SDL_DisplayMode m;
    while (count < n && fitting_mode(d, count, &m) >= 0) count++;
    ret_i32(c, (uint32_t)(n < 0 ? n : count));
}

HOST_CDECL(SDL2, SDL_GetDisplayMode) {  // int SDL_GetDisplayMode(int displayIndex, int modeIndex, SDL_DisplayMode *mode)
    SDL_DisplayMode m;
    if (fitting_mode((int)ARG(0), (int)ARG(1), &m) < 0) {
        ret_i32(c, (uint32_t)SDL_SetError("display mode index out of range"));
        return;
    }
    uint32_t g = ARG(2);
    if (g) {
        wr32(g + G_SDL_DisplayMode_format, m.format);
        wr32(g + G_SDL_DisplayMode_w, (uint32_t)m.w);
        wr32(g + G_SDL_DisplayMode_h, (uint32_t)m.h);
        wr32(g + G_SDL_DisplayMode_refresh_rate, (uint32_t)m.refresh_rate);
        wr32(g + G_SDL_DisplayMode_driverdata, sdl_handle(m.driverdata));
    }
    ret_i32(c, 0);
}

static void event_to_guest(SDL_Event *e, uint32_t g) {
    memcpy(P(g), e, G_SDL_Event_SIZE);
    switch (e->type) {
    case SDL_DROPFILE: case SDL_DROPTEXT: case SDL_DROPBEGIN: case SDL_DROPCOMPLETE:
        wr32(g + G_SDL_DropEvent_file, e->drop.file ? guest_strdup(e->drop.file) : 0);
        wr32(g + G_SDL_DropEvent_windowID, e->drop.windowID);
        SDL_free(e->drop.file);
        break;
    case SDL_TEXTEDITING_EXT: {
        static uint32_t buf;
        wr32(g + G_SDL_TextEditingExtEvent_text, sdl_guest_str(&buf, e->editExt.text));
        wr32(g + G_SDL_TextEditingExtEvent_start, e->editExt.start);
        wr32(g + G_SDL_TextEditingExtEvent_length, e->editExt.length);
        SDL_free(e->editExt.text);
        break;
    }
    case SDL_SYSWMEVENT:
        wr32(g + G_SDL_SysWMEvent_msg, 0);  // host window-system messages mean nothing to the guest
        break;
    default:
        if (e->type >= SDL_USEREVENT && e->type <= SDL_LASTEVENT) {
            wr32(g + G_SDL_UserEvent_data1, sdl_handle(e->user.data1));
            wr32(g + G_SDL_UserEvent_data2, sdl_handle(e->user.data2));
        }
    }
}

static const struct {
    const char *name;
    SDL_Keycode sym;
    SDL_Scancode sc;
} KEYS[] = {
    {"a", SDLK_a, SDL_SCANCODE_A},        {"b", SDLK_b, SDL_SCANCODE_B},
    {"c", SDLK_c, SDL_SCANCODE_C},        {"d", SDLK_d, SDL_SCANCODE_D},
    {"e", SDLK_e, SDL_SCANCODE_E},        {"f", SDLK_f, SDL_SCANCODE_F},
    {"g", SDLK_g, SDL_SCANCODE_G},        {"h", SDLK_h, SDL_SCANCODE_H},
    {"i", SDLK_i, SDL_SCANCODE_I},        {"j", SDLK_j, SDL_SCANCODE_J},
    {"k", SDLK_k, SDL_SCANCODE_K},        {"l", SDLK_l, SDL_SCANCODE_L},
    {"m", SDLK_m, SDL_SCANCODE_M},        {"n", SDLK_n, SDL_SCANCODE_N},
    {"o", SDLK_o, SDL_SCANCODE_O},        {"p", SDLK_p, SDL_SCANCODE_P},
    {"q", SDLK_q, SDL_SCANCODE_Q},        {"r", SDLK_r, SDL_SCANCODE_R},
    {"s", SDLK_s, SDL_SCANCODE_S},        {"t", SDLK_t, SDL_SCANCODE_T},
    {"u", SDLK_u, SDL_SCANCODE_U},        {"v", SDLK_v, SDL_SCANCODE_V},
    {"w", SDLK_w, SDL_SCANCODE_W},        {"x", SDLK_x, SDL_SCANCODE_X},
    {"y", SDLK_y, SDL_SCANCODE_Y},        {"z", SDLK_z, SDL_SCANCODE_Z},
    {"1", SDLK_1, SDL_SCANCODE_1},        {"2", SDLK_2, SDL_SCANCODE_2},
    {"3", SDLK_3, SDL_SCANCODE_3},        {"4", SDLK_4, SDL_SCANCODE_4},
    {"5", SDLK_5, SDL_SCANCODE_5},        {"6", SDLK_6, SDL_SCANCODE_6},
    {"7", SDLK_7, SDL_SCANCODE_7},        {"8", SDLK_8, SDL_SCANCODE_8},
    {"9", SDLK_9, SDL_SCANCODE_9},        {"0", SDLK_0, SDL_SCANCODE_0},
    {"space", SDLK_SPACE, SDL_SCANCODE_SPACE},
    {"escape", SDLK_ESCAPE, SDL_SCANCODE_ESCAPE},
    {"enter", SDLK_RETURN, SDL_SCANCODE_RETURN},
    {"tab", SDLK_TAB, SDL_SCANCODE_TAB},
    {"backspace", SDLK_BACKSPACE, SDL_SCANCODE_BACKSPACE},
    {"shift", SDLK_LSHIFT, SDL_SCANCODE_LSHIFT},
    {"ctrl", SDLK_LCTRL, SDL_SCANCODE_LCTRL},
    {"alt", SDLK_LALT, SDL_SCANCODE_LALT},
    {"left", SDLK_LEFT, SDL_SCANCODE_LEFT},
    {"right", SDLK_RIGHT, SDL_SCANCODE_RIGHT},
    {"up", SDLK_UP, SDL_SCANCODE_UP},
    {"down", SDLK_DOWN, SDL_SCANCODE_DOWN},
    {"f1", SDLK_F1, SDL_SCANCODE_F1},      {"f2", SDLK_F2, SDL_SCANCODE_F2},
    {"f3", SDLK_F3, SDL_SCANCODE_F3},      {"f4", SDLK_F4, SDL_SCANCODE_F4},
    {"f5", SDLK_F5, SDL_SCANCODE_F5},      {"f6", SDLK_F6, SDL_SCANCODE_F6},
    {"f7", SDLK_F7, SDL_SCANCODE_F7},      {"f8", SDLK_F8, SDL_SCANCODE_F8},
    {"f9", SDLK_F9, SDL_SCANCODE_F9},      {"f10", SDLK_F10, SDL_SCANCODE_F10},
    {"f11", SDLK_F11, SDL_SCANCODE_F11},   {"f12", SDLK_F12, SDL_SCANCODE_F12},
};

static void scripted_input(void) {
    static const char *next;
    static uint32_t t0, up;  // up: when a pending click's release is due
    if (!t0) {
        t0 = SDL_GetTicks() | 1;
        next = getenv("NOITAFORGE_CLICKS");
    }
    SDL_Window *w = SDL_GL_GetCurrentWindow();
    SDL_Event e = {0};
    e.button.windowID = w ? SDL_GetWindowID(w) : 0;
    e.button.button = SDL_BUTTON_LEFT;
    static int x, y;
    static uint32_t down;  // when a pending click's press is due (the pointer moves there a few frames earlier)
    static uint32_t key_up;
    static SDL_Event key_release;
    if (down) {
        if (SDL_GetTicks() < down) return;
        down = 0;
        e.type = SDL_MOUSEBUTTONDOWN, e.button.x = x, e.button.y = y, e.button.state = SDL_PRESSED, e.button.clicks = 1;
        SDL_PushEvent(&e);
        up = SDL_GetTicks() + 100;
        return;
    }
    if (up) {
        if (SDL_GetTicks() < up) return;
        up = 0;
        e.type = SDL_MOUSEBUTTONUP, e.button.x = x, e.button.y = y;
        SDL_PushEvent(&e);
        return;
    }
    if (key_up) {
        if (SDL_GetTicks() < key_up) return;
        key_up = 0;
        SDL_PushEvent(&key_release);
        return;
    }
    double t;
    char action[16];
    if (!next || !*next || sscanf(next, "%lf:%15[A-Za-z0-9_,]%*[A-Za-z0-9_,]", &t, action) < 2) return;
    if (SDL_GetTicks() - t0 < t * 1000) return;
    next = strchr(next, ';') ? strchr(next, ';') + 1 : "";
    if (strcmp(action, "quit") == 0) {
        e.type = SDL_QUIT;
        SDL_PushEvent(&e);
        return;
    }
    if (sscanf(action, "%d,%d", &x, &y) == 2) {
        e.type = SDL_MOUSEMOTION, e.motion.x = x, e.motion.y = y;
        SDL_PushEvent(&e);
        down = SDL_GetTicks() + 100;  // some widgets (dialog buttons) only take a press they were hovered before
        return;
    }
    // keys: "name" taps, "name,down" holds, "name,up" releases; down+up arrive as one SDL event pair
    char *mode = strchr(action, ',');
    if (mode) *mode++ = 0;
    const typeof(*KEYS) *key = NULL;
    for (size_t i = 0; i < sizeof KEYS / sizeof *KEYS; i++)
        if (!strcmp(KEYS[i].name, action)) key = &KEYS[i];
    if (!key) {
        fprintf(stderr, "[input] unknown key action '%s'\n", action);
        return;
    }
    e.type = 0, e.key.windowID = w ? SDL_GetWindowID(w) : 0, e.key.keysym.sym = key->sym,
    e.key.keysym.scancode = key->sc;
    int hold = mode && !strcmp(mode, "down"), release = mode && !strcmp(mode, "up");
    if (!release) {
        e.type = SDL_KEYDOWN, e.key.state = SDL_PRESSED;
        SDL_PushEvent(&e);
    }
    if (!hold) {
        key_release = e, key_release.type = SDL_KEYUP, key_release.key.state = SDL_RELEASED;
        key_up = SDL_GetTicks() + 60;
    }
}

static void trace_window_event(const SDL_Event *e) {
    SDL_Window *w = SDL_GetWindowFromID(e->window.windowID);
    int ww = 0, wh = 0, dw = 0, dh = 0;
    if (w) SDL_GetWindowSize(w, &ww, &wh), SDL_GL_GetDrawableSize(w, &dw, &dh);
    fprintf(stderr, "[sdl] %u SDL_WINDOWEVENT %d (%d, %d): window %dx%d, drawable %dx%d, flags %#x\n", SDL_GetTicks(),
            e->window.event, e->window.data1, e->window.data2, ww, wh, dw, dh, w ? SDL_GetWindowFlags(w) : 0);
}

HOST_CDECL(SDL2, SDL_PollEvent) {  // int SDL_PollEvent(SDL_Event *event)
    scripted_input();
    SDL_Event e;
    static int trace = -1;
    if (trace < 0) trace = rt_traced("SDL2", "SDL_WINDOWEVENT");
    if (noitaforge_take_exit()) {  // a mod raised noitaforge_exit: SDL_QUIT, the event the close button sends
        memset(&e, 0, sizeof e);  // SDL_QUIT carries no other members; the guest sees a well-formed event
        e.type = SDL_QUIT;
        if (ARG(0)) event_to_guest(&e, ARG(0));
        ret_i32(c, 1);
        return;
    }
    int r = SDL_PollEvent(ARG(0) ? &e : NULL);
    if (r && e.type == SDL_WINDOWEVENT && ARG(0) && trace) trace_window_event(&e);
    if (r && ARG(0)) event_to_guest(&e, ARG(0));
    ret_i32(c, r);
}

static int fps_on(void) {
    static int on = -1;
    if (on < 0) on = getenv("NOITAFORGE_FPS") && strcmp(getenv("NOITAFORGE_FPS"), "0");
    return on;
}

static void count_frame(SDL_Window *w, double work, double cpu) {
    static int frames;
    static uint64_t last, t0;
    static double worst, work_sum, cpu_sum;
    static char title[256];
    if (!fps_on()) return;
    uint64_t now = SDL_GetPerformanceCounter(), hz = SDL_GetPerformanceFrequency();
    if (!last) {
        last = t0 = now;
        return;
    }
    double ms = (now - last) * 1000.0 / hz;
    last = now, frames++;
    work_sum += work, cpu_sum += cpu;
    if (ms > worst) worst = ms;
    double span = (double)(now - t0) / hz;
    if (span < 1) return;
    double fps = frames / span;
    char tel[256];
    lua_telemetry(tel, sizeof tel);
    fprintf(stderr, "[fps] %.1f fps, frame avg %.2f ms, worst %.2f ms, main work %.2f ms, cpu %.2f ms%s%s\n", fps,
            span * 1000 / frames, worst, work_sum / frames, cpu_sum / frames, tel[0] ? ", " : "", tel);
    if (w) {
        const char *cur = SDL_GetWindowTitle(w);
        if (!title[0] || strncmp(cur, title, strlen(title))) {  // the game's own title, before our suffix
            const char *bar = strstr(cur, " | ");
            snprintf(title, sizeof title, "%.*s", bar ? (int)(bar - cur) : (int)strlen(cur), cur);
        }
        char buf[320];
        snprintf(buf, sizeof buf, "%s | %.0f fps, worst %.1f ms", title, fps, worst);
        SDL_SetWindowTitle(w, buf);
    }
    t0 = now, frames = 0, worst = work_sum = cpu_sum = 0;
}

static double now_ms(clockid_t id) {
    struct timespec ts;
    clock_gettime(id, &ts);
    return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"  // CVDisplayLink (deprecated in macOS 15; SDL uses it)
static struct {
    CVDisplayLinkRef link;
    pthread_mutex_t mu;
    pthread_cond_t cv;
    uint64_t ticks, seen;   // display-link callbacks so far; the count at the last swap (both under mu)
    _Atomic int on;         // pace swaps (late mode and the game asked for vsync)
    int dead;               // the last wait timed out: don't wait again until a tick shows up
    double period_ms;       // nominal refresh period
    int display;            // the window's display index the link follows
    uint64_t swaps, waits, timeouts;
} PACE = {.mu = PTHREAD_MUTEX_INITIALIZER, .cv = PTHREAD_COND_INITIALIZER, .display = -1};

static CVReturn pace_tick(CVDisplayLinkRef l, const CVTimeStamp *now, const CVTimeStamp *out, CVOptionFlags in,
                          CVOptionFlags *outf, void *ctx) {
    (void)l, (void)now, (void)out, (void)in, (void)outf, (void)ctx;
    pthread_mutex_lock(&PACE.mu);
    PACE.ticks++;
    pthread_cond_signal(&PACE.cv);
    pthread_mutex_unlock(&PACE.mu);
    return kCVReturnSuccess;
}

static void pace_follow(void) {
    CGLContextObj ctx = CGLGetCurrentContext();
    if (ctx) CVDisplayLinkSetCurrentCGDisplayFromOpenGLContext(PACE.link, ctx, CGLGetPixelFormat(ctx));
    CVTime p = CVDisplayLinkGetNominalOutputVideoRefreshPeriod(PACE.link);
    PACE.period_ms = !(p.flags & kCVTimeIsIndefinite) && p.timeScale && p.timeValue
                         ? 1000.0 * (double)p.timeValue / (double)p.timeScale : 1000.0 / 60;
}

static int pace_start(void) {
    if (!PACE.link) {
        if (CVDisplayLinkCreateWithActiveCGDisplays(&PACE.link) != kCVReturnSuccess) return PACE.link = NULL, -1;
        CVDisplayLinkSetOutputCallback(PACE.link, pace_tick, NULL);
        pace_follow();
        if (CVDisplayLinkStart(PACE.link) != kCVReturnSuccess) {  // release it, so the next call tries again
            CVDisplayLinkRelease(PACE.link);
            return PACE.link = NULL, -1;
        }
    }
    pthread_mutex_lock(&PACE.mu);
    PACE.seen = PACE.ticks;
    pthread_mutex_unlock(&PACE.mu);
    PACE.on = 1;
    return 0;
}

static void pace_wait(SDL_Window *w) {
    if ((++PACE.swaps & 63) == 0) {  // the window may have moved to another display
        int d = SDL_GetWindowDisplayIndex(w);
        if (d != PACE.display) PACE.display = d, pace_follow();
    }
    pthread_mutex_lock(&PACE.mu);
    if (PACE.ticks != PACE.seen) PACE.dead = 0;
    else if (!PACE.dead) {
        PACE.waits++;
        double limit = 3 * PACE.period_ms, t0 = now_ms(CLOCK_MONOTONIC_RAW), left;
        while (PACE.ticks == PACE.seen && (left = limit - (now_ms(CLOCK_MONOTONIC_RAW) - t0)) > 0) {
            struct timespec ts = {(time_t)(left / 1000), (long)(fmod(left, 1000) * 1e6)};
            pthread_cond_timedwait_relative_np(&PACE.cv, &PACE.mu, &ts);
        }
        if (PACE.ticks == PACE.seen) {
            PACE.dead = 1;
            if (PACE.timeouts++ % 100 == 0)
                fprintf(stderr, "[vsync] no display tick in %.0f ms: unpaced until the next one (%llu times so far)\n",
                        limit, (unsigned long long)PACE.timeouts);
        }
    }
    PACE.seen = PACE.ticks;
    pthread_mutex_unlock(&PACE.mu);
}
#pragma clang diagnostic pop

HOST_CDECL(SDL2, SDL_GL_SetSwapInterval) {  // int SDL_GL_SetSwapInterval(int interval)
    static const char *mode;
    if (!mode) {
        const char *e = getenv("NOITAFORGE_VSYNC");
        mode = e && !strcmp(e, "sdl") ? "sdl" : "late";
        if (e && *e && strcmp(e, "sdl") && strcmp(e, "late"))
            fprintf(stderr, "[vsync] unknown NOITAFORGE_VSYNC=%s (late or sdl): using late\n", e);
    }
    int want = (int)ARG(0), r;
    PACE.on = 0;
    if (gl_backend_metal) {
        r = 0;  // pacing is ours; there is no GL swap interval to set
        if (want > 0 && !strcmp(mode, "late")) pace_start();
    } else if (want > 0 && !strcmp(mode, "late")) {
        r = SDL_GL_SetSwapInterval(0);
        if (r == 0 && pace_start() < 0) r = SDL_GL_SetSwapInterval(want);
    } else {
        r = SDL_GL_SetSwapInterval(want);
    }
    fprintf(stderr, "[vsync] game asked for %d, mode %s: SDL interval %d (r=%d), paced here %s (%.2f ms)\n", want,
            mode, SDL_GL_GetSwapInterval(), r, PACE.on ? "yes" : "no", PACE.period_ms);
    ret_i32(c, (uint32_t)(int32_t)r);
}

HOST_CDECL(SDL2, SDL_GL_CreateContext) {  // SDL_GLContext SDL_GL_CreateContext(SDL_Window * window)
    SDL_Window *w = sdl_host(ARG(0));
    void *ctx = gl_backend_metal ? gl_metal_create_context(SDL_GetWindowTitle(w)) : (void *)SDL_GL_CreateContext(w);
    if (ctx && gl_ctx_set) gl_ctx_set(1);  // GLECTX: the cache may answer GL_CTX from here (read is flag-gated)
    fprintf(stderr, "[noitaforge] SDL_GL_CreateContext metal=%d title='%s' ctx=%p\n", gl_backend_metal,
            SDL_GetWindowTitle(w), ctx);
    ret_i32(c, ctx ? sdl_handle(ctx) : 0);
}

HOST_CDECL(SDL2, SDL_GL_DeleteContext) {  // void SDL_GL_DeleteContext(SDL_GLContext context)
    SDL_GLContext ctx = (SDL_GLContext)sdl_host(ARG(0));
    if (gl_ctx_set) gl_ctx_set(0);  // GLECTX: gone before the delete, so no GL_CTX reads the cache while it dies
    if (gl_backend_metal) gl_metal_destroy_context();  // mirrors CreateContext; no generated thunk ever had this
    else SDL_GL_DeleteContext(ctx);
}

HOST_CDECL(SDL2, SDL_GL_SetAttribute) {  // int SDL_GL_SetAttribute(SDL_GLattr attr, int value)
    if (gl_backend_metal) {
        ret_i32(c, 0);  // no GL attributes apply to the Metal backend
        return;
    }
    ret_i32(c, (uint32_t)SDL_GL_SetAttribute((SDL_GLattr)ARG(0), (int)ARG(1)));
}

HOST_CDECL(SDL2, SDL_GL_SwapWindow) {  // void SDL_GL_SwapWindow(SDL_Window *window)
    static int fd = -2;
    static double wall0, cpu0;
    if (fd == -2) {
        const char *path = getenv("NOITAFORGE_FRAMELOG");
        fd = path && *path ? open(path, O_WRONLY | O_CREAT | O_APPEND, 0644) : -1;
    }
    int timed = fd >= 0 || fps_on();
    double wall = 0, cpu = 0;
    if (timed) wall = now_ms(CLOCK_MONOTONIC_RAW), cpu = now_ms(CLOCK_THREAD_CPUTIME_ID);
    SDL_Window *w = sdl_host(ARG(0));
    uint64_t j0 = joblog_on ? joblog_now() : 0;
    if (PACE.on) pace_wait(w);  // inside the timed span: swap_ms includes the wait, as it does SDL's
    if (gl_backend_metal) gl_metal_present();
    else SDL_GL_SwapWindow(w);
    if (joblog_on) joblog_frame(j0, joblog_now());
    if (!timed) return;
    double after = now_ms(CLOCK_MONOTONIC_RAW), after_cpu = now_ms(CLOCK_THREAD_CPUTIME_ID);
    count_frame(w, wall0 ? wall - wall0 : 0, wall0 ? cpu - cpu0 : 0);
    if (fd >= 0 && wall0) {
        char line[64];
        int n = snprintf(line, sizeof line, "f %.3f %.3f %.3f\n", wall - wall0, cpu - cpu0, after - wall);
        if (write(fd, line, n) < 0) close(fd), fd = -1;
    }
    wall0 = after, cpu0 = after_cpu;
}
