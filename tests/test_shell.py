import base64
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from test_screenshot import make_device
from zxtouch import datahandler, tasktypes


def encode_shell_response(exit_code, stdout=b"", stderr=b""):
    out_b64 = base64.b64encode(stdout).decode("ascii")
    err_b64 = base64.b64encode(stderr).decode("ascii")
    return "0;;{};;{};;{}\r\n".format(exit_code, out_b64, err_b64).encode("ascii")


class ShellCommandProtocolTests(unittest.TestCase):
    def test_captures_stdout_stderr_and_exit_code(self):
        response = encode_shell_response(0, b"mobile\n", b"warning: test\n")
        device = make_device([response])

        ok, result = device.run_shell_command("whoami")

        self.assertTrue(ok)
        self.assertEqual(
            result,
            {"exit_code": 0, "stdout": "mobile\n", "stderr": "warning: test\n"},
        )
        self.assertEqual(
            device.s.sent,
            [datahandler.format_socket_data(tasktypes.TASK_RUN_SHELL, "whoami")],
        )

    def test_nonzero_exit_code_is_returned_in_result(self):
        response = encode_shell_response(127, b"", b"sh: nope: not found\n")
        device = make_device([response])

        ok, result = device.run_shell_command("nope")

        self.assertTrue(ok)
        self.assertEqual(result["exit_code"], 127)
        self.assertEqual(result["stdout"], "")
        self.assertEqual(result["stderr"], "sh: nope: not found\n")

    def test_empty_stdout_and_stderr(self):
        device = make_device([b"0;;0;;;;\r\n"])

        ok, result = device.run_shell_command("true")

        self.assertTrue(ok)
        self.assertEqual(result, {"exit_code": 0, "stdout": "", "stderr": ""})

    def test_preserves_crlf_delimiters_and_utf8(self):
        stdout = "строка 1\r\nстрока;;2\n".encode("utf-8")
        stderr = "ошибка;;\r\n".encode("utf-8")
        device = make_device([encode_shell_response(2, stdout, stderr)])

        cmd = 'case "a" in a) echo "hi";; esac'
        ok, result = device.run_shell_command(cmd)

        self.assertTrue(ok)
        self.assertEqual(result["exit_code"], 2)
        self.assertEqual(result["stdout"], "строка 1\r\nстрока;;2\n")
        self.assertEqual(result["stderr"], "ошибка;;\r\n")
        self.assertEqual(
            device.s.sent,
            [datahandler.format_socket_data(tasktypes.TASK_RUN_SHELL, cmd)],
        )

    def test_binary_output_raw_and_decoded(self):
        raw_out = b"\x00\x01\xff\xfe\r\n;;raw"
        raw_err = b"\x80\x81err"

        device_raw = make_device([encode_shell_response(0, raw_out, raw_err)])
        ok, result_raw = device_raw.run_shell_command("cat /tmp/bin", decode=False)
        self.assertTrue(ok)
        self.assertEqual(result_raw, {"exit_code": 0, "stdout": raw_out, "stderr": raw_err})

        device_text = make_device([encode_shell_response(0, raw_out, raw_err)])
        ok, result_text = device_text.run_shell_command("cat /tmp/bin", decode=True)
        self.assertTrue(ok)
        self.assertEqual(result_text["stdout"], raw_out.decode("utf-8", errors="replace"))
        self.assertEqual(result_text["stderr"], raw_err.decode("utf-8", errors="replace"))

    def test_fragmented_reads_and_next_response_preserved(self):
        shell_resp = encode_shell_response(0, b"ok\n", b"")
        next_resp = b"0;;1170;;2532\r\n"
        combined = shell_resp + next_resp
        chunks = [combined[i : i + 5] for i in range(0, len(combined), 5)]
        device = make_device(chunks)

        ok, shell_result = device.run_shell_command("echo ok")
        self.assertTrue(ok)
        self.assertEqual(shell_result, {"exit_code": 0, "stdout": "ok\n", "stderr": ""})

        self.assertEqual(device.get_screen_size(), (True, {"width": "1170", "height": "2532"}))

    def test_server_error_returns_false_tuple(self):
        device = make_device([b"-1;;Shell command timed out\r\n"])

        ok, err = device.run_shell_command("sleep 60")

        self.assertFalse(ok)
        self.assertEqual(err, "Shell command timed out")

    def test_legacy_server_response_is_backwards_compatible(self):
        device = make_device([b"0\r\n"])
        ok, result = device.run_shell_command("echo hi")
        self.assertTrue(ok)
        self.assertEqual(result, {"exit_code": None, "stdout": "", "stderr": ""})

        device_raw = make_device([b"0\r\n"])
        ok, result_raw = device_raw.run_shell_command("echo hi", decode=False)
        self.assertTrue(ok)
        self.assertEqual(result_raw, {"exit_code": None, "stdout": b"", "stderr": b""})

    def test_malformed_response_raises_runtime_error(self):
        device_short = make_device([b"0;;0\r\n"])
        with self.assertRaisesRegex(RuntimeError, "Malformed ZXTouch shell response"):
            device_short.run_shell_command("echo hi")

        device_bad_b64 = make_device([b"0;;0;;!!!not-base64!!!;;\r\n"])
        with self.assertRaisesRegex(RuntimeError, "Malformed ZXTouch shell response"):
            device_bad_b64.run_shell_command("echo hi")

    def test_rejects_crlf_and_nul_in_command(self):
        device = make_device([])
        with self.assertRaises(ValueError):
            device.run_shell_command("echo a\r\necho b")
        with self.assertRaises(ValueError):
            device.run_shell_command("echo a\x00b")
        self.assertEqual(device.s.sent, [])

    def test_native_shell_capture(self):
        if os.name != "posix":
            self.skipTest("POSIX environment required for native ShellCapture test")
        compiler = shutil.which("cc") or shutil.which("clang")
        if compiler is None:
            self.skipTest("C compiler unavailable")
        source = Path(__file__).with_name("shell_capture.c")
        with tempfile.TemporaryDirectory() as directory:
            executable = Path(directory) / "shell_capture_test"
            subprocess.run(
                [compiler, "-std=c99", "-Wall", "-Wextra", "-Werror", str(source),
                 "-o", str(executable)],
                check=True,
            )
            subprocess.run([str(executable)], check=True)


if __name__ == "__main__":
    unittest.main()
