// zxtouch-runner
//
// Runs shell commands for the ZXTouch tweak from outside SpringBoard.
//
// On iOS 18, SpringBoard's sandbox refuses to exec anything inside the jbroot:
// posix_spawn and execve both fail with EPERM, and the executable extension
// Dopamine hands every process does not authorize exec for SpringBoard there.
// The tweak therefore cannot start a script itself. This daemon runs under
// launchd as mobile, connects to the tweak's socket on port 6000, proves it is
// the real runner with a shared secret, and runs whatever the tweak sends it.
//
// One message per line, CRLF terminated:
//   runner -> tweak   40<secret>                               register
//                     41CAPS;;capture_v1                       advertise output capture support
//                     41STARTED;;<job>;;<pid>                  running; pid is also its process group
//                     41DONE;;<job>;;<status>                  exit code, or 128 + signal number
//                     41FAILED;;<job>;;<errno>                 the shell could not be started
//                     41CAPDONE;;<job>;;<code>;;<b64o>;;<b64e> captured command completed
//                     41CAPFAIL;;<job>;;<kind>;;<b64msg>       captured command failed/timed out
//   tweak -> runner   RUN;;<job>;;<base64 command>
//                     RUNCAP;;<job>;;<timeoutMs>;;<maxBytes>;;<base64 command>
//                     KILL;;<pgid>

#import <Foundation/Foundation.h>
#include <roothide.h>
#define ZX_SHELL_CAPTURE_IMPLEMENTATION
#include "../pccontrol/ShellCapture.h"
#include <spawn.h>
#include <signal.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <string.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <netinet/in.h>

extern char **environ;

#define TWEAK_PORT 6000

static NSString *const kSecretPath = @"/var/mobile/Library/ZXTouch/config/tweak/runner.secret";

// Guards gSock, gGeneration and gGroups.
static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
// Serializes socket writes so blocking send() never holds gLock.
static pthread_mutex_t gSendLock = PTHREAD_MUTEX_INITIALIZER;
static int gSock = -1;
static unsigned long gGeneration = 0;
static NSMutableSet<NSNumber *> *gGroups;

static char gShellPath[PATH_MAX];

static void sendLine(unsigned long generation, NSString *line)
{
    NSData *data = [[line stringByAppendingString:@"\r\n"] dataUsingEncoding:NSUTF8StringEncoding];

    pthread_mutex_lock(&gSendLock);
    pthread_mutex_lock(&gLock);
    int sock = (generation == gGeneration) ? gSock : -1;
    pthread_mutex_unlock(&gLock);

    // A job can outlive the connection it arrived on. Its result must not be
    // written into a newer connection that reused the same descriptor number.
    if (sock >= 0) {
        const uint8_t *bytes = data.bytes;
        size_t left = data.length;
        while (left > 0) {
            ssize_t n = send(sock, bytes, left, 0);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) break;
            bytes += n;
            left -= (size_t)n;
        }
    }
    pthread_mutex_unlock(&gSendLock);
}

