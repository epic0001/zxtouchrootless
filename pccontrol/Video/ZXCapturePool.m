#import "ZXCapturePool.h"
#import <os/lock.h>

@interface ZXCaptureSlot ()
@property (nonatomic, assign) BOOL inUse;
- (instancetype)initWithSurface:(IOSurfaceRef)surface
                    pixelBuffer:(CVPixelBufferRef)pixelBuffer
                          width:(int)width
                         height:(int)height
                    bytesPerRow:(size_t)bytesPerRow
                      slotIndex:(NSUInteger)slotIndex;
@end

@implementation ZXCaptureSlot

- (instancetype)initWithSurface:(IOSurfaceRef)surface
                    pixelBuffer:(CVPixelBufferRef)pixelBuffer
                          width:(int)width
                         height:(int)height
                    bytesPerRow:(size_t)bytesPerRow
                      slotIndex:(NSUInteger)slotIndex
{
    self = [super init];
    if (self) {
        _surface = surface;
        _pixelBuffer = pixelBuffer;
        _width = width;
        _height = height;
        _bytesPerRow = bytesPerRow;
        _slotIndex = slotIndex;
        _inUse = NO;
    }
    return self;
}

- (void)dealloc
{
    if (_pixelBuffer) {
        CVPixelBufferRelease(_pixelBuffer);
        _pixelBuffer = NULL;
    }
    if (_surface) {
        CFRelease(_surface);
        _surface = NULL;
    }
}

@end

@implementation ZXCapturePool {
    os_unfair_lock _lock;
    NSMutableArray<ZXCaptureSlot *> *_slots;
    NSUInteger _nextIndex;
}

static IOSurfaceRef zxCreateBGRAIOSurface(int width, int height, size_t bytesPerRow)
{
    if (width <= 0 || height <= 0 || bytesPerRow == 0) {
        return NULL;
    }
    size_t allocSize = bytesPerRow * (size_t)height;
    if (allocSize / bytesPerRow != (size_t)height) {
        return NULL;
    }

    // Prefer a private (non-global) IOSurface so other processes cannot look it
    // up by surface ID; fall back to global only if creation fails.
    NSDictionary *properties = @{
        (__bridge NSString *)kIOSurfaceWidth: @(width),
        (__bridge NSString *)kIOSurfaceHeight: @(height),
        (__bridge NSString *)kIOSurfaceBytesPerElement: @(4),
        (__bridge NSString *)kIOSurfaceBytesPerRow: @(bytesPerRow),
        (__bridge NSString *)kIOSurfaceAllocSize: @(allocSize),
        (__bridge NSString *)kIOSurfacePixelFormat: @(kCVPixelFormatType_32BGRA),
    };
    IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)properties);
    if (!surface) {
        NSMutableDictionary *fallback = [properties mutableCopy];
        fallback[@"IOSurfaceIsGlobal"] = @1;
        surface = IOSurfaceCreate((__bridge CFDictionaryRef)fallback);
    }
    return surface;
}

- (instancetype)initWithWidth:(int)width height:(int)height capacity:(NSUInteger)capacity
{
    self = [super init];
    if (!self) {
        return nil;
    }

    if (width <= 0 || height <= 0 || capacity == 0) {
        return nil;
    }

    _lock = OS_UNFAIR_LOCK_INIT;
    _width = width;
    _height = height;
    _capacity = capacity;
    _slots = [NSMutableArray arrayWithCapacity:capacity];
    _nextIndex = 0;

    size_t bytesPerRow = (((size_t)width * 4u) + 31u) & ~(size_t)31u;
    NSDictionary *pbAttrs = @{
        (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
    };

    for (NSUInteger i = 0; i < capacity; i++) {
        IOSurfaceRef surface = zxCreateBGRAIOSurface(width, height, bytesPerRow);
        if (!surface) {
            return nil;
        }

        CVPixelBufferRef pixelBuffer = NULL;
        CVReturn status = CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault,
                                                           surface,
                                                           (__bridge CFDictionaryRef)pbAttrs,
                                                           &pixelBuffer);
        if (status != kCVReturnSuccess || !pixelBuffer) {
            CFRelease(surface);
            return nil;
        }

        ZXCaptureSlot *slot = [[ZXCaptureSlot alloc] initWithSurface:surface
                                                         pixelBuffer:pixelBuffer
                                                               width:width
                                                              height:height
                                                         bytesPerRow:bytesPerRow
                                                           slotIndex:i];
        if (!slot) {
            CVPixelBufferRelease(pixelBuffer);
            CFRelease(surface);
            return nil;
        }
        [_slots addObject:slot];
    }

    return self;
}

- (ZXCaptureSlot *)acquireSlot
{
    ZXCaptureSlot *chosen = nil;
    os_unfair_lock_lock(&_lock);
    NSUInteger count = _slots.count;
    for (NSUInteger offset = 0; offset < count; offset++) {
        NSUInteger idx = (_nextIndex + offset) % count;
        ZXCaptureSlot *candidate = _slots[idx];
        if (!candidate.inUse) {
            candidate.inUse = YES;
            _nextIndex = (idx + 1) % count;
            chosen = candidate;
            break;
        }
    }
    os_unfair_lock_unlock(&_lock);
    return chosen;
}

- (void)releaseSlot:(ZXCaptureSlot *)slot
{
    if (!slot) {
        return;
    }
    os_unfair_lock_lock(&_lock);
    slot.inUse = NO;
    os_unfair_lock_unlock(&_lock);
}

@end
