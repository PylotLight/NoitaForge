#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "heap.h"
#include "hle.h"
#include "sdl2.h"

const FnEntry FN_TABLE[1];
const int FN_COUNT = 0;
enum { RET_ADDR = 0x0badf000, STACK_TOP = 0x10000000 };

static int fails;
#define CHECK(name, got, want)                                                                        \
    do {                                                                                              \
        uint64_t g_ = (got), w_ = (want);                                                             \
        printf("%-36s %s got %#llx want %#llx\n", name, g_ == w_ ? "ok  " : "FAIL", g_, w_);         \
        fails += g_ != w_;                                                                            \
    } while (0)

static uint32_t popped;
static uint32_t call(CPU *c, const char *name, int n, const uint32_t *args) {
    uint32_t top = c->esp;
    for (int i = n - 1; i >= 0; i--) { c->esp -= 4; wr32(c->esp, args[i]); }
    c->esp -= 4;
    wr32(c->esp, RET_ADDR);
    guest_call(c, rt_thunk("SDL2.dll", name));
    popped = c->esp - (top - 4 * n - 4);
    c->esp = top;
    return c->eax;
}
#define SDL(name, ...) call(&c, name, sizeof((uint32_t[]){__VA_ARGS__}) / 4, (uint32_t[]){__VA_ARGS__})
#define SDL0(name) call(&c, name, 0, NULL)

static int exit_requested;
void lua_telemetry(char *out, size_t n) {
    if (n) out[0] = 0;
}
int noitaforge_take_exit(void) {
    int was = exit_requested;
    exit_requested = 0;
    return was;
}

static uint32_t gs(const char *s) { return guest_strdup(s); }
static int gstreq(uint32_t p, const char *s) { return p && !strcmp((char *)P(p), s); }

