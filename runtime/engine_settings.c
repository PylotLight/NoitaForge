/* engine_settings.c - shared effective-engine status (Pass 52/B1).
 *
 * One status model for the title readout and the in-game settings
 * rows: publishers record the ACTUAL backend in effect (after
 * fallback), never the requested/saved choice. Readers get an
 * immutable snapshot. Requests queue only; persistence is the
 * single-writer helper's job (Pass 56 completion step).
 *
 * PR review fixes: readiness is per-backend (audio resolves at first
 * FMOD use, graphics at context init, so one global published flag
 * reported STUB for not-yet-resolved audio); override SOURCE is kept
 * separate from fallback REASON (a failed forced-Metal request keeps
 * source=env so its row stays locked); pending requests are per-key
 * and "default" clears the slot (reset already removed the key in
 * the settings file by the time this is called). */
#include <stdio.h>
#include <string.h>
#include "rt.h"

static NfEnginesStatus g_status;

int nf_audio_lifted_resolved;  // cont56: set once by main.c pre-mapping (see rt.h)
int nf_audio_lifted_soft;  // cont81: set once by main.c derivation (AUTO_SOFT=lifted-fmod)

void nf_engines_publish_audio(int backend, int source, const char *fallback_reason) {
    nf_engines_publish_audio_ready(backend, source, fallback_reason, 1);  // cont55: existing publishers unchanged (ready)
}

void nf_engines_publish_audio_ready(int backend, int source, const char *fallback_reason, int ready) {
    g_status.audio = backend;
    g_status.audio_ready = ready ? 1 : 0;  // cont55: lifted id3 stays not-ready until bound
    g_status.audio_source = source;
    g_status.audio_fallback[0] = 0;
    if (fallback_reason && *fallback_reason)
        snprintf(g_status.audio_fallback, sizeof g_status.audio_fallback, "%s", fallback_reason);
    g_status.published = g_status.audio_ready || g_status.gfx_ready;
}

void nf_engines_publish_graphics(int metal, int source, const char *fallback_reason) {
    g_status.gfx_metal = metal;
    g_status.gfx_ready = 1;
    g_status.gfx_source = source;
    g_status.gfx_fallback[0] = 0;
    if (fallback_reason && *fallback_reason)
        snprintf(g_status.gfx_fallback, sizeof g_status.gfx_fallback, "%s", fallback_reason);
    g_status.published = g_status.audio_ready || g_status.gfx_ready;
}

const NfEnginesStatus *nf_engines_read(void) { return &g_status; }

void nf_engines_open(void) {
    /* Snapshot refresh point (menu entry in the settings step):
     * publishers update the live status, so this is a no-op anchor
     * kept for the Pass 56 contract. */
}

static char g_pending_audio[32];
static char g_pending_gfx[32];

int nf_engines_request(const char *key, const char *value) {
    if (!key || !value) return -1;
    int is_audio = !strcmp(key, "audio");
    if (!is_audio && strcmp(key, "graphics")) return -1;
    char *slot = is_audio ? g_pending_audio : g_pending_gfx;
    if (!strcmp(value, "default")) { slot[0] = 0; return 0; }  // reset: helper already removed the key
    int valid = (is_audio && (!strcmp(value, "native") || !strcmp(value, "fmod") || !strcmp(value, "lifted-fmod"))) ||  // cont81: lifted-fmod is a persistable choice
                (!is_audio && (!strcmp(value, "gl") || !strcmp(value, "metal")));
    if (!valid) return -1;
    snprintf(slot, 32, "%s", value);
    return 0;
}

const char *nf_engines_pending_audio(void) { return g_pending_audio; }
const char *nf_engines_pending_gfx(void) { return g_pending_gfx; }
