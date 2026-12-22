#include "phud_proto.h"

#include <errno.h>
#include <math.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>

#ifdef __APPLE__
#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>
#endif

static volatile sig_atomic_t g_keep_running = 1;

static void handle_signal(int sig) {
    (void)sig;
    g_keep_running = 0;
}

static int run_self_test(void) {
    uint8_t pkt[1024];
    int16_t pcm_in[320];
    for (int i = 0; i < 320; i++) {
        pcm_in[i] = (int16_t)(sin((double)i * 0.1) * 16000.0);
    }

    size_t n = phud_encode_packet(pkt, sizeof(pkt), 42u, 16000u, 1u, pcm_in, 320u);
    if (n != PHUD_HEADER_BYTES + 640u) {
        fprintf(stderr, "[FAIL] Expected 652 encoded bytes, got %zu\n", n);
        return 1;
    }

    phud_frame_header_t hdr;
    if (!phud_decode_header(pkt, n, &hdr) ||
        hdr.seq != 42u || hdr.sample_rate != 16000u ||
        hdr.channels != 1u || hdr.pcm_samples != 320u) {
        fprintf(stderr, "[FAIL] Header decode mismatch\n");
        return 1;
    }

    uint8_t bad_pkt[16] = { 'B', 'A', 'D', '!', 0 };
    if (phud_decode_header(bad_pkt, sizeof(bad_pkt), &hdr)) {
        fprintf(stderr, "[FAIL] Accepted invalid magic\n");
        return 1;
    }

    phud_jitter_ring_t ring;
    phud_ring_init(&ring);
    phud_resampler_t rs;
    phud_resampler_init(&rs);

    /* Push 3 x 20ms frames (960 samples = 60ms >= 40ms prefill) */
    for (uint32_t seq = 0; seq < 3; seq++) {
        size_t len = phud_encode_packet(pkt, sizeof(pkt), seq, 16000u, 1u, pcm_in, 320u);
        if (!phud_ring_ingest_udp_packet(&ring, pkt, len)) {
            fprintf(stderr, "[FAIL] Ring ingest failed at seq=%u\n", seq);
            return 1;
        }
    }
    if (phud_ring_available(&ring) != 960u) {
        fprintf(stderr, "[FAIL] Expected 960 available samples, got %u\n", phud_ring_available(&ring));
        return 1;
    }

    /* Render 48kHz output block (960 frames = 20ms @ 48kHz, consumes ~320 input samples) */
    float out_48k[960];
    phud_resampler_render_mono(&rs, &ring, 48000.0, out_48k, 960u);
    double energy = 0.0;
    for (int i = 0; i < 960; i++) {
        energy += (double)out_48k[i] * (double)out_48k[i];
    }
    if (energy < 1.0) {
        fprintf(stderr, "[FAIL] Upsampled 48kHz signal had near-zero energy (%f)\n", energy);
        return 1;
    }

    printf("[OK] pockethud-mic-bridge protocol + jitter ring + 16k->48k resampler self-test passed.\n");
    return 0;
}

#ifdef __APPLE__

typedef struct {
    phud_jitter_ring_t ring;
    phud_resampler_t resampler;
    double device_sample_rate;
    float scratch_mono[4096];
} bridge_audio_ctx_t;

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
    if (!abl) {
        return 0;
    }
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
    if (!devices) {
        return kAudioObjectUnknown;
    }
    AudioDeviceID matched = kAudioObjectUnknown;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &data_size, devices) == noErr) {
        char name[256];
        for (size_t i = 0; i < count; i++) {
            if (!copy_device_name(devices[i], name, sizeof(name))) {
                continue;
            }
            if (strstr(name, needle) != NULL) {
                if (require_output && count_device_channels(devices[i], kAudioDevicePropertyScopeOutput) == 0) {
                    continue;
                }
                if (require_input && count_device_channels(devices[i], kAudioDevicePropertyScopeInput) == 0) {
                    continue;
                }
                matched = devices[i];
                break;
            }
        }
    }
    free(devices);
    return matched;
}

