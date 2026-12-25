#import "ZXVideoEncoder.h"
#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <VideoToolbox/VideoToolbox.h>
#include <string.h>

static const int32_t kZXMaxInFlightEncodedFrames = 2;

@implementation ZXEncodedVideoFrame

- (instancetype)initWithPayload:(NSData *)payload
                          codec:(ZXVideoCodec)codec
                          width:(uint16_t)width
                         height:(uint16_t)height
                    orientation:(uint8_t)orientation
                     rotationCW:(uint8_t)rotationCW
                          flags:(uint8_t)flags
                          ptsUs:(uint64_t)ptsUs
                       sequence:(uint32_t)sequence
{
    self = [super init];
    if (self) {
        _payload = payload;
        _codec = codec;
        _width = width;
        _height = height;
        _orientation = orientation;
        _rotationCW = rotationCW;
        _flags = flags;
        _ptsUs = ptsUs;
        _sequence = sequence;
    }
    return self;
}

@end

@interface ZXVideoFrameContext : NSObject
@property (nonatomic, assign) uint16_t width;
@property (nonatomic, assign) uint16_t height;
@property (nonatomic, assign) uint8_t orientation;
@property (nonatomic, assign) uint8_t rotationCW;
@property (nonatomic, assign) uint64_t ptsUs;
@property (nonatomic, assign) uint64_t encoderGeneration;
@property (nonatomic, assign) BOOL geometryChanged;
@end

@implementation ZXVideoFrameContext
@end

@implementation ZXVideoEncoder {
    ZXVideoStreamConfig _config;
    ZXVideoEncodedFrameHandler _frameHandler;
    dispatch_queue_t _encodeQueue;

    VTCompressionSessionRef _compressionSession;
    int _encodedWidth;
    int _encodedHeight;
    int _lastEmittedWidth;
    int _lastEmittedHeight;
    uint8_t _lastEmittedOrientation;
    uint8_t _lastEmittedRotationCW;
    BOOL _hasEmittedFrame;
    uint64_t _encoderGeneration;
    uint32_t _sequence;
    volatile int32_t _inFlightFrames;
    volatile int32_t _forceKeyFrameRequested;
    BOOL _invalidated;

    // iOS 16+ VideoToolbox transfer & rotation sessions
    VTPixelTransferSessionRef _transferSession;
    VTPixelRotationSessionRef _rotationSession;
    unsigned _rotationSessionQuarterTurns;

    // Reusable scaled pixel pools
    CVPixelBufferPoolRef _intermediatePool;
    int _intermediateWidth;
    int _intermediateHeight;

    CVPixelBufferPoolRef _outputPool;
    int _outputPoolWidth;
    int _outputPoolHeight;
    OSType _outputPoolFormat;

    // iOS 15 fallback Metal-backed CIContext
    CIContext *_ciContext;
}

- (instancetype)initWithConfig:(ZXVideoStreamConfig)config
                  frameHandler:(ZXVideoEncodedFrameHandler)frameHandler
{
    self = [super init];
    if (!self || !frameHandler) {
        return nil;
    }
    _config = config;
    _frameHandler = [frameHandler copy];
    _encodeQueue = dispatch_queue_create("com.zjx.zxtouch.video.encode", DISPATCH_QUEUE_SERIAL);
    _encoderGeneration = 1;
    _forceKeyFrameRequested = 1;
    return self;
}

- (void)computeOutputGeometryForSnapshot:(ZXDisplaySnapshot)snapshot
                                outWidth:(int *)outWidth
                               outHeight:(int *)outHeight
                           outRotationCW:(uint8_t *)outRotationCW
{
    unsigned rawTurns = ZXRenderQuarterTurns(snapshot.orientation, snapshot.landscapeRenderSurface ? 1 : 0);
    int srcW = snapshot.surfaceWidth;
    int srcH = snapshot.surfaceHeight;
    uint8_t headerRotationCW = 0;

    if (_config.rotateMode == ZXVideoRotateAuto) {
        if (rawTurns & 1u) {
            int tmp = srcW;
            srcW = srcH;
            srcH = tmp;
        }
        headerRotationCW = 0;
    } else {
        headerRotationCW = (uint8_t)rawTurns;
    }

    int scaledW = 0;
    int scaledH = 0;
    ZXScaledEvenSize(srcW, srcH, _config.maxDim, &scaledW, &scaledH);

    if (outWidth) *outWidth = scaledW;
    if (outHeight) *outHeight = scaledH;
    if (outRotationCW) *outRotationCW = headerRotationCW;
}

