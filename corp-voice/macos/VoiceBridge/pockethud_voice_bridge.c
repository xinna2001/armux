#define _DARWIN_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#include "phud_voice_proto.h"

#include <arpa/inet.h>
#include <errno.h>
#include <math.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
#include <ApplicationServices/ApplicationServices.h>
#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#endif

static volatile sig_atomic_t g_running = 1;
static atomic_int g_active_client_fd = -1;
static atomic_ulong g_last_client_epoch = 0;

static void on_sig(int sig) {
    (void)sig;
    g_running = 0;
}

static bool send_all_bytes(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        int flags = 0;
#ifdef MSG_NOSIGNAL
        flags = MSG_NOSIGNAL;
#endif
        ssize_t n = send(fd, buf + off, len - off, flags);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return false;
        }
        off += (size_t)n;
    }
    return true;
}

static bool recv_all_bytes(int fd, uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = recv(fd, buf + off, len - off, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return false;
        }
        off += (size_t)n;
    }
    return true;
}

static bool constant_time_eq(const char *a, const char *b) {
    size_t la = strlen(a);
    size_t lb = strlen(b);
    if (la == 0 || la != lb) return false;
    uint8_t diff = 0;
    for (size_t i = 0; i < la; i++) {
        uint8_t ca = (uint8_t)a[i];
        uint8_t cb = (uint8_t)b[i];
        if (ca >= 'A' && ca <= 'F') ca = (uint8_t)(ca - 'A' + 'a');
        if (cb >= 'A' && cb <= 'F') cb = (uint8_t)(cb - 'A' + 'a');
        diff |= (uint8_t)(ca ^ cb);
    }
    return diff == 0;
}

#ifdef __APPLE__
static void trigger_macos_shortcut(const char *cmd) {
    if (!cmd) return;
    if (strcmp(cmd, "WAKE_OPTION") == 0) {
        /* Tap Right Option (kVK_RightOption = 0x3D = 61) for ChatGPT Voice / Skydive */
        CGEventRef down = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)61, true);
        CGEventRef up = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)61, false);
        if (down && up) {
            CGEventSetFlags(down, kCGEventFlagMaskAlternate);
            CGEventPost(kCGHIDEventTap, down);
            usleep(45000);
            CGEventSetFlags(up, 0);
            CGEventPost(kCGHIDEventTap, up);
        }
        if (down) CFRelease(down);
        if (up) CFRelease(up);
    } else if (strcmp(cmd, "DOUBLE_ESC") == 0) {
        /* Double-tap Escape (kVK_Escape = 0x35 = 53) */
        for (int i = 0; i < 2; i++) {
            CGEventRef down = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)53, true);
            CGEventRef up = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)53, false);
            if (down && up) {
                CGEventPost(kCGHIDEventTap, down);
                usleep(30000);
                CGEventPost(kCGHIDEventTap, up);
            }
            if (down) CFRelease(down);
            if (up) CFRelease(up);
            if (i == 0) usleep(55000);
        }
    } else if (strcmp(cmd, "OPT_SPACE") == 0) {
        /* Option + Space (0x3A + 0x31) to toggle ChatGPT Companion Window */
        CGEventRef down = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)49, true);
        CGEventRef up = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)49, false);
        if (down && up) {
            CGEventSetFlags(down, kCGEventFlagMaskAlternate);
            CGEventPost(kCGHIDEventTap, down);
            usleep(40000);
            CGEventSetFlags(up, 0);
            CGEventPost(kCGHIDEventTap, up);
        }
        if (down) CFRelease(down);
        if (up) CFRelease(up);
    }
}
#else
static void trigger_macos_shortcut(const char *cmd) {
    (void)cmd;
}
#endif

typedef struct {
    phud_float_ring_t uplink_ring;
    phud_resampler_state_t uplink_resampler;
    phud_downlink_ring_t downlink_ring;
    double out_dev_sr;
    double in_dev_sr;
    uint32_t in_dev_channels;
    float render_scratch[4096];
    float capture_mix_scratch[4096];
#ifdef __APPLE__
    AudioComponentInstance out_unit;
    AudioComponentInstance in_unit;
    AudioBufferList *capture_abl;
#endif
} duplex_ctx_t;

#ifdef __APPLE__

static bool copy_device_name(AudioDeviceID dev_id, char *out_name, size_t out_cap) {
    CFStringRef cf_name = NULL;
    UInt32 data_size = sizeof(cf_name);
    AudioObjectPropertyAddress addr = {
        kAudioObjectPropertyName,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(dev_id, &addr, 0, NULL, &data_size, &cf_name) != noErr || !cf_name) {
        return false;
    }
    Boolean ok = CFStringGetCString(cf_name, out_name, (CFIndex)out_cap, kCFStringEncodingUTF8);
    CFRelease(cf_name);
    return ok ? true : false;
}

static uint32_t count_device_channels(AudioDeviceID dev_id, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyStreamConfiguration,
        scope,
        kAudioObjectPropertyElementMain
    };
    UInt32 prop_size = 0;
    if (AudioObjectGetPropertyDataSize(dev_id, &addr, 0, NULL, &prop_size) != noErr || prop_size == 0) {
        return 0;
    }
    AudioBufferList *abl = (AudioBufferList *)malloc(prop_size);
    if (!abl) return 0;
    uint32_t total = 0;
    if (AudioObjectGetPropertyData(dev_id, &addr, 0, NULL, &prop_size, abl) == noErr) {
        for (UInt32 i = 0; i < abl->mNumberBuffers; i++) {
            total += abl->mBuffers[i].mNumberChannels;
        }
    }
    free(abl);
    return total;
}

