/*
 * nfplay — NoitaForge POC audio player: plays WAV/OGG files through CoreAudio
 * (AudioQueue) with NO FMOD, NO SDL, NO ffmpeg at runtime.
 *
 * This is the "we can do it ourselves" proof: the same machine that runs the
 * recompiled Noita can play audio extracted from Noita's FMOD banks through a
 * few hundred lines of native code.
 *
 * Build:
 *   clang -O2 nfplay.c stb_vorbis.c -framework AudioToolbox -framework CoreAudio -o nfplay
 * (stb_vorbis.c is public domain; compiled once as the implementation TU.)
 *
 * Usage: ./nfplay file.wav|file.ogg [volume 0..1]
 */
#define STB_VORBIS_HEADER_ONLY
#include "stb_vorbis.c"

#include <AudioToolbox/AudioToolbox.h>
#include <CoreFoundation/CoreFoundation.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// ------------------------------------------------------------------ WAV parse

typedef struct {
    float *samples;      // interleaved float [-1,1]
    uint32_t frames;     // per channel
    uint32_t channels;
    uint32_t rate;
} Audio;

static int wav_load(const uint8_t *d, size_t n, Audio *out) {
    if (n < 12 || memcmp(d, "RIFF", 4) || memcmp(d + 8, "WAVE", 4)) return -1;
    size_t p = 12;
    uint32_t fmt_tags = 0, ch = 0, rate = 0, bits = 0;
    uint64_t bytes_per_frame = 0;
    const uint8_t *data = NULL;
    uint32_t data_size = 0;
    while (p + 8 <= n) {
        uint32_t sz;
        memcpy(&sz, d + p + 4, 4);
        if (memcmp(d + p, "fmt ", 4) == 0) {
            if (sz >= 16) {
                uint16_t af, cbf;
                memcpy(&af, d + p + 8, 2);
                memcpy(&ch, d + p + 10, 2);
                memcpy(&rate, d + p + 12, 4);
                memcpy(&cbf, d + p + 20, 2);
                memcpy(&bits, d + p + 22, 2);
                fmt_tags = af;
                bytes_per_frame = cbf;
            }
        } else if (memcmp(d + p, "data", 4) == 0) {
            data = d + p + 8;
            data_size = sz;
        }
        p += 8 + sz + (sz & 1);
    }
    if (!data || !ch || !rate || !bytes_per_frame) return -1;
    uint32_t frames = data_size / (uint32_t)bytes_per_frame;
    out->channels = ch;
    out->rate = rate;
    out->frames = frames;
    out->samples = malloc((size_t)frames * ch * sizeof(float));
    if (!out->samples) return -1;
    for (uint32_t i = 0; i < frames * ch; i++) {
        float v = 0;
        if (fmt_tags == 3 && bits == 32) { // IEEE float
            float f;
            memcpy(&f, data + i * 4, 4);
            v = f;
        } else if (fmt_tags == 1 && bits == 16) {
            int16_t s;
            memcpy(&s, data + i * 2, 2);
            v = s / 32768.0f;
        } else if (fmt_tags == 1 && bits == 8) {
            v = (data[i] - 128) / 128.0f;
        } else if (fmt_tags == 1 && bits == 32) {
            int32_t s;
            memcpy(&s, data + i * 4, 4);
            v = s / 2147483648.0f;
        } else if (fmt_tags == 1 && bits == 24) {
            int32_t s = (int8_t)data[i * 3 + 2] | ((uint32_t)(uint8_t)data[i * 3 + 1] << 8) |
                        ((uint32_t)(uint8_t)data[i * 3] << 16);
            if (s & 0x800000) s |= (int32_t)0xFF000000;
            v = s / 8388608.0f;
        } else {
            free(out->samples);
            return -2; // unsupported wav format
        }
        out->samples[i] = v;
    }
    return 0;
}

static int ogg_load(const uint8_t *d, size_t n, Audio *out) {
    int err = 0;
    stb_vorbis *f = stb_vorbis_open_memory(d, n, &err, NULL);
    if (!f) {
        fprintf(stderr, "stb_vorbis: %s\n", err ? "decode error" : "open error");
        return -1;
    }
    stb_vorbis_info info = stb_vorbis_get_info(f);
    out->channels = info.channels;
    out->rate = info.sample_rate;
    out->frames = stb_vorbis_stream_length_in_samples(f);
    out->samples = malloc((size_t)out->frames * out->channels * sizeof(float) + 4096);
    if (!out->samples) { stb_vorbis_close(f); return -1; }
    int got = stb_vorbis_get_samples_float_interleaved(f, out->channels, out->samples,
                                                       out->frames * out->channels);
    stb_vorbis_close(f);
    out->frames = got / out->channels;
    return 0;
}

