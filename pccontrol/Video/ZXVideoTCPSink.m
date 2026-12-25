#import "ZXVideoTCPSink.h"
#import <os/lock.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <time.h>

static const double kZXVideoSinkNoProgressTimeoutSec = 3.0;

static double zxSinkNowSec(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

@interface ZXVideoPacket : NSObject
@property (nonatomic, strong) NSData *headerData;
@property (nonatomic, strong) NSData *payloadData;
@property (nonatomic, assign) NSUInteger headerOffset;
@property (nonatomic, assign) NSUInteger payloadOffset;
@property (nonatomic, assign) BOOL isVideoFrame;
@property (nonatomic, assign) BOOL isKeyframe;
@property (nonatomic, assign) double lastProgressSec;
@end

@implementation ZXVideoPacket
@end

@implementation ZXVideoTCPSink {
    int _fd;
    dispatch_queue_t _ioQueue;
    dispatch_source_t _writeSource;
    dispatch_source_t _watchdogTimer;
    BOOL _writeSourceResumed;

    os_unfair_lock _mailboxLock;
    ZXEncodedVideoFrame *_pendingFrame;
    BOOL _drainScheduled;
    BOOL _closed;
    BOOL _needsIDR;
    BOOL _hasSentVideoFrame;
    BOOL _markNextDiscontinuity;
    uint16_t _lastSentWidth;
    uint16_t _lastSentHeight;
    uint8_t _lastSentOrientation;
    uint8_t _lastSentRotationCW;

    ZXVideoPacket *_inFlight;
    NSData *_initialAcceptanceHeader;

    dispatch_block_t _requestIDRBlock;
    dispatch_block_t _onCloseBlock;
    dispatch_block_t _fdReleasedBlock;
    BOOL _started;
}

- (instancetype)initWithFD:(int)fd
                     codec:(ZXVideoCodec)codec
          acceptanceHeader:(NSData *)acceptanceHeader
            requestIDRBlock:(dispatch_block_t)requestIDRBlock
              onCloseBlock:(dispatch_block_t)onCloseBlock
           fdReleasedBlock:(dispatch_block_t)fdReleasedBlock
{
    self = [super init];
    if (!self || fd < 0 || !acceptanceHeader) {
        return nil;
    }
    _fd = fd;
    _codec = codec;
    _initialAcceptanceHeader = [acceptanceHeader copy];
    _requestIDRBlock = [requestIDRBlock copy];
    _onCloseBlock = [onCloseBlock copy];
    _fdReleasedBlock = [fdReleasedBlock copy];
    _mailboxLock = OS_UNFAIR_LOCK_INIT;
    _needsIDR = (codec == ZXVideoCodecH264);
    _ioQueue = dispatch_queue_create("com.zjx.zxtouch.video.tcp-sink", DISPATCH_QUEUE_SERIAL);
    return self;
}

- (void)fireFDReleasedOnce
{
    dispatch_block_t releaseBlock = nil;
    os_unfair_lock_lock(&_mailboxLock);
    releaseBlock = _fdReleasedBlock;
    _fdReleasedBlock = nil;
    os_unfair_lock_unlock(&_mailboxLock);
    if (releaseBlock) {
        releaseBlock();
    }
}

- (void)start
{
    int noDelay = 1;
    setsockopt(_fd, IPPROTO_TCP, TCP_NODELAY, &noDelay, sizeof(noDelay));
    int noSigPipe = 1;
    setsockopt(_fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));
    int flags = fcntl(_fd, F_GETFL, 0);
    if (flags >= 0) {
        fcntl(_fd, F_SETFL, flags | O_NONBLOCK);
    }

    dispatch_async(_ioQueue, ^{
        _started = YES;
        if ([self isClosed]) {
            [self fireFDReleasedOnce];
            return;
        }

        // Queue acceptance line as the first packet through the nonblocking writer.
        ZXVideoPacket *acceptPacket = [[ZXVideoPacket alloc] init];
        acceptPacket.headerData = _initialAcceptanceHeader;
        acceptPacket.payloadData = nil;
        acceptPacket.isVideoFrame = NO;
        acceptPacket.lastProgressSec = zxSinkNowSec();
        _inFlight = acceptPacket;
        _initialAcceptanceHeader = nil;

        __weak typeof(self) weakSelf = self;
        dispatch_source_t ws = dispatch_source_create(DISPATCH_SOURCE_TYPE_WRITE, (uintptr_t)_fd, 0, _ioQueue);
        if (!ws) {
            [self close];
            return;
        }
        dispatch_source_set_event_handler(ws, ^{
            [weakSelf drainOnIOQueue];
        });
        dispatch_source_set_cancel_handler(ws, ^{
            [self fireFDReleasedOnce];
        });
        _writeSource = ws;
        _writeSourceResumed = NO;

        dispatch_source_t wd = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _ioQueue);
        if (wd) {
            dispatch_source_set_timer(wd,
                                      dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC),
                                      (uint64_t)NSEC_PER_SEC,
                                      (uint64_t)(200 * NSEC_PER_MSEC));
            dispatch_source_set_event_handler(wd, ^{
                [weakSelf checkWatchdogOnIOQueue];
            });
            _watchdogTimer = wd;
            dispatch_resume(wd);
        }

        [self drainOnIOQueue];
    });
}

