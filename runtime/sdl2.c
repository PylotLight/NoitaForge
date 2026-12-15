#include "sdl2.h"

#include <CoreVideo/CoreVideo.h>
#include <OpenGL/OpenGL.h>  // CGLGetCurrentContext, for the display link's display
#include <math.h>
#include <pthread.h>
#include <fcntl.h>
#include <os/lock.h>
#include <stddef.h>
#include <stdio.h>
#include <strings.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "glmetal.h"
#include "rt.h"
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

// NOITAFORGE_CLICKS / NOITAFORGE_KEYS log their own traffic: what was pushed, and what the game's
// event loop took back out ("guest polled"). The gate's launcher step greps for the first press
// line to assert a scripted click was delivered to the game instead of only checking the exit code.
static int scripted_logged(void) {
    static int on;  // rechecked until set, so a late setenv (sdltest) still arms logging
    if (!on) {
        const char *c = getenv("NOITAFORGE_CLICKS"), *k = getenv("NOITAFORGE_KEYS");
        on = (c && *c) || (k && *k);
    }
    return on;
}

static void push_scripted(SDL_Event *e) {
    SDL_PushEvent(e);
    if (!scripted_logged()) return;
    switch (e->type) {
    case SDL_MOUSEMOTION:
        fprintf(stderr, "[input] push motion (%d,%d) windowID %u\n", e->motion.x, e->motion.y, e->motion.windowID);
        break;
    case SDL_MOUSEBUTTONDOWN:
        fprintf(stderr, "[input] push press (%d,%d) windowID %u%s\n", e->button.x, e->button.y, e->button.windowID,
                e->button.windowID ? "" : " (no current window)");
        break;
    case SDL_MOUSEBUTTONUP:
        fprintf(stderr, "[input] push release (%d,%d) windowID %u\n", e->button.x, e->button.y, e->button.windowID);
        break;
    case SDL_KEYDOWN: case SDL_KEYUP: {
        const char *name = SDL_GetKeyName(e->key.keysym.sym);
        fprintf(stderr, "[input] push %s %s (scancode %d, sym %d) windowID %u\n",
                e->type == SDL_KEYDOWN ? "keydown" : "keyup", name && *name ? name : "?",
                (int)e->key.keysym.scancode, (int)e->key.keysym.sym, e->key.windowID);
        break;
    }
    case SDL_QUIT:
        fprintf(stderr, "[input] push quit\n");
        break;
    default:
        break;
    }
}

// Scripted key names resolve to both a scancode and a keycode, so a guest checking either field
// sees the key. SDL's own name tables cover most names ("A", "Space", "Return", "F1"); the alias
// pass covers the modifier spellings whose SDL names contain a space or differ ("Left Shift").
static int resolve_key_name(const char *name, SDL_Keycode *sym, SDL_Scancode *scan) {
    static const struct { const char *want, *sdl; } aliases[] = {
        {"LSHIFT", "Left Shift"}, {"RShift", "Right Shift"}, {"L_SHIFT", "Left Shift"}, {"R_SHIFT", "Right Shift"},
        {"LCTRL", "Left Ctrl"}, {"RCTRL", "Right Ctrl"}, {"L_CONTROL", "Left Ctrl"}, {"R_CONTROL", "Right Ctrl"},
        {"LALT", "Left Alt"}, {"RALT", "Right Alt"}, {"ENTER", "Return"}, {"ESC", "Escape"},
    };
    if (!name || !*name) return 0;
    const char *probe = name;
    if (!strncasecmp(probe, "SDLK_", 5)) probe += 5;
    for (size_t i = 0; i < sizeof aliases / sizeof *aliases; i++)
        if (!strcasecmp(probe, aliases[i].want)) probe = aliases[i].sdl;
    SDL_Scancode sc = SDL_GetScancodeFromName(probe);
    SDL_Keycode kc = SDL_GetKeyFromName(probe);
    if (sc == SDL_SCANCODE_UNKNOWN) sc = SDL_GetScancodeFromKey(kc);
    if (!kc) kc = SDL_GetKeyFromScancode(sc);
    if (!kc && sc == SDL_SCANCODE_UNKNOWN) return 0;
    *sym = kc, *scan = sc;
    return 1;
}