- (BOOL)prepareForSnapshot:(ZXDisplaySnapshot)snapshot
{
    __block BOOL ok = NO;
    dispatch_sync(_encodeQueue, ^{
        @autoreleasepool {
            if (_invalidated) {
                return;
            }
            int outW = 0;
            int outH = 0;
            uint8_t rotCW = 0;
            [self computeOutputGeometryForSnapshot:snapshot
                                          outWidth:&outW
                                         outHeight:&outH
                                     outRotationCW:&rotCW];
            if (outW <= 0 || outH <= 0) {
                return;
            }
            if (_config.codec == ZXVideoCodecMJPEG) {
                ok = YES;
                return;
            }
            ok = [self ensureCompressionSessionLockedForWidth:outW height:outH];
        }
    });
    return ok;
}

- (void)requestKeyFrame
{
    __sync_lock_test_and_set(&_forceKeyFrameRequested, 1);
}

- (void)invalidate
{
    dispatch_sync(_encodeQueue, ^{
        _invalidated = YES;
        _encoderGeneration += 1;
        [self teardownCompressionSessionLocked];
        [self teardownTransformResourcesLocked];
        _frameHandler = nil;
    });
}

- (void)teardownCompressionSessionLocked
{
    if (_compressionSession) {
        VTCompressionSessionCompleteFrames(_compressionSession, kCMTimeInvalid);
        VTCompressionSessionInvalidate(_compressionSession);
        CFRelease(_compressionSession);
        _compressionSession = NULL;
    }
    _encodedWidth = 0;
    _encodedHeight = 0;
}

- (void)teardownTransformResourcesLocked
{
    if (_transferSession) {
        VTPixelTransferSessionInvalidate(_transferSession);
        CFRelease(_transferSession);
        _transferSession = NULL;
    }
    if (@available(iOS 16.0, *)) {
        if (_rotationSession) {
            VTPixelRotationSessionInvalidate(_rotationSession);
            CFRelease(_rotationSession);
            _rotationSession = NULL;
        }
    }
    _rotationSessionQuarterTurns = 0;
    if (_intermediatePool) {
        CVPixelBufferPoolRelease(_intermediatePool);
        _intermediatePool = NULL;
    }
    _intermediateWidth = 0;
    _intermediateHeight = 0;
    if (_outputPool) {
        CVPixelBufferPoolRelease(_outputPool);
        _outputPool = NULL;
    }
    _outputPoolWidth = 0;
    _outputPoolHeight = 0;
    _outputPoolFormat = 0;
    _ciContext = nil;
}

static CVPixelBufferPoolRef zxCreatePixelBufferPool(int width, int height, OSType pixelFormat)
{
    NSDictionary *poolAttrs = @{
        (__bridge NSString *)kCVPixelBufferPoolMinimumBufferCountKey: @2,
    };
    NSDictionary *pbAttrs = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(pixelFormat),
        (__bridge NSString *)kCVPixelBufferWidthKey: @(width),
        (__bridge NSString *)kCVPixelBufferHeightKey: @(height),
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    CVPixelBufferPoolRef pool = NULL;
    CVReturn status = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                              (__bridge CFDictionaryRef)poolAttrs,
                                              (__bridge CFDictionaryRef)pbAttrs,
                                              &pool);
    if (status != kCVReturnSuccess) {
        return NULL;
    }
    return pool;
}

