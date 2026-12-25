#include "ZXDisplayState.h"
#include "../Screen.h"
#import <UIKit/UIKit.h>
#import <notify.h>
#import <os/lock.h>

@interface SBBacklightController : NSObject
+ (instancetype)sharedInstanceIfExists;
- (BOOL)screenIsOn;
@end

static os_unfair_lock gDisplayStateLock = OS_UNFAIR_LOCK_INIT;
static ZXDisplaySnapshot gDisplaySnapshot = {0};
static NSInteger gDisplayMonitorRefCount = 0;
static dispatch_source_t gDisplayPollTimer = nil;
static int gDisplayStatusToken = 0;
static BOOL gDisplayStatusRegistered = NO;

static BOOL zxQueryDisplayIsOnMain(BOOL fallback)
{
    @try {
        Class cls = NSClassFromString(@"SBBacklightController");
        if (cls && [cls respondsToSelector:@selector(sharedInstanceIfExists)]) {
            id controller = [cls performSelector:@selector(sharedInstanceIfExists)];
            if (controller && [controller respondsToSelector:@selector(screenIsOn)]) {
                return [(SBBacklightController *)controller screenIsOn];
            }
        }
    } @catch (NSException *exception) {
        (void)exception;
    }
    return fallback;
}

static ZXDisplaySnapshot zxRefreshOnMainThread(void)
{
    UIScreen *screen = [UIScreen mainScreen];
    CGSize portrait = screen.fixedCoordinateSpace.bounds.size;
    CGFloat scale = screen.scale;
    int portraitW = (int)lround(portrait.width * scale);
    int portraitH = (int)lround(portrait.height * scale);

    int rawOrientation = [Screen getScreenOrientation];
    BOOL landscapeSurface = [Screen isLandscapeRenderSurface];

    os_unfair_lock_lock(&gDisplayStateLock);
    ZXDisplaySnapshot next = gDisplaySnapshot;
    if (!next.valid) {
        next.displayOn = YES;
        next.orientation = ZXFrameUpright;
    }

    if (portraitW > 0 && portraitH > 0) {
        int rawW = 0;
        int rawH = 0;
        ZXRawSurfaceSize(portraitW, portraitH, landscapeSurface ? 1 : 0, &rawW, &rawH);

        ZXFrameRotation orientation = next.orientation;
        if (rawOrientation >= ZXFrameUpright && rawOrientation <= ZXFrameRotatedRight) {
            orientation = (ZXFrameRotation)rawOrientation;
        }

        BOOL geometryChanged = (!next.valid ||
                                next.portraitWidth != portraitW ||
                                next.portraitHeight != portraitH ||
                                next.surfaceWidth != rawW ||
                                next.surfaceHeight != rawH ||
                                next.orientation != orientation ||
                                next.landscapeRenderSurface != landscapeSurface);

        next.portraitWidth = portraitW;
        next.portraitHeight = portraitH;
        next.surfaceWidth = rawW;
        next.surfaceHeight = rawH;
        next.orientation = orientation;
        next.landscapeRenderSurface = landscapeSurface;
        next.valid = YES;
        if (geometryChanged) {
            next.geometryGeneration += 1;
        }
    }

    BOOL currentDisplayOn = next.displayOn;
    os_unfair_lock_unlock(&gDisplayStateLock);

    BOOL probedDisplayOn = zxQueryDisplayIsOnMain(currentDisplayOn);

    os_unfair_lock_lock(&gDisplayStateLock);
    next.displayOn = probedDisplayOn;
    gDisplaySnapshot = next;
    ZXDisplaySnapshot result = gDisplaySnapshot;
    os_unfair_lock_unlock(&gDisplayStateLock);
    return result;
}