static SDL_Event key_event(Uint32 type, Uint32 windowID, SDL_Keycode sym, SDL_Scancode scan) {
    SDL_Event e = {0};
    e.key.type = type;
    e.key.state = type == SDL_KEYDOWN ? SDL_PRESSED : SDL_RELEASED;
    e.key.repeat = 0;
    e.key.windowID = windowID;
    e.key.keysym.scancode = scan;
    e.key.keysym.sym = sym;
    e.key.keysym.mod = 0;
    return e;
}

// Delayed scripted events, fired one per SDL_PollEvent call, due events before new script
// entries (the order the click press/release pair always had). `follow` is queued when the
// event fires (a click's release, 100 ms after its press actually fired).
typedef struct { uint32_t due; SDL_Event e, follow; int has_follow; } Delayed;
static Delayed delayed[16];
static int ndelayed;

static void queue_delayed(const SDL_Event *e, uint32_t due, const SDL_Event *follow) {
    if (ndelayed == 16) {
        if (scripted_logged()) fprintf(stderr, "[input] scripted queue full, dropping an event\n");
        return;
    }
    delayed[ndelayed++] = (Delayed){due, *e, follow ? *follow : (SDL_Event){0}, follow != NULL};
}

static const char *advance_entry(const char *s) { return strchr(s, ';') ? strchr(s, ';') + 1 : ""; }

// Peek at a script source's next entry without consuming it (the two sources merge by time).
// The action class must include digits: "20:639,352" is a click, "50:quit" is a quit. Without
// 0-9 in the class the click actions never parse and only quit ever fires (the delivery gap).
// ':' and '_' join the class for key actions ("30:key:A", "32:keydown:L_SHIFT") without
// changing any existing action.
static int peek_entry(const char *s, double *t, char *action, size_t cap) {
    (void)cap;
    return s && *s && sscanf(s, "%lf:%47[A-Za-z0-9_,:]", t, action) == 2;
}

static void fire_key(const char *name, int mode, Uint32 windowID) {  // mode: 0 tap, 1 down, 2 up
    SDL_Keycode sym;
    SDL_Scancode scan;
    if (!resolve_key_name(name, &sym, &scan)) {
        if (scripted_logged()) fprintf(stderr, "[input] ignored unknown key '%s'\n", name);
        return;
    }
    if (mode == 2) {
        SDL_Event up = key_event(SDL_KEYUP, windowID, sym, scan);
        push_scripted(&up);
        return;
    }
    SDL_Event down = key_event(SDL_KEYDOWN, windowID, sym, scan);
    push_scripted(&down);
    if (!mode) {  // a tap releases 100 ms later, the same shape as a click
        SDL_Event up = key_event(SDL_KEYUP, windowID, sym, scan);
        queue_delayed(&up, SDL_GetTicks() + 100, NULL);
    }
}