int main(void) {
    rt_init();
    CPU c = {.esp = STACK_TOP, .fpu_cw = 0x27f};

    uint32_t ver = heap_calloc(1, 4);
    SDL("SDL_GetVersion", ver);
    SDL_version hv;
    SDL_GetVersion(&hv);
    CHECK("GetVersion major", rd8(ver), hv.major);
    CHECK("GetVersion minor", rd8(ver + 1), hv.minor);
    CHECK("GetVersion patch", rd8(ver + 2), hv.patch);
    CHECK("GetVersion is 2.x", rd8(ver), 2);
    CHECK("cdecl: pops only the return", popped, 4);
    uint32_t t0 = SDL0("SDL_GetTicks");
    SDL("SDL_Delay", 30);
    uint32_t t1 = SDL0("SDL_GetTicks"), host = SDL_GetTicks();
    CHECK("GetTicks advances over Delay(30)", t1 - t0 >= 30 && t1 - t0 < 1000, 1);
    CHECK("GetTicks matches host", host - t1 <= 1, 1);

    CHECK("Init(EVENTS)", SDL("SDL_Init", SDL_INIT_EVENTS), 0);

    SDL_SetError("boom %d", 42);
    CHECK("GetError: guest string", gstreq(SDL0("SDL_GetError"), "boom 42"), 1);
    CHECK("GetKeyName(SDLK_a)", gstreq(SDL("SDL_GetKeyName", SDLK_a), "A"), 1);

    uint32_t s = SDL("SDL_CreateRGBSurface", 0, 33, 7, 32, 0xff0000, 0xff00, 0xff, 0xff000000);
    CHECK("CreateRGBSurface: mirror", s != 0, 1);
    CHECK("  w", rd32(s + G_SDL_Surface_w), 33);
    CHECK("  h", rd32(s + G_SDL_Surface_h), 7);
    CHECK("  pitch", rd32(s + G_SDL_Surface_pitch), 132);
    uint32_t px = rd32(s + G_SDL_Surface_pixels), fmt = rd32(s + G_SDL_Surface_format);
    CHECK("  pixels in guest heap", heap_owns(px), 1);
    CHECK("  format BytesPerPixel", rd8(fmt + G_SDL_PixelFormat_BytesPerPixel), 4);
    CHECK("  format Rmask", rd32(fmt + G_SDL_PixelFormat_Rmask), 0xff0000);
    CHECK("  format Ashift", rd8(fmt + G_SDL_PixelFormat_Ashift), 24);
    CHECK("  clip_rect.w", rd32(s + G_SDL_Surface_clip_rect + 8), 33);
    CHECK("  host surface shares pixels", sdl_surface_host(s)->pixels == P(px), 1);
    CHECK("LockSurface", SDL("SDL_LockSurface", s), 0);
    CHECK("  mirror locked", rd32(s + G_SDL_Surface_locked), 1);
    SDL("SDL_UnlockSurface", s);
    CHECK("  mirror unlocked", rd32(s + G_SDL_Surface_locked), 0);
    uint32_t key = heap_alloc(4);
    CHECK("GetColorKey: none", SDL("SDL_GetColorKey", s, key), (uint32_t)-1);

    uint32_t gpx = heap_calloc(16 * 4, 4);
    for (int i = 0; i < 16; i++) wr32(gpx + 4 * i, 0xff000000u | i * 0x010203);
    uint32_t src = SDL("SDL_CreateRGBSurfaceFrom", gpx, 4, 4, 32, 16, 0xff0000, 0xff00, 0xff, 0xff000000);
    CHECK("CreateRGBSurfaceFrom: guest pixels", rd32(src + G_SDL_Surface_pixels), gpx);
    uint32_t dst_rect = heap_calloc(4, 4);
    wr32(dst_rect, 10), wr32(dst_rect + 4, 2);
    CHECK("UpperBlit", SDL("SDL_UpperBlit", src, 0, s, dst_rect), 0);
    CHECK("  pixel (11,3) in guest memory", rd32(px + 3 * 132 + 11 * 4), 0xff000000u | 5 * 0x010203);
    CHECK("  dstrect clipped w", rd32(dst_rect + 8), 4);

    SDL_Surface *h = SDL_CreateRGBSurface(0, 5, 3, 24, 0xff0000, 0xff00, 0xff, 0);
    ((uint8_t *)h->pixels)[h->pitch * 2 + 3 * 4] = 0x5a;
    char dir[4096];
    snprintf(dir, sizeof dir, "/tmp/noitaforge_sdltest_%d", getpid());
    mkdir(dir, 0755);
    char bmp[4200];
    snprintf(bmp, sizeof bmp, "%s/icon.bmp", dir);
    SDL_SaveBMP(h, bmp);
    SDL_FreeSurface(h);
    if (chdir(dir)) perror(dir);
    uint32_t rw = SDL("SDL_RWFromFile", gs(".\\icon.bmp"), gs("rb"));
    CHECK("RWFromFile: handle", rw != 0 && sdl_host(rw) != NULL, 1);
    uint32_t bs = SDL("SDL_LoadBMP_RW", rw, 1);
    CHECK("LoadBMP_RW: mirror", bs != 0, 1);
    CHECK("  size", rd32(bs + G_SDL_Surface_w) << 8 | rd32(bs + G_SDL_Surface_h), 5 << 8 | 3);
    uint32_t bpx = rd32(bs + G_SDL_Surface_pixels);
    CHECK("  pixels moved to guest heap", heap_owns(bpx), 1);
    CHECK("  pixel content", rd8(bpx + rd32(bs + G_SDL_Surface_pitch) * 2 + 3 * 4), 0x5a);
    unlink(bmp);
    rmdir(dir);
    SDL("SDL_FreeSurface", bs);
    CHECK("FreeSurface: mirror freed", heap_owns(bs - 16), 0);
    CHECK("  guest pixels freed", heap_owns(bpx), 0);
    SDL("SDL_FreeSurface", src);
    CHECK("  guest-owned pixels kept", heap_owns(gpx), 1);
    SDL("SDL_FreeSurface", s);
    SDL("SDL_FreeSurface", 0);

    int marker;
    SDL_Event e = {.user = {.type = SDL_USEREVENT, .code = 7, .data1 = &marker}};
    SDL_PushEvent(&e);
    e = (SDL_Event){.key = {.type = SDL_KEYDOWN, .windowID = 3, .keysym = {.scancode = SDL_SCANCODE_A, .sym = SDLK_a}}};
    SDL_PushEvent(&e);
    uint32_t ev = heap_calloc(1, G_SDL_Event_SIZE);
    CHECK("PollEvent: user", SDL("SDL_PollEvent", ev), 1);
    CHECK("  type", rd32(ev), SDL_USEREVENT);
    CHECK("  code", rd32(ev + G_SDL_UserEvent_code), 7);
    CHECK("  data1 handle -> host pointer", sdl_host(rd32(ev + G_SDL_UserEvent_data1)) == &marker, 1);
    CHECK("  data2 NULL", rd32(ev + G_SDL_UserEvent_data2), 0);
    CHECK("PollEvent: key", SDL("SDL_PollEvent", ev), 1);
    CHECK("  windowID", rd32(ev + G_SDL_KeyboardEvent_windowID), 3);
    CHECK("  keysym.sym", rd32(ev + G_SDL_KeyboardEvent_keysym + 4), SDLK_a);
    CHECK("PollEvent(NULL): empty", SDL("SDL_PollEvent", 0), 0);
    // Cont78: queued event + NULL poll reports 1 without consuming (SDL peek
    // semantics) and must not read the uninitialized event struct — run
    // under NOITAFORGE_MOUSE_TRACE on/off in suites.
    e = (SDL_Event){.key = {.type = SDL_KEYDOWN, .windowID = 5, .keysym = {.scancode = SDL_SCANCODE_C, .sym = SDLK_c}}};
    SDL_PushEvent(&e);
    CHECK("PollEvent(NULL): queued reports", SDL("SDL_PollEvent", 0), 1);
    CHECK("PollEvent(NULL): event intact", SDL("SDL_PollEvent", ev), 1);
    CHECK("  type", rd32(ev), SDL_KEYDOWN);
    CHECK("  keysym.sym", rd32(ev + G_SDL_KeyboardEvent_keysym + 4), SDLK_c);

    e = (SDL_Event){.key = {.type = SDL_KEYDOWN, .windowID = 4, .keysym = {.scancode = SDL_SCANCODE_B, .sym = SDLK_b}}};
    SDL_PushEvent(&e);
    exit_requested = 1;
    CHECK("PollEvent: exit request", SDL("SDL_PollEvent", ev), 1);
    CHECK("  type", rd32(ev), SDL_QUIT);
    CHECK("  request consumed", exit_requested, 0);
    { int g2 = 0; for (int i = 0; i < 8 && !g2; i++) g2 = SDL("SDL_PollEvent", ev);  // cont78: same one-poll lag tolerance as scripted sections below
      CHECK("PollEvent: queue resumes", g2, 1); }
    CHECK("  type", rd32(ev), SDL_KEYDOWN);

    // SDL_PollEvent can lag a just-pushed event by a call (the game polls in a loop, so live
    // delivery is unaffected); drain a few calls per expected scripted event.
    setenv("NOITAFORGE_KEYS", "0:keydown:D;0:keyup:D;0:key:W", 1);
    int got = 0;
    for (int i = 0; i < 8 && !got; i++) got = SDL("SDL_PollEvent", ev);
    CHECK("scripted keydown D", got, 1);
    CHECK("  type", rd32(ev), SDL_KEYDOWN);
    CHECK("  keysym.sym", rd32(ev + G_SDL_KeyboardEvent_keysym + 4), SDLK_d);
    CHECK("  scancode", rd32(ev + G_SDL_KeyboardEvent_keysym), SDL_SCANCODE_D);
    got = 0;
    for (int i = 0; i < 8 && !got; i++) got = SDL("SDL_PollEvent", ev);
    CHECK("scripted keyup D", got, 1);
    CHECK("  type", rd32(ev), SDL_KEYUP);
    CHECK("  keysym.sym", rd32(ev + G_SDL_KeyboardEvent_keysym + 4), SDLK_d);
    got = 0;
    for (int i = 0; i < 8 && !got; i++) got = SDL("SDL_PollEvent", ev);
    CHECK("scripted tap W keydown", got, 1);
    CHECK("  keysym.sym", rd32(ev + G_SDL_KeyboardEvent_keysym + 4), SDLK_w);
    CHECK("scripted tap release pending", SDL("SDL_PollEvent", ev), 0);
    SDL_Delay(150);
    got = 0;
    for (int i = 0; i < 8 && !got; i++) got = SDL("SDL_PollEvent", ev);
    CHECK("scripted tap W keyup", got, 1);
    CHECK("  type", rd32(ev), SDL_KEYUP);
    CHECK("  scancode", rd32(ev + G_SDL_KeyboardEvent_keysym), SDL_SCANCODE_W);

    setenv("NOITAFORGE_CLICKS", "0:10,20", 1);
    got = 0;
    for (int i = 0; i < 8 && !got; i++) got = SDL("SDL_PollEvent", ev);
    CHECK("scripted click motion", got, 1);
    CHECK("  type", rd32(ev), SDL_MOUSEMOTION);
    CHECK("scripted click press pending", SDL("SDL_PollEvent", ev), 0);
    SDL_Delay(150);
    got = 0;
    for (int i = 0; i < 8 && !got; i++) got = SDL("SDL_PollEvent", ev);
    CHECK("scripted click press", got, 1);
    CHECK("  type", rd32(ev), SDL_MOUSEBUTTONDOWN);
    SDL_Delay(150);
    got = 0;
    for (int i = 0; i < 8 && !got; i++) got = SDL("SDL_PollEvent", ev);
    CHECK("scripted click release", got, 1);
    CHECK("  type", rd32(ev), SDL_MOUSEBUTTONUP);
    unsetenv("NOITAFORGE_CLICKS");
    unsetenv("NOITAFORGE_KEYS");

    if (SDL_InitSubSystem(SDL_INIT_VIDEO) == 0) {
        uint32_t m = heap_alloc(G_SDL_DisplayMode_SIZE);
        memset(P(m), 0xcc, G_SDL_DisplayMode_SIZE);  // garbage in, as from an uninitialised local
        SDL_DisplayMode hm;
        SDL_GetDesktopDisplayMode(0, &hm);
        CHECK("GetDesktopDisplayMode", SDL("SDL_GetDesktopDisplayMode", 0, m), 0);
        CHECK("  w", rd32(m + G_SDL_DisplayMode_w), hm.w);
        CHECK("  h", rd32(m + G_SDL_DisplayMode_h), hm.h);
        CHECK("  format", rd32(m + G_SDL_DisplayMode_format), hm.format);
        CHECK("  driverdata handle", sdl_host_or_null(rd32(m + G_SDL_DisplayMode_driverdata)) == hm.driverdata, 1);
        CHECK("GetNumVideoDisplays", SDL0("SDL_GetNumVideoDisplays"), SDL_GetNumVideoDisplays());

        SDL_Window *w = SDL_CreateWindow("sdltest", SDL_WINDOWPOS_CENTERED, SDL_WINDOWPOS_CENTERED, 1280, 720,
                                         SDL_WINDOW_OPENGL);
        SDL_GLContext ctx = w ? SDL_GL_CreateContext(w) : NULL;
        uint32_t gw = sdl_handle(w);
        const uint32_t modes[] = {SDL_WINDOW_FULLSCREEN_DESKTOP, SDL_WINDOW_FULLSCREEN, 0};
        const char *names[] = {"fullscreen desktop", "fullscreen", "windowed"};
        for (int i = 0; w && i < 3; i++) {
            int rw = modes[i] ? hm.w : 1280, rh = modes[i] ? hm.h : 720, dw, dh;
            SDL("SDL_SetWindowSize", gw, rw, rh);
            SDL("SDL_SetWindowFullscreen", gw, modes[i]);
            SDL_PumpEvents();
            SDL_GL_GetDrawableSize(w, &dw, &dh);
            char name[64];
            snprintf(name, sizeof name, "%s: drawable w", names[i]);
            CHECK(name, dw, rw);
            snprintf(name, sizeof name, "%s: drawable h", names[i]);
            CHECK(name, dh, rh);
        }
        if (w && SDL_GetNumVideoDisplays() > 1) {
            int dw, dh;
            SDL_SetWindowPosition(w, SDL_WINDOWPOS_CENTERED_DISPLAY(1), SDL_WINDOWPOS_CENTERED_DISPLAY(1));
            SDL("SDL_SetWindowSize", gw, hm.w, hm.h);
            SDL("SDL_SetWindowFullscreen", gw, SDL_WINDOW_FULLSCREEN_DESKTOP);
            SDL_PumpEvents();
            SDL_GL_GetDrawableSize(w, &dw, &dh);
            CHECK("dragged to display 1, fullscreen: drawable w", dw, hm.w);
            CHECK("  drawable h", dh, hm.h);
            CHECK("  on display 0", SDL_GetWindowDisplayIndex(w), 0);
            SDL("SDL_SetWindowSize", gw, 1280, 720);
            SDL("SDL_SetWindowFullscreen", gw, 0);
        } else {
            printf("(one display: drag-to-another-display check skipped)\n");
        }
        if (ctx) {
            // The hand-written SDL_GL_DeleteContext hostcall (both generators' HAND sets; it
            // fences the GLECTX context cache), not the raw SDL call: guest handle in, host
            // context out. Off-mode the cache write is inert (stub link), on-mode it clears
            // the published flag; the delete itself happens either way.
            uint32_t gc = sdl_handle(ctx);
            SDL("SDL_GL_DeleteContext", gc);
            CHECK("DeleteContext: pops ret only", popped, 4);
        }
        if (w) SDL_DestroyWindow(w);

        int n = (int)SDL("SDL_GetNumDisplayModes", 0), too_big = 0, desktop_listed = 0;
        for (int i = 0; i < n; i++) {
            memset(P(m), 0xcc, G_SDL_DisplayMode_SIZE);
            if (SDL("SDL_GetDisplayMode", 0, i, m)) { too_big++; continue; }
            int mw = (int)rd32(m + G_SDL_DisplayMode_w), mh = (int)rd32(m + G_SDL_DisplayMode_h);
            too_big += mw > hm.w || mh > hm.h;
            desktop_listed |= mw == hm.w && mh == hm.h;
        }
        CHECK("GetNumDisplayModes > 0", n > 0, 1);
        CHECK("  modes larger than the desktop", too_big, 0);
        CHECK("  desktop size listed", desktop_listed, 1);
    } else {
        printf("(video unavailable, display mode checks skipped: %s)\n", SDL_GetError());
    }
    SDL0("SDL_Quit");

    printf("sdltest: %s (%d failed)\n", fails ? "FAIL" : "ok", fails);
    return fails != 0;
}
