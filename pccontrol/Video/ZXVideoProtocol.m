#import "ZXVideoProtocol.h"
#import <CoreFoundation/CoreFoundation.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>

static BOOL zxParseStrictInt(NSString *value, long long minVal, long long maxVal, int *outValue)
{
    if (!value || value.length == 0) {
        return NO;
    }
    const char *utf8 = [value UTF8String];
    if (!utf8 || utf8[0] == '\0' || utf8[0] == ' ' || utf8[0] == '\t' || utf8[0] == '+') {
        return NO;
    }
    errno = 0;
    char *endPtr = NULL;
    long long parsed = strtoll(utf8, &endPtr, 10);
    if (errno != 0 || endPtr == utf8 || *endPtr != '\0') {
        return NO;
    }
    if (parsed < minVal || parsed > maxVal) {
        return NO;
    }
    if (outValue) {
        *outValue = (int)parsed;
    }
    return YES;
}

BOOL zxVideoParseRequest(const char *rawArgs, size_t rawArgsLength, ZXVideoStreamConfig *outConfig, NSString **outError)
{
    if (!outConfig) {
        return NO;
    }

    BOOL sawVersion = NO;
    BOOL sawCodec = NO;
    BOOL sawFps = NO;
    BOOL sawMaxDim = NO;
    BOOL sawBitrate = NO;
    BOOL sawQuality = NO;
    BOOL sawRotate = NO;

    ZXVideoStreamConfig cfg;
    cfg.version = kZXVideoProtocolVersion;
    cfg.codec = ZXVideoCodecH264;
    cfg.rotateMode = ZXVideoRotateAuto;
    cfg.fps = 0;
    cfg.maxDim = 0;
    cfg.bitrate = 4000000;
    cfg.quality = 75;

    if (rawArgs && rawArgsLength > 0) {
        if (rawArgsLength > 1024) {
            if (outError) *outError = @"Video stream request exceeds maximum length";
            return NO;
        }
        if (memchr(rawArgs, '\0', rawArgsLength) != NULL) {
            if (outError) *outError = @"Malformed video stream parameters";
            return NO;
        }
        NSString *argString = [[NSString alloc] initWithBytes:rawArgs
                                                       length:rawArgsLength
                                                     encoding:NSASCIIStringEncoding];
        if (!argString) {
            if (outError) *outError = @"Malformed video stream parameters";
            return NO;
        }

        NSArray<NSString *> *parts = [argString componentsSeparatedByString:@";;"];
        for (NSString *part in parts) {
            if (part.length == 0) {
                if (outError) *outError = @"Empty parameter in video stream request";
                return NO;
            }
            NSRange eqRange = [part rangeOfString:@"="];
            if (eqRange.location == NSNotFound || eqRange.location == 0 || eqRange.location + 1 >= part.length) {
                if (outError) *outError = [NSString stringWithFormat:@"Malformed parameter: %@", part];
                return NO;
            }
            NSString *key = [part substringToIndex:eqRange.location];
            NSString *val = [part substringFromIndex:eqRange.location + 1];

            if ([key isEqualToString:@"v"]) {
                if (sawVersion) {
                    if (outError) *outError = @"Duplicate parameter: v";
                    return NO;
                }
                int v = 0;
                if (!zxParseStrictInt(val, 1, 1, &v)) {
                    if (outError) *outError = @"Unsupported video protocol version";
                    return NO;
                }
                cfg.version = (uint8_t)v;
                sawVersion = YES;
            } else if ([key isEqualToString:@"codec"]) {
                if (sawCodec) {
                    if (outError) *outError = @"Duplicate parameter: codec";
                    return NO;
                }
                if ([val isEqualToString:@"h264"]) {
                    cfg.codec = ZXVideoCodecH264;
                } else if ([val isEqualToString:@"mjpeg"]) {
                    cfg.codec = ZXVideoCodecMJPEG;
                } else {
                    if (outError) *outError = @"Unsupported video codec";
                    return NO;
                }
                sawCodec = YES;
            } else if ([key isEqualToString:@"fps"]) {
                if (sawFps) {
                    if (outError) *outError = @"Duplicate parameter: fps";
                    return NO;
                }
                if (!zxParseStrictInt(val, 1, 60, &cfg.fps)) {
                    if (outError) *outError = @"Invalid fps: expected 1-60";
                    return NO;
                }
                sawFps = YES;
            } else if ([key isEqualToString:@"max_dim"]) {
                if (sawMaxDim) {
                    if (outError) *outError = @"Duplicate parameter: max_dim";
                    return NO;
                }
                if (!zxParseStrictInt(val, 160, 4096, &cfg.maxDim)) {
                    if (outError) *outError = @"Invalid max_dim: expected 160-4096";
                    return NO;
                }
                sawMaxDim = YES;
            } else if ([key isEqualToString:@"bitrate"]) {
                if (sawBitrate) {
                    if (outError) *outError = @"Duplicate parameter: bitrate";
                    return NO;
                }
                if (!zxParseStrictInt(val, 100000, 50000000, &cfg.bitrate)) {
                    if (outError) *outError = @"Invalid bitrate: expected 100000-50000000";
                    return NO;
                }
                sawBitrate = YES;
            } else if ([key isEqualToString:@"quality"]) {
                if (sawQuality) {
                    if (outError) *outError = @"Duplicate parameter: quality";
                    return NO;
                }
                if (!zxParseStrictInt(val, 1, 100, &cfg.quality)) {
                    if (outError) *outError = @"Invalid quality: expected 1-100";
                    return NO;
                }
                sawQuality = YES;
            } else if ([key isEqualToString:@"rotate"]) {
                if (sawRotate) {
                    if (outError) *outError = @"Duplicate parameter: rotate";
                    return NO;
                }
                if ([val isEqualToString:@"auto"]) {
                    cfg.rotateMode = ZXVideoRotateAuto;
                } else if ([val isEqualToString:@"raw"]) {
                    cfg.rotateMode = ZXVideoRotateRaw;
                } else {
                    if (outError) *outError = @"Invalid rotate: expected auto or raw";
                    return NO;
                }
                sawRotate = YES;
            } else {
                if (outError) *outError = [NSString stringWithFormat:@"Unknown video parameter: %@", key];
                return NO;
            }
        }
    }

    if (cfg.codec == ZXVideoCodecH264 && sawQuality) {
        if (outError) *outError = @"quality parameter is only valid for mjpeg codec";
        return NO;
    }
    if (cfg.codec == ZXVideoCodecMJPEG && sawBitrate) {
        if (outError) *outError = @"bitrate parameter is only valid for h264 codec";
        return NO;
    }

    if (!sawFps) {
        cfg.fps = (cfg.codec == ZXVideoCodecH264) ? 30 : 15;
    }
    if (!sawMaxDim) {
        cfg.maxDim = (cfg.codec == ZXVideoCodecH264) ? 1280 : 960;
    }

    *outConfig = cfg;
    return YES;
}

