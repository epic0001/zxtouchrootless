#ifndef ZX_SHELL_CAPTURE_H
#define ZX_SHELL_CAPTURE_H

#include <signal.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>

#define ZX_SHELL_CAPTURE_DEFAULT_MAX_OUTPUT (256 * 1024)
#define ZX_SHELL_CAPTURE_DEFAULT_TIMEOUT_MS 30000
#define ZX_SHELL_CAPTURE_DEFAULT_DRAIN_GRACE_MS 250
#define ZX_SHELL_CAPTURE_KILL_GRACE_MS 200

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    ZX_SHELL_STATUS_OK = 0,
    ZX_SHELL_STATUS_SPAWN_ERROR = 1,
    ZX_SHELL_STATUS_TIMEOUT = 2,
    ZX_SHELL_STATUS_CANCELLED = 3,
    ZX_SHELL_STATUS_RUNNER_ERROR = 4
} ZXShellCaptureStatus;

typedef struct {
    ZXShellCaptureStatus status;
    int exitCode;
    int errorNumber;
    uint8_t *stdoutBytes;
    size_t stdoutLength;
    bool stdoutTruncated;
    uint8_t *stderrBytes;
    size_t stderrLength;
    bool stderrTruncated;
    char errorMessage[256];
} ZXShellCaptureResult;

typedef struct {
    size_t maxOutputBytes;
    int timeoutMs;
    int postExitDrainGraceMs;
    bool allowForkFallback;
    bool (*reacquireExecGrant)(const char *shellPath, void *ctx);
    void (*onStarted)(pid_t pid, void *ctx);
    void (*onExited)(pid_t pid, void *ctx);
    void *callbackCtx;
    volatile sig_atomic_t *cancelRequested;
} ZXShellCaptureOptions;

static inline void zxShellCaptureResultInit(ZXShellCaptureResult *result)
{
    if (!result) return;
    memset(result, 0, sizeof(*result));
    result->status = ZX_SHELL_STATUS_SPAWN_ERROR;
    result->exitCode = -1;
}

static inline void zxShellCaptureResultFree(ZXShellCaptureResult *result)
{
    if (!result) return;
    free(result->stdoutBytes);
    free(result->stderrBytes);
    result->stdoutBytes = NULL;
    result->stderrBytes = NULL;
    result->stdoutLength = 0;
    result->stderrLength = 0;
}

#ifdef ZX_SHELL_CAPTURE_IMPLEMENTATION

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

static int64_t zxShellMonotonicNowMs(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0;
    }
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
}

static void zxShellSetCloexec(int fd)
{
    if (fd < 0) return;
    int flags = fcntl(fd, F_GETFD, 0);
    if (flags >= 0) {
        (void)fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
    }
}

static void zxShellClearCloexec(int fd)
{
    if (fd < 0) return;
    int flags = fcntl(fd, F_GETFD, 0);
    if (flags >= 0) {
        (void)fcntl(fd, F_SETFD, flags & ~FD_CLOEXEC);
    }
}

static void zxShellSetNonblock(int fd)
{
    if (fd < 0) return;
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) {
        (void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }
}

typedef struct {
    uint8_t *data;
    size_t length;
    size_t capacity;
    size_t limit;
    bool truncated;
} ZXShellByteBuffer;

static void zxShellBufferAppend(ZXShellByteBuffer *buf, const uint8_t *chunk, size_t count)
{
    if (!buf || !chunk || count == 0) return;
    if (buf->length >= buf->limit) {
        buf->truncated = true;
        return;
    }

    size_t remaining = buf->limit - buf->length;
    size_t toCopy = count;
    if (toCopy > remaining) {
        toCopy = remaining;
        buf->truncated = true;
    }

    size_t needed = buf->length + toCopy;
    if (needed > buf->capacity) {
        size_t newCap = buf->capacity ? buf->capacity : 1024;
        while (newCap < needed) {
            if (newCap > buf->limit / 2) {
                newCap = buf->limit;
                break;
            }
            newCap *= 2;
        }
        if (newCap < needed) {
            newCap = needed;
        }
        uint8_t *grown = (uint8_t *)realloc(buf->data, newCap);
        if (!grown) {
            buf->truncated = true;
            return;
        }
        buf->data = grown;
        buf->capacity = newCap;
    }

    memcpy(buf->data + buf->length, chunk, toCopy);
    buf->length += toCopy;
}