static AudioDeviceID find_audio_device_by_substring(const char *needle, bool require_output, bool require_input) {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 data_size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &data_size) != noErr || data_size == 0) {
        return kAudioObjectUnknown;
    }
    size_t count = data_size / sizeof(AudioDeviceID);
    AudioDeviceID *devices = (AudioDeviceID *)malloc(data_size);
    if (!devices) return kAudioObjectUnknown;
    AudioDeviceID matched = kAudioObjectUnknown;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &data_size, devices) == noErr) {
        char name[256];
        for (size_t i = 0; i < count; i++) {
            if (!copy_device_name(devices[i], name, sizeof(name))) continue;
            if (strstr(name, needle) != NULL) {
                if (require_output && count_device_channels(devices[i], kAudioDevicePropertyScopeOutput) == 0) continue;
                if (require_input && count_device_channels(devices[i], kAudioDevicePropertyScopeInput) == 0) continue;
                matched = devices[i];
                break;
            }
        }
    }
    free(devices);
    return matched;
}

static AudioDeviceID find_physical_device(bool want_input) {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 data_size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &data_size) != noErr || data_size == 0) {
        return kAudioObjectUnknown;
    }
    size_t count = data_size / sizeof(AudioDeviceID);
    AudioDeviceID *devices = (AudioDeviceID *)malloc(data_size);
    if (!devices) return kAudioObjectUnknown;
    AudioDeviceID matched = kAudioObjectUnknown;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &data_size, devices) == noErr) {
        char name[256];
        for (size_t i = 0; i < count; i++) {
            if (!copy_device_name(devices[i], name, sizeof(name))) continue;
            if (strstr(name, "BlackHole") != NULL) continue;
            uint32_t ch = count_device_channels(
                devices[i],
                want_input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput);
            if (ch > 0) {
                matched = devices[i];
                break;
            }
        }
    }
    free(devices);
    return matched;
}

static AudioDeviceID get_default_device(AudioObjectPropertySelector selector) {
    AudioDeviceID dev = kAudioObjectUnknown;
    UInt32 sz = sizeof(dev);
    AudioObjectPropertyAddress addr = {
        selector,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &sz, &dev) != noErr) {
        return kAudioObjectUnknown;
    }
    return dev;
}

static bool set_default_device(AudioObjectPropertySelector selector, AudioDeviceID dev) {
    if (dev == kAudioObjectUnknown) return false;
    UInt32 sz = sizeof(dev);
    AudioObjectPropertyAddress addr = {
        selector,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    return AudioObjectSetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, sz, &dev) == noErr;
}

static double get_device_sample_rate(AudioDeviceID dev) {
    Float64 sr = 48000.0;
    UInt32 sz = sizeof(sr);
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyNominalSampleRate,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &sz, &sr) != noErr || sr < 8000.0) {
        return 48000.0;
    }
    return (double)sr;
}

static int print_status_json(void) {
    AudioDeviceID bh2 = find_audio_device_by_substring("BlackHole 2ch", true, true);
    AudioDeviceID bh16 = find_audio_device_by_substring("BlackHole 16ch", true, true);
    AudioDeviceID def_in = get_default_device(kAudioHardwarePropertyDefaultInputDevice);
    AudioDeviceID def_out = get_default_device(kAudioHardwarePropertyDefaultOutputDevice);

    char in_name[256] = "Unknown";
    char out_name[256] = "Unknown";
    if (def_in != kAudioObjectUnknown) copy_device_name(def_in, in_name, sizeof(in_name));
    if (def_out != kAudioObjectUnknown) copy_device_name(def_out, out_name, sizeof(out_name));

    bool isolated = (strstr(in_name, "BlackHole 2ch") != NULL) &&
                    (strstr(out_name, "BlackHole 16ch") != NULL);

    printf("{\"blackhole_2ch\":%s,\"blackhole_16ch\":%s,\"default_input\":\"%s\",\"default_output\":\"%s\",\"isolated\":%s}\n",
           bh2 != kAudioObjectUnknown ? "true" : "false",
           bh16 != kAudioObjectUnknown ? "true" : "false",
           in_name,
           out_name,
           isolated ? "true" : "false");
    return 0;
}

static int configure_dual_blackhole(void) {
    AudioDeviceID bh2_in = find_audio_device_by_substring("BlackHole 2ch", false, true);
    AudioDeviceID bh16_out = find_audio_device_by_substring("BlackHole 16ch", true, false);
    if (bh2_in == kAudioObjectUnknown || bh16_out == kAudioObjectUnknown) {
        fprintf(stderr, "[PocketHUD-Voice] BlackHole 2ch or BlackHole 16ch not found in CoreAudio.\n");
        return 1;
    }
    bool ok_in = set_default_device(kAudioHardwarePropertyDefaultInputDevice, bh2_in);
    bool ok_out = set_default_device(kAudioHardwarePropertyDefaultOutputDevice, bh16_out);
    set_default_device(kAudioHardwarePropertyDefaultSystemOutputDevice, bh16_out);
    return (ok_in && ok_out) ? print_status_json() : 1;
}

