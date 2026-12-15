/* engine_settings.c - shared effective-engine status (Pass 52/B1).
 *
 * One status model for the title readout and (later) the in-game
 * settings rows: publishers record the ACTUAL backend in effect
 * (after fallback), never the requested/saved choice. Readers get
 * an immutable snapshot. Requests queue only; persistence is the
 * single-writer helper's job (Pass 56 completion step). */
#include <stdio.h>
#include <string.h>
#include "rt.h"

static NfEnginesStatus g_status;

void nf_engines_publish_audio(int backend, int source, const char *fallback_reason) {
    g_status.audio = backend;
    g_status.audio_source = source;
    g_status.audio_fallback[0] = 0;
    if (fallback_reason && *fallback_reason)
        snprintf(g_status.audio_fallback, sizeof g_status.audio_fallback, "%s", fallback_reason);
    g_status.published = 1;
}

void nf_engines_publish_graphics(int metal, int source, const char *fallback_reason) {
    g_status.gfx_metal = metal;
    g_status.gfx_source = source;
    g_status.gfx_fallback[0] = 0;
    if (fallback_reason && *fallback_reason)
        snprintf(g_status.gfx_fallback, sizeof g_status.gfx_fallback, "%s", fallback_reason);
    g_status.published = 1;
}

const NfEnginesStatus *nf_engines_read(void) { return &g_status; }

void nf_engines_open(void) {
    /* Snapshot refresh point (menu entry in the settings step):
     * publishers update the live status, so this is a no-op anchor
     * kept for the Pass 56 contract. */
}

static char g_pending_key[32];
static char g_pending_value[32];

int nf_engines_request(const char *key, const char *value) {
    if (!key || !value) return -1;
    if (!((!strcmp(key, "audio") && (!strcmp(value, "native") || !strcmp(value, "fmod"))) ||
          (!strcmp(key, "graphics") && (!strcmp(value, "gl") || !strcmp(value, "metal")))))
        return -1;
    snprintf(g_pending_key, sizeof g_pending_key, "%s", key);
    snprintf(g_pending_value, sizeof g_pending_value, "%s", value);
    return 0;
}

const char *nf_engines_pending_key(void) { return g_pending_key; }
const char *nf_engines_pending_value(void) { return g_pending_value; }