static void fire_action(char *action, int from_keys, Uint32 windowID) {
    if (strcmp(action, "quit") == 0) {
        SDL_Event e = {0};
        e.type = SDL_QUIT;
        push_scripted(&e);
        return;
    }
    const char *kname = NULL;
    int mode = 0;
    if (!strncmp(action, "keydown:", 8)) kname = action + 8, mode = 1;
    else if (!strncmp(action, "keyup:", 6)) kname = action + 6, mode = 2;
    else if (!strncmp(action, "key:", 4)) kname = action + 4;
    else if (from_keys) kname = action;  // NOITAFORGE_KEYS entries are bare names
    if (kname) {
        char *suffix = strrchr(kname, ':');
        if (suffix && !strcmp(suffix + 1, "up")) *suffix = 0, mode = 2;
        else if (suffix && !strcmp(suffix + 1, "down")) *suffix = 0, mode = 1;
        fire_key(kname, mode, windowID);
        return;
    }
    int x, y;
    if (sscanf(action, "%d,%d", &x, &y) != 2) {
        if (scripted_logged()) fprintf(stderr, "[input] ignored scripted action '%s'\n", action);
        return;  // not "x,y" and not a key action: nothing to do
    }
    SDL_Event e = {0};
    e.button.windowID = windowID;
    e.button.button = SDL_BUTTON_LEFT;
    e.type = SDL_MOUSEMOTION, e.motion.x = x, e.motion.y = y;
    push_scripted(&e);
    // some widgets (dialog buttons) only take a press they were hovered before: the press
    // follows the motion by 100 ms, its release by another 100 ms.
    e.type = SDL_MOUSEBUTTONDOWN, e.button.x = x, e.button.y = y, e.button.state = SDL_PRESSED, e.button.clicks = 1;
    SDL_Event rel = {0};
    rel.button.windowID = windowID, rel.button.button = SDL_BUTTON_LEFT;
    rel.type = SDL_MOUSEBUTTONUP, rel.button.x = x, rel.button.y = y;
    queue_delayed(&e, SDL_GetTicks() + 100, &rel);
}

static void scripted_input(void) {
    static const char *next_clicks, *next_keys;
    static int clicks_read, keys_read;
    static int armed;
    static uint32_t t0;
    if (!armed) {
        /* An armed flag, not t0 != 0: t0 = SDL_GetTicks() | 1 made t0 one past
         * an even first tick and the unsigned SDL_GetTicks() - t0 then wrapped
         * to 2^32-1 on that same call, firing the first scripted action
         * instantly (poc/audio pass 9a: native boots faster than fmod, so the
         * first-poll parity shifted). */
        armed = 1;
        t0 = SDL_GetTicks();
    }
    if (!clicks_read && (next_clicks = getenv("NOITAFORGE_CLICKS")) && *next_clicks) {
        clicks_read = 1;
        if (scripted_logged()) fprintf(stderr, "[input] scripted clicks armed: '%s'\n", next_clicks);
    }
    if (!keys_read && (next_keys = getenv("NOITAFORGE_KEYS")) && *next_keys) {
        keys_read = 1;
        if (scripted_logged()) fprintf(stderr, "[input] scripted keys armed: '%s'\n", next_keys);
    }
    if (ndelayed) {
        if (SDL_GetTicks() < delayed[0].due) return;
        Delayed d = delayed[0];
        memmove(delayed, delayed + 1, --ndelayed * sizeof *delayed);
        push_scripted(&d.e);
        if (d.has_follow) queue_delayed(&d.follow, SDL_GetTicks() + 100, NULL);
        return;
    }
    double tc = 0, tk = 0;
    char ac[48], ak[48];
    int hc = peek_entry(next_clicks, &tc, ac, sizeof ac), hk = peek_entry(next_keys, &tk, ak, sizeof ak);
    if (!hc && !hk) return;
    int use_keys = hk && (!hc || tk < tc);  // earlier entry wins; clicks win ties (stable order)
    double t = use_keys ? tk : tc;
    if (SDL_GetTicks() - t0 < t * 1000) return;
    if (use_keys) next_keys = advance_entry(next_keys);
    else next_clicks = advance_entry(next_clicks);
    SDL_Window *w = SDL_GL_GetCurrentWindow();
    fire_action(use_keys ? ak : ac, use_keys, w ? SDL_GetWindowID(w) : 0);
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
    if (r && scripted_logged() && (e.type == SDL_KEYDOWN || e.type == SDL_KEYUP)) {
        const char *name = SDL_GetKeyName(e.key.keysym.sym);
        fprintf(stderr, "[input] guest polled %s %s (scancode %d, sym %d) windowID %u\n",
                e.type == SDL_KEYDOWN ? "keydown" : "keyup", name && *name ? name : "?",
                (int)e.key.keysym.scancode, (int)e.key.keysym.sym, e.key.windowID);
    } else if (r && scripted_logged() && (e.type == SDL_MOUSEBUTTONDOWN || e.type == SDL_MOUSEBUTTONUP ||
                                          e.type == SDL_MOUSEMOTION || e.type == SDL_QUIT))
        fprintf(stderr, "[input] guest polled %s (%d,%d) windowID %u\n",
                e.type == SDL_QUIT ? "quit" : e.type == SDL_MOUSEMOTION ? "motion"
                                                                        : e.type == SDL_MOUSEBUTTONDOWN ? "press"
                                                                                                       : "release",
                e.type == SDL_MOUSEMOTION ? e.motion.x : e.button.x, e.type == SDL_MOUSEMOTION ? e.motion.y : e.button.y,
                e.type == SDL_QUIT ? 0u : e.button.windowID);
    if (r && ARG(0)) event_to_guest(&e, ARG(0));
    ret_i32(c, r);
}

