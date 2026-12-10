// oracle.c - ground-truth dumper against the user's own FMOD 2.01.05 macOS
// dylibs. Loads Noita banks (read-only) and prints FMOD's answers for event
// metadata (info mode) or timeline beat/marker callbacks (beats mode).
// Build (from repo root, with build/fmod_api symlinked to the SDK):
//   clang -O2 -I build/fmod_api/inc oracle.c -L build/fmod_api/lib \
//     -lfmodstudio -lfmod -Wl,-rpath,@loader_path/../build/fmod_api/lib -o oracle
// Usage:
//   oracle info  <bankdir>
//   oracle beats <bankdir> <event:/path> <wall_seconds>
#include <dirent.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fmod_studio.h>
#include <fmod_errors.h>

static FMOD_STUDIO_SYSTEM *sys_;
static FMOD_SYSTEM *core_;
static const char *errname(FMOD_RESULT r) { return FMOD_ErrorString(r); }
#define CK(x) do { FMOD_RESULT _r = (x); if (_r) { fprintf(stderr, "FMOD %s at %s:%d\n", errname(_r), __FILE__, __LINE__); } } while (0)

static int cmpstr(const void *a, const void *b) {
    return strcmp(*(char *const *)a, *(char *const *)b);
}

static void load_banks(const char *dir) {
    DIR *d = opendir(dir);
    if (!d) { perror(dir); exit(1); }
    char **names = NULL; size_t n = 0, cap = 0;
    struct dirent *e;
    while ((e = readdir(d))) {
        size_t l = strlen(e->d_name);
        if (l > 5 && !strcmp(e->d_name + l - 5, ".bank")) {
            if (n == cap) { cap = cap ? cap * 2 : 32; names = realloc(names, cap * sizeof *names); }
            names[n++] = strdup(e->d_name);
        }
    }
    closedir(d);
    qsort(names, n, sizeof *names, cmpstr);
    // strings bank first so paths resolve everywhere
    for (int pass = 0; pass < 2; pass++)
        for (size_t i = 0; i < n; i++) {
            int isstr = strstr(names[i], "strings") != NULL;
            if ((pass == 0) != isstr) continue;
            char path[4096];
            snprintf(path, sizeof path, "%s/%s", dir, names[i]);
            FMOD_STUDIO_BANK *bank = NULL;
            FMOD_RESULT r = FMOD_Studio_System_LoadBankFile(sys_, path, FMOD_STUDIO_LOAD_BANK_NORMAL, &bank);
            if (r) fprintf(stderr, "load %s: %s\n", names[i], errname(r));
        }
    for (size_t i = 0; i < n; i++) free(names[i]);
    free(names);
}

static FMOD_STUDIO_SYSTEM *create(void) {
    FMOD_STUDIO_SYSTEM *s = NULL;
    CK(FMOD_Studio_System_Create(&s, FMOD_VERSION));
    CK(FMOD_Studio_System_GetCoreSystem(s, &core_));
    CK(FMOD_System_SetOutput(core_, FMOD_OUTPUTTYPE_NOSOUND_NRT));
    CK(FMOD_Studio_System_Initialize(s, 512, FMOD_STUDIO_INIT_NORMAL, FMOD_INIT_NORMAL, NULL));
    return s;
}

static int info_mode(const char *dir) {
    sys_ = create();
    load_banks(dir);
    CK(FMOD_Studio_System_Update(sys_));
    // enumerate events from every loaded bank via bank list
    int nb = 0;
    FMOD_STUDIO_BANK *banks[64];
    CK(FMOD_Studio_System_GetBankList(sys_, banks, 64, &nb));
    if (nb > 64) nb = 64;
    for (int i = 0; i < nb; i++) {
        int ne = 0;
        if (FMOD_Studio_Bank_GetEventCount(banks[i], &ne)) continue;
        FMOD_STUDIO_EVENTDESCRIPTION **evs = calloc(ne ? ne : 1, sizeof *evs);
        int got = 0;
        if (FMOD_Studio_Bank_GetEventList(banks[i], evs, ne, &got)) { free(evs); continue; }
        for (int j = 0; j < got; j++) {
            char path[512] = {0};
            int plen = 0;
            FMOD_Studio_EventDescription_GetPath(evs[j], path, sizeof path, &plen);
            int length = 0, np = 0;
            float mind = 0, maxd = 0;
            FMOD_BOOL snap = 0;
            FMOD_Studio_EventDescription_GetLength(evs[j], &length);
            FMOD_Studio_EventDescription_GetMinimumDistance(evs[j], &mind);
            FMOD_Studio_EventDescription_GetMaximumDistance(evs[j], &maxd);
            FMOD_Studio_EventDescription_IsSnapshot(evs[j], &snap);
            FMOD_Studio_EventDescription_GetParameterDescriptionCount(evs[j], &np);
            printf("EVENT %s len=%d min=%.6g max=%.6g snap=%d params=%d\n",
                   path[0] ? path : "?", length, mind, maxd, snap != 0, np);
            for (int k = 0; k < np; k++) {
                FMOD_STUDIO_PARAMETER_DESCRIPTION pd;
                memset(&pd, 0, sizeof pd);
                if (FMOD_Studio_EventDescription_GetParameterDescriptionByIndex(evs[j], k, &pd) == FMOD_OK)
                    printf("  PARAM %s min=%.6g max=%.6g def=%.6g type=%d flags=%u\n",
                           pd.name ? pd.name : "?", pd.minimum, pd.maximum,
                           pd.defaultvalue, (int)pd.type, (unsigned)pd.flags);
            }
            fflush(stdout);
        }
        free(evs);
    }
    FMOD_Studio_System_Release(sys_);
    return 0;
}

