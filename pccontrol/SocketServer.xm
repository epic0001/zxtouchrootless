#include "SocketServer.h"
#include "Task.h"
#include "Runner.h"
#include "Video/ZXVideoStreamer.h"
#include <errno.h>
#include <poll.h>
#include <time.h>
#import <os/lock.h>

typedef NS_ENUM(NSUInteger, ZXSocketMode) {
    ZXSocketModeUndecided = 0,
    ZXSocketModeControl = 1,
    ZXSocketModeStreaming = 2,
};

static const NSUInteger kZXSocketMaxPendingBytes = 1024 * 1024;
static const double kZXSocketWriteNoProgressTimeoutSeconds = 5.0;

static double zxMonotonicSeconds(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

@interface ZXSocketConnection : NSObject {
    os_unfair_lock _stateLock;
    BOOL _closed;
    BOOL _readClosed;
    BOOL _writeStreamClosed;
    BOOL _deferWriteStreamClose;
    dispatch_block_t _onCloseBlock;
}
@property (nonatomic, readonly) CFSocketNativeHandle fd;
@property (nonatomic, readonly) CFReadStreamRef readStream;
@property (nonatomic, readonly) CFWriteStreamRef writeStream;
@property (nonatomic, readonly) dispatch_queue_t commandQueue;
@property (nonatomic, readonly) dispatch_group_t asyncWorkGroup;
@property (nonatomic, readonly) NSMutableData *inputBuffer;
@property (nonatomic, readonly) NSLock *writeLock;
@property (nonatomic, readonly) BOOL loopback;
@property (nonatomic, assign) ZXSocketMode mode;

- (instancetype)initWithFD:(CFSocketNativeHandle)fd
                readStream:(CFReadStreamRef)readStream
               writeStream:(CFWriteStreamRef)writeStream
                  loopback:(BOOL)loopback;
- (BOOL)isClosed;
- (BOOL)markReadClosed;
- (BOOL)markClosed;
- (BOOL)setDeferWriteStreamClose:(BOOL)deferClose;
- (BOOL)shouldDeferWriteStreamClose;
- (void)attachOnCloseBlock:(dispatch_block_t)onCloseBlock;
- (dispatch_block_t)takeOnCloseBlock;
- (void)closeWriteStreamSafely;
@end

@implementation ZXSocketConnection

- (instancetype)initWithFD:(CFSocketNativeHandle)fd
                readStream:(CFReadStreamRef)readStream
               writeStream:(CFWriteStreamRef)writeStream
                  loopback:(BOOL)loopback
{
    self = [super init];
    if (self) {
        _stateLock = OS_UNFAIR_LOCK_INIT;
        _closed = NO;
        _readClosed = NO;
        _writeStreamClosed = NO;
        _deferWriteStreamClose = NO;
        _fd = fd;
        _readStream = readStream;
        _writeStream = writeStream;
        _loopback = loopback;
        _mode = ZXSocketModeUndecided;
        _inputBuffer = [NSMutableData data];
        _writeLock = [[NSLock alloc] init];
        _commandQueue = dispatch_queue_create("com.zjx.springboard.socket-client", DISPATCH_QUEUE_SERIAL);
        _asyncWorkGroup = dispatch_group_create();
    }
    return self;
}

- (BOOL)isClosed
{
    os_unfair_lock_lock(&_stateLock);
    BOOL closed = _closed;
    os_unfair_lock_unlock(&_stateLock);
    return closed;
}

- (BOOL)markReadClosed
{
    os_unfair_lock_lock(&_stateLock);
    BOOL transitioned = !_readClosed;
    _readClosed = YES;
    os_unfair_lock_unlock(&_stateLock);
    return transitioned;
}

- (BOOL)markClosed
{
    os_unfair_lock_lock(&_stateLock);
    BOOL transitioned = !_closed;
    _closed = YES;
    os_unfair_lock_unlock(&_stateLock);
    return transitioned;
}

- (BOOL)setDeferWriteStreamClose:(BOOL)deferClose
{
    os_unfair_lock_lock(&_stateLock);
    BOOL wasClosed = _closed;
    if (!wasClosed || !deferClose) {
        _deferWriteStreamClose = deferClose;
    }
    os_unfair_lock_unlock(&_stateLock);
    return !wasClosed;
}

- (BOOL)shouldDeferWriteStreamClose
{
    os_unfair_lock_lock(&_stateLock);
    BOOL deferClose = _deferWriteStreamClose;
    os_unfair_lock_unlock(&_stateLock);
    return deferClose;
}

- (void)attachOnCloseBlock:(dispatch_block_t)onCloseBlock
{
    dispatch_block_t invokeImmediately = nil;
    os_unfair_lock_lock(&_stateLock);
    if (_closed) {
        invokeImmediately = [onCloseBlock copy];
    } else {
        _onCloseBlock = [onCloseBlock copy];
    }
    os_unfair_lock_unlock(&_stateLock);
    if (invokeImmediately) {
        invokeImmediately();
    }
}

- (dispatch_block_t)takeOnCloseBlock
{
    os_unfair_lock_lock(&_stateLock);
    dispatch_block_t block = _onCloseBlock;
    _onCloseBlock = nil;
    os_unfair_lock_unlock(&_stateLock);
    return block;
}

- (void)closeWriteStreamSafely
{
    [_writeLock lock];
    if (!_writeStreamClosed && _writeStream) {
        CFWriteStreamClose(_writeStream);
        _writeStreamClosed = YES;
    }
    [_writeLock unlock];
}

- (void)dealloc
{
    if (!_writeStreamClosed && _writeStream) {
        CFWriteStreamClose(_writeStream);
        _writeStreamClosed = YES;
    }
    if (_writeStream) {
        CFRelease(_writeStream);
        _writeStream = NULL;
    }
    if (!_readClosed && _readStream) {
        CFReadStreamClose(_readStream);
        _readClosed = YES;
    }
    if (_readStream) {
        CFRelease(_readStream);
        _readStream = NULL;
    }
}

@end

// Owned exclusively by the socket server run loop thread.
static NSMutableDictionary<NSNumber *, ZXSocketConnection *> *socketConnectionsByReadStream = nil;
static CFRunLoopRef gSocketRunLoop = NULL;

// Shared between the socket run loop and worker threads (notifyClientData,
// zxSocketClientIsLoopback, zxSocketClientIsOpen, zxSocketCloseClient).
static os_unfair_lock gSocketRegistryLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSNumber *, ZXSocketConnection *> *socketConnectionsByWriteStream = nil;

static void readStreamCallback(CFReadStreamRef stream, CFStreamEventType eventype, void *clientCallBackInfo);
static void TCPServerAcceptCallBack(CFSocketRef socket, CFSocketCallBackType type, CFDataRef address, const void *data, void *info);

static ZXSocketConnection *zxLookupConnectionByWriteStream(CFWriteStreamRef client)
{
    if (client == NULL) {
        return nil;
    }
    NSNumber *key = @((uintptr_t)client);
    os_unfair_lock_lock(&gSocketRegistryLock);
    ZXSocketConnection *connection = socketConnectionsByWriteStream[key];
    os_unfair_lock_unlock(&gSocketRegistryLock);
    return connection;
}

static void zxStopReadingOnRunLoop(ZXSocketConnection *connection)
{
    if (!connection || ![connection markReadClosed]) {
        return;
    }

    NSNumber *readKey = @((uintptr_t)connection.readStream);
    [socketConnectionsByReadStream removeObjectForKey:readKey];

    if (connection.readStream) {
        CFReadStreamSetClient(connection.readStream, kCFStreamEventNone, NULL, NULL);
        if (gSocketRunLoop) {
            CFReadStreamUnscheduleFromRunLoop(connection.readStream, gSocketRunLoop, kCFRunLoopCommonModes);
        }
        CFReadStreamClose(connection.readStream);
    }
}

static void zxCompleteClosingConnection(ZXSocketConnection *connection)
{
    NSNumber *writeKey = @((uintptr_t)connection.writeStream);
    os_unfair_lock_lock(&gSocketRegistryLock);
    [socketConnectionsByWriteStream removeObjectForKey:writeKey];
    CFRunLoopRef runLoop = gSocketRunLoop;
    os_unfair_lock_unlock(&gSocketRegistryLock);

    // Unblock any peer or stalled writer immediately while the underlying
    // streams still own the native socket descriptor.
    if (connection.fd >= 0) {
        shutdown(connection.fd, SHUT_RDWR);
    }

    zxRunnerStreamClosed(connection.writeStream);

    dispatch_block_t onCloseBlock = [connection takeOnCloseBlock];
    if (onCloseBlock) {
        onCloseBlock();
    }

    if (runLoop) {
        if (CFRunLoopGetCurrent() == runLoop) {
            zxStopReadingOnRunLoop(connection);
        } else {
            CFRunLoopPerformBlock(runLoop, kCFRunLoopCommonModes, ^{
                zxStopReadingOnRunLoop(connection);
            });
            CFRunLoopWakeUp(runLoop);
        }
    }

    // Reclaim the write stream and underlying socket descriptor promptly once
    // any active writer exits writeLock, unless an upgraded video sink owns a
    // dispatch write source on fd and will invoke closeWriteStreamSafely from
    // its cancel handler.
    if (![connection shouldDeferWriteStreamClose]) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [connection closeWriteStreamSafely];
        });
    }
}