static bool copy_device_uid(AudioDeviceID dev_id, char *out_uid, size_t out_cap) {
    CFStringRef cf_uid = NULL;
    UInt32 data_size = sizeof(cf_uid);
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyDeviceUID,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(dev_id, &addr, 0, NULL, &data_size, &cf_uid) != noErr || !cf_uid) {
        return false;
    }
    Boolean ok = CFStringGetCString(cf_uid, out_uid, (CFIndex)out_cap, kCFStringEncodingUTF8);
    CFRelease(cf_uid);
    return ok ? true : false;
}

static UInt32 get_device_transport_type(AudioDeviceID dev_id) {
    UInt32 transport = 0;
    UInt32 sz = sizeof(transport);
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyTransportType,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(dev_id, &addr, 0, NULL, &sz, &transport) != noErr) {
        return 0;
    }
    return transport;
}

static bool is_virtual_or_blackhole_name(const char *name) {
    if (!name || !name[0]) return true;
    return strstr(name, "BlackHole") != NULL ||
           strstr(name, "LarkAudio") != NULL ||
           strstr(name, "Feishu") != NULL ||
           strstr(name, "ZoomAudio") != NULL ||
           strstr(name, "Teams Audio") != NULL ||
           strstr(name, "Loopback") != NULL ||
           strstr(name, "Soundflower") != NULL;
}

static AudioDeviceID find_audio_device_by_uid(const char *target_uid, bool require_output, bool require_input) {
    if (!target_uid || !target_uid[0]) return kAudioObjectUnknown;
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
        char uid[256];
        char name[256];
        for (size_t i = 0; i < count; i++) {
            if (!copy_device_uid(devices[i], uid, sizeof(uid))) continue;
            if (strcmp(uid, target_uid) != 0) continue;
            if (copy_device_name(devices[i], name, sizeof(name)) && strstr(name, "BlackHole") != NULL) continue;
            if (require_output && count_device_channels(devices[i], kAudioDevicePropertyScopeOutput) == 0) continue;
            if (require_input && count_device_channels(devices[i], kAudioDevicePropertyScopeInput) == 0) continue;
            matched = devices[i];
            break;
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
    AudioDeviceID builtin_match = kAudioObjectUnknown;
    AudioDeviceID external_hw_match = kAudioObjectUnknown;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &data_size, devices) == noErr) {
        char name[256];
        for (size_t i = 0; i < count; i++) {
            if (!copy_device_name(devices[i], name, sizeof(name))) continue;
            if (is_virtual_or_blackhole_name(name)) continue;
            UInt32 transport = get_device_transport_type(devices[i]);
            if (transport == kAudioDeviceTransportTypeVirtual || transport == kAudioDeviceTransportTypeAggregate) {
                continue;
            }
            uint32_t ch = count_device_channels(
                devices[i],
                want_input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput);
            if (ch == 0) continue;
            if (transport == kAudioDeviceTransportTypeBuiltIn) {
                if (builtin_match == kAudioObjectUnknown) builtin_match = devices[i];
            } else if (external_hw_match == kAudioObjectUnknown) {
                external_hw_match = devices[i];
            }
        }
    }
    free(devices);
    return builtin_match != kAudioObjectUnknown ? builtin_match : external_hw_match;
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
    if (dev == kAudioObjectUnknown) {
        return false;
    }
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
    AudioDeviceID bh16 = find_audio_device_by_substring("BlackHole 16ch", true, false);
    AudioDeviceID def_in = get_default_device(kAudioHardwarePropertyDefaultInputDevice);
    AudioDeviceID def_out = get_default_device(kAudioHardwarePropertyDefaultOutputDevice);

    char in_name[256] = "Unknown";
    char out_name[256] = "Unknown";
    if (def_in != kAudioObjectUnknown) {
        copy_device_name(def_in, in_name, sizeof(in_name));
    }
    if (def_out != kAudioObjectUnknown) {
        copy_device_name(def_out, out_name, sizeof(out_name));
    }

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

static const char *SAVED_PERSONAL_AUDIO_UID_FILE = "/tmp/armux-personal-saved-audio-uids.txt";

