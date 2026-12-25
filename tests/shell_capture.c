#define _POSIX_C_SOURCE 200809L
#define ZX_SHELL_CAPTURE_IMPLEMENTATION
#include "../pccontrol/ShellCapture.h"

#include <assert.h>
#include <stdio.h>
#include <string.h>

static void expect_bytes(const uint8_t *actual, size_t actualLen, const char *expected)
{
    size_t expectedLen = strlen(expected);
    assert(actualLen == expectedLen);
    if (expectedLen > 0) {
        assert(actual != NULL);
        assert(memcmp(actual, expected, expectedLen) == 0);
    }
}

int main(void)
{
    const char *sh = "/bin/sh";
    ZXShellCaptureOptions opts;
    ZXShellCaptureResult res;

    /* 1. Basic separate stdout + stderr + exit 0 */
    memset(&opts, 0, sizeof(opts));
    zxShellRunCapture(sh, "printf 'hello out\\n'; printf 'hello err\\n' >&2", &opts, &res);
    assert(res.status == ZX_SHELL_STATUS_OK);
    assert(res.exitCode == 0);
    expect_bytes(res.stdoutBytes, res.stdoutLength, "hello out\n");
    expect_bytes(res.stderrBytes, res.stderrLength, "hello err\n");
    assert(!res.stdoutTruncated);
    assert(!res.stderrTruncated);
    zxShellCaptureResultFree(&res);

    /* 2. Quotes, variables, and ';;' shell syntax preserved (no double sh -c) */
    memset(&opts, 0, sizeof(opts));
    zxShellRunCapture(sh, "X=\"quoted val\"; case \"$X\" in 'quoted val') printf '%s' \"$X\";; esac", &opts, &res);
    assert(res.status == ZX_SHELL_STATUS_OK);
    assert(res.exitCode == 0);
    expect_bytes(res.stdoutBytes, res.stdoutLength, "quoted val");
    zxShellCaptureResultFree(&res);

    /* 3. Non-zero exit codes including 125 */
    memset(&opts, 0, sizeof(opts));
    zxShellRunCapture(sh, "printf 'oops' >&2; exit 125", &opts, &res);
    assert(res.status == ZX_SHELL_STATUS_OK);
    assert(res.exitCode == 125);
    assert(res.stdoutLength == 0);
    expect_bytes(res.stderrBytes, res.stderrLength, "oops");
    zxShellCaptureResultFree(&res);

    /* 4. Binary output with NUL and CRLF */
    memset(&opts, 0, sizeof(opts));
    zxShellRunCapture(sh, "printf 'A\\0B\\r\\n;;C'", &opts, &res);
    assert(res.status == ZX_SHELL_STATUS_OK);
    assert(res.exitCode == 0);
    assert(res.stdoutLength == 8);
    assert(memcmp(res.stdoutBytes, "A\0B\r\n;;C", 8) == 0);
    zxShellCaptureResultFree(&res);

    /* 5. Large simultaneous stdout + stderr exceeding kernel pipe buffer without deadlock */
    memset(&opts, 0, sizeof(opts));
    opts.maxOutputBytes = 4096;
    zxShellRunCapture(
        sh,
        "awk 'BEGIN { for (i = 0; i < 4000; i++) { print \"out-line-\" i; print \"err-line-\" i > \"/dev/stderr\" } }'",
        &opts,
        &res);
    assert(res.status == ZX_SHELL_STATUS_OK);
    assert(res.exitCode == 0);
    assert(res.stdoutLength == 4096);
    assert(res.stderrLength == 4096);
    assert(res.stdoutTruncated);
    assert(res.stderrTruncated);
    zxShellCaptureResultFree(&res);

    /* 6. Stdin is /dev/null so reading stdin does not hang */
    memset(&opts, 0, sizeof(opts));
    opts.timeoutMs = 2000;
    zxShellRunCapture(sh, "cat", &opts, &res);
    assert(res.status == ZX_SHELL_STATUS_OK);
    assert(res.exitCode == 0);
    assert(res.stdoutLength == 0);
    zxShellCaptureResultFree(&res);

    /* 7. Timeout terminates process group promptly */
    memset(&opts, 0, sizeof(opts));
    opts.timeoutMs = 150;
    int64_t t0 = zxShellMonotonicNowMs();
    zxShellRunCapture(sh, "sleep 10", &opts, &res);
    int64_t elapsed = zxShellMonotonicNowMs() - t0;
    assert(res.status == ZX_SHELL_STATUS_TIMEOUT);
    assert(res.exitCode == -1);
    assert(elapsed < 2000);
    zxShellCaptureResultFree(&res);

    /* 8. Background child holding pipe open does not hang past drain grace */
    memset(&opts, 0, sizeof(opts));
    opts.timeoutMs = 5000;
    opts.postExitDrainGraceMs = 150;
    t0 = zxShellMonotonicNowMs();
    zxShellRunCapture(sh, "printf 'done\\n'; (sleep 5) &", &opts, &res);
    elapsed = zxShellMonotonicNowMs() - t0;
    assert(res.status == ZX_SHELL_STATUS_OK);
    assert(res.exitCode == 0);
    expect_bytes(res.stdoutBytes, res.stdoutLength, "done\n");
    assert(elapsed < 2000);
    zxShellCaptureResultFree(&res);

    /* 9. Missing shell path reports spawn error */
    memset(&opts, 0, sizeof(opts));
    zxShellRunCapture("/nonexistent/zxtouch_missing_sh", "echo hi", &opts, &res);
    assert(res.status == ZX_SHELL_STATUS_SPAWN_ERROR);
    assert(res.exitCode == -1);
    assert(res.errorNumber == ENOENT);
    zxShellCaptureResultFree(&res);

    return 0;
}