static void zxBeginClosingConnection(ZXSocketConnection *connection)
{
    if (!connection || ![connection markClosed]) {
        return;
    }
    zxCompleteClosingConnection(connection);
}

static void zxFinishReadingAndDrainOnRunLoop(ZXSocketConnection *connection)
{
    if (!connection || [connection isClosed]) {
        return;
    }

    zxStopReadingOnRunLoop(connection);

    // Preserve half-close (shutdown(SHUT_WR)) semantics: let already-accepted
    // commands on this client's serial queue and any registered async replies
    // (such as startRecording) finish before tearing down the write side.
    void (^drainClose)(void) = ^{
        dispatch_group_notify(connection.asyncWorkGroup,
                              dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0),
                              ^{
            zxBeginClosingConnection(connection);
        });
    };

    if (connection.commandQueue != nil) {
        dispatch_async(connection.commandQueue, drainClose);
    } else {
        drainClose();
    }
}

// Reference: https://www.jianshu.com/p/9353105a9129

void socketServer(void)
{
    @autoreleasepool {
        CFSocketRef _socket = CFSocketCreate(kCFAllocatorDefault, PF_INET, SOCK_STREAM, IPPROTO_TCP, kCFSocketAcceptCallBack, TCPServerAcceptCallBack, NULL);

        if (_socket == NULL) {
            NSLog(@"### com.zjx.springboard: failed to create socket.");
            return;
        }

        UInt32 reused = 1;

        setsockopt(CFSocketGetNative(_socket), SOL_SOCKET, SO_REUSEADDR, (const void *)&reused, sizeof(reused));

        struct sockaddr_in Socketaddr;
        memset(&Socketaddr, 0, sizeof(Socketaddr));
        Socketaddr.sin_len = sizeof(Socketaddr);
        Socketaddr.sin_family = AF_INET;

        Socketaddr.sin_addr.s_addr = inet_addr(ADDR);

        Socketaddr.sin_port = htons(PORT);

        CFDataRef address = CFDataCreate(kCFAllocatorDefault, (UInt8 *)&Socketaddr, sizeof(Socketaddr));

        if (!address || CFSocketSetAddress(_socket, address) != kCFSocketSuccess) {
            NSLog(@"### com.zjx.springboard: failed to bind socket on port %d", PORT);
            [@"socket-bind-failed" writeToFile:@"/var/mobile/d_sockfail.txt" atomically:YES encoding:NSUTF8StringEncoding error:nil];
            if (address) CFRelease(address);
            CFRelease(_socket);
            return;
        }
        CFRelease(address);
        [@"socket-bound-ok" writeToFile:@"/var/mobile/d_sockbound.txt" atomically:YES encoding:NSUTF8StringEncoding error:nil];

        socketConnectionsByReadStream = [[NSMutableDictionary alloc] init];
        os_unfair_lock_lock(&gSocketRegistryLock);
        socketConnectionsByWriteStream = [[NSMutableDictionary alloc] init];
        gSocketRunLoop = (CFRunLoopRef)CFRetain(CFRunLoopGetCurrent());
        os_unfair_lock_unlock(&gSocketRegistryLock);

        NSLog(@"### com.zjx.springboard: connection waiting");
        CFRunLoopRef cfrunLoop = CFRunLoopGetCurrent();
        CFRunLoopSourceRef source = CFSocketCreateRunLoopSource(kCFAllocatorDefault, _socket, 0);

        CFRunLoopAddSource(cfrunLoop, source, kCFRunLoopCommonModes);

        CFRelease(source);
        CFRunLoopRun();
    }
}