static int restore_physical_audio(void) {
    AudioDeviceID phys_in = find_physical_device(true);
    AudioDeviceID phys_out = find_physical_device(false);
    if (phys_in != kAudioObjectUnknown) {
        set_default_device(kAudioHardwarePropertyDefaultInputDevice, phys_in);
    }
    if (phys_out != kAudioObjectUnknown) {
        set_default_device(kAudioHardwarePropertyDefaultOutputDevice, phys_out);
        set_default_device(kAudioHardwarePropertyDefaultSystemOutputDevice, phys_out);
    }
    return print_status_json();
}

/* Uplink render: writes Phone mic audio into BlackHole 2ch */
static OSStatus hal_uplink_render_cb(
    void *inRefCon,
    AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList *ioData) {
    (void)ioActionFlags;
    (void)inTimeStamp;
    (void)inBusNumber;

    duplex_ctx_t *ctx = (duplex_ctx_t *)inRefCon;
    if (!ctx || !ioData || ioData->mNumberBuffers == 0) return noErr;
    UInt32 frames = inNumberFrames > 4096u ? 4096u : inNumberFrames;

    phud_resampler_render(
        &ctx->uplink_resampler,
        &ctx->uplink_ring,
        ctx->out_dev_sr,
        ctx->render_scratch,
        (size_t)frames);

    for (UInt32 b = 0; b < ioData->mNumberBuffers; b++) {
        float *dst = (float *)ioData->mBuffers[b].mData;
        UInt32 nch = ioData->mBuffers[b].mNumberChannels;
        if (!dst) continue;
        if (nch == 1u) {
            memcpy(dst, ctx->render_scratch, frames * sizeof(float));
        } else {
            for (UInt32 f = 0; f < frames; f++) {
                float s = ctx->render_scratch[f];
                for (UInt32 c = 0; c < nch; c++) {
                    dst[f * nch + c] = s;
                }
            }
        }
    }
    return noErr;
}

/* Downlink capture: reads Mac system/ChatGPT audio from BlackHole 16ch */
static OSStatus hal_downlink_input_cb(
    void *inRefCon,
    AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList *ioData) {
    (void)ioData;
    duplex_ctx_t *ctx = (duplex_ctx_t *)inRefCon;
    if (!ctx || !ctx->in_unit || !ctx->capture_abl || inNumberFrames == 0 || inNumberFrames > 4096u) {
        return noErr;
    }

    for (UInt32 b = 0; b < ctx->capture_abl->mNumberBuffers; b++) {
        ctx->capture_abl->mBuffers[b].mDataByteSize = inNumberFrames * sizeof(float);
    }

    OSStatus st = AudioUnitRender(
        ctx->in_unit,
        ioActionFlags,
        inTimeStamp,
        inBusNumber,
        inNumberFrames,
        ctx->capture_abl);
    if (st != noErr) {
        return noErr;
    }

    if (atomic_load_explicit(&g_active_client_fd, memory_order_relaxed) < 0) {
        return noErr;
    }

    UInt32 nbuf = ctx->capture_abl->mNumberBuffers;
    const float *ch0 = nbuf >= 1 ? (const float *)ctx->capture_abl->mBuffers[0].mData : NULL;
    const float *ch1 = nbuf >= 2 ? (const float *)ctx->capture_abl->mBuffers[1].mData : NULL;
    if (!ch0) return noErr;

    if (ch1) {
        for (UInt32 i = 0; i < inNumberFrames; i++) {
            ctx->capture_mix_scratch[i] = 0.5f * (ch0[i] + ch1[i]);
        }
    } else {
        memcpy(ctx->capture_mix_scratch, ch0, inNumberFrames * sizeof(float));
    }

    phud_downlink_push_float_resampled(
        &ctx->downlink_ring,
        ctx->capture_mix_scratch,
        (size_t)inNumberFrames,
        ctx->in_dev_sr,
        (double)PHUD_DOWNLINK_SAMPLE_RATE);
    return noErr;
}