BOOL zxVideoConfigEqual(const ZXVideoStreamConfig *a, const ZXVideoStreamConfig *b)
{
    if (!a || !b) return NO;
    if (a->version != b->version ||
        a->codec != b->codec ||
        a->rotateMode != b->rotateMode ||
        a->fps != b->fps ||
        a->maxDim != b->maxDim) {
        return NO;
    }
    if (a->codec == ZXVideoCodecH264) {
        return a->bitrate == b->bitrate;
    }
    return a->quality == b->quality;
}

NSString *zxVideoMimeType(ZXVideoCodec codec)
{
    return (codec == ZXVideoCodecMJPEG) ? @"video/mjpeg" : @"video/h264";
}

NSData *zxVideoAcceptanceHeaderData(const ZXVideoStreamConfig *config,
                                    int width,
                                    int height,
                                    uint8_t orientation,
                                    uint8_t rotationCW)
{
    NSString *line = [NSString stringWithFormat:@"0;;%@;;%u;;%u;;%d;;%d;;%d;;%u;;%u\r\n",
                      zxVideoMimeType(config->codec),
                      (unsigned)config->version,
                      (unsigned)kZXVideoFrameHeaderSize,
                      width,
                      height,
                      config->fps,
                      (unsigned)orientation,
                      (unsigned)(rotationCW & 3u)];
    return [line dataUsingEncoding:NSASCIIStringEncoding];
}

void zxVideoSerializeFrameHeader(uint8_t outHeader[32],
                                 uint8_t flags,
                                 uint16_t width,
                                 uint16_t height,
                                 uint8_t orientation,
                                 ZXVideoCodec codec,
                                 uint8_t rotationCW,
                                 uint64_t ptsUs,
                                 uint32_t payloadLength,
                                 uint32_t sequence)
{
    outHeader[0] = 'Z';
    outHeader[1] = 'X';
    outHeader[2] = 'V';
    outHeader[3] = 'F';
    outHeader[4] = kZXVideoProtocolVersion;
    outHeader[5] = flags;

    uint16_t hdrSizeBE = CFSwapInt16HostToBig(kZXVideoFrameHeaderSize);
    uint16_t widthBE = CFSwapInt16HostToBig(width);
    uint16_t heightBE = CFSwapInt16HostToBig(height);
    memcpy(outHeader + 6, &hdrSizeBE, 2);
    memcpy(outHeader + 8, &widthBE, 2);
    memcpy(outHeader + 10, &heightBE, 2);

    outHeader[12] = orientation;
    outHeader[13] = (uint8_t)codec;
    outHeader[14] = (uint8_t)(rotationCW & 3u);
    outHeader[15] = 0;

    uint64_t ptsBE = CFSwapInt64HostToBig(ptsUs);
    uint32_t lenBE = CFSwapInt32HostToBig(payloadLength);
    uint32_t seqBE = CFSwapInt32HostToBig(sequence);
    memcpy(outHeader + 16, &ptsBE, 8);
    memcpy(outHeader + 24, &lenBE, 4);
    memcpy(outHeader + 28, &seqBE, 4);
}