static void readStreamCallback(CFReadStreamRef stream, CFStreamEventType eventype, void *clientCallBackInfo)
{
    // This callback and TCPServerAcceptCallBack both run on the socket server's
    // run loop thread, so every access to socketConnectionsByReadStream happens
    // on one thread. Only the parsed command is handed off.
    NSNumber *clientKey = @((uintptr_t)stream);
    ZXSocketConnection *connection = socketConnectionsByReadStream[clientKey];
    if (!connection || [connection isClosed]) {
        return;
    }

    if (eventype == kCFStreamEventErrorOccurred) {
        zxBeginClosingConnection(connection);
        return;
    }

    if (eventype == kCFStreamEventEndEncountered) {
        if (connection.mode == ZXSocketModeStreaming) {
            zxBeginClosingConnection(connection);
        } else {
            zxFinishReadingAndDrainOnRunLoop(connection);
        }
        return;
    }

    UInt8 readDataBuff[2048];
    CFIndex hasRead = CFReadStreamRead(stream, readDataBuff, sizeof(readDataBuff));
    if (hasRead == 0) {
        if (connection.mode == ZXSocketModeStreaming) {
            zxBeginClosingConnection(connection);
        } else {
            zxFinishReadingAndDrainOnRunLoop(connection);
        }
        return;
    }
    if (hasRead < 0) {
        zxBeginClosingConnection(connection);
        return;
    }

    // Dedicated video streaming connections are strictly server-to-client once
    // upgraded; any trailing client bytes close the stream immediately.
    if (connection.mode == ZXSocketModeStreaming) {
        zxBeginClosingConnection(connection);
        return;
    }

    NSMutableData *pendingData = connection.inputBuffer;
    if ([pendingData length] + (NSUInteger)hasRead > kZXSocketMaxPendingBytes) {
        NSLog(@"### com.zjx.springboard: closing client whose buffered command exceeded %lu bytes",
              (unsigned long)kZXSocketMaxPendingBytes);
        zxBeginClosingConnection(connection);
        return;
    }
    [pendingData appendBytes:readDataBuff length:(NSUInteger)hasRead];

    // Each client gets its own serial queue. Commands from one client stay in
    // order, but a slow task (a screenshot encode, OCR, or a sleep task) no
    // longer blocks every other connection the way a single shared serial queue
    // would.
    dispatch_queue_t clientQueue = connection.commandQueue;

    while ([pendingData length] >= 2) {
        const UInt8 *bytes = (const UInt8 *)[pendingData bytes];
        NSUInteger commandLength = NSNotFound;
        for (NSUInteger index = 0; index + 1 < [pendingData length]; index++) {
            if (bytes[index] == '\r' && bytes[index + 1] == '\n') {
                commandLength = index;
                break;
            }
        }

        if (commandLength == NSNotFound) {
            break;
        }

        NSData *commandData = [pendingData subdataWithRange:NSMakeRange(0, commandLength)];
        [pendingData replaceBytesInRange:NSMakeRange(0, commandLength + 2)
                               withBytes:NULL
                                  length:0];

        if ([commandData length] < 2) {
            continue;
        }

        const UInt8 *cmdBytes = (const UInt8 *)[commandData bytes];
        BOOL isVideoStreamRequest = (cmdBytes[0] == '3' && cmdBytes[1] == '1');

        if (isVideoStreamRequest) {
            if (connection.mode != ZXSocketModeUndecided) {
                void (^rejectBlock)(void) = ^{
                    @autoreleasepool {
                        if (![connection isClosed]) {
                            notifyClient((UInt8 *)"-1;;Video streaming requires a dedicated connection\r\n",
                                         connection.writeStream);
                        }
                    }
                };
                if (clientQueue != nil) {
                    dispatch_async(clientQueue, rejectBlock);
                } else {
                    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), rejectBlock);
                }
                continue;
            }

            if ([pendingData length] > 0) {
                connection.mode = ZXSocketModeStreaming;
                dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                    @autoreleasepool {
                        notifyClient((UInt8 *)"-1;;Unexpected data after video stream request\r\n",
                                     connection.writeStream);
                        zxBeginClosingConnection(connection);
                    }
                });
                return;
            }

            connection.mode = ZXSocketModeStreaming;
            NSData *rawArgsData = [NSData dataWithBytes:cmdBytes + 2
                                                 length:[commandData length] - 2];

            if (![connection setDeferWriteStreamClose:YES]) {
                return;
            }

            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                @autoreleasepool {
                    if ([connection isClosed]) {
                        [connection setDeferWriteStreamClose:NO];
                        [connection closeWriteStreamSafely];
                        return;
                    }

                    NSString *errorMessage = nil;
                    dispatch_block_t cancelVideo = zxVideoSubscribeTCPClient(
                        connection.fd,
                        (const char *)[rawArgsData bytes],
                        (size_t)[rawArgsData length],
                        ^{
                            zxBeginClosingConnection(connection);
                        },
                        ^{
                            [connection closeWriteStreamSafely];
                        },
                        &errorMessage);

                    if (!cancelVideo) {
                        NSString *reply = [NSString stringWithFormat:@"-1;;%@\r\n",
                                           errorMessage ?: @"Unable to start video stream"];
                        notifyClient((UInt8 *)[reply UTF8String], connection.writeStream);
                        [connection setDeferWriteStreamClose:NO];
                        if ([connection markClosed]) {
                            zxCompleteClosingConnection(connection);
                        } else {
                            [connection closeWriteStreamSafely];
                        }
                        return;
                    }

                    [connection attachOnCloseBlock:cancelVideo];
                }
            });
            return;
        }

        if (connection.mode == ZXSocketModeUndecided) {
            connection.mode = ZXSocketModeControl;
        }

        NSMutableData *nullTerminatedCommand = [commandData mutableCopy];
        const UInt8 terminator = 0;
        [nullTerminatedCommand appendBytes:&terminator length:1];

        void (^runTask)(void) = ^{
            @autoreleasepool {
                if ([connection isClosed]) {
                    return;
                }
                processTask((UInt8 *)[nullTerminatedCommand mutableBytes], connection.writeStream);
            }
        };

        if (clientQueue != nil) {
            dispatch_async(clientQueue, runTask);
        } else {
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), runTask);
        }
    }
}

