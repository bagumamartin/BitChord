#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#include <math.h>
#include <stdatomic.h>

@interface BitChordSpatialOutput : NSObject {
@public
    atomic_bool _needsReprime;
}
@property (strong) id automaticFlushObserver;
@property (strong) id configurationObserver;
- (void)observeRenderer;
- (void)recoverRendererIfNeeded;
@property (strong) AVSampleBufferAudioRenderer *renderer;
@property (strong) AVSampleBufferRenderSynchronizer *synchronizer;
@property CMAudioFormatDescriptionRef format;
@property int32_t sampleRate;
@property int64_t nextFrame;
@end

@implementation BitChordSpatialOutput
- (void)observeRenderer {
    atomic_init(&_needsReprime, false);
    __weak BitChordSpatialOutput *weakOutput = self;
    void (^markForReprime)(NSNotification *) = ^(NSNotification *notification) {
        (void)notification;
        BitChordSpatialOutput *output = weakOutput;
        if (output) atomic_store(&output->_needsReprime, true);
    };
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    self.automaticFlushObserver = [center addObserverForName:
        AVSampleBufferAudioRendererWasFlushedAutomaticallyNotification
        object:self.renderer queue:nil usingBlock:markForReprime];
    self.configurationObserver = [center addObserverForName:
        AVSampleBufferAudioRendererOutputConfigurationDidChangeNotification
        object:self.renderer queue:nil usingBlock:markForReprime];
}

- (void)recoverRendererIfNeeded {
    if (!atomic_exchange(&_needsReprime, false)) return;
    [self.renderer flush];
    CMTime current = self.synchronizer.currentTime;
    self.nextFrame = CMTIME_IS_NUMERIC(current)
        ? MAX(0, CMTimeConvertScale(current, self.sampleRate,
                   kCMTimeRoundingMethod_RoundTowardPositiveInfinity).value)
        : 0;
}

- (void)dealloc {
    if (_automaticFlushObserver) [NSNotificationCenter.defaultCenter removeObserver:_automaticFlushObserver];
    if (_configurationObserver) [NSNotificationCenter.defaultCenter removeObserver:_configurationObserver];
    self.synchronizer.rate = 0;
    [self.renderer flush];
    if (_format) CFRelease(_format);
}
@end

void *bch_spatial_create(int32_t rate) {
    @autoreleasepool {
        BitChordSpatialOutput *output = [BitChordSpatialOutput new];
        AudioStreamBasicDescription pcm = {
            .mSampleRate = rate,
            .mFormatID = kAudioFormatLinearPCM,
            .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            .mBytesPerPacket = 2 * sizeof(float),
            .mFramesPerPacket = 1,
            .mBytesPerFrame = 2 * sizeof(float),
            .mChannelsPerFrame = 2,
            .mBitsPerChannel = 8 * sizeof(float),
        };
        CMAudioFormatDescriptionRef format = NULL;
        AudioChannelLayout stereo = { .mChannelLayoutTag = kAudioChannelLayoutTag_Stereo };
        if (CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &pcm, sizeof(stereo), &stereo, 0, NULL,
                                           NULL, &format) != noErr) return NULL;
        output.format = format;
        output.sampleRate = rate;
        output.renderer = [AVSampleBufferAudioRenderer new];
        output.renderer.allowedAudioSpatializationFormats = AVAudioSpatializationFormatMonoAndStereo;
        output.synchronizer = [AVSampleBufferRenderSynchronizer new];
        output.synchronizer.delaysRateChangeUntilHasSufficientMediaData = NO;
        [output.synchronizer addRenderer:output.renderer];
        [output observeRenderer];
        return (__bridge_retained void *)output;
    }
}

// The queue's length in seconds and the renderer's own clock, which stands
// still until the device has really started. -1 failed, 0 full, 1 ready.
int bch_spatial_state(void *handle, double *lead, double *clock) {
    @autoreleasepool {
        BitChordSpatialOutput *output = (__bridge BitChordSpatialOutput *)handle;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        if (output.renderer.status == AVQueuedSampleBufferRenderingStatusFailed) return -1;
#pragma clang diagnostic pop
        [output recoverRendererIfNeeded];
        double current = CMTimeGetSeconds(output.synchronizer.currentTime);
        if (!isfinite(current)) current = 0;
        *clock = current;
        *lead = MAX(0, (double)output.nextFrame / output.sampleRate - current);
        return output.renderer.readyForMoreMediaData ? 1 : 0;
    }
}

void bch_spatial_run(void *handle, bool running) {
    @autoreleasepool {
        BitChordSpatialOutput *output = (__bridge BitChordSpatialOutput *)handle;
        if ((output.synchronizer.rate != 0) != running) output.synchronizer.rate = running ? 1 : 0;
    }
}

// Applied by the renderer as it plays, so a change is not behind the queue.
void bch_spatial_volume(void *handle, float volume) {
    @autoreleasepool {
        ((__bridge BitChordSpatialOutput *)handle).renderer.volume = volume;
    }
}

// Throws the queue away. The clock keeps its time: it is set asynchronously,
// and new audio stamped against a stale one would be scheduled far ahead.
void bch_spatial_flush(void *handle) {
    @autoreleasepool {
        BitChordSpatialOutput *output = (__bridge BitChordSpatialOutput *)handle;
        output.synchronizer.rate = 0;
        atomic_store(&output->_needsReprime, true);
        [output recoverRendererIfNeeded];
    }
}

bool bch_spatial_enqueue(void *handle, const float *samples, int32_t frames) {
    @autoreleasepool {
        BitChordSpatialOutput *output = (__bridge BitChordSpatialOutput *)handle;
        CMTime current = output.synchronizer.currentTime;
        int64_t clockFrame = CMTimeConvertScale(current, output.sampleRate,
                                               kCMTimeRoundingMethod_RoundTowardPositiveInfinity).value;
        if (output.nextFrame < clockFrame) {
            // Recover after a worker scheduling gap without enqueueing expired audio.
            output.nextFrame = clockFrame + output.sampleRate / 100;
        }
        CMTime pts = CMTimeMake(output.nextFrame, output.sampleRate);
        size_t length = (size_t)frames * 2 * sizeof(float);
        CMBlockBufferRef block = NULL;
        CMSampleBufferRef buffer = NULL;
        OSStatus status = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, length,
            kCFAllocatorDefault, NULL, 0, length, kCMBlockBufferAssureMemoryNowFlag, &block);
        if (status == noErr) status = CMBlockBufferReplaceDataBytes(samples, block, 0, length);
        if (status == noErr) status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            kCFAllocatorDefault, block, output.format, frames, pts, NULL, &buffer);
        if (status == noErr) {
            [output.renderer enqueueSampleBuffer:buffer];
            output.nextFrame += frames;
        }
        if (buffer) CFRelease(buffer);
        if (block) CFRelease(block);
        return status == noErr;
    }
}

void bch_spatial_destroy(void *handle) {
    @autoreleasepool {
        CFBridgingRelease(handle);
    }
}