static void zxShellTerminateGroup(pid_t pid, int *waitStatus, bool *exited)
{
    if (pid <= 0 || *exited) return;

    (void)kill(-pid, SIGTERM);
    int64_t killDeadline = zxShellMonotonicNowMs() + ZX_SHELL_CAPTURE_KILL_GRACE_MS;
    for (;;) {
        pid_t w = waitpid(pid, waitStatus, WNOHANG);
        if (w == pid) {
            *exited = true;
            return;
        }
        if (w < 0 && errno != EINTR) {
            *exited = true;
            return;
        }
        int64_t now = zxShellMonotonicNowMs();
        if (now >= killDeadline) {
            break;
        }
        int64_t left = killDeadline - now;
        int waitMs = (left > 20) ? 20 : (int)left;
        (void)poll(NULL, 0, waitMs);
    }

    (void)kill(-pid, SIGKILL);
    pid_t w;
    do {
        w = waitpid(pid, waitStatus, 0);
    } while (w < 0 && errno == EINTR);
    *exited = true;
}

static void zxShellRunCapture(const char *shellPath,
                              const char *command,
                              const ZXShellCaptureOptions *options,
                              ZXShellCaptureResult *result)
{
    if (!result) return;
    zxShellCaptureResultInit(result);

    if (!shellPath || !shellPath[0] || !command) {
        result->status = ZX_SHELL_STATUS_SPAWN_ERROR;
        result->errorNumber = EINVAL;
        snprintf(result->errorMessage, sizeof(result->errorMessage), "Invalid shell path or command");
        return;
    }

    size_t maxOutput = (options && options->maxOutputBytes > 0)
        ? options->maxOutputBytes
        : (size_t)ZX_SHELL_CAPTURE_DEFAULT_MAX_OUTPUT;
    int timeoutMs = (options && options->timeoutMs != 0)
        ? options->timeoutMs
        : ZX_SHELL_CAPTURE_DEFAULT_TIMEOUT_MS;
    int drainGraceMs = (options && options->postExitDrainGraceMs > 0)
        ? options->postExitDrainGraceMs
        : ZX_SHELL_CAPTURE_DEFAULT_DRAIN_GRACE_MS;

    int stdoutPipe[2] = { -1, -1 };
    int stderrPipe[2] = { -1, -1 };

    if (pipe(stdoutPipe) != 0) {
        result->errorNumber = errno;
        snprintf(result->errorMessage, sizeof(result->errorMessage),
                 "pipe(stdout) failed: %s", strerror(result->errorNumber));
        return;
    }
    zxShellSetCloexec(stdoutPipe[0]);
    zxShellSetCloexec(stdoutPipe[1]);

    if (pipe(stderrPipe) != 0) {
        result->errorNumber = errno;
        snprintf(result->errorMessage, sizeof(result->errorMessage),
                 "pipe(stderr) failed: %s", strerror(result->errorNumber));
        close(stdoutPipe[0]);
        close(stdoutPipe[1]);
        return;
    }
    zxShellSetCloexec(stderrPipe[0]);
    zxShellSetCloexec(stderrPipe[1]);

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&actions, stderrPipe[1], STDERR_FILENO);
    if (stdoutPipe[0] > STDERR_FILENO) posix_spawn_file_actions_addclose(&actions, stdoutPipe[0]);
    if (stdoutPipe[1] > STDERR_FILENO) posix_spawn_file_actions_addclose(&actions, stdoutPipe[1]);
    if (stderrPipe[0] > STDERR_FILENO) posix_spawn_file_actions_addclose(&actions, stderrPipe[0]);
    if (stderrPipe[1] > STDERR_FILENO) posix_spawn_file_actions_addclose(&actions, stderrPipe[1]);

    posix_spawnattr_t attrs;
    posix_spawnattr_init(&attrs);
    sigset_t emptyMask, allSignals;
    sigemptyset(&emptyMask);
    sigfillset(&allSignals);
    posix_spawnattr_setsigmask(&attrs, &emptyMask);
    posix_spawnattr_setsigdefault(&attrs, &allSignals);
    posix_spawnattr_setpgroup(&attrs, 0);
    posix_spawnattr_setflags(&attrs, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETPGROUP);

    char *const argv[] = {
        (char *)"sh",
        (char *)"-c",
        (char *)command,
        NULL
    };

    pid_t pid = 0;
    int spawnErr = posix_spawn(&pid, shellPath, &actions, &attrs, argv, environ);
    if (spawnErr == EPERM && options && options->reacquireExecGrant) {
        (void)options->reacquireExecGrant(shellPath, options->callbackCtx);
        pid = 0;
        spawnErr = posix_spawn(&pid, shellPath, &actions, &attrs, argv, environ);
    }

    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attrs);

    if (spawnErr != 0) {
        if (spawnErr == EPERM && options && options->allowForkFallback) {
            int errPipe[2] = { -1, -1 };
            if (pipe(errPipe) != 0) {
                result->errorNumber = errno;
                snprintf(result->errorMessage, sizeof(result->errorMessage),
                         "pipe(err) failed: %s", strerror(result->errorNumber));
                close(stdoutPipe[0]); close(stdoutPipe[1]);
                close(stderrPipe[0]); close(stderrPipe[1]);
                return;
            }
            zxShellSetCloexec(errPipe[0]);
            zxShellSetCloexec(errPipe[1]);

            pid = fork();
            if (pid == 0) {
                (void)setpgid(0, 0);

                int devnull = open("/dev/null", O_RDONLY);
                if (devnull >= 0) {
                    if (devnull != STDIN_FILENO) {
                        (void)dup2(devnull, STDIN_FILENO);
                        close(devnull);
                    } else {
                        zxShellClearCloexec(STDIN_FILENO);
                    }
                }

                if (stdoutPipe[1] == STDOUT_FILENO) {
                    zxShellClearCloexec(STDOUT_FILENO);
                } else {
                    (void)dup2(stdoutPipe[1], STDOUT_FILENO);
                }
                if (stderrPipe[1] == STDERR_FILENO) {
                    zxShellClearCloexec(STDERR_FILENO);
                } else {
                    (void)dup2(stderrPipe[1], STDERR_FILENO);
                }

                if (stdoutPipe[0] > STDERR_FILENO) close(stdoutPipe[0]);
                if (stdoutPipe[1] > STDERR_FILENO) close(stdoutPipe[1]);
                if (stderrPipe[0] > STDERR_FILENO) close(stderrPipe[0]);
                if (stderrPipe[1] > STDERR_FILENO) close(stderrPipe[1]);
                close(errPipe[0]);

                sigset_t childEmpty;
                sigemptyset(&childEmpty);
                (void)sigprocmask(SIG_SETMASK, &childEmpty, NULL);
                (void)signal(SIGPIPE, SIG_DFL);

                execve(shellPath, argv, environ);

                int execErrno = errno;
                ssize_t unused = write(errPipe[1], &execErrno, sizeof(execErrno));
                (void)unused;
                close(errPipe[1]);
                _exit(125);
            }

            close(errPipe[1]);
            if (pid < 0) {
                result->errorNumber = errno;
                snprintf(result->errorMessage, sizeof(result->errorMessage),
                         "fork failed: %s", strerror(result->errorNumber));
                close(errPipe[0]);
                close(stdoutPipe[0]); close(stdoutPipe[1]);
                close(stderrPipe[0]); close(stderrPipe[1]);
                return;
            }

            (void)setpgid(pid, pid);

            int execErrno = 0;
            size_t errRead = 0;
            uint8_t *errDst = (uint8_t *)&execErrno;
            while (errRead < sizeof(execErrno)) {
                ssize_t n = read(errPipe[0], errDst + errRead, sizeof(execErrno) - errRead);
                if (n < 0 && errno == EINTR) continue;
                if (n <= 0) break;
                errRead += (size_t)n;
            }
            close(errPipe[0]);

            if (errRead == sizeof(execErrno)) {
                int dummyStatus = 0;
                pid_t w;
                do {
                    w = waitpid(pid, &dummyStatus, 0);
                } while (w < 0 && errno == EINTR);
                close(stdoutPipe[0]); close(stdoutPipe[1]);
                close(stderrPipe[0]); close(stderrPipe[1]);
                result->status = ZX_SHELL_STATUS_SPAWN_ERROR;
                result->errorNumber = execErrno;
                snprintf(result->errorMessage, sizeof(result->errorMessage),
                         "execve(%s) failed: %s", shellPath, strerror(execErrno));
                return;
            }
        } else {
            close(stdoutPipe[0]); close(stdoutPipe[1]);
            close(stderrPipe[0]); close(stderrPipe[1]);
            result->status = ZX_SHELL_STATUS_SPAWN_ERROR;
            result->errorNumber = spawnErr;
            snprintf(result->errorMessage, sizeof(result->errorMessage),
                     "posix_spawn(%s) failed: %s", shellPath, strerror(spawnErr));
            return;
        }
    }

    close(stdoutPipe[1]);
    close(stderrPipe[1]);
    zxShellSetNonblock(stdoutPipe[0]);
    zxShellSetNonblock(stderrPipe[0]);

    if (options && options->onStarted) {
        options->onStarted(pid, options->callbackCtx);
    }

    int fds[2] = { stdoutPipe[0], stderrPipe[0] };
    ZXShellByteBuffer bufs[2];
    memset(bufs, 0, sizeof(bufs));
    bufs[0].limit = maxOutput;
    bufs[1].limit = maxOutput;

    bool exited = false;
    bool timedOut = false;
    bool cancelled = false;
    int waitStatus = 0;

    int64_t deadlineMs = (timeoutMs > 0) ? (zxShellMonotonicNowMs() + (int64_t)timeoutMs) : -1;
    int64_t drainDeadlineMs = -1;

    while (!exited || fds[0] >= 0 || fds[1] >= 0) {
        if (options && options->cancelRequested && *options->cancelRequested) {
            cancelled = true;
            if (!exited) {
                zxShellTerminateGroup(pid, &waitStatus, &exited);
            }
            break;
        }

        int64_t now = zxShellMonotonicNowMs();
        if (!exited && deadlineMs >= 0 && now >= deadlineMs) {
            timedOut = true;
            zxShellTerminateGroup(pid, &waitStatus, &exited);
            break;
        }

        if (exited && drainDeadlineMs >= 0 && now >= drainDeadlineMs) {
            break;
        }

        struct pollfd pfds[2];
        int mapIdx[2];
        nfds_t nfds = 0;
        for (int i = 0; i < 2; i++) {
            if (fds[i] >= 0) {
                pfds[nfds].fd = fds[i];
                pfds[nfds].events = POLLIN;
                pfds[nfds].revents = 0;
                mapIdx[nfds] = i;
                nfds++;
            }
        }

        int pollTimeout = 50;
        if (!exited && deadlineMs >= 0) {
            int64_t left = deadlineMs - now;
            if (left < 0) left = 0;
            if (left < pollTimeout) pollTimeout = (int)left;
        } else if (exited && drainDeadlineMs >= 0) {
            int64_t left = drainDeadlineMs - now;
            if (left < 0) left = 0;
            if (left < pollTimeout) pollTimeout = (int)left;
        }

        int pr = poll(nfds > 0 ? pfds : NULL, nfds, pollTimeout);
        if (pr > 0) {
            for (nfds_t k = 0; k < nfds; k++) {
                int idx = mapIdx[k];
                short re = pfds[k].revents;
                if (re == 0) continue;

                if (re & (POLLIN | POLLHUP)) {
                    uint8_t chunk[4096];
                    for (int batch = 0; batch < 4; batch++) {
                        ssize_t n = read(fds[idx], chunk, sizeof(chunk));
                        if (n > 0) {
                            zxShellBufferAppend(&bufs[idx], chunk, (size_t)n);
                        } else if (n == 0) {
                            close(fds[idx]);
                            fds[idx] = -1;
                            break;
                        } else {
                            if (errno == EINTR) continue;
                            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                            close(fds[idx]);
                            fds[idx] = -1;
                            break;
                        }
                    }
                }

                if (fds[idx] >= 0 && (re & (POLLERR | POLLNVAL))) {
                    close(fds[idx]);
                    fds[idx] = -1;
                }
            }
        }

        if (!exited) {
            pid_t w = waitpid(pid, &waitStatus, WNOHANG);
            if (w == pid) {
                exited = true;
                drainDeadlineMs = zxShellMonotonicNowMs() + (int64_t)drainGraceMs;
            } else if (w < 0 && errno != EINTR) {
                exited = true;
                drainDeadlineMs = zxShellMonotonicNowMs() + (int64_t)drainGraceMs;
            }
        }
    }

    for (int i = 0; i < 2; i++) {
        if (fds[i] >= 0) {
            close(fds[i]);
            fds[i] = -1;
        }
    }

    if (!exited) {
        pid_t w;
        do {
            w = waitpid(pid, &waitStatus, 0);
        } while (w < 0 && errno == EINTR);
        exited = true;
    }

    if (options && options->onExited) {
        options->onExited(pid, options->callbackCtx);
    }

    result->stdoutBytes = bufs[0].data;
    result->stdoutLength = bufs[0].length;
    result->stdoutTruncated = bufs[0].truncated;
    result->stderrBytes = bufs[1].data;
    result->stderrLength = bufs[1].length;
    result->stderrTruncated = bufs[1].truncated;

    if (cancelled) {
        result->status = ZX_SHELL_STATUS_CANCELLED;
        result->exitCode = -1;
        snprintf(result->errorMessage, sizeof(result->errorMessage), "Shell command cancelled");
    } else if (timedOut) {
        result->status = ZX_SHELL_STATUS_TIMEOUT;
        result->exitCode = -1;
        snprintf(result->errorMessage, sizeof(result->errorMessage), "Shell command timed out");
    } else {
        result->status = ZX_SHELL_STATUS_OK;
        if (WIFEXITED(waitStatus)) {
            result->exitCode = WEXITSTATUS(waitStatus);
        } else if (WIFSIGNALED(waitStatus)) {
            result->exitCode = 128 + WTERMSIG(waitStatus);
        } else {
            result->exitCode = -1;
        }
    }
}

#endif /* ZX_SHELL_CAPTURE_IMPLEMENTATION */

#ifdef __cplusplus
}
#endif

#endif /* ZX_SHELL_CAPTURE_H */