static CVPixelBufferRef zxAcquirePooledBuffer(CVPixelBufferPoolRef pool)
{
    if (!pool) return NULL;
    NSDictionary *aux = @{
        (__bridge NSString *)kCVPixelBufferPoolAllocationThresholdKey: @3,
    };
    CVPixelBufferRef buffer = NULL;
    CVReturn status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
        kCFAllocatorDefault,
        pool,
        (__bridge CFDictionaryRef)aux,
        &buffer);
    if (status != kCVReturnSuccess) {
        return NULL;
    }
    return buffer;
}

- (CVPixelBufferRef)preparePixelBufferLocked:(CVPixelBufferRef)sourceBuffer
                                 applyTurns:(unsigned)applyTurns
                                   outWidth:(int)outWidth
                                  outHeight:(int)outHeight
{
    OSType desiredFormat = (_config.codec == ZXVideoCodecH264)
        ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        : kCVPixelFormatType_32BGRA;

    if (@available(iOS 16.0, *)) {
        if (!_outputPool || _outputPoolWidth != outWidth || _outputPoolHeight != outHeight || _outputPoolFormat != desiredFormat) {
            if (_outputPool) {
                CVPixelBufferPoolRelease(_outputPool);
                _outputPool = NULL;
            }
            _outputPool = zxCreatePixelBufferPool(outWidth, outHeight, desiredFormat);
            _outputPoolWidth = outWidth;
            _outputPoolHeight = outHeight;
            _outputPoolFormat = desiredFormat;
        }
        if (!_outputPool) {
            return NULL;
        }

        if (!_transferSession) {
            if (VTPixelTransferSessionCreate(kCFAllocatorDefault, &_transferSession) != noErr) {
                return NULL;
            }
            VTSessionSetProperty(_transferSession, kVTPixelTransferPropertyKey_ScalingMode, kVTScalingMode_Normal);
        }

        CVPixelBufferRef dst = zxAcquirePooledBuffer(_outputPool);
        if (!dst) {
            return NULL;
        }

        if (applyTurns == 0) {
            OSStatus st = VTPixelTransferSessionTransferImage(_transferSession, sourceBuffer, dst);
            if (st != noErr) {
                CVPixelBufferRelease(dst);
                return NULL;
            }
            return dst;
        }

        // Scale before rotating so rotation operates on the downscaled buffer.
        int scaledRawW = (applyTurns & 1u) ? outHeight : outWidth;
        int scaledRawH = (applyTurns & 1u) ? outWidth : outHeight;
        if (!_intermediatePool || _intermediateWidth != scaledRawW || _intermediateHeight != scaledRawH) {
            if (_intermediatePool) {
                CVPixelBufferPoolRelease(_intermediatePool);
                _intermediatePool = NULL;
            }
            _intermediatePool = zxCreatePixelBufferPool(scaledRawW, scaledRawH, desiredFormat);
            _intermediateWidth = scaledRawW;
            _intermediateHeight = scaledRawH;
        }
        CVPixelBufferRef scaled = zxAcquirePooledBuffer(_intermediatePool);
        if (!scaled) {
            CVPixelBufferRelease(dst);
            return NULL;
        }

        OSStatus st = VTPixelTransferSessionTransferImage(_transferSession, sourceBuffer, scaled);
        if (st != noErr) {
            CVPixelBufferRelease(scaled);
            CVPixelBufferRelease(dst);
            return NULL;
        }

        if (!_rotationSession || _rotationSessionQuarterTurns != applyTurns) {
            if (_rotationSession) {
                VTPixelRotationSessionInvalidate(_rotationSession);
                CFRelease(_rotationSession);
                _rotationSession = NULL;
            }
            if (VTPixelRotationSessionCreate(kCFAllocatorDefault, &_rotationSession) != noErr) {
                CVPixelBufferRelease(scaled);
                CVPixelBufferRelease(dst);
                return NULL;
            }
            CFStringRef rotValue = kVTRotation_0;
            switch (applyTurns & 3u) {
                case 1: rotValue = kVTRotation_CW90; break;
                case 2: rotValue = kVTRotation_180; break;
                case 3: rotValue = kVTRotation_CCW90; break;
                default: rotValue = kVTRotation_0; break;
            }
            VTSessionSetProperty(_rotationSession, kVTPixelRotationPropertyKey_Rotation, rotValue);
            _rotationSessionQuarterTurns = applyTurns;
        }

        st = VTPixelRotationSessionRotateImage(_rotationSession, scaled, dst);
        CVPixelBufferRelease(scaled);
        if (st != noErr) {
            CVPixelBufferRelease(dst);
            return NULL;
        }
        return dst;
    }

    // iOS 15 fallback: Metal-backed CIContext renders scaled + rotated 32BGRA
    // into a pooled IOSurface-backed CVPixelBuffer (accepted directly by H.264 VT).
    OSType bgraFormat = kCVPixelFormatType_32BGRA;
    if (!_outputPool || _outputPoolWidth != outWidth || _outputPoolHeight != outHeight || _outputPoolFormat != bgraFormat) {
        if (_outputPool) {
            CVPixelBufferPoolRelease(_outputPool);
            _outputPool = NULL;
        }
        _outputPool = zxCreatePixelBufferPool(outWidth, outHeight, bgraFormat);
        _outputPoolWidth = outWidth;
        _outputPoolHeight = outHeight;
        _outputPoolFormat = bgraFormat;
    }
    if (!_outputPool) {
        return NULL;
    }

    if (!_ciContext) {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        NSDictionary *ciOpts = @{
            kCIContextWorkingColorSpace: [NSNull null],
            kCIContextCacheIntermediates: @NO,
        };
        _ciContext = device ? [CIContext contextWithMTLDevice:device options:ciOpts]
                            : [CIContext contextWithOptions:ciOpts];
    }

    CVPixelBufferRef dst = zxAcquirePooledBuffer(_outputPool);
    if (!dst) {
        return NULL;
    }

    CIImage *image = [CIImage imageWithCVPixelBuffer:sourceBuffer];
    if (applyTurns != 0) {
        CGImagePropertyOrientation cgOrient = kCGImagePropertyOrientationUp;
        switch (applyTurns & 3u) {
            case 1: cgOrient = kCGImagePropertyOrientationRight; break;
            case 2: cgOrient = kCGImagePropertyOrientationDown; break;
            case 3: cgOrient = kCGImagePropertyOrientationLeft; break;
            default: cgOrient = kCGImagePropertyOrientationUp; break;
        }
        image = [image imageByApplyingCGOrientation:cgOrient];
    }
    CGRect extent = image.extent;
    if (extent.size.width <= 0 || extent.size.height <= 0) {
        CVPixelBufferRelease(dst);
        return NULL;
    }
    CGAffineTransform tx = CGAffineTransformMakeTranslation(-extent.origin.x, -extent.origin.y);
    tx = CGAffineTransformConcat(tx, CGAffineTransformMakeScale((CGFloat)outWidth / extent.size.width,
                                                                (CGFloat)outHeight / extent.size.height));
    image = [image imageByApplyingTransform:tx];
    [_ciContext render:image toCVPixelBuffer:dst];
    return dst;
}

