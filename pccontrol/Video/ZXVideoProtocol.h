#ifndef ZX_VIDEO_PROTOCOL_H
#define ZX_VIDEO_PROTOCOL_H

#import <Foundation/Foundation.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

static const uint8_t kZXVideoProtocolVersion = 1;
static const uint16_t kZXVideoFrameHeaderSize = 32;
static const uint32_t kZXVideoMaxPayloadBytes = 16u * 1024u * 1024u;

typedef NS_ENUM(uint8_t, ZXVideoCodec) {
    ZXVideoCodecH264 = 1,
    ZXVideoCodecMJPEG = 2,
};

typedef NS_ENUM(uint8_t, ZXVideoRotateMode) {
    ZXVideoRotateAuto = 0, // Rotate on device into upright display coordinates
    ZXVideoRotateRaw = 1,  // Keep raw hardware surface orientation + send rotation_cw
};

typedef NS_OPTIONS(uint8_t, ZXVideoFrameFlags) {
    ZXVideoFrameFlagKeyframe = 0x01,
    ZXVideoFrameFlagConfig = 0x02,
    ZXVideoFrameFlagOrientation = 0x04,
    ZXVideoFrameFlagDiscontinuity = 0x08,
};

typedef struct {
    uint8_t version;
    ZXVideoCodec codec;
    ZXVideoRotateMode rotateMode;
    int fps;
    int maxDim;
    int bitrate;
    int quality;
} ZXVideoStreamConfig;

BOOL zxVideoParseRequest(const char *rawArgs, size_t rawArgsLength, ZXVideoStreamConfig *outConfig, NSString **outError);
BOOL zxVideoConfigEqual(const ZXVideoStreamConfig *a, const ZXVideoStreamConfig *b);
NSString *zxVideoMimeType(ZXVideoCodec codec);
NSData *zxVideoAcceptanceHeaderData(const ZXVideoStreamConfig *config,
                                    int width,
                                    int height,
                                    uint8_t orientation,
                                    uint8_t rotationCW);

void zxVideoSerializeFrameHeader(uint8_t outHeader[32],
                                 uint8_t flags,
                                 uint16_t width,
                                 uint16_t height,
                                 uint8_t orientation,
                                 ZXVideoCodec codec,
                                 uint8_t rotationCW,
                                 uint64_t ptsUs,
                                 uint32_t payloadLength,
                                 uint32_t sequence);

#ifdef __cplusplus
}
#endif

#endif
