/*
 * nfplay — NoitaForge POC audio player: plays WAV/OGG through AVAudioEngine's
 * render-callback graph (AVAudioSourceNode) with NO FMOD, NO SDL, NO ffmpeg
 * at runtime.
 *
 * This is the "we can do it ourselves" proof: a few hundred lines of native
 * code decode Noita's FMOD bank samples (stb_vorbis for the OGGs our extractor
 * rebuilds) and render them through the OS audio engine via a pull-style
 * render block — the same architecture a real FMOD-replacement engine uses
 * (mixer callback -> AudioBufferList -> device).
 *
 * macOS 27.x notes (learned the hard way):
 *  - AudioQueue: AudioQueueStart() returns success but the queue never runs
 *    and callbacks never fire in this shell context. Abandoned (see
 *    nfplay_audioqueue.c).
 *  - AVAudioPlayerNode: renders fine (taps fire) but scheduleBuffer
 *    completion handlers are not delivered until teardown. Abandoned.
 *  - AVAudioSourceNode render block: works, gives exact real-time pacing and
 *    needs no callbacks. Used here.
 *
 * Build:
 *   clang -O2 -fobjc-arc -x objective-c nfplay.m stb_vorbis.c \
 *       -framework AVFoundation -framework CoreAudio -framework CoreFoundation -o nfplay
 * (stb_vorbis.c is public domain, compiled once as the implementation TU.)
 *
 * Usage: ./nfplay file.wav|file.ogg [volume 0..1]
 */
#define STB_VORBIS_HEADER_ONLY
#include "stb_vorbis.c"

#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

// ------------------------------------------------------------------ load