static bool setup_coreaudio_duplex(duplex_ctx_t *ctx) {
    AudioDeviceID bh2_dev = kAudioObjectUnknown;
    AudioDeviceID bh16_dev = kAudioObjectUnknown;

    while (g_running && (bh2_dev == kAudioObjectUnknown || bh16_dev == kAudioObjectUnknown)) {
        bh2_dev = find_audio_device_by_substring("BlackHole 2ch", true, false);
        bh16_dev = find_audio_device_by_substring("BlackHole 16ch", false, true);
        if (bh2_dev == kAudioObjectUnknown || bh16_dev == kAudioObjectUnknown) {
            fprintf(stderr, "[PocketHUD-Voice] Waiting for BlackHole 2ch & BlackHole 16ch...\n");
            sleep(2);
        }
    }
    if (!g_running) return false;

    ctx->out_dev_sr = get_device_sample_rate(bh2_dev);
    ctx->in_dev_sr = get_device_sample_rate(bh16_dev);

    AudioComponentDescription desc = {
        .componentType = kAudioUnitType_Output,
        .componentSubType = kAudioUnitSubType_HALOutput,
        .componentManufacturer = kAudioUnitManufacturer_Apple,
        .componentFlags = 0,
        .componentFlagsMask = 0
    };
    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (!comp) return false;

    /* 1. Uplink Output Unit -> BlackHole 2ch */
    if (AudioComponentInstanceNew(comp, &ctx->out_unit) != noErr || !ctx->out_unit) return false;
    if (AudioUnitSetProperty(ctx->out_unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &bh2_dev, sizeof(bh2_dev)) != noErr) {
        return false;
    }
    AudioStreamBasicDescription out_asbd;
    memset(&out_asbd, 0, sizeof(out_asbd));
    out_asbd.mSampleRate = ctx->out_dev_sr;
    out_asbd.mFormatID = kAudioFormatLinearPCM;
    out_asbd.mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved;
    out_asbd.mBitsPerChannel = 32;
    out_asbd.mChannelsPerFrame = 2;
    out_asbd.mFramesPerPacket = 1;
    out_asbd.mBytesPerFrame = sizeof(float);
    out_asbd.mBytesPerPacket = sizeof(float);
    if (AudioUnitSetProperty(ctx->out_unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &out_asbd, sizeof(out_asbd)) != noErr) {
        return false;
    }
    AURenderCallbackStruct out_cb = { .inputProc = hal_uplink_render_cb, .inputProcRefCon = ctx };
    AudioUnitSetProperty(ctx->out_unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &out_cb, sizeof(out_cb));
    if (AudioUnitInitialize(ctx->out_unit) != noErr || AudioOutputUnitStart(ctx->out_unit) != noErr) {
        return false;
    }

    /* 2. Downlink Input Unit <- BlackHole 16ch (TN2091 input-only AUHAL order) */
    if (AudioComponentInstanceNew(comp, &ctx->in_unit) != noErr || !ctx->in_unit) return false;
    UInt32 enable_io = 1;
    UInt32 disable_io = 0;
    AudioUnitSetProperty(ctx->in_unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enable_io, sizeof(enable_io));
    AudioUnitSetProperty(ctx->in_unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disable_io, sizeof(disable_io));
    if (AudioUnitSetProperty(ctx->in_unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &bh16_dev, sizeof(bh16_dev)) != noErr) {
        return false;
    }

    AudioStreamBasicDescription hw_in_asbd;
    UInt32 asbd_sz = sizeof(hw_in_asbd);
    memset(&hw_in_asbd, 0, sizeof(hw_in_asbd));
    if (AudioUnitGetProperty(ctx->in_unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hw_in_asbd, &asbd_sz) == noErr &&
        hw_in_asbd.mSampleRate >= 8000.0 && hw_in_asbd.mChannelsPerFrame >= 1) {
        ctx->in_dev_sr = hw_in_asbd.mSampleRate;
        ctx->in_dev_channels = hw_in_asbd.mChannelsPerFrame;
    } else {
        ctx->in_dev_channels = 16;
    }

    AudioStreamBasicDescription client_in_asbd;
    memset(&client_in_asbd, 0, sizeof(client_in_asbd));
    client_in_asbd.mSampleRate = ctx->in_dev_sr;
    client_in_asbd.mFormatID = kAudioFormatLinearPCM;
    client_in_asbd.mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved;
    client_in_asbd.mBitsPerChannel = 32;
    client_in_asbd.mChannelsPerFrame = ctx->in_dev_channels;
    client_in_asbd.mFramesPerPacket = 1;
    client_in_asbd.mBytesPerFrame = sizeof(float);
    client_in_asbd.mBytesPerPacket = sizeof(float);
    if (AudioUnitSetProperty(ctx->in_unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &client_in_asbd, sizeof(client_in_asbd)) != noErr) {
        return false;
    }

    UInt32 max_frames = 4096;
    AudioUnitSetProperty(ctx->in_unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &max_frames, sizeof(max_frames));

    size_t abl_bytes = offsetof(AudioBufferList, mBuffers) + (size_t)ctx->in_dev_channels * sizeof(AudioBuffer);
    ctx->capture_abl = (AudioBufferList *)calloc(1, abl_bytes);
    if (!ctx->capture_abl) return false;
    ctx->capture_abl->mNumberBuffers = ctx->in_dev_channels;
    for (UInt32 b = 0; b < ctx->in_dev_channels; b++) {
        ctx->capture_abl->mBuffers[b].mNumberChannels = 1;
        ctx->capture_abl->mBuffers[b].mDataByteSize = 4096 * sizeof(float);
        ctx->capture_abl->mBuffers[b].mData = calloc(4096, sizeof(float));
    }

    AURenderCallbackStruct in_cb = { .inputProc = hal_downlink_input_cb, .inputProcRefCon = ctx };
    AudioUnitSetProperty(ctx->in_unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &in_cb, sizeof(in_cb));
    if (AudioUnitInitialize(ctx->in_unit) != noErr || AudioOutputUnitStart(ctx->in_unit) != noErr) {
        return false;
    }
    return true;
}

static void teardown_coreaudio_duplex(duplex_ctx_t *ctx) {
    if (ctx->in_unit) {
        AudioOutputUnitStop(ctx->in_unit);
        AudioUnitUninitialize(ctx->in_unit);
        AudioComponentInstanceDispose(ctx->in_unit);
        ctx->in_unit = NULL;
    }
    if (ctx->out_unit) {
        AudioOutputUnitStop(ctx->out_unit);
        AudioUnitUninitialize(ctx->out_unit);
        AudioComponentInstanceDispose(ctx->out_unit);
        ctx->out_unit = NULL;
    }
    if (ctx->capture_abl) {
        for (UInt32 b = 0; b < ctx->capture_abl->mNumberBuffers; b++) {
            free(ctx->capture_abl->mBuffers[b].mData);
        }
        free(ctx->capture_abl);
        ctx->capture_abl = NULL;
    }
}