static void zxVTOutputCallback(void *outputCallbackRefCon,
                               void *sourceFrameRefCon,
                               OSStatus status,
                               VTEncodeInfoFlags infoFlags,
                               CMSampleBufferRef sampleBuffer)
{
    ZXVideoEncoder *encoder = (__bridge ZXVideoEncoder *)outputCallbackRefCon;
    ZXVideoFrameContext *ctx = sourceFrameRefCon
        ? (ZXVideoFrameContext *)CFBridgingRelease(sourceFrameRefCon)
        : nil;
    if (!encoder) {
        return;
    }
    __sync_sub_and_fetch(&encoder->_inFlightFrames, 1);

    if (status != noErr || !sampleBuffer || !CMSampleBufferDataIsReady(sampleBuffer)) {
        return;
    }
    if (infoFlags & kVTEncodeInfo_FrameDropped) {
        return;
    }

    [encoder handleEncodedSampleBuffer:sampleBuffer context:ctx];
}

- (BOOL)configureAndPrepareSession:(VTCompressionSessionRef)session
                     useLowLatency:(BOOL)useLowLatency
{
    VTSessionSetProperty(session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);

    int expectedFps = _config.fps;
    CFNumberRef fpsNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &expectedFps);
    if (fpsNum) {
        VTSessionSetProperty(session, kVTCompressionPropertyKey_ExpectedFrameRate, fpsNum);
        CFRelease(fpsNum);
    }

    int bitrate = _config.bitrate;
    CFNumberRef brNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &bitrate);
    if (brNum) {
        VTSessionSetProperty(session, kVTCompressionPropertyKey_AverageBitRate, brNum);
        CFRelease(brNum);
    }

    if (!useLowLatency) {
        VTSessionSetProperty(session, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel);
    }

    // Request bounded GOP where supported (ignored in strict infinite-GOP
    // low-latency mode, honored by standard H.264 sessions).
    int gop = expectedFps * 2;
    CFNumberRef gopNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &gop);
    if (gopNum) {
        VTSessionSetProperty(session, kVTCompressionPropertyKey_MaxKeyFrameInterval, gopNum);
        CFRelease(gopNum);
    }
    double gopSec = 2.0;
    CFNumberRef gopSecNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &gopSec);
    if (gopSecNum) {
        VTSessionSetProperty(session, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, gopSecNum);
        CFRelease(gopSecNum);
    }

    return VTCompressionSessionPrepareToEncodeFrames(session) == noErr;
}