static void zxStartTimersOnMainThread(void)
{
    if (!gDisplayStatusRegistered) {
        uint32_t status = notify_register_dispatch(
            "com.apple.iokit.hid.displayStatus",
            &gDisplayStatusToken,
            dispatch_get_main_queue(),
            ^(int token) {
                uint64_t state = 1;
                if (notify_get_state(token, &state) == NOTIFY_STATUS_OK) {
                    os_unfair_lock_lock(&gDisplayStateLock);
                    gDisplaySnapshot.displayOn = (state != 0);
                    os_unfair_lock_unlock(&gDisplayStateLock);
                }
            });
        if (status == NOTIFY_STATUS_OK) {
            gDisplayStatusRegistered = YES;
        }
    }

    if (!gDisplayPollTimer) {
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        if (timer) {
            dispatch_source_set_timer(timer,
                                      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(200 * NSEC_PER_MSEC)),
                                      (uint64_t)(200 * NSEC_PER_MSEC),
                                      (uint64_t)(50 * NSEC_PER_MSEC));
            dispatch_source_set_event_handler(timer, ^{
                @autoreleasepool {
                    zxRefreshOnMainThread();
                }
            });
            gDisplayPollTimer = timer;
            dispatch_resume(timer);
        }
    }
}

static void zxStopTimersOnMainThread(void)
{
    if (gDisplayPollTimer) {
        dispatch_source_cancel(gDisplayPollTimer);
        gDisplayPollTimer = nil;
    }
    if (gDisplayStatusRegistered) {
        notify_cancel(gDisplayStatusToken);
        gDisplayStatusToken = 0;
        gDisplayStatusRegistered = NO;
    }
    os_unfair_lock_lock(&gDisplayStateLock);
    gDisplaySnapshot.valid = NO;
    os_unfair_lock_unlock(&gDisplayStateLock);
}

void zxDisplayStateStartMonitoring(void)
{
    BOOL shouldStart = NO;
    os_unfair_lock_lock(&gDisplayStateLock);
    gDisplayMonitorRefCount += 1;
    if (gDisplayMonitorRefCount == 1) {
        shouldStart = YES;
    }
    os_unfair_lock_unlock(&gDisplayStateLock);

    if (shouldStart) {
        if ([NSThread isMainThread]) {
            zxRefreshOnMainThread();
            zxStartTimersOnMainThread();
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                @autoreleasepool {
                    os_unfair_lock_lock(&gDisplayStateLock);
                    BOOL stillActive = (gDisplayMonitorRefCount > 0);
                    os_unfair_lock_unlock(&gDisplayStateLock);
                    if (stillActive) {
                        zxRefreshOnMainThread();
                        zxStartTimersOnMainThread();
                    }
                }
            });
        }
    }
}

void zxDisplayStateStopMonitoring(void)
{
    BOOL shouldStop = NO;
    os_unfair_lock_lock(&gDisplayStateLock);
    if (gDisplayMonitorRefCount > 0) {
        gDisplayMonitorRefCount -= 1;
        if (gDisplayMonitorRefCount == 0) {
            shouldStop = YES;
        }
    }
    os_unfair_lock_unlock(&gDisplayStateLock);

    if (shouldStop) {
        if ([NSThread isMainThread]) {
            zxStopTimersOnMainThread();
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                os_unfair_lock_lock(&gDisplayStateLock);
                BOOL stillStopped = (gDisplayMonitorRefCount == 0);
                os_unfair_lock_unlock(&gDisplayStateLock);
                if (stillStopped) {
                    zxStopTimersOnMainThread();
                }
            });
        }
    }
}

ZXDisplaySnapshot zxDisplayStateSnapshot(void)
{
    os_unfair_lock_lock(&gDisplayStateLock);
    ZXDisplaySnapshot snapshot = gDisplaySnapshot;
    os_unfair_lock_unlock(&gDisplayStateLock);
    return snapshot;
}

ZXDisplaySnapshot zxDisplayStateRefreshNow(void)
{
    if ([NSThread isMainThread]) {
        return zxRefreshOnMainThread();
    }
    __block ZXDisplaySnapshot result = {0};
    dispatch_sync(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            result = zxRefreshOnMainThread();
        }
    });
    return result;
}