static void save_current_non_blackhole_audio_uids(void) {
    AudioDeviceID cur_in = get_default_device(kAudioHardwarePropertyDefaultInputDevice);
    AudioDeviceID cur_out = get_default_device(kAudioHardwarePropertyDefaultOutputDevice);
    AudioDeviceID cur_sys = get_default_device(kAudioHardwarePropertyDefaultSystemOutputDevice);

    char in_name[256] = {0}, out_name[256] = {0};
    if (cur_in != kAudioObjectUnknown) copy_device_name(cur_in, in_name, sizeof(in_name));
    if (cur_out != kAudioObjectUnknown) copy_device_name(cur_out, out_name, sizeof(out_name));
    if (strstr(in_name, "BlackHole") != NULL && strstr(out_name, "BlackHole") != NULL) {
        return;
    }

    char in_uid[256] = {0}, out_uid[256] = {0}, sys_uid[256] = {0};
    if (cur_in != kAudioObjectUnknown && strstr(in_name, "BlackHole") == NULL) copy_device_uid(cur_in, in_uid, sizeof(in_uid));
    if (cur_out != kAudioObjectUnknown && strstr(out_name, "BlackHole") == NULL) copy_device_uid(cur_out, out_uid, sizeof(out_uid));
    if (cur_sys != kAudioObjectUnknown) copy_device_uid(cur_sys, sys_uid, sizeof(sys_uid));

    FILE *wf = fopen(SAVED_PERSONAL_AUDIO_UID_FILE, "w");
    if (wf) {
        fprintf(wf, "in=%s\nout=%s\nsys=%s\n", in_uid, out_uid, sys_uid);
        fclose(wf);
    }
}

static int configure_dual_blackhole(void) {
    AudioDeviceID bh2_in = find_audio_device_by_substring("BlackHole 2ch", false, true);
    AudioDeviceID bh16_out = find_audio_device_by_substring("BlackHole 16ch", true, false);
    if (bh2_in == kAudioObjectUnknown || bh16_out == kAudioObjectUnknown) {
        fprintf(stderr, "[ARMux] BlackHole 2ch or BlackHole 16ch not found in CoreAudio.\n");
        return 1;
    }
    save_current_non_blackhole_audio_uids();
    bool ok_in = set_default_device(kAudioHardwarePropertyDefaultInputDevice, bh2_in);
    bool ok_out = set_default_device(kAudioHardwarePropertyDefaultOutputDevice, bh16_out);
    set_default_device(kAudioHardwarePropertyDefaultSystemOutputDevice, bh16_out);
    return (ok_in && ok_out) ? print_status_json() : 1;
}

static int restore_physical_audio(void) {
    char saved_in[256] = {0}, saved_out[256] = {0}, saved_sys[256] = {0};
    FILE *rf = fopen(SAVED_PERSONAL_AUDIO_UID_FILE, "r");
    if (rf) {
        char line[320];
        while (fgets(line, sizeof(line), rf)) {
            size_t l = strlen(line);
            while (l > 0 && (line[l - 1] == '\n' || line[l - 1] == '\r')) line[--l] = '\0';
            if (strncmp(line, "in=", 3) == 0) snprintf(saved_in, sizeof(saved_in), "%s", line + 3);
            else if (strncmp(line, "out=", 4) == 0) snprintf(saved_out, sizeof(saved_out), "%s", line + 4);
            else if (strncmp(line, "sys=", 4) == 0) snprintf(saved_sys, sizeof(saved_sys), "%s", line + 4);
        }
        fclose(rf);
    }

    AudioDeviceID target_in = find_audio_device_by_uid(saved_in, false, true);
    if (target_in == kAudioObjectUnknown) target_in = find_physical_device(true);
    AudioDeviceID target_out = find_audio_device_by_uid(saved_out, true, false);
    if (target_out == kAudioObjectUnknown) target_out = find_physical_device(false);
    AudioDeviceID target_sys = find_audio_device_by_uid(saved_sys, true, false);
    if (target_sys == kAudioObjectUnknown) target_sys = target_out;

    if (target_in != kAudioObjectUnknown) set_default_device(kAudioHardwarePropertyDefaultInputDevice, target_in);
    if (target_out != kAudioObjectUnknown) set_default_device(kAudioHardwarePropertyDefaultOutputDevice, target_out);
    if (target_sys != kAudioObjectUnknown) set_default_device(kAudioHardwarePropertyDefaultSystemOutputDevice, target_sys);
    unlink(SAVED_PERSONAL_AUDIO_UID_FILE);
    return print_status_json();
}