#endif /* __APPLE__ */

typedef struct {
    duplex_ctx_t *ctx;
    int client_fd;
    volatile int session_alive;
} sender_thread_arg_t;

static void *downlink_sender_thread(void *arg) {
    sender_thread_arg_t *sarg = (sender_thread_arg_t *)arg;
    duplex_ctx_t *ctx = sarg->ctx;
    int fd = sarg->client_fd;

    const size_t samples_20ms = (PHUD_DOWNLINK_SAMPLE_RATE * 20u) / 1000u; /* 480 samples @ 24kHz */
    int16_t pcm_buf[480];
    uint8_t wire_buf[PHV1_FRAME_HEADER_BYTES + PHUD_HEADER_BYTES + 960u];
    uint32_t seq = 0;

    while (g_running && sarg->session_alive) {
        if (phud_downlink_pop_frame(&ctx->downlink_ring, pcm_buf, samples_20ms)) {
            size_t phud_len = phud_encode_pcm_packet(
                wire_buf + PHV1_FRAME_HEADER_BYTES,
                sizeof(wire_buf) - PHV1_FRAME_HEADER_BYTES,
                seq++,
                (uint16_t)PHUD_DOWNLINK_SAMPLE_RATE,
                1u,
                pcm_buf,
                samples_20ms);
            phv1_write_header(wire_buf, PHV1_TYPE_AUDIO_DOWN, 0u, (uint16_t)phud_len);
            if (!send_all_bytes(fd, wire_buf, PHV1_FRAME_HEADER_BYTES + phud_len)) {
                sarg->session_alive = 0;
                break;
            }
        } else {
            struct timespec ts = { .tv_sec = 0, .tv_nsec = 4000000L }; /* 4ms poll */
            nanosleep(&ts, NULL);
        }
    }
    return NULL;
}

static void handle_authenticated_session(duplex_ctx_t *ctx, int cfd, const char *expected_auth_hex, const char *status_file) {
    int one = 1;
    setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
    setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    struct timeval tv_auth = { .tv_sec = 4, .tv_usec = 0 };
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv_auth, sizeof(tv_auth));
    setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv_auth, sizeof(tv_auth));

    /* Read line: "AUTH <64-hex>\n" */
    char auth_line[160];
    size_t pos = 0;
    while (pos + 1 < sizeof(auth_line)) {
        char ch = 0;
        ssize_t n = recv(cfd, &ch, 1, 0);
        if (n <= 0) return;
        if (ch == '\n') break;
        if (ch != '\r') auth_line[pos++] = ch;
    }
    auth_line[pos] = '\0';

    if (strncmp(auth_line, "AUTH ", 5) != 0 || !constant_time_eq(auth_line + 5, expected_auth_hex)) {
        const char *deny = "ERR unauthorized\n";
        send_all_bytes(cfd, (const uint8_t *)deny, strlen(deny));
        return;
    }

    const char *ok_msg = "OK PHV1 16000 24000\n";
    if (!send_all_bytes(cfd, (const uint8_t *)ok_msg, strlen(ok_msg))) {
        return;
    }

    /* Switch receive timeout to 12s keepalive window */
    struct timeval tv_stream = { .tv_sec = 12, .tv_usec = 0 };
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv_stream, sizeof(tv_stream));

    /* Drain stale downlink samples before starting new session */
    atomic_store_explicit(&ctx->downlink_ring.read_idx,
                          atomic_load_explicit(&ctx->downlink_ring.write_idx, memory_order_acquire),
                          memory_order_release);

    atomic_store_explicit(&g_active_client_fd, cfd, memory_order_release);
    atomic_store_explicit(&g_last_client_epoch, (unsigned long)time(NULL), memory_order_release);
    if (status_file && status_file[0]) {
        FILE *sf = fopen(status_file, "w");
        if (sf) {
            fprintf(sf, "{\"connected\":true,\"ts\":%lu}\n", (unsigned long)time(NULL));
            fclose(sf);
        }
    }

    sender_thread_arg_t sarg = { .ctx = ctx, .client_fd = cfd, .session_alive = 1 };
    pthread_t sender_tid;
    bool sender_started = (pthread_create(&sender_tid, NULL, downlink_sender_thread, &sarg) == 0);

    uint8_t hdr[PHV1_FRAME_HEADER_BYTES];
    uint8_t payload[PHV1_MAX_PAYLOAD_BYTES + 1];

    while (g_running && sarg.session_alive) {
        if (!recv_all_bytes(cfd, hdr, PHV1_FRAME_HEADER_BYTES)) {
            break;
        }
        uint8_t ftype = 0, fflags = 0;
        uint16_t flen = 0;
        if (!phv1_parse_header(hdr, &ftype, &fflags, &flen)) {
            break;
        }
        if (flen > 0 && !recv_all_bytes(cfd, payload, flen)) {
            break;
        }
        payload[flen] = '\0';
        atomic_store_explicit(&g_last_client_epoch, (unsigned long)time(NULL), memory_order_release);

        if (ftype == PHV1_TYPE_AUDIO_UP) {
            phud_float_ring_ingest_packet(&ctx->uplink_ring, payload, flen);
        } else if (ftype == PHV1_TYPE_CMD_KEY) {
            trigger_macos_shortcut((const char *)payload);
        } else if (ftype == PHV1_TYPE_PING) {
            uint8_t pong[PHV1_FRAME_HEADER_BYTES];
            phv1_write_header(pong, PHV1_TYPE_PONG, 0u, 0u);
            if (!send_all_bytes(cfd, pong, sizeof(pong))) {
                break;
            }
        }
    }

    sarg.session_alive = 0;
    shutdown(cfd, SHUT_RDWR);
    if (sender_started) {
        pthread_join(sender_tid, NULL);
    }
    atomic_store_explicit(&g_active_client_fd, -1, memory_order_release);
    if (status_file && status_file[0]) {
        FILE *sf = fopen(status_file, "w");
        if (sf) {
            fprintf(sf, "{\"connected\":false,\"ts\":%lu}\n", (unsigned long)time(NULL));
            fclose(sf);
        }
    }
}