- (BOOL)isClosed
{
    os_unfair_lock_lock(&_mailboxLock);
    BOOL closed = _closed;
    os_unfair_lock_unlock(&_mailboxLock);
    return closed;
}

- (void)enqueueFrame:(ZXEncodedVideoFrame *)frame
{
    if (!frame) return;

    BOOL isKey = (frame.flags & ZXVideoFrameFlagKeyframe) != 0;
    BOOL needScheduleDrain = NO;
    dispatch_block_t requestIDR = nil;

    os_unfair_lock_lock(&_mailboxLock);
    if (_closed) {
        os_unfair_lock_unlock(&_mailboxLock);
        return;
    }

    if (_codec == ZXVideoCodecMJPEG) {
        if (_pendingFrame != nil && _hasSentVideoFrame) {
            _markNextDiscontinuity = YES;
        }
        _pendingFrame = frame;
    } else {
        // H.264 reference-chain preservation: never drop a P-frame and keep
        // forwarding subsequent P-frames that depend on it.
        if (_needsIDR) {
            if (isKey) {
                _needsIDR = NO;
                if (_hasSentVideoFrame) {
                    _markNextDiscontinuity = YES;
                }
                _pendingFrame = frame;
            } else {
                // Keep retrying coalesced IDR recovery while awaiting a keyframe.
                requestIDR = _requestIDRBlock;
                os_unfair_lock_unlock(&_mailboxLock);
                if (requestIDR) {
                    requestIDR();
                }
                return;
            }
        } else if (isKey) {
            if (_pendingFrame != nil && _hasSentVideoFrame) {
                _markNextDiscontinuity = YES;
            }
            _pendingFrame = frame;
        } else if (_pendingFrame == nil) {
            _pendingFrame = frame;
        } else if ((_pendingFrame.flags & ZXVideoFrameFlagKeyframe) != 0) {
            // Preserve the queued IDR instead of discarding it, drop this delta,
            // and request a fresh IDR so subsequent frames recover cleanly.
            _needsIDR = YES;
            requestIDR = _requestIDRBlock;
            os_unfair_lock_unlock(&_mailboxLock);
            if (requestIDR) {
                requestIDR();
            }
            return;
        } else {
            // Viewer is behind; discard stale unsent delta and recover at next IDR.
            _pendingFrame = nil;
            _needsIDR = YES;
            requestIDR = _requestIDRBlock;
            os_unfair_lock_unlock(&_mailboxLock);
            if (requestIDR) {
                requestIDR();
            }
            return;
        }
    }

    if (!_drainScheduled) {
        _drainScheduled = YES;
        needScheduleDrain = YES;
    }
    os_unfair_lock_unlock(&_mailboxLock);

    if (needScheduleDrain) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(_ioQueue, ^{
            [weakSelf drainOnIOQueue];
        });
    }
}

- (void)setWriteSourceActive:(BOOL)active
{
    if (!_writeSource) return;
    if (active && !_writeSourceResumed) {
        dispatch_resume(_writeSource);
        _writeSourceResumed = YES;
    } else if (!active && _writeSourceResumed) {
        dispatch_suspend(_writeSource);
        _writeSourceResumed = NO;
    }
}

- (ZXVideoPacket *)buildNextPacketFromMailbox
{
    os_unfair_lock_lock(&_mailboxLock);
    ZXEncodedVideoFrame *frame = _pendingFrame;
    _pendingFrame = nil;
    _drainScheduled = NO;
    BOOL closed = _closed;
    BOOL addDiscontinuity = _markNextDiscontinuity;
    if (frame && addDiscontinuity) {
        _markNextDiscontinuity = NO;
    }
    if (frame) {
        _hasSentVideoFrame = YES;
    }
    os_unfair_lock_unlock(&_mailboxLock);

    if (closed || !frame) {
        return nil;
    }

    uint8_t flags = frame.flags;
    if (addDiscontinuity) {
        flags |= ZXVideoFrameFlagDiscontinuity;
    }
    if (_lastSentWidth != 0 &&
        (_lastSentWidth != frame.width ||
         _lastSentHeight != frame.height ||
         _lastSentOrientation != frame.orientation ||
         _lastSentRotationCW != frame.rotationCW)) {
        flags |= ZXVideoFrameFlagOrientation;
    }
    _lastSentWidth = frame.width;
    _lastSentHeight = frame.height;
    _lastSentOrientation = frame.orientation;
    _lastSentRotationCW = frame.rotationCW;

    uint8_t headerBytes[32];
    zxVideoSerializeFrameHeader(headerBytes,
                                flags,
                                frame.width,
                                frame.height,
                                frame.orientation,
                                frame.codec,
                                frame.rotationCW,
                                frame.ptsUs,
                                (uint32_t)frame.payload.length,
                                frame.sequence);

    ZXVideoPacket *pkt = [[ZXVideoPacket alloc] init];
    pkt.headerData = [NSData dataWithBytes:headerBytes length:sizeof(headerBytes)];
    pkt.payloadData = frame.payload;
    pkt.isVideoFrame = YES;
    pkt.isKeyframe = (flags & ZXVideoFrameFlagKeyframe) != 0;
    pkt.lastProgressSec = zxSinkNowSec();
    return pkt;
}

