#import <TargetConditionals.h>

#if TARGET_OS_OSX

#import "WebRTCFactoryBuilder.h"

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
};

OverlookAudioCallbackContext * _Nullable OverlookCreateAudioCallbackContext(void) {
    OverlookAudioCallbackContext *context =
        (OverlookAudioCallbackContext *)calloc(1, sizeof(OverlookAudioCallbackContext));
    return context;
}

void OverlookDestroyAudioCallbackContext(OverlookAudioCallbackContext * _Nullable context) {
    if (!context) {
        return;
    }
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