static int zxWriteBufferLocked(ZXSocketConnection *connection,
                               const UInt8 *data,
                               CFIndex length,
                               BOOL *shouldCloseOut)
{
    int fd = connection.fd;
    if (fd < 0) {
        return -1;
    }

    CFIndex totalWritten = 0;
    double lastProgressTime = zxMonotonicSeconds();

    while (totalWritten < length) {
        if ([connection isClosed]) {
            return -1;
        }

        ssize_t written = send(fd,
                               data + totalWritten,
                               (size_t)(length - totalWritten),
                               MSG_DONTWAIT);
        if (written > 0) {
            totalWritten += (CFIndex)written;
            lastProgressTime = zxMonotonicSeconds();
            continue;
        }

        if (written < 0 && errno == EINTR) {
            continue;
        }

        if (written == 0 || (written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))) {
            // The socket send buffer is temporarily full. Wait for writability
            // in bounded slices so our monotonic no-progress timeout and
            // concurrent close notifications are always honored promptly.
            double elapsed = zxMonotonicSeconds() - lastProgressTime;
            double remaining = kZXSocketWriteNoProgressTimeoutSeconds - elapsed;
            if (remaining <= 0.0) {
                NSLog(@"com.zjx.springboard: socket write timed out after %ld/%ld bytes",
                      (long)totalWritten, (long)length);
                if (shouldCloseOut) *shouldCloseOut = YES;
                return -1;
            }

            int waitMs = (int)(remaining * 1000.0);
            if (waitMs > 100) waitMs = 100;
            if (waitMs < 1) waitMs = 1;

            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLOUT;
            pfd.revents = 0;

            int pollRc = poll(&pfd, 1, waitMs);
            if (pollRc < 0) {
                if (errno == EINTR) {
                    continue;
                }
                NSLog(@"com.zjx.springboard: socket poll failed after %ld/%ld bytes (errno %d)",
                      (long)totalWritten, (long)length, errno);
                if (shouldCloseOut) *shouldCloseOut = YES;
                return -1;
            }
            if (pollRc > 0 && (pfd.revents & (POLLERR | POLLHUP | POLLNVAL))) {
                NSLog(@"com.zjx.springboard: socket disconnected during write after %ld/%ld bytes (revents 0x%x)",
                      (long)totalWritten, (long)length, (unsigned int)pfd.revents);
                if (shouldCloseOut) *shouldCloseOut = YES;
                return -1;
            }
            continue;
        }

        NSLog(@"com.zjx.springboard: socket write failed after %ld/%ld bytes (errno %d)",
              (long)totalWritten, (long)length, errno);
        if (shouldCloseOut) *shouldCloseOut = YES;
        return -1;
    }

    return 0;
}

