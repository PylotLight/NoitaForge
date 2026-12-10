/*
 * fsb5test.c - decode one FSB5 sample through the C decoder (runtime/fsb5.c)
 * and report frame counts and levels. Dev tool (like beatengine.c);
 * outputs go to scratch, never the repo.
 *
 *   clang -O2 -I ../../runtime fsb5test.c ../../runtime/fsb5.c \
 *       ../../runtime/stb_vorbis.c -o fsb5test
 *   ./fsb5test <bank.bank> <fmod.dll> <sample-name|fsb:sample> [out.wav]
 *
 * The fmod.dll argument feeds the Vorbis setup harvest for Vorbis
 * samples (pass the game's own fmod.dll; "-" to skip the harvest).
 */
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "fsb5.h"

static void put16(FILE *f, uint32_t v) {
    uint8_t b[2] = {(uint8_t)v, (uint8_t)(v >> 8)};
    fwrite(b, 1, 2, f);
}
static void put32(FILE *f, uint32_t v) {
    uint8_t b[4] = {(uint8_t)v, (uint8_t)(v >> 8), (uint8_t)(v >> 16), (uint8_t)(v >> 24)};
    fwrite(b, 1, 4, f);
}
static int write_wav(const char *path, const float *pcm, unsigned frames, int channels, int rate) {
    FILE *f = fopen(path, "wb");
    if (!f) return -1;
    uint32_t data_bytes = frames * (uint32_t)channels * 2;
    fwrite("RIFF", 1, 4, f);
    put32(f, 36 + data_bytes);
    fwrite("WAVEfmt ", 1, 8, f);
    put32(f, 16);
    put16(f, 1), put16(f, (uint32_t)channels), put32(f, (uint32_t)rate);
    put32(f, (uint32_t)rate * (uint32_t)channels * 2), put16(f, (uint32_t)channels * 2), put16(f, 16);
    fwrite("data", 1, 4, f);
    put32(f, data_bytes);
    for (unsigned i = 0; i < frames * (unsigned)channels; i++) {
        float v = pcm[i];
        if (v > 1.0f) v = 1.0f;
        if (v < -1.0f) v = -1.0f;
        int16_t s = (int16_t)(v * 32767.0f);
        uint8_t b[2] = {(uint8_t)(s & 0xff), (uint8_t)((s >> 8) & 0xff)};
        fwrite(b, 1, 2, f);
    }
    fclose(f);
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 4) {
        fprintf(stderr, "usage: fsb5test <bank> <fmod.dll|-> <sample-name|fsb:sample> [out.wav]\n");
        return 2;
    }
    const char *bank_path = argv[1];
    const char *dll = strcmp(argv[2], "-") ? argv[2] : NULL;
    const char *sel = argv[3];
    char err[256] = {0};
    Fsb5Bank *b = fsb5_open(bank_path, err, sizeof err);
    if (!b) { fprintf(stderr, "bank open: %s\n", err); return 1; }
    int fsb = -1, sample = -1;
    if (strchr(sel, ':')) {
        if (sscanf(sel, "%d:%d", &fsb, &sample) != 2) { fprintf(stderr, "bad selector\n"); return 2; }
    } else if (fsb5_find_sample(b, sel, &fsb, &sample)) {
        fprintf(stderr, "sample %s not found (%d fsbs)\n", sel, fsb5_fsb_count(b));
        return 1;
    }
    Fsb5SampleInfo info;
    if (fsb5_sample_info(b, fsb, sample, &info)) { fprintf(stderr, "bad sample\n"); return 1; }
    printf("bank=%s fsb=%d sample=%d name=%s codec=%d rate=%d ch=%d meta_frames=%u loop=%d..%d vorbis_crc=%08x\n",
           bank_path, fsb, sample, info.name, info.codec, info.rate, info.channels,
           info.frames, info.loop_begin, info.loop_end, info.vorbis_crc);
    if (info.codec == 15) printf("vorbis setups harvested: %d\n", fsb5_vorbis_table_count(dll));
    float *pcm = NULL;
    unsigned frames = 0;
    if (fsb5_decode_all(b, fsb, sample, dll, &pcm, &frames, err, sizeof err)) {
        fprintf(stderr, "decode: %s\n", err);
        return 1;
    }
    double sumsq = 0, peak = 0, sum = 0;
    unsigned n = frames * (unsigned)info.channels;
    for (unsigned i = 0; i < n; i++) {
        double v = pcm[i];
        sumsq += v * v;
        sum += v;
        if (fabs(v) > peak) peak = fabs(v);
    }
    printf("decoded_frames=%u rms=%.6f peak=%.6f sum=%.6f delta_frames=%d\n",
           frames, n ? sqrt(sumsq / n) : 0, peak, sum, (int)frames - (int)info.frames);
    if (argc > 4 && write_wav(argv[4], pcm, frames, info.channels, info.rate)) {
        fprintf(stderr, "wav write failed\n");
        return 1;
    }
    free(pcm);
    fsb5_close(b);
    return 0;
}
