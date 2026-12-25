#ifndef ZX_VIDEO_TCP_SINK_H
#define ZX_VIDEO_TCP_SINK_H

#import <Foundation/Foundation.h>
#import "ZXVideoEncoder.h"
#import "ZXVideoProtocol.h"

@interface ZXVideoTCPSink : NSObject

@property (nonatomic, readonly) ZXVideoCodec codec;

- (instancetype)initWithFD:(int)fd
                     codec:(ZXVideoCodec)codec
          acceptanceHeader:(NSData *)acceptanceHeader
            requestIDRBlock:(dispatch_block_t)requestIDRBlock
              onCloseBlock:(dispatch_block_t)onCloseBlock
           fdReleasedBlock:(dispatch_block_t)fdReleasedBlock;

- (void)start;
- (void)enqueueFrame:(ZXEncodedVideoFrame *)frame;
- (void)close;

@end

#endif
