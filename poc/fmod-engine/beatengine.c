/*
 * beatengine.c - NoitaForge POC: C implementation of the timeline
 * beat/marker generator (beatengine.py semantics), for the future
 * native audio backend.
 *
 * Input (stdin, line-oriented):
 *   E <end_samples>                  stop position; 0 = no global cap
 *   T <upper> <lower> <pos> <tempo>  tempo segment at sample position
 *   M <pos> <name>                   named marker (bare "M <pos>" = empty)
 * Output (stdout), oracle capture format, one callback per line:
 *   BEAT bar=<n> beat=<n> pos=<ms> tempo=<g> sig=<upper>/<lower>
 *   MARKER name=<name> pos=<ms>
 *
 * Semantics (identical to beatengine.py, verified against six oracle
 * captures): segments sorted by position reset bar/beat to 1/1 at the
 * segment position; subsequent beats every 48000*60/tempo samples,
 * reported as truncated milliseconds; empty-name markers never fire;
 * at equal positions markers fire before the beat; within a kind,
 * generation order is preserved (markers in array order).
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { int upper, lower; long pos; double tempo; } Seg;
typedef struct { long pos; char name[128]; } Marker;
typedef struct {
    double pos;          /* sample position (fractional for beats) */
    int is_beat;         /* 0 marker, 1 beat (markers sort first) */
    int seq;             /* generation order within kind */
    int bar, beat;       /* beats only */
    const Seg *seg;      /* beats only */
} Ev;

static Seg segs[4096];
static Marker marks[4096];
static Ev evs[1 << 20];
static int nev;

static int seg_cmp(const void *a, const void *b) {
    long pa = ((const Seg *)a)->pos, pb = ((const Seg *)b)->pos;
    return (pa > pb) - (pa < pb);
}
static int ev_cmp(const void *a, const void *b) {
    const Ev *ea = a, *eb = b;
    if (ea->pos != eb->pos) return ea->pos < eb->pos ? -1 : 1;
    if (ea->is_beat != eb->is_beat) return ea->is_beat - eb->is_beat;
    return ea->seq - eb->seq;
}
static long pos_ms(double pos_samples) {
    return (long)(pos_samples * 1000.0 / 48000.0);
}

int main(void) {
    int nseg = 0, nmark = 0;
    long end_samples = 0;
    char line[512];
    while (fgets(line, sizeof line, stdin)) {
        if (line[0] == 'E') {
            end_samples = strtol(line + 1, NULL, 10);
        } else if (line[0] == 'T' && nseg < 4096) {
            Seg *s = &segs[nseg++];
            memset(s, 0, sizeof *s);
            sscanf(line + 1, "%d %d %ld %lf", &s->upper, &s->lower,
                   &s->pos, &s->tempo);
        } else if (line[0] == 'M' && nmark < 4096) {
            Marker *m = &marks[nmark++];
            memset(m, 0, sizeof *m);
            if (sscanf(line + 1, "%ld %127s", &m->pos, m->name) < 1)
                m->pos = 0;
        }
    }
    qsort(segs, nseg, sizeof(Seg), seg_cmp);
    nev = 0;
    int bseq = 0;
    for (int i = 0; i < nseg; i++) {
        Seg *s = &segs[i];
        if (s->tempo <= 0) continue;
        long seg_end = (i + 1 < nseg) ? segs[i + 1].pos : 0;
        double spb = 48000.0 * 60.0 / s->tempo;
        int lo = s->lower > 0 ? s->lower : 4;
        for (int k = 0;; k++) {
            double p = s->pos + k * spb;
            if (seg_end && p >= seg_end) break;
            if (end_samples && p >= end_samples) break;
            if (nev >= (1 << 20)) break;
            Ev *e = &evs[nev++];
            e->pos = p; e->is_beat = 1; e->seq = bseq++;
            e->bar = 1 + k / lo; e->beat = 1 + k % lo; e->seg = s;
        }
    }
    for (int i = 0; i < nmark; i++) {
        Marker *m = &marks[i];
        if (!m->name[0]) continue;
        if (end_samples && m->pos >= end_samples) continue;
        if (nev >= (1 << 20)) break;
        Ev *e = &evs[nev++];
        e->pos = m->pos; e->is_beat = 0; e->seq = i; e->seg = NULL;
    }
    qsort(evs, nev, sizeof(Ev), ev_cmp);
    for (int i = 0; i < nev; i++) {
        Ev *e = &evs[i];
        if (e->is_beat)
            printf("BEAT bar=%d beat=%d pos=%ld tempo=%g sig=%d/%d\n",
                   e->bar, e->beat, pos_ms(e->pos), e->seg->tempo,
                   e->seg->upper, e->seg->lower);
        else
            printf("MARKER name=%s pos=%ld\n", marks[e->seq].name,
                   pos_ms(e->pos));
    }
    return 0;
}