static FMOD_RESULT beat_cb(FMOD_STUDIO_EVENT_CALLBACK_TYPE type,
                                         FMOD_STUDIO_EVENTINSTANCE *ev, void *params) {
    (void)ev;
    if (type == FMOD_STUDIO_EVENT_CALLBACK_TIMELINE_BEAT && params) {
        FMOD_STUDIO_TIMELINE_BEAT_PROPERTIES *b = params;
        printf("BEAT bar=%d beat=%d pos=%d tempo=%g sig=%d/%d\n", b->bar, b->beat,
               b->position, b->tempo, b->timesignatureupper, b->timesignaturelower);
    } else if (type == FMOD_STUDIO_EVENT_CALLBACK_TIMELINE_MARKER && params) {
        FMOD_STUDIO_TIMELINE_MARKER_PROPERTIES *m = params;
        printf("MARKER name=%s pos=%d\n", m->name ? m->name : "?", m->position);
    } else if (type == FMOD_STUDIO_EVENT_CALLBACK_NESTED_TIMELINE_BEAT && params) {
        FMOD_STUDIO_TIMELINE_NESTED_BEAT_PROPERTIES *n = params;
        printf("NESTED_BEAT ev=%08x-%04x-%04x bar=%d beat=%d pos=%d tempo=%g sig=%d/%d\n",
               n->eventid.Data1, n->eventid.Data2, n->eventid.Data3, n->properties.bar,
               n->properties.beat, n->properties.position, n->properties.tempo,
               n->properties.timesignatureupper, n->properties.timesignaturelower);
    }
    fflush(stdout);
    return FMOD_OK;
}

static int beats_mode(const char *dir, const char *path, double secs) {
    sys_ = create();
    load_banks(dir);
    FMOD_STUDIO_EVENTDESCRIPTION *desc = NULL;
    CK(FMOD_Studio_System_GetEvent(sys_, path, &desc));
    if (!desc) { fprintf(stderr, "no event %s\n", path); return 1; }
    int length = 0;
    FMOD_Studio_EventDescription_GetLength(desc, &length);
    printf("EVENT %s len=%d\n", path, length);
    FMOD_STUDIO_EVENTINSTANCE *inst = NULL;
    CK(FMOD_Studio_EventDescription_CreateInstance(desc, &inst));
    CK(FMOD_Studio_EventInstance_SetCallback(inst,
        beat_cb, FMOD_STUDIO_EVENT_CALLBACK_TIMELINE_BEAT |
                 FMOD_STUDIO_EVENT_CALLBACK_TIMELINE_MARKER |
                 FMOD_STUDIO_EVENT_CALLBACK_NESTED_TIMELINE_BEAT));
    CK(FMOD_Studio_EventInstance_Start(inst));
    double waited = 0;
    while (waited < secs) {
        CK(FMOD_Studio_System_Update(sys_));
        int pos = 0;
        FMOD_Studio_EventInstance_GetTimelinePosition(inst, &pos);
        (void)pos;
        usleep(20000);
        waited += 0.02;
    }
    int pos = 0;
    FMOD_Studio_EventInstance_GetTimelinePosition(inst, &pos);
    printf("END pos=%d after %.2fs\n", pos, waited);
    CK(FMOD_Studio_EventInstance_Stop(inst, FMOD_STUDIO_STOP_IMMEDIATE));
    CK(FMOD_Studio_System_Update(sys_));
    FMOD_Studio_System_Release(sys_);
    return 0;
}

int main(int argc, char **argv) {
    if (argc >= 3 && !strcmp(argv[1], "info")) return info_mode(argv[2]);
    if (argc >= 5 && !strcmp(argv[1], "beats")) return beats_mode(argv[2], argv[3], atof(argv[4]));
    fprintf(stderr, "usage: oracle info <bankdir> | oracle beats <bankdir> <event> <secs>\n");
    return 2;
}
