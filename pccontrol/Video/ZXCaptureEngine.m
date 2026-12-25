#import "ZXCaptureEngine.h"
#import <CoreMedia/CoreMedia.h>
#import <IOSurface/IOSurfaceRef.h>
#include <time.h>

extern void CARenderServerRenderDisplay(kern_return_t a, CFStringRef b, IOSurfaceRef surface, int x, int y);

static const NSUInteger kZXCapturePoolSlots = 2;

static uint64_t zxCaptureNowUs(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000ULL + (uint64_t)(ts.tv_nsec / 1000L);
}

@implementation ZXCaptureEngine {
    dispatch_queue_t _captureQueue;
    dispatch_source_t _timer;
    ZXCapturePool *_pool;
    ZXCaptureFrameHandler _frameHandler;
    NSUInteger _targetFPS;
    BOOL _running;
    uint64_t _startTimeUs;
}

- (instancetype)initWithTargetFPS:(NSUInteger)fps
                     frameHandler:(ZXCaptureFrameHandler)frameHandler
{
    self = [super init];
    if (!self) {
        return nil;
    }
    if (!frameHandler) {
        return nil;
    }
    _captureQueue = dispatch_queue_create("com.zjx.zxtouch.video.capture", DISPATCH_QUEUE_SERIAL);
    _targetFPS = (fps < 1) ? 1 : (fps > 60 ? 60 : fps);
    _frameHandler = [frameHandler copy];
    _running = NO;
    return self;
}

- (BOOL)start
{
    __block BOOL started = NO;
    dispatch_sync(_captureQueue, ^{
        if (_running) {
            started = YES;
            return;
        }
        zxDisplayStateStartMonitoring();
        _startTimeUs = zxCaptureNowUs();
        _running = YES;
        [self scheduleTimerLocked];
        started = YES;
    });
    return started;
}

- (void)stop
{
    dispatch_sync(_captureQueue, ^{
        if (!_running) {
            return;
        }
        _running = NO;
        if (_timer) {
            dispatch_source_cancel(_timer);
            _timer = nil;
        }
        _pool = nil;
        zxDisplayStateStopMonitoring();
    });
}

- (void)setTargetFPS:(NSUInteger)fps
{
    NSUInteger clamped = (fps < 1) ? 1 : (fps > 60 ? 60 : fps);
    dispatch_async(_captureQueue, ^{
        if (_targetFPS == clamped) {
            return;
        }
        _targetFPS = clamped;
        if (_running) {
            [self scheduleTimerLocked];
        }
    });
}

- (void)scheduleTimerLocked
{
    if (_timer) {
        dispatch_source_cancel(_timer);
        _timer = nil;
    }

    uint64_t intervalNs = NSEC_PER_SEC / (uint64_t)_targetFPS;
    uint64_t leewayNs = intervalNs / 10;
    if (leewayNs < NSEC_PER_MSEC) {
        leewayNs = NSEC_PER_MSEC;
    }

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _captureQueue);
    if (!timer) {
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, 0),
                              intervalNs,
                              leewayNs);
    dispatch_source_set_event_handler(timer, ^{
        @autoreleasepool {
            [weakSelf captureTickLocked];
        }
    });
    _timer = timer;
    dispatch_resume(timer);
}

- (void)captureTickLocked
{
    if (!_running || !_frameHandler) {
        return;
    }

    ZXDisplaySnapshot snapshot = zxDisplayStateSnapshot();
    if (!snapshot.valid || !snapshot.displayOn || snapshot.surfaceWidth <= 0 || snapshot.surfaceHeight <= 0) {
        return;
    }

    if (!_pool || _pool.width != snapshot.surfaceWidth || _pool.height != snapshot.surfaceHeight) {
        _pool = [[ZXCapturePool alloc] initWithWidth:snapshot.surfaceWidth
                                              height:snapshot.surfaceHeight
                                            capacity:kZXCapturePoolSlots];
        if (!_pool) {
            return;
        }
    }

    ZXCapturePool *activePool = _pool;
    ZXCaptureSlot *slot = [activePool acquireSlot];
    if (!slot) {
        // Downstream encoder is still busy; skip this tick to avoid queue buildup.
        return;
    }

    CARenderServerRenderDisplay(0, CFSTR("LCD"), slot.surface, 0, 0);

    uint64_t nowUs = zxCaptureNowUs();
    uint64_t ptsUs = (nowUs >= _startTimeUs) ? (nowUs - _startTimeUs) : 0;

    // Re-check display & geometry generation after render; discard frames
    // straddling an orientation or display-state transition.
    ZXDisplaySnapshot after = zxDisplayStateSnapshot();
    if (!after.valid || !after.displayOn ||
        after.geometryGeneration != snapshot.geometryGeneration ||
        after.surfaceWidth != snapshot.surfaceWidth ||
        after.surfaceHeight != snapshot.surfaceHeight) {
        [activePool releaseSlot:slot];
        return;
    }

    __block int32_t released = 0;
    dispatch_block_t releaseBlock = ^{
        if (__sync_bool_compare_and_swap(&released, 0, 1)) {
            [activePool releaseSlot:slot];
        }
    };

    _frameHandler(slot, after, ptsUs, releaseBlock);
}

- (void)dealloc
{
    if (_timer) {
        dispatch_source_cancel(_timer);
        _timer = nil;
    }
    if (_running) {
        _running = NO;
        zxDisplayStateStopMonitoring();
    }
}

@end
