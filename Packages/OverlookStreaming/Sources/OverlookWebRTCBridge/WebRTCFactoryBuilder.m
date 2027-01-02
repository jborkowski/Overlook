#import <TargetConditionals.h>

#if TARGET_OS_OSX

#import "WebRTCFactoryBuilder.h"

#include <os/os_sync_wait_on_address.h>
#include <stdlib.h>
#include <string.h>

struct OverlookAudioCallbackContext {
    _Atomic(AudioComponentInstance _Nullable) inputUnit;
    _Atomic(const void * _Nullable) getPlayoutDataBlock;
    _Atomic(const void * _Nullable) deliverRecordedDataBlock;
    _Atomic(AudioBufferList * _Nullable) inputBufferList;
    _Atomic(void * _Nullable) inputBufferData;
    _Atomic(UInt32) inputBufferCapacityFrames;
    _Atomic(UInt32) inputChannels;

    // Lock-free SPSC ring buffer for off-RT microphone processing (e.g. AUSoundIsolation).
    _Atomic(bool) useCaptureRing;
    int16_t * _Nullable captureRingSamples;
    UInt32 captureRingCapacityFrames;
    UInt32 captureRingMask;
    _Atomic(uint32_t) captureRingWriteIndex;
    _Atomic(uint32_t) captureRingReadIndex;
    _Atomic(uint32_t) captureRingSignalSeq;
};

static UInt32 OverlookNextPowerOfTwo(UInt32 value) {
    if (value <= 1024) {
        return 1024;
    }
    UInt32 p = 1;
    while (p < value && p < (1u << 24)) {
        p <<= 1;
    }
    return p;
}

OverlookAudioCallbackContext * _Nullable OverlookCreateAudioCallbackContext(void) {
    OverlookAudioCallbackContext *context =
        (OverlookAudioCallbackContext *)calloc(1, sizeof(OverlookAudioCallbackContext));
    return context;
}

void OverlookDestroyAudioCallbackContext(OverlookAudioCallbackContext * _Nullable context) {
    if (!context) {
        return;
    }
    __c11_atomic_store(&context->useCaptureRing, false, __ATOMIC_RELEASE);
    const void *playoutPtr = __c11_atomic_exchange(&context->getPlayoutDataBlock, NULL, __ATOMIC_ACQ_REL);
    if (playoutPtr) {
        CFRelease(playoutPtr);
    }
    const void *recordPtr = __c11_atomic_exchange(&context->deliverRecordedDataBlock, NULL, __ATOMIC_ACQ_REL);
    if (recordPtr) {
        CFRelease(recordPtr);
    }
    __c11_atomic_store(&context->inputUnit, NULL, __ATOMIC_RELEASE);
    __c11_atomic_store(&context->inputBufferList, NULL, __ATOMIC_RELEASE);
    __c11_atomic_store(&context->inputBufferData, NULL, __ATOMIC_RELEASE);
    if (context->captureRingSamples) {
        free(context->captureRingSamples);
        context->captureRingSamples = NULL;
    }
    free(context);
}

void OverlookSetPlayoutCallbackBlock(
    OverlookAudioCallbackContext *context,
    RTC_OBJC_TYPE(RTCAudioDeviceGetPlayoutDataBlock) _Nullable block) {
    if (!context) {
        return;
    }
    const void *retained = block ? CFBridgingRetain([block copy]) : NULL;
    const void *previous = __c11_atomic_exchange(&context->getPlayoutDataBlock, retained, __ATOMIC_ACQ_REL);
    if (previous) {
        CFRelease(previous);
    }
}

void OverlookSetRecordingInputBuffer(
    OverlookAudioCallbackContext *context,
    AudioBufferList * _Nullable bufferList,
    void * _Nullable bufferData,
    UInt32 capacityFrames,
    UInt32 channels) {
    if (!context) {
        return;
    }
    __c11_atomic_store(&context->inputBufferList, bufferList, __ATOMIC_RELEASE);
    __c11_atomic_store(&context->inputBufferData, bufferData, __ATOMIC_RELEASE);
    __c11_atomic_store(&context->inputBufferCapacityFrames, capacityFrames, __ATOMIC_RELEASE);
    __c11_atomic_store(&context->inputChannels, channels, __ATOMIC_RELEASE);
}