// ------------------------------------------------------------------ AudioQueue

static AudioQueueRef g_q;
static Audio g_audio;
static uint32_t g_buf_bytes;
static uint64_t g_pos;          // float-sample position copied out so far
static uint32_t g_buf_frames;   // frames per buffer
static uint32_t g_need_bufs;    // buffers needed to hold all the audio
static volatile uint64_t g_completed = 0;
static volatile int g_exhausted = 0;
static float g_volume = 1.0f;

static void fill_and_enqueue(AudioQueueRef q, AudioQueueBufferRef b) {
    uint64_t total = (uint64_t)g_audio.frames * g_audio.channels;
    uint64_t take = total - g_pos;
    if (take > (uint64_t)g_buf_frames * g_audio.channels)
        take = (uint64_t)g_buf_frames * g_audio.channels;
    float *dst = (float *)b->mAudioData;
    if (take) {
        memcpy(dst, g_audio.samples + g_pos, take * sizeof(float));
        if (g_volume != 1.0f)
            for (uint64_t i = 0; i < take; i++) dst[i] *= g_volume;
        g_pos += take;
    } else {
        memset(b->mAudioData, 0, g_buf_bytes); // tail silence
        g_exhausted = 1;
    }
    AudioQueueEnqueueBuffer(q, b, 0, NULL);
}

static void proc_cb(void *ud, AudioQueueRef q, AudioQueueBufferRef b) {
    (void)ud;
    fill_and_enqueue(q, b);
    g_completed++;
    if (g_completed >= g_need_bufs) {
        fprintf(stderr, "[nfplay] all %u buffers played\n", g_need_bufs);
        CFRunLoopStop(CFRunLoopGetCurrent());
    }
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: %s file.wav|file.ogg [volume]\n", argv[0]);
        return 2;
    }
    if (argc > 2) g_volume = (float)atof(argv[2]);
    FILE *fh = fopen(argv[1], "rb");
    if (!fh) { perror(argv[1]); return 2; }
    fseek(fh, 0, SEEK_END);
    long sz = ftell(fh);
    fseek(fh, 0, SEEK_SET);
    uint8_t *buf = malloc(sz);
    if (fread(buf, 1, sz, fh) != (size_t)sz) { fprintf(stderr, "short read\n"); return 2; }
    fclose(fh);

    Audio a = {0};
    int r = memcmp(buf, "OggS", 4) == 0 ? ogg_load(buf, sz, &a) : wav_load(buf, sz, &a);
    if (r) { fprintf(stderr, "load failed (%d)\n", r); return 2; }
    printf("playing %s: %u Hz, %u ch, %u frames (%.2fs)\n", argv[1], a.rate, a.channels,
           a.frames, (double)a.frames / a.rate);
    g_audio = a;

    AudioStreamBasicDescription fmt = {0};
    fmt.mSampleRate = a.rate;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    fmt.mBitsPerChannel = 32;
    fmt.mChannelsPerFrame = a.channels;
    fmt.mFramesPerPacket = 1;
    fmt.mBytesPerFrame = a.channels * 4;
    fmt.mBytesPerPacket = fmt.mBytesPerFrame;

    OSStatus st = AudioQueueNewOutput(&fmt, proc_cb, NULL, CFRunLoopGetCurrent(),
                                      kCFRunLoopDefaultMode, 0, &g_q);
    if (st) { fprintf(stderr, "AudioQueueNewOutput: %d\n", (int)st); return 2; }
    g_buf_bytes = a.rate / 10 * a.channels * 4; // ~100ms buffers
    g_buf_frames = g_buf_bytes / (a.channels * 4);
    g_need_bufs = (uint32_t)((a.frames + g_buf_frames - 1) / g_buf_frames) + 1;
    AudioQueueBufferRef bufs[4];
    for (int i = 0; i < 4; i++) {
        if (AudioQueueAllocateBuffer(g_q, g_buf_bytes, &bufs[i])) { fprintf(stderr, "alloc\n"); return 2; }
        fill_and_enqueue(g_q, bufs[i]);
    }
    if (AudioQueueStart(g_q, NULL)) { fprintf(stderr, "start\n"); return 2; }
    fflush(stdout);
    CFRunLoopRun(); // callbacks fire here; proc_cb stops it when drained
    usleep(100000); // let the tail ring out
    AudioQueueStop(g_q, true);
    AudioQueueDispose(g_q, true);
    printf("done\n");
    return 0;
}