- (BOOL)ensureCompressionSessionLockedForWidth:(int)width height:(int)height
{
    if (_compressionSession && _encodedWidth == width && _encodedHeight == height) {
        return YES;
    }

    [self teardownCompressionSessionLocked];
    _encoderGeneration += 1;

    NSDictionary *lowLatencySpec = @{
        (__bridge NSString *)kVTVideoEncoderSpecification_EnableLowLatencyRateControl: @YES,
    };

    VTCompressionSessionRef session = NULL;
    OSStatus status = VTCompressionSessionCreate(kCFAllocatorDefault,
                                                 width,
                                                 height,
                                                 kCMVideoCodecType_H264,
                                                 (__bridge CFDictionaryRef)lowLatencySpec,
                                                 NULL,
                                                 NULL,
                                                 zxVTOutputCallback,
                                                 (__bridge void *)self,
                                                 &session);
    if (status == noErr && session != NULL) {
        if (![self configureAndPrepareSession:session useLowLatency:YES]) {
            VTCompressionSessionInvalidate(session);
            CFRelease(session);
            session = NULL;
        }
    }

    if (!session) {
        status = VTCompressionSessionCreate(kCFAllocatorDefault,
                                            width,
                                            height,
                                            kCMVideoCodecType_H264,
                                            NULL,
                                            NULL,
                                            NULL,
                                            zxVTOutputCallback,
                                            (__bridge void *)self,
                                            &session);
        if (status != noErr || !session) {
            return NO;
        }
        if (![self configureAndPrepareSession:session useLowLatency:NO]) {
            VTCompressionSessionInvalidate(session);
            CFRelease(session);
            return NO;
        }
    }

    _compressionSession = session;
    _encodedWidth = width;
    _encodedHeight = height;
    __sync_lock_test_and_set(&_forceKeyFrameRequested, 1);
    return YES;
}

