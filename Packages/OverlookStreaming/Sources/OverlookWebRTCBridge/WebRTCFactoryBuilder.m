#import <TargetConditionals.h>

#if TARGET_OS_OSX

#import "WebRTCFactoryBuilder.h"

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