int notifyClientDataParts(const UInt8 *firstData, CFIndex firstLength,
                          const UInt8 *secondData, CFIndex secondLength,
                          CFWriteStreamRef client)
{
    if (client == NULL || firstLength < 0 || secondLength < 0) {
        return -1;
    }
    if ((firstLength > 0 && firstData == NULL) || (secondLength > 0 && secondData == NULL)) {
        return -1;
    }

    ZXSocketConnection *connection = zxLookupConnectionByWriteStream(client);
    if (!connection || [connection isClosed]) {
        return -1;
    }

    int result = 0;
    BOOL shouldClose = NO;
    BOOL needsTeardown = NO;

    [connection.writeLock lock];
    if ([connection isClosed]) {
        result = -1;
    } else {
        if (firstLength > 0) {
            result = zxWriteBufferLocked(connection, firstData, firstLength, &shouldClose);
        }
        if (result == 0 && secondLength > 0) {
            result = zxWriteBufferLocked(connection, secondData, secondLength, &shouldClose);
        }
        // Mark closed before releasing writeLock so another queued writer
        // cannot append bytes onto a partially transmitted frame.
        if (shouldClose) {
            needsTeardown = [connection markClosed];
        }
    }
    [connection.writeLock unlock];

    if (needsTeardown) {
        zxCompleteClosingConnection(connection);
    }

    return result;
}

