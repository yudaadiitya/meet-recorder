#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/AudioHardware.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <Foundation/Foundation.h>

#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef void (*MeetRecTapCallback)(void *ctx, const int16_t *samples, size_t count);

typedef struct MeetRecTapHandle {
    AudioObjectID tap_id;
    AudioObjectID aggregate_id;
    AudioDeviceIOProcID io_proc_id;
    uint32_t sample_rate;
    uint32_t channels;
    bool is_float;
    uint32_t bits_per_channel;
    MeetRecTapCallback callback;
    void *callback_ctx;
    int16_t *scratch;
    size_t scratch_cap;
    _Atomic bool stopped;
} MeetRecTapHandle;

static void write_err(char *buf, size_t len, const char *msg) {
    if (buf && len > 0) {
        snprintf(buf, len, "%s", msg ? msg : "unknown CoreAudio error");
    }
}

static inline int16_t float_to_i16(float v) {
    if (v > 1.0f) {
        v = 1.0f;
    } else if (v < -1.0f) {
        v = -1.0f;
    }
    long rounded = lroundf(v * 32767.0f);
    if (rounded > 32767) return 32767;
    if (rounded < -32768) return -32768;
    return (int16_t)rounded;
}

static OSStatus meetrec_tap_io_proc(
    AudioObjectID inDevice,
    const AudioTimeStamp *inNow,
    const AudioBufferList *inInputData,
    const AudioTimeStamp *inInputTime,
    AudioBufferList *outOutputData,
    const AudioTimeStamp *inOutputTime,
    void *inClientData
) {
    (void)inDevice;
    (void)inNow;
    (void)inInputTime;
    (void)outOutputData;
    (void)inOutputTime;

    MeetRecTapHandle *h = (MeetRecTapHandle *)inClientData;
    if (!h || atomic_load_explicit(&h->stopped, memory_order_acquire)) {
        return noErr;
    }
    if (!inInputData || inInputData->mNumberBuffers == 0 || !h->callback) {
        return noErr;
    }

    if (inInputData->mNumberBuffers == 1) {
        const AudioBuffer *buf = &inInputData->mBuffers[0];
        if (!buf->mData || buf->mDataByteSize == 0) {
            return noErr;
        }
        uint32_t ch = buf->mNumberChannels > 0 ? buf->mNumberChannels : h->channels;
        if (ch == 0) ch = 1;

        if (h->is_float && (h->bits_per_channel == 32 || h->bits_per_channel == 0)) {
            const float *src = (const float *)buf->mData;
            size_t total_samples = buf->mDataByteSize / sizeof(float);
            size_t frames = total_samples / ch;
            size_t offset = 0;
            while (offset < frames) {
                size_t chunk = frames - offset;
                if (chunk > h->scratch_cap) chunk = h->scratch_cap;
                for (size_t f = 0; f < chunk; f++) {
                    const float *frame_ptr = src + (offset + f) * ch;
                    float sum = 0.0f;
                    for (uint32_t c = 0; c < ch; c++) {
                        sum += frame_ptr[c];
                    }
                    h->scratch[f] = float_to_i16(sum / (float)ch);
                }
                h->callback(h->callback_ctx, h->scratch, chunk);
                offset += chunk;
            }
        } else if (!h->is_float && h->bits_per_channel == 16) {
            const int16_t *src = (const int16_t *)buf->mData;
            size_t total_samples = buf->mDataByteSize / sizeof(int16_t);
            size_t frames = total_samples / ch;
            size_t offset = 0;
            while (offset < frames) {
                size_t chunk = frames - offset;
                if (chunk > h->scratch_cap) chunk = h->scratch_cap;
                for (size_t f = 0; f < chunk; f++) {
                    const int16_t *frame_ptr = src + (offset + f) * ch;
                    int32_t sum = 0;
                    for (uint32_t c = 0; c < ch; c++) {
                        sum += frame_ptr[c];
                    }
                    h->scratch[f] = (int16_t)(sum / (int32_t)ch);
                }
                h->callback(h->callback_ctx, h->scratch, chunk);
                offset += chunk;
            }
        }
        return noErr;
    }

    // Non-interleaved (planar) buffers: one AudioBuffer per channel.
    uint32_t ch = inInputData->mNumberBuffers;
    if (h->is_float && (h->bits_per_channel == 32 || h->bits_per_channel == 0)) {
        size_t frames = SIZE_MAX;
        for (uint32_t c = 0; c < ch; c++) {
            const AudioBuffer *b = &inInputData->mBuffers[c];
            if (!b->mData || b->mDataByteSize == 0) {
                return noErr;
            }
            size_t f = b->mDataByteSize / sizeof(float);
            if (f < frames) frames = f;
        }
        if (frames == 0 || frames == SIZE_MAX) {
            return noErr;
        }
        size_t offset = 0;
        while (offset < frames) {
            size_t chunk = frames - offset;
            if (chunk > h->scratch_cap) chunk = h->scratch_cap;
            for (size_t f = 0; f < chunk; f++) {
                float sum = 0.0f;
                for (uint32_t c = 0; c < ch; c++) {
                    const float *plane = (const float *)inInputData->mBuffers[c].mData;
                    sum += plane[offset + f];
                }
                h->scratch[f] = float_to_i16(sum / (float)ch);
            }
            h->callback(h->callback_ctx, h->scratch, chunk);
            offset += chunk;
        }
    }

    return noErr;
}