static OSStatus hal_render_callback(
    void *inRefCon,
    AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList *ioData) {
    (void)ioActionFlags;
    (void)inTimeStamp;
    (void)inBusNumber;

    bridge_audio_ctx_t *ctx = (bridge_audio_ctx_t *)inRefCon;
    if (!ctx || !ioData || ioData->mNumberBuffers == 0) {
        return noErr;
    }

    UInt32 frames = inNumberFrames;
    if (frames > 4096u) {
        frames = 4096u;
    }

    phud_resampler_render_mono(
        &ctx->resampler,
        &ctx->ring,
        ctx->device_sample_rate,
        ctx->scratch_mono,
        (size_t)frames);

    for (UInt32 b = 0; b < ioData->mNumberBuffers; b++) {
        float *dst = (float *)ioData->mBuffers[b].mData;
        UInt32 nch = ioData->mBuffers[b].mNumberChannels;
        if (!dst) {
            continue;
        }
        if (nch == 1u) {
            memcpy(dst, ctx->scratch_mono, frames * sizeof(float));
        } else {
            for (UInt32 f = 0; f < frames; f++) {
                float s = ctx->scratch_mono[f];
                for (UInt32 c = 0; c < nch; c++) {
                    dst[f * nch + c] = s;
                }
            }
        }
    }
    return noErr;
}

