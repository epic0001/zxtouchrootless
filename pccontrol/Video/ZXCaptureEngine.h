#ifndef ZX_CAPTURE_ENGINE_H
#define ZX_CAPTURE_ENGINE_H

#import <Foundation/Foundation.h>
#import "ZXCapturePool.h"
#import "ZXDisplayState.h"

typedef void (^ZXCaptureFrameHandler)(ZXCaptureSlot *slot,
                                      ZXDisplaySnapshot snapshot,
                                      uint64_t ptsUs,
                                      dispatch_block_t releaseSlot);

@interface ZXCaptureEngine : NSObject

- (instancetype)initWithTargetFPS:(NSUInteger)fps
                     frameHandler:(ZXCaptureFrameHandler)frameHandler;
- (BOOL)start;
- (void)stop;
- (void)setTargetFPS:(NSUInteger)fps;

@end

#endif
