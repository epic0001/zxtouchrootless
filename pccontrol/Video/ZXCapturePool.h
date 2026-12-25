#ifndef ZX_CAPTURE_POOL_H
#define ZX_CAPTURE_POOL_H

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurfaceRef.h>

@interface ZXCaptureSlot : NSObject
@property (nonatomic, readonly) IOSurfaceRef surface;
@property (nonatomic, readonly) CVPixelBufferRef pixelBuffer;
@property (nonatomic, readonly) int width;
@property (nonatomic, readonly) int height;
@property (nonatomic, readonly) size_t bytesPerRow;
@property (nonatomic, readonly) NSUInteger slotIndex;
@end

@interface ZXCapturePool : NSObject
@property (nonatomic, readonly) int width;
@property (nonatomic, readonly) int height;
@property (nonatomic, readonly) NSUInteger capacity;

- (instancetype)initWithWidth:(int)width height:(int)height capacity:(NSUInteger)capacity;
- (ZXCaptureSlot *)acquireSlot;
- (void)releaseSlot:(ZXCaptureSlot *)slot;
@end

#endif