static int run_bridge_daemon(uint16_t udp_port, const char *device_needle) {
    signal(SIGINT, handle_signal);
    signal(SIGTERM, handle_signal);

    bridge_audio_ctx_t *ctx = (bridge_audio_ctx_t *)calloc(1, sizeof(bridge_audio_ctx_t));
    if (!ctx) {
        return 1;
    }
    phud_ring_init(&ctx->ring);
    phud_resampler_init(&ctx->resampler);

    int sock = socket(AF_INET, SOCK_DGRAM, 0);
    if (sock < 0) {
        perror("socket");
        free(ctx);
        return 1;
    }
    int reuse = 1;
    setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
    int rcvbuf = 262144;
    setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf));

    struct timeval tv;
    tv.tv_sec = 0;
    tv.tv_usec = 250000; /* 250ms timeout for clean signal handling */
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    struct sockaddr_in bind_addr;
    memset(&bind_addr, 0, sizeof(bind_addr));
    bind_addr.sin_family = AF_INET;
    bind_addr.sin_addr.s_addr = htonl(INADDR_ANY);
    bind_addr.sin_port = htons(udp_port);

    if (bind(sock, (struct sockaddr *)&bind_addr, sizeof(bind_addr)) < 0) {
        perror("bind UDP 48010");
        close(sock);
        free(ctx);
        return 1;
    }

    AudioDeviceID target_dev = kAudioObjectUnknown;
    while (g_keep_running && target_dev == kAudioObjectUnknown) {
        target_dev = find_audio_device_by_substring(device_needle, true, false);
        if (target_dev == kAudioObjectUnknown) {
            fprintf(stderr, "[PocketHUD] Waiting for CoreAudio device '%s'...\n", device_needle);
            sleep(2);
        }
    }
    if (!g_keep_running) {
        close(sock);
        free(ctx);
        return 0;
    }

    ctx->device_sample_rate = get_device_sample_rate(target_dev);

    AudioComponentDescription desc = {
        .componentType = kAudioUnitType_Output,
        .componentSubType = kAudioUnitSubType_HALOutput,
        .componentManufacturer = kAudioUnitManufacturer_Apple,
        .componentFlags = 0,
        .componentFlagsMask = 0
    };
    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (!comp) {
        fprintf(stderr, "[PocketHUD] HALOutput AudioComponent not found\n");
        close(sock);
        free(ctx);
        return 1;
    }

    AudioComponentInstance audio_unit = NULL;
    if (AudioComponentInstanceNew(comp, &audio_unit) != noErr || !audio_unit) {
        fprintf(stderr, "[PocketHUD] AudioComponentInstanceNew failed\n");
        close(sock);
        free(ctx);
        return 1;
    }

    OSStatus st = AudioUnitSetProperty(
        audio_unit,
        kAudioOutputUnitProperty_CurrentDevice,
        kAudioUnitScope_Global,
        0,
        &target_dev,
        sizeof(target_dev));
    if (st != noErr) {
        fprintf(stderr, "[PocketHUD] Failed to bind AudioUnit to '%s' (OSStatus=%d)\n", device_needle, (int)st);
        AudioComponentInstanceDispose(audio_unit);
        close(sock);
        free(ctx);
        return 1;
    }

    AudioStreamBasicDescription asbd;
    memset(&asbd, 0, sizeof(asbd));
    asbd.mSampleRate = ctx->device_sample_rate;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved;
    asbd.mBitsPerChannel = 32;
    asbd.mChannelsPerFrame = 2;
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = sizeof(float);
    asbd.mBytesPerPacket = sizeof(float);

    st = AudioUnitSetProperty(
        audio_unit,
        kAudioUnitProperty_StreamFormat,
        kAudioUnitScope_Input,
        0,
        &asbd,
        sizeof(asbd));
    if (st != noErr) {
        fprintf(stderr, "[PocketHUD] AudioUnitSetProperty(StreamFormat) failed: %d\n", (int)st);
        AudioComponentInstanceDispose(audio_unit);
        close(sock);
        free(ctx);
        return 1;
    }

    AURenderCallbackStruct cb = {
        .inputProc = hal_render_callback,
        .inputProcRefCon = ctx
    };
    AudioUnitSetProperty(
        audio_unit,
        kAudioUnitProperty_SetRenderCallback,
        kAudioUnitScope_Input,
        0,
        &cb,
        sizeof(cb));

    if (AudioUnitInitialize(audio_unit) != noErr || AudioOutputUnitStart(audio_unit) != noErr) {
        fprintf(stderr, "[PocketHUD] Failed to start CoreAudio output unit\n");
        AudioComponentInstanceDispose(audio_unit);
        close(sock);
        free(ctx);
        return 1;
    }

    fprintf(stdout, "[PocketHUD] Mic bridge listening on UDP 0.0.0.0:%u -> '%s' (%.0f Hz)\n",
            udp_port, device_needle, ctx->device_sample_rate);
    fflush(stdout);

    pid_t launch_ppid = getppid();
    uint8_t udp_buf[4096];
    while (g_keep_running) {
        if (launch_ppid > 1 && getppid() != launch_ppid) {
            g_keep_running = 0;
            break;
        }
        ssize_t n = recvfrom(sock, udp_buf, sizeof(udp_buf), 0, NULL, NULL);
        if (n > 0) {
            phud_ring_ingest_udp_packet(&ctx->ring, udp_buf, (size_t)n);
        } else if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
            perror("recvfrom");
        }
    }

    AudioOutputUnitStop(audio_unit);
    AudioUnitUninitialize(audio_unit);
    AudioComponentInstanceDispose(audio_unit);
    close(sock);
    restore_physical_audio();
    free(ctx);
    return 0;
}

#endif /* __APPLE__ */

int main(int argc, char **argv) {
    uint16_t port = PHUD_DEFAULT_UDP_PORT;
    const char *device_name = "BlackHole 2ch";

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
        } else if (strcmp(argv[i], "--device") == 0 && i + 1 < argc) {
            device_name = argv[++i];
        }
    }

#ifdef __APPLE__
    return run_bridge_daemon(port, device_name);
#else
    (void)port;
    (void)device_name;
    fprintf(stderr, "CoreAudio daemon mode is only available on macOS; run with --self-test on Linux.\n");
    return 1;
#endif
}