MeetRecTapHandle *meetrec_macos_tap_create(
    uint32_t *out_sample_rate,
    MeetRecTapCallback cb,
    void *ctx,
    char *err_buf,
    size_t err_buf_len
) {
    if (!out_sample_rate || !cb) {
        write_err(err_buf, err_buf_len, "Invalid arguments to meetrec_macos_tap_create");
        return NULL;
    }

    @autoreleasepool {
        if (@available(macOS 14.2, *)) {
            pid_t pid = getpid();
            AudioObjectPropertyAddress procAddr = {
                kAudioHardwarePropertyTranslatePIDToProcessObject,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            AudioObjectID ownProcessID = kAudioObjectUnknown;
            UInt32 procSize = sizeof(ownProcessID);
            OSStatus procStatus = AudioObjectGetPropertyData(
                kAudioObjectSystemObject,
                &procAddr,
                sizeof(pid_t),
                &pid,
                &procSize,
                &ownProcessID
            );
            NSArray<NSNumber *> *excludeList =
                (procStatus == noErr && ownProcessID != kAudioObjectUnknown)
                    ? @[ @(ownProcessID) ]
                    : @[];

            CATapDescription *desc =
                [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:excludeList];
            if (!desc) {
                write_err(err_buf, err_buf_len, "Failed to allocate CATapDescription");
                return NULL;
            }
            desc.name = @"MeetRecorder system tap";
            desc.UUID = [NSUUID UUID];
            desc.privateTap = YES;
            desc.muteBehavior = CATapUnmuted;

            AudioObjectID tapID = kAudioObjectUnknown;
            OSStatus status = AudioHardwareCreateProcessTap(desc, &tapID);
            if (status != noErr || tapID == kAudioObjectUnknown) {
                char msg[256];
                snprintf(
                    msg,
                    sizeof(msg),
                    "AudioHardwareCreateProcessTap failed (OSStatus %d); check System Audio Recording permission in System Settings > Privacy & Security",
                    (int)status
                );
                write_err(err_buf, err_buf_len, msg);
                return NULL;
            }

            AudioDeviceID outputDevice = kAudioObjectUnknown;
            UInt32 devSize = sizeof(outputDevice);
            AudioObjectPropertyAddress outAddr = {
                kAudioHardwarePropertyDefaultOutputDevice,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            status = AudioObjectGetPropertyData(
                kAudioObjectSystemObject,
                &outAddr,
                0,
                NULL,
                &devSize,
                &outputDevice
            );
            if (status != noErr || outputDevice == kAudioObjectUnknown) {
                AudioObjectPropertyAddress sysOutAddr = {
                    kAudioHardwarePropertyDefaultSystemOutputDevice,
                    kAudioObjectPropertyScopeGlobal,
                    kAudioObjectPropertyElementMain
                };
                devSize = sizeof(outputDevice);
                status = AudioObjectGetPropertyData(
                    kAudioObjectSystemObject,
                    &sysOutAddr,
                    0,
                    NULL,
                    &devSize,
                    &outputDevice
                );
            }
            if (status != noErr || outputDevice == kAudioObjectUnknown) {
                AudioHardwareDestroyProcessTap(tapID);
                write_err(
                    err_buf,
                    err_buf_len,
                    "No default macOS output device available for CoreAudio Process Tap"
                );
                return NULL;
            }

            CFStringRef uidRef = NULL;
            UInt32 uidSize = sizeof(uidRef);
            AudioObjectPropertyAddress uidAddr = {
                kAudioDevicePropertyDeviceUID,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            status = AudioObjectGetPropertyData(outputDevice, &uidAddr, 0, NULL, &uidSize, &uidRef);
            NSString *outputUID = uidRef ? CFBridgingRelease(uidRef) : nil;
            if (status != noErr || outputUID.length == 0) {
                AudioHardwareDestroyProcessTap(tapID);
                char msg[192];
                snprintf(
                    msg,
                    sizeof(msg),
                    "Failed to read default output device UID (OSStatus %d)",
                    (int)status
                );
                write_err(err_buf, err_buf_len, msg);
                return NULL;
            }

            NSDictionary *aggDesc = @{
                @kAudioAggregateDeviceNameKey: @"MeetRecorder Tap",
                @kAudioAggregateDeviceUIDKey: [[NSUUID UUID] UUIDString],
                @kAudioAggregateDeviceMainSubDeviceKey: outputUID,
                @kAudioAggregateDeviceIsPrivateKey: @YES,
                @kAudioAggregateDeviceIsStackedKey: @NO,
                @kAudioAggregateDeviceTapAutoStartKey: @YES,
                @kAudioAggregateDeviceSubDeviceListKey: @[
                    @{ @kAudioSubDeviceUIDKey: outputUID }
                ],
                @kAudioAggregateDeviceTapListKey: @[
                    @{
                        @kAudioSubTapDriftCompensationKey: @YES,
                        @kAudioSubTapUIDKey: desc.UUID.UUIDString,
                    }
                ],
            };

            AudioObjectID aggregateID = kAudioObjectUnknown;
            status = AudioHardwareCreateAggregateDevice(
                (__bridge CFDictionaryRef)aggDesc,
                &aggregateID
            );
            if (status != noErr || aggregateID == kAudioObjectUnknown) {
                AudioHardwareDestroyProcessTap(tapID);
                char msg[192];
                snprintf(
                    msg,
                    sizeof(msg),
                    "AudioHardwareCreateAggregateDevice failed (OSStatus %d)",
                    (int)status
                );
                write_err(err_buf, err_buf_len, msg);
                return NULL;
            }

            AudioStreamBasicDescription asbd;
            memset(&asbd, 0, sizeof(asbd));
            UInt32 asbdSize = sizeof(asbd);
            AudioObjectPropertyAddress fmtAddr = {
                kAudioTapPropertyFormat,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            status = AudioObjectGetPropertyData(tapID, &fmtAddr, 0, NULL, &asbdSize, &asbd);
            if (status != noErr || asbd.mSampleRate <= 0.0) {
                AudioHardwareDestroyAggregateDevice(aggregateID);
                AudioHardwareDestroyProcessTap(tapID);
                char msg[192];
                snprintf(
                    msg,
                    sizeof(msg),
                    "Failed to query CoreAudio tap stream format (OSStatus %d)",
                    (int)status
                );
                write_err(err_buf, err_buf_len, msg);
                return NULL;
            }

            const size_t scratchCap = 8192;
            MeetRecTapHandle *h = (MeetRecTapHandle *)calloc(1, sizeof(MeetRecTapHandle));
            if (!h) {
                AudioHardwareDestroyAggregateDevice(aggregateID);
                AudioHardwareDestroyProcessTap(tapID);
                write_err(err_buf, err_buf_len, "Failed to allocate CoreAudio tap handle");
                return NULL;
            }
            h->scratch = (int16_t *)calloc(scratchCap, sizeof(int16_t));
            if (!h->scratch) {
                free(h);
                AudioHardwareDestroyAggregateDevice(aggregateID);
                AudioHardwareDestroyProcessTap(tapID);
                write_err(err_buf, err_buf_len, "Failed to allocate CoreAudio tap buffer");
                return NULL;
            }

            h->tap_id = tapID;
            h->aggregate_id = aggregateID;
            h->io_proc_id = NULL;
            h->sample_rate = (uint32_t)lround(asbd.mSampleRate);
            h->channels = asbd.mChannelsPerFrame > 0 ? asbd.mChannelsPerFrame : 2;
            h->is_float = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0;
            h->bits_per_channel = asbd.mBitsPerChannel;
            h->callback = cb;
            h->callback_ctx = ctx;
            h->scratch_cap = scratchCap;
            atomic_init(&h->stopped, false);

            status = AudioDeviceCreateIOProcID(
                aggregateID,
                meetrec_tap_io_proc,
                h,
                &h->io_proc_id
            );
            if (status != noErr || h->io_proc_id == NULL) {
                free(h->scratch);
                free(h);
                AudioHardwareDestroyAggregateDevice(aggregateID);
                AudioHardwareDestroyProcessTap(tapID);
                char msg[192];
                snprintf(
                    msg,
                    sizeof(msg),
                    "AudioDeviceCreateIOProcID failed (OSStatus %d)",
                    (int)status
                );
                write_err(err_buf, err_buf_len, msg);
                return NULL;
            }

            status = AudioDeviceStart(aggregateID, h->io_proc_id);
            if (status != noErr) {
                AudioDeviceDestroyIOProcID(aggregateID, h->io_proc_id);
                free(h->scratch);
                free(h);
                AudioHardwareDestroyAggregateDevice(aggregateID);
                AudioHardwareDestroyProcessTap(tapID);
                char msg[192];
                snprintf(msg, sizeof(msg), "AudioDeviceStart failed (OSStatus %d)", (int)status);
                write_err(err_buf, err_buf_len, msg);
                return NULL;
            }

            *out_sample_rate = h->sample_rate;
            return h;
        } else {
            write_err(
                err_buf,
                err_buf_len,
                "CoreAudio Process Tap requires macOS 14.2 or later"
            );
            return NULL;
        }
    }
}

void meetrec_macos_tap_stop_and_destroy(MeetRecTapHandle *h) {
    if (!h) {
        return;
    }
    atomic_store_explicit(&h->stopped, true, memory_order_release);

    if (h->aggregate_id != kAudioObjectUnknown) {
        if (h->io_proc_id != NULL) {
            AudioDeviceStop(h->aggregate_id, h->io_proc_id);
            AudioDeviceDestroyIOProcID(h->aggregate_id, h->io_proc_id);
            h->io_proc_id = NULL;
        }
        AudioHardwareDestroyAggregateDevice(h->aggregate_id);
        h->aggregate_id = kAudioObjectUnknown;
    }
    if (h->tap_id != kAudioObjectUnknown) {
        if (@available(macOS 14.2, *)) {
            AudioHardwareDestroyProcessTap(h->tap_id);
        }
        h->tap_id = kAudioObjectUnknown;
    }

    free(h->scratch);
    h->scratch = NULL;
    free(h);
}