- (void)drainOnIOQueue
{
    if ([self isClosed]) {
        return;
    }

    for (;;) {
        if (!_inFlight) {
            _inFlight = [self buildNextPacketFromMailbox];
            if (!_inFlight) {
                [self setWriteSourceActive:NO];
                return;
            }
        }

        struct iovec iov[2];
        int iovCount = 0;

        NSUInteger hdrRem = _inFlight.headerData.length - _inFlight.headerOffset;
        if (hdrRem > 0) {
            iov[iovCount].iov_base = (void *)((const uint8_t *)_inFlight.headerData.bytes + _inFlight.headerOffset);
            iov[iovCount].iov_len = hdrRem;
            iovCount++;
        }
        NSUInteger payRem = _inFlight.payloadData ? (_inFlight.payloadData.length - _inFlight.payloadOffset) : 0;
        if (payRem > 0) {
            iov[iovCount].iov_base = (void *)((const uint8_t *)_inFlight.payloadData.bytes + _inFlight.payloadOffset);
            iov[iovCount].iov_len = payRem;
            iovCount++;
        }

        if (iovCount == 0) {
            _inFlight = nil;
            continue;
        }

        struct msghdr msg;
        memset(&msg, 0, sizeof(msg));
        msg.msg_iov = iov;
        msg.msg_iovlen = iovCount;

        ssize_t written = sendmsg(_fd, &msg, MSG_DONTWAIT);
        if (written > 0) {
            _inFlight.lastProgressSec = zxSinkNowSec();
            NSUInteger rem = (NSUInteger)written;
            if (hdrRem > 0) {
                NSUInteger advanceHdr = rem < hdrRem ? rem : hdrRem;
                _inFlight.headerOffset += advanceHdr;
                rem -= advanceHdr;
            }
            if (rem > 0 && payRem > 0) {
                NSUInteger advancePay = rem < payRem ? rem : payRem;
                _inFlight.payloadOffset += advancePay;
            }
            if (_inFlight.headerOffset >= _inFlight.headerData.length &&
                (!_inFlight.payloadData || _inFlight.payloadOffset >= _inFlight.payloadData.length)) {
                _inFlight = nil;
            }
            continue;
        }

        if (written < 0 && errno == EINTR) {
            continue;
        }

        if (written == 0 || (written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))) {
            [self setWriteSourceActive:YES];
            return;
        }

        // Fatal write error (EPIPE, ECONNRESET, etc.)
        [self close];
        return;
    }
}

- (void)checkWatchdogOnIOQueue
{
    if ([self isClosed] || !_inFlight) {
        return;
    }
    if ((zxSinkNowSec() - _inFlight.lastProgressSec) >= kZXVideoSinkNoProgressTimeoutSec) {
        [self close];
    }
}

- (void)close
{
    dispatch_block_t onClose = nil;
    os_unfair_lock_lock(&_mailboxLock);
    if (_closed) {
        os_unfair_lock_unlock(&_mailboxLock);
        return;
    }
    _closed = YES;
    _pendingFrame = nil;
    onClose = _onCloseBlock;
    _onCloseBlock = nil;
    _requestIDRBlock = nil;
    os_unfair_lock_unlock(&_mailboxLock);

    dispatch_async(_ioQueue, ^{
        if (_watchdogTimer) {
            dispatch_source_cancel(_watchdogTimer);
            _watchdogTimer = nil;
        }
        if (_writeSource) {
            if (!_writeSourceResumed) {
                dispatch_resume(_writeSource);
                _writeSourceResumed = YES;
            }
            dispatch_source_cancel(_writeSource);
            _writeSource = nil;
        } else {
            [self fireFDReleasedOnce];
        }
        _inFlight = nil;
        _initialAcceptanceHeader = nil;
    });

    if (onClose) {
        onClose();
    }
}

@end