- (void)handleEncodedSampleBuffer:(CMSampleBufferRef)sampleBuffer context:(ZXVideoFrameContext *)ctx
{
    @autoreleasepool {
        if (!ctx) return;

        BOOL isKeyframe = YES;
        CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
        if (attachments && CFArrayGetCount(attachments) > 0) {
            CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
            if (dict) {
                CFBooleanRef notSync = (CFBooleanRef)CFDictionaryGetValue(dict, kCMSampleAttachmentKey_NotSync);
                if (notSync && CFBooleanGetValue(notSync)) {
                    isKeyframe = NO;
                }
            }
        }

        CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sampleBuffer);
        if (!fmt) return;

        int nalLengthFieldSize = 4;
        size_t paramCount = 0;
        OSStatus fmtStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            fmt, 0, NULL, NULL, &paramCount, &nalLengthFieldSize);
        if (fmtStatus != noErr || (nalLengthFieldSize != 1 && nalLengthFieldSize != 2 && nalLengthFieldSize != 4)) {
            return;
        }

        CMBlockBufferRef blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer);
        if (!blockBuffer) return;

        size_t totalLength = CMBlockBufferGetDataLength(blockBuffer);
        if (totalLength == 0 || totalLength > kZXVideoMaxPayloadBytes) return;

        NSMutableData *avccCopy = nil;
        const uint8_t *srcBytes = NULL;
        size_t lengthAtOffset = 0;
        char *dataPointer = NULL;
        OSStatus bbStatus = CMBlockBufferGetDataPointer(blockBuffer, 0, &lengthAtOffset, NULL, &dataPointer);
        if (bbStatus == kCMBlockBufferNoErr && lengthAtOffset >= totalLength && dataPointer != NULL) {
            srcBytes = (const uint8_t *)dataPointer;
        } else {
            avccCopy = [NSMutableData dataWithLength:totalLength];
            if (!avccCopy || CMBlockBufferCopyDataBytes(blockBuffer, 0, totalLength, avccCopy.mutableBytes) != kCMBlockBufferNoErr) {
                return;
            }
            srcBytes = (const uint8_t *)avccCopy.bytes;
        }

        static const uint8_t kStartCode[4] = {0x00, 0x00, 0x00, 0x01};
        NSMutableData *annexB = [NSMutableData dataWithCapacity:totalLength + 128];
        uint8_t flags = 0;

        if (isKeyframe) {
            flags |= ZXVideoFrameFlagKeyframe;
            BOOL wroteParamSet = NO;
            for (size_t i = 0; i < paramCount; i++) {
                const uint8_t *psPtr = NULL;
                size_t psSize = 0;
                if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, &psPtr, &psSize, NULL, NULL) == noErr &&
                    psPtr != NULL && psSize > 0) {
                    [annexB appendBytes:kStartCode length:4];
                    [annexB appendBytes:psPtr length:psSize];
                    wroteParamSet = YES;
                }
            }
            if (wroteParamSet) {
                flags |= ZXVideoFrameFlagConfig;
            }
        }

        size_t offset = 0;
        while (offset + (size_t)nalLengthFieldSize <= totalLength) {
            uint32_t nalLen = 0;
            for (int b = 0; b < nalLengthFieldSize; b++) {
                nalLen = (nalLen << 8) | (uint32_t)srcBytes[offset + (size_t)b];
            }
            offset += (size_t)nalLengthFieldSize;
            if (nalLen == 0 || offset + (size_t)nalLen > totalLength) {
                return;
            }
            [annexB appendBytes:kStartCode length:4];
            [annexB appendBytes:srcBytes + offset length:(NSUInteger)nalLen];
            offset += (size_t)nalLen;
        }

        if (annexB.length == 0 || annexB.length > kZXVideoMaxPayloadBytes) {
            return;
        }

        // Dispatch delivery onto _encodeQueue to serialize sequence numbers,
        // commit orientation transitions only on successful output, and drop
        // frames from stale invalidated generations cleanly.
        dispatch_async(_encodeQueue, ^{
            if (_invalidated || !_frameHandler || ctx.encoderGeneration != _encoderGeneration) {
                return;
            }
            uint8_t finalFlags = flags;
            if (_hasEmittedFrame &&
                (_lastEmittedWidth != (int)ctx.width ||
                 _lastEmittedHeight != (int)ctx.height ||
                 _lastEmittedOrientation != ctx.orientation ||
                 _lastEmittedRotationCW != ctx.rotationCW)) {
                finalFlags |= ZXVideoFrameFlagOrientation | ZXVideoFrameFlagDiscontinuity;
            }
            _lastEmittedWidth = (int)ctx.width;
            _lastEmittedHeight = (int)ctx.height;
            _lastEmittedOrientation = ctx.orientation;
            _lastEmittedRotationCW = ctx.rotationCW;
            _hasEmittedFrame = YES;

            uint32_t seq = _sequence++;
            ZXEncodedVideoFrame *frame = [[ZXEncodedVideoFrame alloc] initWithPayload:[annexB copy]
                                                                                codec:ZXVideoCodecH264
                                                                                width:ctx.width
                                                                               height:ctx.height
                                                                          orientation:ctx.orientation
                                                                           rotationCW:ctx.rotationCW
                                                                                flags:finalFlags
                                                                                ptsUs:ctx.ptsUs
                                                                             sequence:seq];
            _frameHandler(frame);
        });
    }
}