void OverlookSetRecordingCallbackState(
    OverlookAudioCallbackContext *context,
    AudioComponentInstance _Nullable inputUnit,
    RTC_OBJC_TYPE(RTCAudioDeviceDeliverRecordedDataBlock) _Nullable block) {
    if (!context) {
        return;
    }
    __c11_atomic_store(&context->inputUnit, inputUnit, __ATOMIC_RELEASE);
    const void *retained = block ? CFBridgingRetain([block copy]) : NULL;
    const void *previous = __c11_atomic_exchange(&context->deliverRecordedDataBlock, retained, __ATOMIC_ACQ_REL);
    if (previous) {
        CFRelease(previous);
    }
}

OSStatus OverlookPlayoutRenderCallback(
    void *inRefCon,
    AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList * _Nullable ioData) {
    OverlookAudioCallbackContext *ctx = (OverlookAudioCallbackContext *)inRefCon;
    if (!ctx || !ioData) {
        return noErr;
    }
    const void *blockPtr = __c11_atomic_load(&ctx->getPlayoutDataBlock, __ATOMIC_ACQUIRE);
    if (!blockPtr) {
        for (UInt32 i = 0; i < ioData->mNumberBuffers; i++) {
            if (ioData->mBuffers[i].mData && ioData->mBuffers[i].mDataByteSize > 0) {
                memset(ioData->mBuffers[i].mData, 0, ioData->mBuffers[i].mDataByteSize);
            }
        }
        if (ioActionFlags) {
            *ioActionFlags |= kAudioUnitRenderAction_OutputIsSilence;
        }
        return noErr;
    }
    __unsafe_unretained RTC_OBJC_TYPE(RTCAudioDeviceGetPlayoutDataBlock) block =
        (__bridge __unsafe_unretained RTC_OBJC_TYPE(RTCAudioDeviceGetPlayoutDataBlock))blockPtr;
    return block(ioActionFlags, inTimeStamp, (NSInteger)inBusNumber, inNumberFrames, ioData);
}

void OverlookSetCaptureRingEnabled(
    OverlookAudioCallbackContext *context,
    bool enabled,
    UInt32 ringCapacityFrames) {
    if (!context) {
        return;
    }
    if (!enabled) {
        __c11_atomic_store(&context->useCaptureRing, false, __ATOMIC_RELEASE);
        OverlookCaptureRingWake(context);
        return;
    }
    UInt32 capacity = OverlookNextPowerOfTwo(ringCapacityFrames > 0 ? ringCapacityFrames : 16384);
    if (!context->captureRingSamples || context->captureRingCapacityFrames != capacity) {
        int16_t *newBuffer = (int16_t *)calloc(capacity, sizeof(int16_t));
        if (!newBuffer) {
            return;
        }
        if (context->captureRingSamples) {
            free(context->captureRingSamples);
        }
        context->captureRingSamples = newBuffer;
        context->captureRingCapacityFrames = capacity;
        context->captureRingMask = capacity - 1;
    }
    __c11_atomic_store(&context->captureRingWriteIndex, 0, __ATOMIC_RELAXED);
    __c11_atomic_store(&context->captureRingReadIndex, 0, __ATOMIC_RELAXED);
    __c11_atomic_store(&context->useCaptureRing, true, __ATOMIC_RELEASE);
}