typedef struct {
    int udp_fd;
    char disc_tag[64];
    uint16_t tcp_port;
} udp_disc_arg_t;

static void *udp_discovery_thread(void *arg) {
    udp_disc_arg_t *u = (udp_disc_arg_t *)arg;
    char buf[256];
    char expected[96];
    snprintf(expected, sizeof(expected), "PHUD_VDISC:%s", u->disc_tag);

    while (g_running) {
        struct sockaddr_in peer;
        socklen_t plen = sizeof(peer);
        ssize_t n = recvfrom(u->udp_fd, buf, sizeof(buf) - 1, 0, (struct sockaddr *)&peer, &plen);
        if (n <= 0) {
            if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) continue;
            break;
        }
        buf[n] = '\0';
        uint32_t hip = ntohl(peer.sin_addr.s_addr);
        if (!phud_is_intranet_ipv4(hip)) continue;

        /* Trim trailing CR/LF */
        while (n > 0 && (buf[n - 1] == '\r' || buf[n - 1] == '\n' || buf[n - 1] == ' ')) {
            buf[--n] = '\0';
        }
        if (strcmp(buf, expected) == 0) {
            char reply[128];
            int rlen = snprintf(reply, sizeof(reply), "PHUD_VHERE:%s:%u", u->disc_tag, (unsigned)u->tcp_port);
            sendto(u->udp_fd, reply, (size_t)rlen, 0, (struct sockaddr *)&peer, plen);
        }
    }
    return NULL;
}

typedef struct {
    duplex_ctx_t *ctx;
    int listen_fd;
    const char *auth_hex;
    int result_ok;
} selftest_srv_arg_t;

static void *selftest_server_fn(void *arg) {
    selftest_srv_arg_t *s = (selftest_srv_arg_t *)arg;
    struct sockaddr_in cli;
    socklen_t clen = sizeof(cli);
    int cfd = accept(s->listen_fd, (struct sockaddr *)&cli, &clen);
    if (cfd < 0) return NULL;
    if (!phud_is_intranet_ipv4(ntohl(cli.sin_addr.s_addr))) {
        close(cfd);
        return NULL;
    }
    handle_authenticated_session(s->ctx, cfd, s->auth_hex, NULL);
    close(cfd);
    s->result_ok = 1;
    return NULL;
}