static NSString *loadOrCreateSecret(void)
{
    NSString *existing = [[NSString stringWithContentsOfFile:kSecretPath encoding:NSUTF8StringEncoding error:nil]
                          stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (existing.length >= 64) return existing;

    uint8_t raw[32];
    arc4random_buf(raw, sizeof(raw));
    NSMutableString *hex = [NSMutableString stringWithCapacity:sizeof(raw) * 2];
    for (size_t i = 0; i < sizeof(raw); i++) [hex appendFormat:@"%02x", raw[i]];

    [[NSFileManager defaultManager] createDirectoryAtPath:[kSecretPath stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:nil];

    // Created 0600 from the outset so there is no moment where it is readable
    // by anyone but mobile.
    int fd = open(kSecretPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) return nil;
    fchmod(fd, 0600);
    const char *bytes = hex.UTF8String;
    BOOL ok = write(fd, bytes, strlen(bytes)) == (ssize_t)strlen(bytes);
    close(fd);
    return ok ? hex : nil;
}

static BOOL looksExecutable(const char *path)
{
    struct stat st;
    return path && stat(path, &st) == 0 && S_ISREG(st.st_mode) && (st.st_mode & 0111);
}

static void resolveShell(void)
{
    // jbroot() writes into one static buffer, so take a copy before calling it
    // or anything else that might.
    char viaJbroot[PATH_MAX];
    strlcpy(viaJbroot, jbroot("/bin/sh"), sizeof(viaJbroot));

    const char *candidates[] = { viaJbroot, "/var/jb/bin/sh", "/var/jb/usr/bin/sh", "/bin/sh", NULL };
    for (int i = 0; candidates[i]; i++) {
        if (looksExecutable(candidates[i])) {
            strlcpy(gShellPath, candidates[i], sizeof(gShellPath));
            return;
        }
    }
    strlcpy(gShellPath, "/bin/sh", sizeof(gShellPath));
}

static void prepareEnvironment(void)
{
    // launchd starts daemons with a bare environment. Scripts call plain rm,
    // cat and friends, which on a rootless jailbreak only exist in the jbroot.
    NSArray<NSString *> *dirs = @[
        jbroot(@"/usr/local/bin"), jbroot(@"/usr/bin"), jbroot(@"/bin"),
        jbroot(@"/usr/sbin"), jbroot(@"/sbin"),
        @"/usr/bin", @"/bin", @"/usr/sbin", @"/sbin"
    ];
    setenv("PATH", [dirs componentsJoinedByString:@":"].UTF8String, 1);
    setenv("HOME", "/var/mobile", 0);
    setenv("USER", "mobile", 0);
    setenv("LOGNAME", "mobile", 0);
    setenv("TMPDIR", "/var/tmp", 0);
}

static void runJob(unsigned long generation, NSString *jobId, NSString *command)
{
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    // Matches the tweak's own spawn when no pipes are requested: the command
    // writes its own log, so the shell's standard streams go nowhere.
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    posix_spawnattr_t attrs;
    posix_spawnattr_init(&attrs);
    sigset_t none, all;
    sigemptyset(&none);
    sigfillset(&all);
    posix_spawnattr_setsigmask(&attrs, &none);
    // This daemon ignores SIGPIPE. Without resetting dispositions the script
    // would inherit that and survive a broken pipe it should die from.
    posix_spawnattr_setsigdefault(&attrs, &all);
    // A process group of its own, so a stop ends the shell, python and the
    // log pipeline together.
    posix_spawnattr_setpgroup(&attrs, 0);
    posix_spawnattr_setflags(&attrs, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETPGROUP);

    char *argv[] = { (char *)"sh", (char *)"-c", (char *)command.UTF8String, NULL };
    pid_t pid = 0;
    int err = posix_spawn(&pid, gShellPath, &actions, &attrs, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attrs);

    if (err != 0) {
        sendLine(generation, [NSString stringWithFormat:@"41FAILED;;%@;;%d", jobId, err]);
        return;
    }

    pthread_mutex_lock(&gLock);
    [gGroups addObject:@(pid)];
    pthread_mutex_unlock(&gLock);

    sendLine(generation, [NSString stringWithFormat:@"41STARTED;;%@;;%d", jobId, pid]);

    int status = 0;
    pid_t waited;
    do {
        waited = waitpid(pid, &status, 0);
    } while (waited < 0 && errno == EINTR);

    pthread_mutex_lock(&gLock);
    [gGroups removeObject:@(pid)];
    pthread_mutex_unlock(&gLock);

    int code = -1;
    if (waited == pid) {
        if (WIFEXITED(status)) code = WEXITSTATUS(status);
        else if (WIFSIGNALED(status)) code = 128 + WTERMSIG(status);
    }
    sendLine(generation, [NSString stringWithFormat:@"41DONE;;%@;;%d", jobId, code]);
}

typedef struct {
    unsigned long generation;
    const char *jobId;
} ZXRunnerCaptureCtx;

static void runnerCaptureOnStarted(pid_t pid, void *ctx)
{
    ZXRunnerCaptureCtx *c = (ZXRunnerCaptureCtx *)ctx;
    BOOL alive = NO;
    pthread_mutex_lock(&gLock);
    if (c->generation == gGeneration && gSock >= 0) {
        [gGroups addObject:@(pid)];
        alive = YES;
    }
    pthread_mutex_unlock(&gLock);

    if (!alive) {
        // Connection dropped while spawning; kill immediately so the child doesn't linger.
        kill(-pid, SIGKILL);
        return;
    }

    sendLine(c->generation, [NSString stringWithFormat:@"41STARTED;;%s;;%d", c->jobId, pid]);
}

static void runnerCaptureOnExited(pid_t pid, void *ctx)
{
    (void)ctx;
    pthread_mutex_lock(&gLock);
    [gGroups removeObject:@(pid)];
    pthread_mutex_unlock(&gLock);
}

static NSString *encodeBase64Bytes(const uint8_t *bytes, size_t length)
{
    if (!bytes || length == 0) return @"";
    NSData *data = [NSData dataWithBytesNoCopy:(void *)bytes length:length freeWhenDone:NO];
    return [data base64EncodedStringWithOptions:0] ?: @"";
}

static void runCaptureJob(unsigned long generation, NSString *jobId, NSString *command,
                          int timeoutMs, size_t maxOutputBytes)
{
    if (timeoutMs <= 0 || timeoutMs > 300000) {
        timeoutMs = ZX_SHELL_CAPTURE_DEFAULT_TIMEOUT_MS;
    }
    if (maxOutputBytes == 0 || maxOutputBytes > ZX_SHELL_CAPTURE_DEFAULT_MAX_OUTPUT) {
        maxOutputBytes = ZX_SHELL_CAPTURE_DEFAULT_MAX_OUTPUT;
    }

    ZXRunnerCaptureCtx ctx = { generation, jobId.UTF8String };
    ZXShellCaptureOptions opts;
    memset(&opts, 0, sizeof(opts));
    opts.maxOutputBytes = maxOutputBytes;
    opts.timeoutMs = timeoutMs;
    opts.postExitDrainGraceMs = ZX_SHELL_CAPTURE_DEFAULT_DRAIN_GRACE_MS;
    opts.allowForkFallback = false;
    opts.onStarted = runnerCaptureOnStarted;
    opts.onExited = runnerCaptureOnExited;
    opts.callbackCtx = &ctx;

    ZXShellCaptureResult res;
    zxShellRunCapture(gShellPath, command.UTF8String, &opts, &res);

    if (res.status == ZX_SHELL_STATUS_OK) {
        NSString *b64Out = encodeBase64Bytes(res.stdoutBytes, res.stdoutLength);
        NSString *b64Err = encodeBase64Bytes(res.stderrBytes, res.stderrLength);
        sendLine(generation, [NSString stringWithFormat:@"41CAPDONE;;%@;;%d;;%@;;%@",
                              jobId, res.exitCode, b64Out, b64Err]);
    } else {
        NSString *kind = @"ERROR";
        if (res.status == ZX_SHELL_STATUS_TIMEOUT) kind = @"TIMEOUT";
        else if (res.status == ZX_SHELL_STATUS_CANCELLED) kind = @"CANCELLED";
        else if (res.status == ZX_SHELL_STATUS_SPAWN_ERROR) kind = @"SPAWN";

        NSString *b64Msg = encodeBase64Bytes((const uint8_t *)res.errorMessage, strlen(res.errorMessage));
        sendLine(generation, [NSString stringWithFormat:@"41CAPFAIL;;%@;;%@;;%@",
                              jobId, kind, b64Msg]);
    }

    zxShellCaptureResultFree(&res);
}

static void handleLine(unsigned long generation, NSString *line)
{
    NSArray<NSString *> *parts = [line componentsSeparatedByString:@";;"];

    if (parts.count == 3 && [parts[0] isEqualToString:@"RUN"]) {
        NSString *jobId = parts[1];
        NSData *decoded = [[NSData alloc] initWithBase64EncodedString:parts[2] options:0];
        NSString *command = decoded ? [[NSString alloc] initWithData:decoded encoding:NSUTF8StringEncoding] : nil;
        if (!command) {
            sendLine(generation, [NSString stringWithFormat:@"41FAILED;;%@;;%d", jobId, EINVAL]);
            return;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                runJob(generation, jobId, command);
            }
        });
    }
    else if (parts.count == 5 && [parts[0] isEqualToString:@"RUNCAP"]) {
        NSString *jobId = parts[1];
        int timeoutMs = [parts[2] intValue];
        long long maxBytesRaw = [parts[3] longLongValue];
        size_t maxBytes = (maxBytesRaw > 0) ? (size_t)maxBytesRaw : ZX_SHELL_CAPTURE_DEFAULT_MAX_OUTPUT;
        NSData *decoded = [[NSData alloc] initWithBase64EncodedString:parts[4] options:0];
        NSString *command = decoded ? [[NSString alloc] initWithData:decoded encoding:NSUTF8StringEncoding] : nil;
        if (!command) {
            NSString *b64Msg = encodeBase64Bytes((const uint8_t *)"Invalid shell command encoding", 30);
            sendLine(generation, [NSString stringWithFormat:@"41CAPFAIL;;%@;;ERROR;;%@", jobId, b64Msg]);
            return;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                runCaptureJob(generation, jobId, command, timeoutMs, maxBytes);
            }
        });
    }
    else if (parts.count == 2 && [parts[0] isEqualToString:@"KILL"]) {
        pid_t pgid = (pid_t)[parts[1] intValue];
        pthread_mutex_lock(&gLock);
        BOOL ours = pgid > 1 && [gGroups containsObject:@(pgid)];
        pthread_mutex_unlock(&gLock);
        // Only groups this runner started, never an arbitrary pid it is handed.
        if (ours) kill(-pgid, SIGKILL);
    }
}