UInt32 OverlookCaptureRingPop(
    OverlookAudioCallbackContext *context,
    int16_t *dst,
    UInt32 frameCount) {
    if (!context || !dst || frameCount == 0 || !context->captureRingSamples) {
        return 0;
    }
    uint32_t readIdx = __c11_atomic_load(&context->captureRingReadIndex, __ATOMIC_RELAXED);
    uint32_t writeIdx = __c11_atomic_load(&context->captureRingWriteIndex, __ATOMIC_ACQUIRE);
    uint32_t available = writeIdx - readIdx;
    if (available < frameCount) {
        return 0;
    }
    UInt32 mask = context->captureRingMask;
    UInt32 capacity = context->captureRingCapacityFrames;
    UInt32 pos = readIdx & mask;
    UInt32 firstChunk = capacity - pos;
    if (firstChunk >= frameCount) {
        memcpy(dst, context->captureRingSamples + pos, (size_t)frameCount * sizeof(int16_t));
    } else {
        memcpy(dst, context->captureRingSamples + pos, (size_t)firstChunk * sizeof(int16_t));
        memcpy(dst + firstChunk, context->captureRingSamples, (size_t)(frameCount - firstChunk) * sizeof(int16_t));
    }
    __c11_atomic_store(&context->captureRingReadIndex, readIdx + frameCount, __ATOMIC_RELEASE);
    return frameCount;
}

uint32_t OverlookCaptureRingSignalSeq(OverlookAudioCallbackContext *context) {
    if (!context) {
        return 0;
    }
    return __c11_atomic_load(&context->captureRingSignalSeq, __ATOMIC_ACQUIRE);
}

void OverlookCaptureRingWait(
    OverlookAudioCallbackContext *context,
    uint32_t lastSeenSeq,
    uint64_t timeoutNs) {
    if (!context) {
        return;
    }
    if (__builtin_available(macOS 14.4, *)) {
        (void)os_sync_wait_on_address_with_timeout(
            (void *)&context->captureRingSignalSeq,
            lastSeenSeq,
            sizeof(uint32_t),
            OS_SYNC_WAIT_ON_ADDRESS_NONE,
            OS_CLOCK_MACH_ABSOLUTE_TIME,
            timeoutNs);
    }
}

void OverlookCaptureRingWake(OverlookAudioCallbackContext *context) {
    if (!context) {
        return;
    }
    __c11_atomic_fetch_add(&context->captureRingSignalSeq, 1, __ATOMIC_RELEASE);
    if (__builtin_available(macOS 14.4, *)) {
        (void)os_sync_wake_by_address_any(
            (void *)&context->captureRingSignalSeq,
            sizeof(uint32_t),
            OS_SYNC_WAKE_BY_ADDRESS_NONE);
    }
}

OSStatus OverlookDeliverRecordedData(
    OverlookAudioCallbackContext *context,
    AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp,
    NSInteger inBusNumber,
    UInt32 inNumberFrames,
    const AudioBufferList *inputData) {
    if (!context) {
        return noErr;
    }
    const void *blockPtr = __c11_atomic_load(&context->deliverRecordedDataBlock, __ATOMIC_ACQUIRE);
    if (!blockPtr) {
        return noErr;
    }
    __unsafe_unretained RTC_OBJC_TYPE(RTCAudioDeviceDeliverRecordedDataBlock) block =
        (__bridge __unsafe_unretained RTC_OBJC_TYPE(RTCAudioDeviceDeliverRecordedDataBlock))blockPtr;
    return block(ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, inputData, NULL, NULL);
}

