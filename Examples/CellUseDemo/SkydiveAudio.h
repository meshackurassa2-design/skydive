#import <WebRTC/RTCAudioDevice.h>

// The session owner explicitly starts and stops the physical microphone.
// WebRTC negotiation alone must never turn it on.
@interface SkydiveAudio : NSObject <RTCAudioDevice>
- (BOOL)startCapture;
- (void)stopCapture;
- (void)ingestExternalPCM:(const int16_t *)samples count:(size_t)count;
- (void)resetExternalState;
@property(nonatomic,readonly) uint64_t waveformSnapshot;
@property(nonatomic,readonly) NSUInteger inputFrames;
@property(nonatomic,readonly) NSUInteger deliveredFrames;
@property(nonatomic,readonly) BOOL hasSignal;
@property(nonatomic,readonly) int32_t lastStatus;
@end