static int fps_on(void) {
    static int on = -1;
    if (on < 0) on = getenv("NOITAFORGE_FPS") && strcmp(getenv("NOITAFORGE_FPS"), "0");
    return on;
}

/* Per-backend readiness + source word (PR review): a backend whose
 * selector has not resolved yet reads UNKNOWN(pending), never a guessed
 * STUB/GL. The source word never collapses to "fallback": the fallback
 * reason stays in the status snapshot/log, the source is the origin. */
static const char *nf_src_word(int ready, int src) {
    if (!ready) return "pending";
    return src == 1 ? "env" : src == 2 ? "saved" : "default";
}

static void count_frame(SDL_Window *w, double work, double cpu) {
    static int frames;
    static uint64_t last, t0;
    static double worst, work_sum, cpu_sum;
    static char title[256];
    static uint64_t last_title_us;
    (void)last_title_us;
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
    if (fps_on()) {
        char tel[256];
        lua_telemetry(tel, sizeof tel);
        fprintf(stderr, "[fps] %.1f fps, frame avg %.2f ms, worst %.2f ms, main work %.2f ms, cpu %.2f ms%s%s\n", fps,
                span * 1000 / frames, worst, work_sum / frames, cpu_sum / frames, tel[0] ? ", " : "", tel);
    }
    if (w) {
        const char *cur = SDL_GetWindowTitle(w);
        if (!title[0] || strncmp(cur, title, strlen(title))) {  // the game's own title, before our suffix
            const char *bar = strstr(cur, " | ");
            snprintf(title, sizeof title, "%.*s", bar ? (int)(bar - cur) : (int)strlen(cur), cur);
        }
        const NfEnginesStatus *st = nf_engines_read();
        const char *an = !st->audio_ready ? "UNKNOWN" : st->audio == 2 ? "FMOD" : st->audio == 1 ? "NATIVE" : "STUB";
        const char *gn = !st->gfx_ready ? "UNKNOWN" : st->gfx_metal ? "METAL" : "GL";
        char buf[384];
        if (fps_on())
            snprintf(buf, sizeof buf, "%s | A:%s(%s) G:%s(%s) | %.0f fps, worst %.1f ms", title,
                     an, nf_src_word(st->audio_ready, st->audio_source),
                     gn, nf_src_word(st->gfx_ready, st->gfx_source), fps, worst);
        else
            snprintf(buf, sizeof buf, "%s | A:%s(%s) G:%s(%s)", title,
                     an, nf_src_word(st->audio_ready, st->audio_source),
                     gn, nf_src_word(st->gfx_ready, st->gfx_source));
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
    int timed = fd >= 0 || fps_on() || nf_engines_read()->published;  // title readout runs even with FPS off (Pass 57)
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