- (void)encodeMJPEGLocked:(CVPixelBufferRef)preparedBuffer
                    width:(int)width
                   height:(int)height
              orientation:(uint8_t)orientation
               rotationCW:(uint8_t)rotationCW
                    ptsUs:(uint64_t)ptsUs
          geometryChanged:(BOOL)geometryChanged
{
    CGImageRef cgImage = NULL;
    if (VTCreateCGImageFromCVPixelBuffer(preparedBuffer, NULL, &cgImage) != noErr || !cgImage) {
        return;
    }

    NSMutableData *jpegData = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)jpegData,
                                                                  CFSTR("public.jpeg"),
                                                                  1,
                                                                  NULL);
    if (dest) {
        NSDictionary *opts = @{
            (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @((double)_config.quality / 100.0),
        };
        CGImageDestinationAddImage(dest, cgImage, (__bridge CFDictionaryRef)opts);
        BOOL ok = CGImageDestinationFinalize(dest);
        CFRelease(dest);
        if (ok && jpegData.length > 0 && jpegData.length <= kZXVideoMaxPayloadBytes && _frameHandler) {
            uint8_t flags = ZXVideoFrameFlagKeyframe;
            if (_hasEmittedFrame &&
                (_lastEmittedWidth != width ||
                 _lastEmittedHeight != height ||
                 _lastEmittedOrientation != orientation ||
                 _lastEmittedRotationCW != rotationCW)) {
                flags |= ZXVideoFrameFlagOrientation | ZXVideoFrameFlagDiscontinuity;
            }
            _lastEmittedWidth = width;
            _lastEmittedHeight = height;
            _lastEmittedOrientation = orientation;
            _lastEmittedRotationCW = rotationCW;
            _hasEmittedFrame = YES;

            uint32_t seq = _sequence++;
            ZXEncodedVideoFrame *frame = [[ZXEncodedVideoFrame alloc] initWithPayload:[jpegData copy]
                                                                                codec:ZXVideoCodecMJPEG
                                                                                width:(uint16_t)width
                                                                               height:(uint16_t)height
                                                                          orientation:orientation
                                                                           rotationCW:rotationCW
                                                                                flags:flags
                                                                                ptsUs:ptsUs
                                                                             sequence:seq];
            _frameHandler(frame);
        }
    }
    CGImageRelease(cgImage);
}