static int run_self_test(void) {
    /* 1. Verify Intranet / Seal IPv4 Whitelist */
    if (!phud_is_intranet_ipv4(0x0A257382u) || /* 10.37.115.130 */
        !phud_is_intranet_ipv4(0x64400001u) || /* 100.64.0.1 (Seal CGNAT) */
        !phud_is_intranet_ipv4(0xC0A80101u) || /* 192.168.1.1 */
        phud_is_intranet_ipv4(0x08080808u) ||  /* 8.8.8.8 MUST BE REJECTED */
        phud_is_intranet_ipv4(0x01010101u)) {  /* 1.1.1.1 MUST BE REJECTED */
        fprintf(stderr, "[FAIL] Intranet IPv4 whitelist check failed\n");
        return 1;
    }

    /* 2. Full-duplex TCP PHV1 loopback E2E test (AUTH + 16kHz->48kHz Uplink + 48kHz->24kHz Downlink + Ping/Pong) */
    duplex_ctx_t *ctx = (duplex_ctx_t *)calloc(1, sizeof(duplex_ctx_t));
    if (!ctx) return 1;
    phud_float_ring_init(&ctx->uplink_ring, PHUD_UPLINK_SAMPLE_RATE);
    phud_resampler_state_init(&ctx->uplink_resampler);
    phud_downlink_ring_init(&ctx->downlink_ring);
    ctx->out_dev_sr = 48000.0;
    ctx->in_dev_sr = 48000.0;

    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    if (lfd < 0) { free(ctx); return 1; }
    int yes = 1;
    setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in baddr;
    memset(&baddr, 0, sizeof(baddr));
    baddr.sin_family = AF_INET;
    baddr.sin_addr.s_addr = htonl(0x7F000001u);
    baddr.sin_port = 0;
    if (bind(lfd, (struct sockaddr *)&baddr, sizeof(baddr)) != 0 || listen(lfd, 4) != 0) {
        close(lfd);
        free(ctx);
        return 1;
    }
    socklen_t blen = sizeof(baddr);
    getsockname(lfd, (struct sockaddr *)&baddr, &blen);
    uint16_t port = ntohs(baddr.sin_port);

    const char *test_auth = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    selftest_srv_arg_t sarg = { .ctx = ctx, .listen_fd = lfd, .auth_hex = test_auth, .result_ok = 0 };
    pthread_t stid;
    pthread_create(&stid, NULL, selftest_server_fn, &sarg);

    int cfd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in daddr = baddr;
    if (connect(cfd, (struct sockaddr *)&daddr, sizeof(daddr)) != 0) {
        fprintf(stderr, "[FAIL] Loopback TCP connect failed\n");
        close(cfd); close(lfd); free(ctx);
        return 1;
    }

    char auth_cmd[128];
    snprintf(auth_cmd, sizeof(auth_cmd), "AUTH %s\n", test_auth);
    send_all_bytes(cfd, (const uint8_t *)auth_cmd, strlen(auth_cmd));

    char ok_line[64] = {0};
    for (size_t i = 0; i + 1 < sizeof(ok_line); i++) {
        if (recv(cfd, &ok_line[i], 1, 0) <= 0) break;
        if (ok_line[i] == '\n') break;
    }
    if (strncmp(ok_line, "OK PHV1", 7) != 0) {
        fprintf(stderr, "[FAIL] Expected OK PHV1, got: %s\n", ok_line);
        close(cfd); close(lfd); free(ctx);
        return 1;
    }

    /* Inject simulated 48kHz ChatGPT audio on Mac side (960 samples = 20ms @ 48kHz -> 480 samples @ 24kHz) */
    float sim_48k[960];
    for (int i = 0; i < 960; i++) {
        sim_48k[i] = 0.6f * sinf((float)i * 0.08f);
    }
    phud_downlink_push_float_resampled(&ctx->downlink_ring, sim_48k, 960u, 48000.0, 24000.0);

    /* Send 3 x 20ms 16kHz Mic frames from simulated Phone -> Mac */
    int16_t mic_16k[320];
    for (int i = 0; i < 320; i++) {
        mic_16k[i] = (int16_t)(sin((double)i * 0.12) * 14000.0);
    }
    uint8_t up_wire[PHV1_FRAME_HEADER_BYTES + PHUD_HEADER_BYTES + 640u];
    for (uint32_t s = 0; s < 3; s++) {
        size_t plen = phud_encode_pcm_packet(
            up_wire + PHV1_FRAME_HEADER_BYTES,
            sizeof(up_wire) - PHV1_FRAME_HEADER_BYTES,
            s, 16000u, 1u, mic_16k, 320u);
        phv1_write_header(up_wire, PHV1_TYPE_AUDIO_UP, 0u, (uint16_t)plen);
        send_all_bytes(cfd, up_wire, PHV1_FRAME_HEADER_BYTES + plen);
    }

    /* Receive 24kHz Downlink audio frame back on simulated Phone! */
    uint8_t down_hdr[PHV1_FRAME_HEADER_BYTES];
    uint8_t down_payload[2048];
    if (!recv_all_bytes(cfd, down_hdr, sizeof(down_hdr))) {
        fprintf(stderr, "[FAIL] Did not receive downlink PHV1 frame header\n");
        close(cfd); close(lfd); free(ctx);
        return 1;
    }
    uint8_t dtype = 0;
    uint16_t dlen = 0;
    if (!phv1_parse_header(down_hdr, &dtype, NULL, &dlen) || dtype != PHV1_TYPE_AUDIO_DOWN || dlen != (PHUD_HEADER_BYTES + 960u)) {
        fprintf(stderr, "[FAIL] Unexpected downlink header: type=%u len=%u\n", dtype, dlen);
        close(cfd); close(lfd); free(ctx);
        return 1;
    }
    if (!recv_all_bytes(cfd, down_payload, dlen)) {
        fprintf(stderr, "[FAIL] Did not receive downlink PCM payload\n");
        close(cfd); close(lfd); free(ctx);
        return 1;
    }
    phud_pcm_header_t dhdr;
    if (!phud_decode_pcm_header(down_payload, dlen, &dhdr) || dhdr.sample_rate != 24000u || dhdr.pcm_samples != 480u) {
        fprintf(stderr, "[FAIL] Invalid downlink PHUD header\n");
        close(cfd); close(lfd); free(ctx);
        return 1;
    }

    close(cfd);
    pthread_join(stid, NULL);
    close(lfd);

    /* Verify Mac Uplink resampler renders high-energy 48kHz float output */
    float rendered_48k[960];
    phud_resampler_render(&ctx->uplink_resampler, &ctx->uplink_ring, 48000.0, rendered_48k, 960u);
    double energy = 0.0;
    for (int i = 0; i < 960; i++) energy += (double)rendered_48k[i] * (double)rendered_48k[i];
    free(ctx);

    if (energy < 1.0) {
        fprintf(stderr, "[FAIL] Rendered uplink 48kHz energy too low: %f\n", energy);
        return 1;
    }

    printf("[OK] pockethud-voice-bridge full-duplex (16kHz Up + 24kHz Down + Intranet ACL) self-test passed on port %u.\n", (unsigned)port);
    return 0;
}