OSStatus OverlookRecordingInputCallback(
    void *inRefCon,
    AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList * _Nullable ioData) {
    (void)ioData;
    OverlookAudioCallbackContext *ctx = (OverlookAudioCallbackContext *)inRefCon;
    if (!ctx) {
        return noErr;
    }
    AudioComponentInstance unit = __c11_atomic_load(&ctx->inputUnit, __ATOMIC_ACQUIRE);
    const void *blockPtr = __c11_atomic_load(&ctx->deliverRecordedDataBlock, __ATOMIC_ACQUIRE);
    AudioBufferList *abl = __c11_atomic_load(&ctx->inputBufferList, __ATOMIC_ACQUIRE);
    void *bufferData = __c11_atomic_load(&ctx->inputBufferData, __ATOMIC_ACQUIRE);
    UInt32 capacityFrames = __c11_atomic_load(&ctx->inputBufferCapacityFrames, __ATOMIC_ACQUIRE);
    UInt32 channels = __c11_atomic_load(&ctx->inputChannels, __ATOMIC_ACQUIRE);
    if (!unit || !blockPtr || !abl || !bufferData) {
        return noErr;
    }
    if (inNumberFrames > capacityFrames) {
        return kAudioUnitErr_TooManyFramesToProcess;
    }
    if (channels == 0) {
        channels = 1;
    }
    abl->mNumberBuffers = 1;
    abl->mBuffers[0].mNumberChannels = channels;
    abl->mBuffers[0].mDataByteSize = inNumberFrames * channels * (UInt32)sizeof(int16_t);
    abl->mBuffers[0].mData = bufferData;

    AudioUnitRenderActionFlags renderFlags = 0;
    OSStatus status = AudioUnitRender(unit, &renderFlags, inTimeStamp, 1, inNumberFrames, abl);
    if (status != noErr) {
        return status;
    }

    if (__c11_atomic_load(&ctx->useCaptureRing, __ATOMIC_ACQUIRE) && channels == 1 && ctx->captureRingSamples) {
        uint32_t writeIdx = __c11_atomic_load(&ctx->captureRingWriteIndex, __ATOMIC_RELAXED);
        uint32_t readIdx = __c11_atomic_load(&ctx->captureRingReadIndex, __ATOMIC_ACQUIRE);
        UInt32 capacity = ctx->captureRingCapacityFrames;
        UInt32 freeFrames = capacity - (writeIdx - readIdx);
        if (inNumberFrames <= freeFrames) {
            UInt32 mask = ctx->captureRingMask;
            UInt32 pos = writeIdx & mask;
            const int16_t *src = (const int16_t *)bufferData;
            UInt32 firstChunk = capacity - pos;
            if (firstChunk >= inNumberFrames) {
                memcpy(ctx->captureRingSamples + pos, src, (size_t)inNumberFrames * sizeof(int16_t));
            } else {
                memcpy(ctx->captureRingSamples + pos, src, (size_t)firstChunk * sizeof(int16_t));
                memcpy(ctx->captureRingSamples, src + firstChunk, (size_t)(inNumberFrames - firstChunk) * sizeof(int16_t));
            }
            __c11_atomic_store(&ctx->captureRingWriteIndex, writeIdx + inNumberFrames, __ATOMIC_RELEASE);
            OverlookCaptureRingWake(ctx);
        }
        return noErr;
    }

    __unsafe_unretained RTC_OBJC_TYPE(RTCAudioDeviceDeliverRecordedDataBlock) block =
        (__bridge __unsafe_unretained RTC_OBJC_TYPE(RTCAudioDeviceDeliverRecordedDataBlock))blockPtr;
    return block(ioActionFlags, inTimeStamp, (NSInteger)inBusNumber, inNumberFrames, abl, NULL, NULL);
}

@implementation WebRTCFactoryBuilder

+ (RTCPeerConnectionFactory *)makeFactoryWithAudioDevice:(id<RTCAudioDevice>)audioDevice {
    // Video is receive-only; skip allocating an unused encoder factory.
    RTCDefaultVideoDecoderFactory *decoderFactory = [[RTCDefaultVideoDecoderFactory alloc] init];

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (audioDevice != nil) {
        return [[RTCPeerConnectionFactory alloc] initWithEncoderFactory:nil
                                                         decoderFactory:decoderFactory
                                                            audioDevice:audioDevice];
    }

    return [[RTCPeerConnectionFactory alloc] initWithEncoderFactory:nil
                                                     decoderFactory:decoderFactory];
#pragma clang diagnostic pop
}

@end

#endif  // TARGET_OS_OSX
