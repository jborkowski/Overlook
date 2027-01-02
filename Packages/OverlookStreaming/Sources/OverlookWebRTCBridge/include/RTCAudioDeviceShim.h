#ifndef OVERLOOK_RTCAUDIO_DEVICE_SHIM_H_
#define OVERLOOK_RTCAUDIO_DEVICE_SHIM_H_

#import <TargetConditionals.h>

#if TARGET_OS_OSX

#import <AudioUnit/AudioUnit.h>
#import <Foundation/Foundation.h>
#include <stdbool.h>
#include <stdint.h>

#import <WebRTC/RTCMacros.h>

NS_ASSUME_NONNULL_BEGIN

typedef OSStatus (^RTC_OBJC_TYPE(RTCAudioDeviceGetPlayoutDataBlock))(
    AudioUnitRenderActionFlags *_Nonnull actionFlags,
    const AudioTimeStamp *_Nonnull timestamp,
    NSInteger inputBusNumber,
    UInt32 frameCount,
    AudioBufferList *_Nonnull outputData);

typedef OSStatus (^RTC_OBJC_TYPE(RTCAudioDeviceRenderRecordedDataBlock))(
    AudioUnitRenderActionFlags *_Nonnull actionFlags,
    const AudioTimeStamp *_Nonnull timestamp,
    NSInteger inputBusNumber,
    UInt32 frameCount,
    AudioBufferList *_Nonnull inputData,
    void *_Nullable renderContext);

typedef OSStatus (^RTC_OBJC_TYPE(RTCAudioDeviceDeliverRecordedDataBlock))(
    AudioUnitRenderActionFlags *_Nonnull actionFlags,
    const AudioTimeStamp *_Nonnull timestamp,
    NSInteger inputBusNumber,
    UInt32 frameCount,
    const AudioBufferList *_Nullable inputData,
    void *_Nullable renderContext,
    NS_NOESCAPE RTC_OBJC_TYPE(RTCAudioDeviceRenderRecordedDataBlock) _Nullable renderBlock);

RTC_OBJC_EXPORT
@protocol RTC_OBJC_TYPE(RTCAudioDeviceDelegate) <NSObject>
@property(readonly, nonnull) RTC_OBJC_TYPE(RTCAudioDeviceDeliverRecordedDataBlock) deliverRecordedData;
@property(readonly) double preferredInputSampleRate;
@property(readonly) NSTimeInterval preferredInputIOBufferDuration;
@property(readonly) double preferredOutputSampleRate;
@property(readonly) NSTimeInterval preferredOutputIOBufferDuration;
@property(readonly, nonnull) RTC_OBJC_TYPE(RTCAudioDeviceGetPlayoutDataBlock) getPlayoutData;
- (void)notifyAudioInputParametersChange;
- (void)notifyAudioOutputParametersChange;
- (void)notifyAudioInputInterrupted;
- (void)notifyAudioOutputInterrupted;
- (void)dispatchAsync:(dispatch_block_t)block;
- (void)dispatchSync:(dispatch_block_t)block;
@end

RTC_OBJC_EXPORT
@protocol RTC_OBJC_TYPE(RTCAudioDevice) <NSObject>
@property(readonly) double deviceInputSampleRate;
@property(readonly) NSTimeInterval inputIOBufferDuration;
@property(readonly) NSInteger inputNumberOfChannels;
@property(readonly) NSTimeInterval inputLatency;
@property(readonly) double deviceOutputSampleRate;
@property(readonly) NSTimeInterval outputIOBufferDuration;
@property(readonly) NSInteger outputNumberOfChannels;
@property(readonly) NSTimeInterval outputLatency;
@property(readonly) BOOL isInitialized;
- (BOOL)initializeWithDelegate:(id<RTC_OBJC_TYPE(RTCAudioDeviceDelegate)>)delegate;
- (BOOL)terminateDevice;
@property(readonly) BOOL isPlayoutInitialized;
- (BOOL)initializePlayout;
@property(readonly) BOOL isPlaying;
- (BOOL)startPlayout;
- (BOOL)stopPlayout;
@property(readonly) BOOL isRecordingInitialized;
- (BOOL)initializeRecording;
@property(readonly) BOOL isRecording;
- (BOOL)startRecording;
- (BOOL)stopRecording;
@end

typedef struct OverlookAudioCallbackContext OverlookAudioCallbackContext;

OverlookAudioCallbackContext * _Nullable OverlookCreateAudioCallbackContext(void);
void OverlookDestroyAudioCallbackContext(OverlookAudioCallbackContext * _Nullable context);

void OverlookSetPlayoutCallbackBlock(
    OverlookAudioCallbackContext *context,
    RTC_OBJC_TYPE(RTCAudioDeviceGetPlayoutDataBlock) _Nullable block);

void OverlookSetRecordingInputBuffer(
    OverlookAudioCallbackContext *context,
    AudioBufferList * _Nullable bufferList,
    void * _Nullable bufferData,
    UInt32 capacityFrames,
    UInt32 channels);

void OverlookSetRecordingCallbackState(
    OverlookAudioCallbackContext *context,
    AudioComponentInstance _Nullable inputUnit,
    RTC_OBJC_TYPE(RTCAudioDeviceDeliverRecordedDataBlock) _Nullable block);

void OverlookSetCaptureRingEnabled(
    OverlookAudioCallbackContext *context,
    bool enabled,
    UInt32 ringCapacityFrames);

UInt32 OverlookCaptureRingPop(
    OverlookAudioCallbackContext *context,
    int16_t *dst,
    UInt32 frameCount);

uint32_t OverlookCaptureRingSignalSeq(OverlookAudioCallbackContext *context);

void OverlookCaptureRingWait(
    OverlookAudioCallbackContext *context,
    uint32_t lastSeenSeq,
    uint64_t timeoutNs);

void OverlookCaptureRingWake(OverlookAudioCallbackContext *context);

OSStatus OverlookDeliverRecordedData(
    OverlookAudioCallbackContext *context,
    AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp,
    NSInteger inBusNumber,
    UInt32 inNumberFrames,
    const AudioBufferList *inputData);

OSStatus OverlookPlayoutRenderCallback(
    void *inRefCon,
    AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList * _Nullable ioData);

OSStatus OverlookRecordingInputCallback(
    void *inRefCon,
    AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList * _Nullable ioData);

NS_ASSUME_NONNULL_END

#endif  // TARGET_OS_OSX

#endif  // OVERLOOK_RTCAUDIO_DEVICE_SHIM_H_