static void killAllGroups(void)
{
    pthread_mutex_lock(&gLock);
    for (NSNumber *pgid in gGroups) kill(-pgid.intValue, SIGKILL);
    pthread_mutex_unlock(&gLock);
}

static int connectToTweak(void)
{
    int s = socket(AF_INET, SOCK_STREAM, 0);
    if (s < 0) return -1;

    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    struct timeval sendTimeout = { .tv_sec = 5, .tv_usec = 0 };
    setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, sizeof(sendTimeout));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(TWEAK_PORT);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    if (connect(s, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(s);
        return -1;
    }
    return s;
}

int main(void)
{
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        gGroups = [NSMutableSet set];
        resolveShell();
        prepareEnvironment();
    }

    for (;;) {
        @autoreleasepool {
            NSString *secret = loadOrCreateSecret();
            int s = secret ? connectToTweak() : -1;
            if (s < 0) {
                // SpringBoard is not up yet, or is respringing.
                sleep(2);
                continue;
            }

            pthread_mutex_lock(&gLock);
            gSock = s;
            unsigned long generation = ++gGeneration;
            pthread_mutex_unlock(&gLock);

            sendLine(generation, [@"40" stringByAppendingString:secret]);
            sendLine(generation, @"41CAPS;;capture_v1");

            NSData *crlf = [NSData dataWithBytes:"\r\n" length:2];
            NSMutableData *pending = [NSMutableData data];
            uint8_t buf[4096];
            for (;;) {
                ssize_t n = recv(s, buf, sizeof(buf), 0);
                if (n < 0 && errno == EINTR) continue;
                if (n <= 0) break;
                @autoreleasepool {
                    [pending appendBytes:buf length:(NSUInteger)n];

                    for (;;) {
                        NSRange r = [pending rangeOfData:crlf options:0 range:NSMakeRange(0, pending.length)];
                        if (r.location == NSNotFound) break;
                        NSString *line = [[NSString alloc] initWithData:[pending subdataWithRange:NSMakeRange(0, r.location)]
                                                               encoding:NSUTF8StringEncoding];
                        [pending replaceBytesInRange:NSMakeRange(0, r.location + 2) withBytes:NULL length:0];
                        if (line.length) handleLine(generation, line);
                    }
                }
                // A peer that never sends a line terminator is not the tweak.
                if (pending.length > (1 << 20)) break;
            }

            pthread_mutex_lock(&gSendLock);
            pthread_mutex_lock(&gLock);
            gSock = -1;
            pthread_mutex_unlock(&gLock);
            close(s);
            pthread_mutex_unlock(&gSendLock);

            // SpringBoard is gone. Scripts talk to it constantly, so leaving
            // them running with nothing on the other end helps no one.
            killAllGroups();
        }
        sleep(1);
    }
}
