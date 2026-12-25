#ifndef ZX_VIDEO_STREAMER_H
#define ZX_VIDEO_STREAMER_H

#import <Foundation/Foundation.h>
#import "ZXVideoProtocol.h"

#ifdef __cplusplus
extern "C" {
#endif

// Subscribe an upgraded TCP connection to the shared video streamer.
// On failure, *outErrorMessage is populated with a human-readable message and
// nil is returned (no subscriber registered). On success, returns an opaque
// cancellation block that MUST be invoked when the TCP connection closes.
dispatch_block_t zxVideoSubscribeTCPClient(int fd,
                                           const char *rawArgs,
                                           size_t rawArgsLength,
                                           dispatch_block_t closeConnectionBlock,
                                           dispatch_block_t fdReleasedBlock,
                                           NSString **outErrorMessage);

#ifdef __cplusplus
}
#endif

#endif
