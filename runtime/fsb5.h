/*
 * fsb5.h - FSB5 sample decode for the native FMOD backend (poc/audio pass 5).
 *
 * Parses FMOD FEV (.bank) files: the SNDH table of embedded FSB5
 * containers, per-sample headers/chunks (frequency, channels, loop points,
 * Vorbis setup CRC), and decodes PCM16 and Vorbis samples to interleaved
 * float PCM. Vorbis setup packets are harvested at run time from the
 * user's own fmod.dll (PE32 table walk with CRC self-check, a C port of
 * poc/fmod-engine/vorbis_tables.py) - never committed, never downloaded.
 *
 * Noita's banks use only PCM16 (type 2) and Vorbis (type 15), all at
 * 48 kHz, mono or stereo (census in docs/AUDIO-POC.md pass 5).
 */
#pragma once

#include <stddef.h>

typedef struct Fsb5Bank Fsb5Bank;
typedef struct Fsb5Decoder Fsb5Decoder;

typedef struct {
    int index;
    char name[96];
    int rate, channels;
    unsigned frames; /* per channel */
    int loop_begin, loop_end; /* frames; -1 when no LOOP chunk */
    unsigned vorbis_crc;      /* valid when codec == 15 */
    int codec;                /* FSB5 audio_type: 2 PCM16, 15 Vorbis */
} Fsb5SampleInfo;

/* Map a .bank file read-only. NULL on error (message in err buf). */
Fsb5Bank *fsb5_open(const char *path, char *err, size_t errcap);
void fsb5_close(Fsb5Bank *b);
int fsb5_fsb_count(Fsb5Bank *b);
int fsb5_sample_count(Fsb5Bank *b, int fsb);
int fsb5_sample_info(Fsb5Bank *b, int fsb, int sample, Fsb5SampleInfo *out);
/* Find a sample by name (first match across FSBs); fsb/sample out-params. */
int fsb5_find_sample(Fsb5Bank *b, const char *name, int *fsb, int *sample);

/*
 * Streaming decoder over one sample. read() fills interleaved float
 * frames (rate/channels from Fsb5SampleInfo) and returns frames read,
 * 0 at EOF, -1 on error. For Vorbis, dll_path names the game's fmod.dll
 * for the setup-packet harvest (may be NULL if no Vorbis sample is
 * decoded); the harvest runs once per process.
 */
Fsb5Decoder *fsb5_decoder_open(Fsb5Bank *b, int fsb, int sample,
                               const char *dll_path, char *err, size_t errcap);
int fsb5_decoder_read(Fsb5Decoder *d, float *out, int max_frames);
void fsb5_decoder_close(Fsb5Decoder *d);

/* Whole-sample convenience decode (malloc'd; caller frees). */
int fsb5_decode_all(Fsb5Bank *b, int fsb, int sample, const char *dll_path,
                    float **out_pcm, unsigned *out_frames, char *err, size_t errcap);

/* Vorbis setup table harvested from a PE32 fmod.dll: count or -1. */
int fsb5_vorbis_table_count(const char *dll_path);
