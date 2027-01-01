#import "WebRTCFactoryBuilder.h"

@implementation WebRTCFactoryBuilder

+ (RTCPeerConnectionFactory *)makeFactoryWithAudioDevice:(id<RTCAudioDevice>)audioDevice {
    // Video is receive-only; skip allocating an unused encoder factory.
    RTCDefaultVideoDecoderFactory *decoderFactory = [[RTCDefaultVideoDecoderFactory alloc] init];

    if (audioDevice != nil) {
        return [[RTCPeerConnectionFactory alloc] initWithEncoderFactory:nil
                                                         decoderFactory:decoderFactory
                                                            audioDevice:audioDevice];
    }

    return [[RTCPeerConnectionFactory alloc] initWithEncoderFactory:nil
                                                     decoderFactory:decoderFactory];
}

+ (void)setPlayoutDelayHintIfSupportedForReceiver:(RTCRtpReceiver *)receiver seconds:(double)seconds {
    if (receiver == nil) {
        return;
    }

    SEL sel = NSSelectorFromString(@"setPlayoutDelayHint:");
    if (![receiver respondsToSelector:sel]) {
        return;
    }

    NSMethodSignature *sig = [receiver methodSignatureForSelector:sel];
    if (sig == nil) {
        return;
    }

    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setTarget:receiver];
    [inv setSelector:sel];

    double value = seconds;
    [inv setArgument:&value atIndex:2];
    [inv invoke];
}

@end