- (void)encodePixelBuffer:(CVPixelBufferRef)sourceBuffer
                 snapshot:(ZXDisplaySnapshot)snapshot
                    ptsUs:(uint64_t)ptsUs
             releaseInput:(dispatch_block_t)releaseInput
{
    if (!sourceBuffer) {
        if (releaseInput) releaseInput();
        return;
    }

    CVPixelBufferRetain(sourceBuffer);
    dispatch_async(_encodeQueue, ^{
        @autoreleasepool {
            if (_invalidated || !_frameHandler) {
                CVPixelBufferRelease(sourceBuffer);
                if (releaseInput) releaseInput();
                return;
            }

            if (_config.codec == ZXVideoCodecH264 &&
                __sync_fetch_and_add(&_inFlightFrames, 0) >= kZXMaxInFlightEncodedFrames) {
                CVPixelBufferRelease(sourceBuffer);
                if (releaseInput) releaseInput();
                return;
            }

            int outW = 0;
            int outH = 0;
            uint8_t headerRotationCW = 0;
            [self computeOutputGeometryForSnapshot:snapshot
                                          outWidth:&outW
                                         outHeight:&outH
                                     outRotationCW:&headerRotationCW];
            if (outW <= 0 || outH <= 0) {
                CVPixelBufferRelease(sourceBuffer);
                if (releaseInput) releaseInput();
                return;
            }

            unsigned rawTurns = ZXRenderQuarterTurns(snapshot.orientation, snapshot.landscapeRenderSurface ? 1 : 0);
            unsigned applyTurns = (_config.rotateMode == ZXVideoRotateAuto) ? rawTurns : 0u;

            CVPixelBufferRef prepared = [self preparePixelBufferLocked:sourceBuffer
                                                            applyTurns:applyTurns
                                                              outWidth:outW
                                                             outHeight:outH];
            // Release full-resolution BGRA capture slot immediately after scaling/conversion.
            CVPixelBufferRelease(sourceBuffer);
            if (releaseInput) releaseInput();

            if (!prepared) {
                return;
            }

            BOOL geometryChanged = (_hasEmittedFrame &&
                                    (_lastEmittedWidth != outW ||
                                     _lastEmittedHeight != outH ||
                                     _lastEmittedOrientation != (uint8_t)snapshot.orientation ||
                                     _lastEmittedRotationCW != headerRotationCW));

            if (_config.codec == ZXVideoCodecMJPEG) {
                _encodedWidth = outW;
                _encodedHeight = outH;
                [self encodeMJPEGLocked:prepared
                                  width:outW
                                 height:outH
                            orientation:(uint8_t)snapshot.orientation
                             rotationCW:headerRotationCW
                                  ptsUs:ptsUs
                        geometryChanged:geometryChanged];
                CVPixelBufferRelease(prepared);
                return;
            }

            if (![self ensureCompressionSessionLockedForWidth:outW height:outH]) {
                CVPixelBufferRelease(prepared);
                return;
            }

            BOOL forceKeyFrame = (__sync_lock_test_and_set(&_forceKeyFrameRequested, 0) != 0) || geometryChanged;
            NSDictionary *frameProps = forceKeyFrame
                ? @{ (__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame: @YES }
                : nil;

            ZXVideoFrameContext *ctx = [[ZXVideoFrameContext alloc] init];
            ctx.width = (uint16_t)outW;
            ctx.height = (uint16_t)outH;
            ctx.orientation = (uint8_t)snapshot.orientation;
            ctx.rotationCW = headerRotationCW;
            ctx.ptsUs = ptsUs;
            ctx.encoderGeneration = _encoderGeneration;
            ctx.geometryChanged = geometryChanged;

            CMTime pts = CMTimeMake((int64_t)ptsUs, 1000000);
            CMTime duration = CMTimeMake(1, _config.fps > 0 ? _config.fps : 30);

            __sync_add_and_fetch(&_inFlightFrames, 1);
            void *refCon = (void *)CFBridgingRetain(ctx);
            VTEncodeInfoFlags infoFlags = 0;
            OSStatus st = VTCompressionSessionEncodeFrame(_compressionSession,
                                                          prepared,
                                                          pts,
                                                          duration,
                                                          (__bridge CFDictionaryRef)frameProps,
                                                          refCon,
                                                          &infoFlags);
            CVPixelBufferRelease(prepared);
            if (st != noErr) {
                __sync_sub_and_fetch(&_inFlightFrames, 1);
                CFBridgingRelease(refCon);
                // Preserve keyframe request and recreate the session on next tick.
                __sync_lock_test_and_set(&_forceKeyFrameRequested, 1);
                [self teardownCompressionSessionLocked];
            }
        }
    });
}

- (void)dealloc
{
    [self teardownCompressionSessionLocked];
    [self teardownTransformResourcesLocked];
}

@end