typedef struct {
    float *samples;   // interleaved float [-1,1]
    uint32_t frames;  // per channel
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
        if (memcmp(d + p, "fmt ", 4) == 0 && sz >= 16) {
            uint16_t cbf;
            memcpy(&fmt_tags, d + p + 8, 2);
            memcpy(&ch, d + p + 10, 2);
            memcpy(&rate, d + p + 12, 4);
            memcpy(&cbf, d + p + 20, 2);
            memcpy(&bits, d + p + 22, 2);
            bytes_per_frame = cbf;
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
    out->samples = calloc((size_t)frames * ch + 1, sizeof(float));
    if (!out->samples) return -1;
    for (uint32_t i = 0; i < frames * ch; i++) {
        float v = 0;
        if (fmt_tags == 3 && bits == 32) {
            memcpy(&v, data + i * 4, 4);
        } else if (fmt_tags == 1 && bits == 16) {
            int16_t s; memcpy(&s, data + i * 2, 2); v = s / 32768.0f;
        } else if (fmt_tags == 1 && bits == 8) {
            v = (data[i] - 128) / 128.0f;
        } else if (fmt_tags == 1 && bits == 32) {
            int32_t s; memcpy(&s, data + i * 4, 4); v = s / 2147483648.0f;
        } else if (fmt_tags == 1 && bits == 24) {
            int32_t s = (int8_t)data[i * 3 + 2] | ((uint32_t)(uint8_t)data[i * 3 + 1] << 8) |
                        ((uint32_t)(uint8_t)data[i * 3] << 16);
            if (s & 0x800000) s |= (int32_t)0xFF000000;
            v = s / 8388608.0f;
        } else {
            free(out->samples);
            return -2;
        }
        out->samples[i] = v;
    }
    return 0;
}

static int ogg_load(const uint8_t *d, size_t n, Audio *out) {
    int err = 0;
    stb_vorbis *f = stb_vorbis_open_memory(d, n, &err, NULL);
    if (!f) { fprintf(stderr, "stb_vorbis: open/decode error %d\n", err); return -1; }
    stb_vorbis_info info = stb_vorbis_get_info(f);
    out->channels = info.channels;
    out->rate = info.sample_rate;
    out->frames = stb_vorbis_stream_length_in_samples(f);
    uint32_t request = out->frames ? out->frames : 4000000;  // fallback: decode to EOS
    out->samples = calloc((size_t)request * out->channels + 4096, sizeof(float));
    if (!out->samples) { stb_vorbis_close(f); return -1; }
    int got = stb_vorbis_get_samples_float_interleaved(f, out->channels, out->samples,
                                                       (int)request * out->channels);
    stb_vorbis_close(f);
    out->frames = (uint32_t)got;  // API returns frames per channel, not floats
    return 0;
}

// ------------------------------------------------------------------ play

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: %s file.wav|file.ogg [volume]\n", argv[0]);
        return 2;
    }
    setvbuf(stdout, NULL, _IONBF, 0);
    float volume = argc > 2 ? (float)atof(argv[2]) : 1.0f;
    FILE *fh = fopen(argv[1], "rb");
    if (!fh) { perror(argv[1]); return 2; }
    fseek(fh, 0, SEEK_END);
    long sz = ftell(fh);
    fseek(fh, 0, SEEK_SET);
    uint8_t *buf = malloc(sz);
    if (fread(buf, 1, sz, fh) != (size_t)sz) { fprintf(stderr, "short read\n"); return 2; }
    fclose(fh);

    @autoreleasepool {
        Audio a = {0};
        int r = memcmp(buf, "OggS", 4) == 0 ? ogg_load(buf, sz, &a) : wav_load(buf, sz, &a);
        if (r) { fprintf(stderr, "load failed (%d)\n", r); return 2; }
        printf("playing %s: %u Hz, %u ch, %u frames (%.2fs)\n", argv[1], a.rate, a.channels,
               a.frames, (double)a.frames / a.rate);

        NSError *err = nil;
        AVAudioEngine *engine = [[AVAudioEngine alloc] init];
        AVAudioFormat *hwFmt = [engine.outputNode inputFormatForBus:0];
        printf("device format: %.0f Hz, %u ch, interleaved=%d\n", hwFmt.sampleRate,
               hwFmt.channelCount, hwFmt.isInterleaved);

        // source PCM buffer in the file's format
        AVAudioFormat *srcFmt = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                                                  sampleRate:(double)a.rate
                                                                    channels:(AVAudioChannelCount)a.channels
                                                                  interleaved:YES];
        AVAudioPCMBuffer *srcBuf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:srcFmt frameCapacity:a.frames];
        srcBuf.frameLength = a.frames;
        memcpy(srcBuf.floatChannelData[0], a.samples, (size_t)a.frames * a.channels * sizeof(float));
        if (volume != 1.0f)
            for (size_t i = 0; i < (size_t)a.frames * a.channels; i++)
                srcBuf.floatChannelData[0][i] *= volume;

        // convert to the device's format once, up front (a real engine does this
        // per-sample/per-event in its mixer; here the whole file is pre-converted)
        AVAudioConverter *conv = [[AVAudioConverter alloc] initFromFormat:srcFmt toFormat:hwFmt];
        if (!conv) { fprintf(stderr, "converter creation failed\n"); return 2; }
        AVAudioFramePosition est =
            (AVAudioFramePosition)((double)a.frames * hwFmt.sampleRate / srcFmt.sampleRate) + 4096;
        AVAudioPCMBuffer *dstBuf =
            [[AVAudioPCMBuffer alloc] initWithPCMFormat:hwFmt frameCapacity:(AVAudioFrameCount)est];
        if (![conv convertToBuffer:dstBuf fromBuffer:srcBuf error:&err]) {
            fprintf(stderr, "convert: %s\n", err.localizedDescription.UTF8String);
            return 2;
        }
        uint32_t out_frames = dstBuf.frameLength;
        uint32_t out_ch = hwFmt.channelCount;
        float *pcm = dstBuf.floatChannelData[0]; // hwFmt is interleaved? verify below
        if (!hwFmt.isInterleaved && hwFmt.channelCount > 1) {
            // deinterleave into our own interleaved copy for the render block
            float *il = calloc((size_t)out_frames * out_ch, sizeof(float));
            for (uint32_t c = 0; c < out_ch; c++)
                for (uint32_t i = 0; i < out_frames; i++)
                    il[(size_t)i * out_ch + c] = dstBuf.floatChannelData[c][i];
            pcm = il;
        }
        printf("converted %u -> %u frames\n", a.frames, out_frames);

        // render-block source: the engine pulls samples from us in real time
        __block atomic_uint pos = 0;          // float-sample position
        __block atomic_int exhausted = 0;     // data fully rendered
        AVAudioFormat *nodeFmt = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                                                   sampleRate:hwFmt.sampleRate
                                                                     channels:(AVAudioChannelCount)out_ch
                                                                   interleaved:YES];
        AVAudioSourceNode *node = [[AVAudioSourceNode alloc]
            initWithFormat:nodeFmt
                renderBlock:^OSStatus(BOOL *isSilence, const AudioTimeStamp *ts,
                                      AVAudioFrameCount frameCount, AudioBufferList *outData) {
                    (void)isSilence; (void)ts;
                    uint64_t total = (uint64_t)out_frames * out_ch;
                    uint64_t p = atomic_load(&pos);
                    uint64_t avail = total > p ? total - p : 0;
                    uint64_t take = avail < frameCount * out_ch ? avail : (uint64_t)frameCount * out_ch;
                    Float32 *dst = (Float32 *)outData->mBuffers[0].mData;
                    if (take) {
                        memcpy(dst, pcm + p, take * sizeof(float));
                        atomic_store(&pos, p + take);
                    } else {
                        memset(dst, 0, (size_t)frameCount * out_ch * sizeof(float));
                        atomic_store(&exhausted, 1);
                    }
                    outData->mNumberBuffers = 1;
                    outData->mBuffers[0].mDataByteSize = frameCount * out_ch * sizeof(float);
                    return noErr;
                }];
        [engine attachNode:node];
        if (![engine connect:node to:engine.outputNode format:nodeFmt error:&err]) {
            fprintf(stderr, "connect: %s\n", err.localizedDescription.UTF8String);
            return 2;
        }
        [engine prepare];
        struct timespec t_start, t_now;
        clock_gettime(CLOCK_MONOTONIC, &t_start);
        if (![engine startAndReturnError:&err]) {
            fprintf(stderr, "engine start: %s\n", err.localizedDescription.UTF8String);
            return 2;
        }
        printf("rendering...\n");

        // poll until the render block has handed out every sample (+ tail margin)
        double deadline = (double)a.frames / a.rate + 10.0; // watchdog
        while (!atomic_load(&exhausted)) {
            usleep(2000);
            clock_gettime(CLOCK_MONOTONIC, &t_now);
            double el = (t_now.tv_sec - t_start.tv_sec) + (t_now.tv_nsec - t_start.tv_nsec) / 1e9;
            if (el > deadline) {
                fprintf(stderr, "WATCHDOG: render stalled at %llu/%u samples after %.1fs\n",
                        (unsigned long long)atomic_load(&pos), out_frames * out_ch, el);
                break;
            }
        }
        usleep(150000); // let the audible tail ring out
        [engine stop];
        printf("done (%llu samples rendered)\n", (unsigned long long)atomic_load(&pos));
    }
    return 0;
}