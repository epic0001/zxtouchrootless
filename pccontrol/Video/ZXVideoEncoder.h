#ifndef ZX_VIDEO_ENCODER_H
#define ZX_VIDEO_ENCODER_H

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import "ZXDisplayState.h"
#import "ZXVideoProtocol.h"

@interface ZXEncodedVideoFrame : NSObject
@property (nonatomic, readonly, strong) NSData *payload;
@property (nonatomic, readonly) ZXVideoCodec codec;
@property (nonatomic, readonly) uint16_t width;
@property (nonatomic, readonly) uint16_t height;
@property (nonatomic, readonly) uint8_t orientation;
@property (nonatomic, readonly) uint8_t rotationCW;
@property (nonatomic, readonly) uint8_t flags;
@property (nonatomic, readonly) uint64_t ptsUs;
@property (nonatomic, readonly) uint32_t sequence;
@end

typedef void (^ZXVideoEncodedFrameHandler)(ZXEncodedVideoFrame *frame);

@interface ZXVideoEncoder : NSObject

- (instancetype)initWithConfig:(ZXVideoStreamConfig)config
                  frameHandler:(ZXVideoEncodedFrameHandler)frameHandler;

// Compute the encoded output geometry and display rotation for a snapshot.
- (void)computeOutputGeometryForSnapshot:(ZXDisplaySnapshot)snapshot
                                outWidth:(int *)outWidth
                               outHeight:(int *)outHeight
                           outRotationCW:(uint8_t *)outRotationCW;

// Eagerly initializes the encoder session for the initial display snapshot so
// handshake errors can be reported before sending the stream acceptance line.
- (BOOL)prepareForSnapshot:(ZXDisplaySnapshot)snapshot;

// Submits a captured BGRA pixel buffer. releaseInput is guaranteed to be called
// once pixel conversion/reading is finished (never retained across async encode).
- (void)encodePixelBuffer:(CVPixelBufferRef)sourceBuffer
                 snapshot:(ZXDisplaySnapshot)snapshot
                    ptsUs:(uint64_t)ptsUs
             releaseInput:(dispatch_block_t)releaseInput;

- (void)requestKeyFrame;
- (void)invalidate;

@end

#endif