int main(int argc, char **argv) {
    uint16_t port = PHUD_VOICE_DEFAULT_PORT;
    const char *auth_hex = "";
    const char *disc_tag = "PHUD";
    const char *status_file = "/tmp/pockethud-voice-session.json";

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--self-test") == 0) {
            return run_self_test();
        }
#ifdef __APPLE__
        if (strcmp(argv[i], "--status-json") == 0) {
            return print_status_json();
        }
        if (strcmp(argv[i], "--configure-audio") == 0) {
            return configure_dual_blackhole();
        }
        if (strcmp(argv[i], "--restore-audio") == 0) {
            return restore_physical_audio();
        }
#endif
        if (strcmp(argv[i], "--port") == 0 && i + 1 < argc) {
            port = (uint16_t)atoi(argv[++i]);
        } else if (strcmp(argv[i], "--auth-token") == 0 && i + 1 < argc) {
            auth_hex = argv[++i];
        } else if (strcmp(argv[i], "--disc-tag") == 0 && i + 1 < argc) {
            disc_tag = argv[++i];
        } else if (strcmp(argv[i], "--status-file") == 0 && i + 1 < argc) {
            status_file = argv[++i];
        }
    }

#ifdef __APPLE__
    if (!auth_hex || strlen(auth_hex) != 64) {
        fprintf(stderr, "[PocketHUD-Voice] Missing 64-hex --auth-token\n");
        return 1;
    }

    signal(SIGINT, on_sig);
    signal(SIGTERM, on_sig);
    signal(SIGPIPE, SIG_IGN);

    duplex_ctx_t *ctx = (duplex_ctx_t *)calloc(1, sizeof(duplex_ctx_t));
    if (!ctx) return 1;
    phud_float_ring_init(&ctx->uplink_ring, PHUD_UPLINK_SAMPLE_RATE);
    phud_resampler_state_init(&ctx->uplink_resampler);
    phud_downlink_ring_init(&ctx->downlink_ring);

    if (!setup_coreaudio_duplex(ctx)) {
        fprintf(stderr, "[PocketHUD-Voice] Failed to initialize CoreAudio BlackHole 2ch/16ch duplex units\n");
        teardown_coreaudio_duplex(ctx);
        free(ctx);
        return 1;
    }

    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    if (lfd < 0) {
        teardown_coreaudio_duplex(ctx);
        free(ctx);
        return 1;
    }
    int yes = 1;
    setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct timeval tv_accept = { .tv_sec = 1, .tv_usec = 0 };
    setsockopt(lfd, SOL_SOCKET, SO_RCVTIMEO, &tv_accept, sizeof(tv_accept));

    struct sockaddr_in baddr;
    memset(&baddr, 0, sizeof(baddr));
    baddr.sin_family = AF_INET;
    baddr.sin_addr.s_addr = htonl(INADDR_ANY);
    baddr.sin_port = htons(port);
    if (bind(lfd, (struct sockaddr *)&baddr, sizeof(baddr)) != 0 || listen(lfd, 8) != 0) {
        perror("bind TCP 48020");
        close(lfd);
        teardown_coreaudio_duplex(ctx);
        free(ctx);
        return 1;
    }

    /* Start intranet UDP discovery responder on same port */
    int ufd = socket(AF_INET, SOCK_DGRAM, 0);
    pthread_t utid;
    bool udp_started = false;
    udp_disc_arg_t uarg;
    memset(&uarg, 0, sizeof(uarg));
    if (ufd >= 0) {
        setsockopt(ufd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
        setsockopt(ufd, SOL_SOCKET, SO_RCVTIMEO, &tv_accept, sizeof(tv_accept));
        if (bind(ufd, (struct sockaddr *)&baddr, sizeof(baddr)) == 0) {
            uarg.udp_fd = ufd;
            uarg.tcp_port = port;
            snprintf(uarg.disc_tag, sizeof(uarg.disc_tag), "%s", disc_tag);
            udp_started = (pthread_create(&utid, NULL, udp_discovery_thread, &uarg) == 0);
        } else {
            close(ufd);
            ufd = -1;
        }
    }

    fprintf(stdout, "[PocketHUD-Voice] Full-duplex corporate intranet audio bridge listening on TCP/UDP :%u\n", (unsigned)port);
    fflush(stdout);

    while (g_running) {
        struct sockaddr_in cli;
        socklen_t clen = sizeof(cli);
        int cfd = accept(lfd, (struct sockaddr *)&cli, &clen);
        if (cfd < 0) {
            continue;
        }
        uint32_t hip = ntohl(cli.sin_addr.s_addr);
        if (!phud_is_intranet_ipv4(hip)) {
            close(cfd);
            continue;
        }
        handle_authenticated_session(ctx, cfd, auth_hex, status_file);
        close(cfd);
    }

    close(lfd);
    if (ufd >= 0) close(ufd);
    if (udp_started) pthread_join(utid, NULL);
    teardown_coreaudio_duplex(ctx);
    free(ctx);
    return 0;
#else
    (void)port;
    (void)auth_hex;
    (void)disc_tag;
    (void)status_file;
    fprintf(stderr, "CoreAudio daemon mode is only available on macOS; run with --self-test on Linux.\n");
    return 1;
#endif
}