int notifyClientData(const UInt8 *data, CFIndex length, CFWriteStreamRef client)
{
    if (data == NULL || length < 0) {
        return -1;
    }
    return notifyClientDataParts(data, length, NULL, 0, client);
}

int notifyClient(UInt8 *msg, CFWriteStreamRef client)
{
    if (msg == NULL) {
        return -1;
    }
    return notifyClientData(msg, (CFIndex)strlen((char *)msg), client);
}

static void TCPServerAcceptCallBack(CFSocketRef socket, CFSocketCallBackType type, CFDataRef address, const void *data, void *info)
{
    if (kCFSocketAcceptCallBack != type) {
        return;
    }

    CFSocketNativeHandle nativeSocketHandle = *(CFSocketNativeHandle *)data;

    int noSigPipe = 1;
    setsockopt(nativeSocketHandle, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));

    uint8_t name[SOCK_MAXADDRLEN];
    socklen_t namelen = sizeof(name);

    if (getpeername(nativeSocketHandle, (struct sockaddr *)name, &namelen) != 0) {
        NSLog(@"### com.zjx.springboard: getpeername failed on accepted socket (errno %d); closing connection", errno);
        close(nativeSocketHandle);
        return;
    }

    struct sockaddr_in *addr_in = (struct sockaddr_in *)name;
    NSLog(@"### com.zjx.springboard: connection from %s:%d", inet_ntoa(addr_in->sin_addr), ntohs(addr_in->sin_port));

    CFReadStreamRef acceptedReadStream = NULL;
    CFWriteStreamRef acceptedWriteStream = NULL;

    CFStreamCreatePairWithSocket(kCFAllocatorDefault, nativeSocketHandle, &acceptedReadStream, &acceptedWriteStream);

    if (!acceptedReadStream || !acceptedWriteStream) {
        if (acceptedReadStream) CFRelease(acceptedReadStream);
        if (acceptedWriteStream) CFRelease(acceptedWriteStream);
        close(nativeSocketHandle);
        return;
    }

    // CoreFoundation shares one socket context across a paired read/write
    // stream; setting this on both closes the descriptor once when both streams
    // have closed.
    CFReadStreamSetProperty(acceptedReadStream, kCFStreamPropertyShouldCloseNativeSocket, kCFBooleanTrue);
    CFWriteStreamSetProperty(acceptedWriteStream, kCFStreamPropertyShouldCloseNativeSocket, kCFBooleanTrue);

    if (!CFReadStreamOpen(acceptedReadStream) || !CFWriteStreamOpen(acceptedWriteStream)) {
        NSLog(@"### com.zjx.springboard: failed to open accepted client streams");
        CFReadStreamClose(acceptedReadStream);
        CFWriteStreamClose(acceptedWriteStream);
        CFRelease(acceptedReadStream);
        CFRelease(acceptedWriteStream);
        return;
    }

    CFStreamClientContext context = {0, NULL, NULL, NULL};
    CFOptionFlags streamEvents = kCFStreamEventHasBytesAvailable |
                                 kCFStreamEventEndEncountered |
                                 kCFStreamEventErrorOccurred;
    if (!CFReadStreamSetClient(acceptedReadStream, streamEvents, readStreamCallback, &context)) {
        NSLog(@"### com.zjx.springboard: failed to register read stream callback");
        CFReadStreamClose(acceptedReadStream);
        CFWriteStreamClose(acceptedWriteStream);
        CFRelease(acceptedReadStream);
        CFRelease(acceptedWriteStream);
        return;
    }

    BOOL isLoopback = ((ntohl(addr_in->sin_addr.s_addr) >> 24) == 127);
    ZXSocketConnection *connection = [[ZXSocketConnection alloc] initWithFD:nativeSocketHandle
                                                                 readStream:acceptedReadStream
                                                                writeStream:acceptedWriteStream
                                                                   loopback:isLoopback];
    if (!connection) {
        CFReadStreamSetClient(acceptedReadStream, kCFStreamEventNone, NULL, NULL);
        CFReadStreamClose(acceptedReadStream);
        CFWriteStreamClose(acceptedWriteStream);
        CFRelease(acceptedReadStream);
        CFRelease(acceptedWriteStream);
        return;
    }

    NSNumber *readKey = @((uintptr_t)acceptedReadStream);
    NSNumber *writeKey = @((uintptr_t)acceptedWriteStream);

    socketConnectionsByReadStream[readKey] = connection;
    os_unfair_lock_lock(&gSocketRegistryLock);
    socketConnectionsByWriteStream[writeKey] = connection;
    os_unfair_lock_unlock(&gSocketRegistryLock);

    CFReadStreamScheduleWithRunLoop(acceptedReadStream, CFRunLoopGetCurrent(), kCFRunLoopCommonModes);
}

BOOL zxSocketClientIsLoopback(CFWriteStreamRef client)
{
    ZXSocketConnection *connection = zxLookupConnectionByWriteStream(client);
    return connection != nil && ![connection isClosed] && connection.loopback;
}

BOOL zxSocketClientIsOpen(CFWriteStreamRef client)
{
    ZXSocketConnection *connection = zxLookupConnectionByWriteStream(client);
    return connection != nil && ![connection isClosed];
}

void zxSocketCloseClient(CFWriteStreamRef client)
{
    ZXSocketConnection *connection = zxLookupConnectionByWriteStream(client);
    if (!connection) {
        return;
    }
    zxBeginClosingConnection(connection);
}

ZXSocketAsyncWorkToken zxSocketBeginAsyncWork(CFWriteStreamRef client)
{
    ZXSocketConnection *connection = zxLookupConnectionByWriteStream(client);
    if (!connection || [connection isClosed]) {
        return nil;
    }
    dispatch_group_t group = connection.asyncWorkGroup;
    dispatch_group_enter(group);
    __block int32_t finished = 0;
    return [^{
        if (__sync_bool_compare_and_swap(&finished, 0, 1)) {
            dispatch_group_leave(group);
        }
    } copy];
}
