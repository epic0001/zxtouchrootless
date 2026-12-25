import io
import os
import socket
import struct
import sys
import unittest
from unittest import mock


PYTHON_CLIENT_ROOT = os.path.abspath(
    os.path.join(os.path.dirname(__file__), "..", "layout", "usr", "share", "zxtouch", "python")
)
sys.path.insert(0, PYTHON_CLIENT_ROOT)

from zxtouch import datahandler, tasktypes  # noqa: E402
from zxtouch.client import zxtouch  # noqa: E402
from zxtouch.video import (  # noqa: E402
    CODEC_H264,
    CODEC_MJPEG,
    FLAG_CONFIG,
    FLAG_DISCONTINUITY,
    FLAG_KEYFRAME,
    FLAG_ORIENTATION,
    VIDEO_HEADER,
    VideoProtocolError,
    VideoStream,
    build_video_stream_request,
)


class ChunkedVideoSocket:
    def __init__(self, chunks):
        self.chunks = [bytes(chunk) for chunk in chunks]
        self.sent = []
        self.closed = False
        self.shutdown_called = False
        self.timeout = None

    def settimeout(self, timeout):
        self.timeout = timeout

    def sendall(self, data):
        self.sent.append(bytes(data))

    def send(self, data):
        self.sent.append(bytes(data))
        return len(data)

    def recv(self, size):
        if not self.chunks:
            return b""
        chunk = self.chunks[0]
        result = chunk[:size]
        if len(result) == len(chunk):
            self.chunks.pop(0)
        else:
            self.chunks[0] = chunk[size:]
        return result

    def shutdown(self, how):
        self.shutdown_called = True

    def close(self):
        self.closed = True


def make_frame(
    payload,
    *,
    magic=b"ZXVF",
    version=1,
    flags=FLAG_KEYFRAME | FLAG_CONFIG,
    header_size=32,
    width=590,
    height=1280,
    orientation=1,
    codec=CODEC_H264,
    rotation_cw=0,
    reserved=0,
    pts_us=100_000,
    payload_length=None,
    sequence=0,
):
    if payload_length is None:
        payload_length = len(payload)
    header = VIDEO_HEADER.pack(
        magic,
        version,
        flags,
        header_size,
        width,
        height,
        orientation,
        codec,
        rotation_cw,
        reserved,
        pts_us,
        payload_length,
        sequence,
    )
    return header + payload


def make_device(control_chunks=None):
    device = zxtouch.__new__(zxtouch)
    device._host = "127.0.0.1"
    device._port = 6000
    device.s = ChunkedVideoSocket(control_chunks or [])
    device._recv_buffer = bytearray()
    return device


class VideoStreamProtocolTests(unittest.TestCase):
    def test_h264_request_exact_bytes(self):
        req = build_video_stream_request(
            codec="h264",
            fps=30,
            max_dim=1280,
            bitrate=4_000_000,
            rotate="auto",
        )
        self.assertEqual(
            req,
            b"31v=1;;codec=h264;;fps=30;;max_dim=1280;;rotate=auto;;bitrate=4000000\r\n",
        )

    def test_mjpeg_request_exact_bytes(self):
        req = build_video_stream_request(
            codec="mjpeg",
            fps=15,
            max_dim=960,
            quality=75,
            rotate="raw",
        )
        self.assertEqual(
            req,
            b"31v=1;;codec=mjpeg;;fps=15;;max_dim=960;;rotate=raw;;quality=75\r\n",
        )

    def test_request_validation(self):
        with self.assertRaises(ValueError):
            build_video_stream_request(codec="vp9")
        with self.assertRaises(ValueError):
            build_video_stream_request(rotate="sideways")
        with self.assertRaises(ValueError):
            build_video_stream_request(codec="h264", quality=80)
        with self.assertRaises(ValueError):
            build_video_stream_request(codec="mjpeg", bitrate=2_000_000)
        with self.assertRaises(ValueError):
            build_video_stream_request(fps=0)
        with self.assertRaises(ValueError):
            build_video_stream_request(fps=61)
        with self.assertRaises(ValueError):
            build_video_stream_request(max_dim=100)
        with self.assertRaises(ValueError):
            build_video_stream_request(bitrate=50_000)
        with self.assertRaises(ValueError):
            build_video_stream_request(codec="mjpeg", quality=101)

    def test_opens_separate_socket_and_preserves_control_commands(self):
        control_device = make_device([b"0;;1242;;2208\r\n"])
        video_sock = ChunkedVideoSocket([
            b"0;;video/h264;;1;;32;;590;;1280;;30;;1;;0\r\n",
            make_frame(b"\x00\x00\x00\x01\x65idr", sequence=0),
        ])

        with mock.patch("socket.create_connection", return_value=video_sock) as create_conn:
            with control_device.open_video_stream(fps=30, max_dim=1280) as stream:
                create_conn.assert_called_once_with(("127.0.0.1", 6000), timeout=5.0)
                self.assertEqual((stream.width, stream.height, stream.fps, stream.orientation, stream.rotation_cw),
                                 (590, 1280, 30, 1, 0))
                frame = next(stream)
                self.assertEqual(frame.data, b"\x00\x00\x00\x01\x65idr")
                self.assertTrue(frame.is_keyframe)
                self.assertTrue(frame.has_config)
                self.assertEqual(frame.rotation_degrees, 0)

                # Control socket remained untouched and usable
                self.assertEqual(control_device.get_screen_size(), (True, {"width": "1242", "height": "2208"}))

        self.assertTrue(video_sock.shutdown_called)
        self.assertTrue(video_sock.closed)
        self.assertEqual(
            control_device.s.sent,
            [datahandler.format_socket_data(tasktypes.TASK_GET_DEVICE_INFO, 1)],
        )

    def test_split_handshake_and_byte_by_byte_frame(self):
        payload = b"\x00\x00\x00\x01\x67sps\r\nZXVF\x00\x00\x00\x01\x65idr"
        raw = b"0;;video/h264;;1;;32;;590;;1280;;30;;1;;0\r\n" + make_frame(payload, pts_us=123456, sequence=7)
        video_sock = ChunkedVideoSocket([bytes([b]) for b in raw])

        with mock.patch("socket.create_connection", return_value=video_sock):
            with VideoStream.open("127.0.0.1") as stream:
                frames = list(stream)

        self.assertEqual(len(frames), 1)
        self.assertEqual(frames[0].data, payload)
        self.assertEqual(frames[0].pts_us, 123456)
        self.assertEqual(frames[0].sequence, 7)

    def test_coalesced_handshake_and_multiple_frames(self):
        f0 = make_frame(b"\x00\x00\x00\x01\x65k0", pts_us=10, sequence=0xFFFFFFFF)
        f1 = make_frame(
            b"\x00\x00\x00\x01\x41p1",
            flags=0,
            pts_us=43_333,
            sequence=0,
        )
        f2 = make_frame(
            b"\x00\x00\x00\x01\x65k2",
            flags=FLAG_KEYFRAME | FLAG_CONFIG | FLAG_ORIENTATION | FLAG_DISCONTINUITY,
            width=1280,
            height=590,
            orientation=3,
            rotation_cw=0,
            pts_us=76_666,
            sequence=2,
        )
        video_sock = ChunkedVideoSocket([
            b"0;;video/h264;;1;;32;;590;;1280;;30;;1;;0\r\n" + f0 + f1 + f2
        ])

        with mock.patch("socket.create_connection", return_value=video_sock):
            with VideoStream.open("127.0.0.1") as stream:
                frames = list(stream)
                self.assertEqual((stream.width, stream.height, stream.orientation), (1280, 590, 3))

        self.assertEqual([f.sequence for f in frames], [0xFFFFFFFF, 0, 2])
        self.assertFalse(frames[1].is_keyframe)
        self.assertTrue(frames[2].orientation_changed)
        self.assertTrue(frames[2].discontinuity)

    def test_raw_rotation_metadata_propagated(self):
        video_sock = ChunkedVideoSocket([
            b"0;;video/h264;;1;;32;;1280;;960;;30;;1;;1\r\n",
            make_frame(
                b"\x00\x00\x00\x01\x65ipad",
                width=1280,
                height=960,
                orientation=3,
                rotation_cw=3,
                flags=FLAG_KEYFRAME | FLAG_CONFIG | FLAG_ORIENTATION,
                pts_us=50_000,
                sequence=1,
            ),
        ])

        with mock.patch("socket.create_connection", return_value=video_sock):
            with VideoStream.open("127.0.0.1", rotate="raw") as stream:
                self.assertEqual(stream.rotation_cw, 1)
                frame = next(stream)
                self.assertEqual(frame.rotation_cw, 3)
                self.assertEqual(frame.rotation_degrees, 270)
                self.assertEqual(stream.rotation_cw, 3)

    def test_iter_and_write_annexb(self):
        p0 = b"\x00\x00\x00\x01\x65idr"
        p1 = b"\x00\x00\x00\x01\x41delta"
        video_sock = ChunkedVideoSocket([
            b"0;;video/h264;;1;;32;;590;;1280;;30;;1;;0\r\n",
            make_frame(p0, pts_us=100, sequence=0),
            make_frame(p1, flags=0, pts_us=200, sequence=1),
        ])

        out = io.BytesIO()
        with mock.patch("socket.create_connection", return_value=video_sock):
            with VideoStream.open("127.0.0.1") as stream:
                stream.write_annexb(out)
        self.assertEqual(out.getvalue(), p0 + p1)

    def test_mjpeg_stream_and_annexb_rejection(self):
        jpg = b"\xff\xd8fake-jpeg\xff\xd9"
        video_sock = ChunkedVideoSocket([
            b"0;;video/mjpeg;;1;;32;;442;;960;;15;;1;;0\r\n",
            make_frame(jpg, codec=CODEC_MJPEG, flags=FLAG_KEYFRAME, width=442, height=960, pts_us=1000, sequence=0),
        ])

        with mock.patch("socket.create_connection", return_value=video_sock):
            with VideoStream.open("127.0.0.1", codec="mjpeg") as stream:
                with self.assertRaises(ValueError):
                    list(stream.iter_annexb())
                frame = next(stream)
                self.assertEqual(frame.codec, "mjpeg")
                self.assertEqual(frame.data, jpg)

    def test_server_error_closes_socket(self):
        video_sock = ChunkedVideoSocket([b"-1;;Video subscriber limit reached\r\n"])
        with mock.patch("socket.create_connection", return_value=video_sock):
            with self.assertRaisesRegex(RuntimeError, "Video subscriber limit reached"):
                VideoStream.open("127.0.0.1")
        self.assertTrue(video_sock.closed)

    def test_protocol_error_cases(self):
        bad_frames = [
            make_frame(b"abc", magic=b"NOPE"),
            make_frame(b"abc", version=2),
            make_frame(b"abc", header_size=28),
            make_frame(b"abc", reserved=1),
            make_frame(b"abc", flags=0x80),
            make_frame(b"abc", codec=CODEC_MJPEG),
            make_frame(b"abc", width=591),
            make_frame(b"abc", orientation=5),
            make_frame(b"abc", rotation_cw=4),
            make_frame(b"abc", payload_length=0),
            make_frame(b"abc", payload_length=16 * 1024 * 1024 + 1),
        ]
        for bad in bad_frames:
            video_sock = ChunkedVideoSocket([
                b"0;;video/h264;;1;;32;;590;;1280;;30;;1;;0\r\n",
                bad,
            ])
            with mock.patch("socket.create_connection", return_value=video_sock):
                with VideoStream.open("127.0.0.1") as stream:
                    with self.assertRaises(VideoProtocolError):
                        stream.read_frame()
            self.assertTrue(video_sock.closed)

    def test_non_monotonic_pts_rejected(self):
        video_sock = ChunkedVideoSocket([
            b"0;;video/h264;;1;;32;;590;;1280;;30;;1;;0\r\n",
            make_frame(b"a", pts_us=200, sequence=0),
            make_frame(b"b", pts_us=100, sequence=1),
        ])
        with mock.patch("socket.create_connection", return_value=video_sock):
            with VideoStream.open("127.0.0.1") as stream:
                self.assertEqual(stream.read_frame().pts_us, 200)
                with self.assertRaises(VideoProtocolError):
                    stream.read_frame()

    def test_truncated_header_and_payload_raise_connection_error(self):
        for partial in (
            make_frame(b"hello")[:10],
            make_frame(b"hello")[:-2],
        ):
            video_sock = ChunkedVideoSocket([
                b"0;;video/h264;;1;;32;;590;;1280;;30;;1;;0\r\n",
                partial,
            ])
            with mock.patch("socket.create_connection", return_value=video_sock):
                with VideoStream.open("127.0.0.1") as stream:
                    with self.assertRaises(ConnectionError):
                        stream.read_frame()

    def test_eof_before_handshake_raises_connection_error(self):
        video_sock = ChunkedVideoSocket([b""])
        with mock.patch("socket.create_connection", return_value=video_sock):
            with self.assertRaises(ConnectionError):
                VideoStream.open("127.0.0.1")
        self.assertTrue(video_sock.closed)

    def test_close_is_idempotent(self):
        video_sock = ChunkedVideoSocket([b"0;;video/h264;;1;;32;;590;;1280;;30;;1;;0\r\n"])
        with mock.patch("socket.create_connection", return_value=video_sock):
            stream = VideoStream.open("127.0.0.1")
            stream.close()
            stream.close()
            self.assertIsNone(stream.read_frame())

    def test_golden_wire_header_fixture(self):
        # Independent big-endian wire fixture (not built via VIDEO_HEADER.pack):
        # magic="ZXVF", version=1, flags=0x03, header_size=32 (0x0020),
        # width=720 (0x02d0), height=1280 (0x0500), orientation=1, codec=1 (h264),
        # rotation_cw=1, reserved=0, pts_us=0x00000000000186a0 (100000),
        # payload_length=6 (0x00000006), sequence=42 (0x0000002a)
        golden_header = bytes.fromhex(
            "5a585646"
            "01030020"
            "02d00500"
            "01010100"
            "00000000000186a0"
            "00000006"
            "0000002a"
        )
        golden_payload = b"\x00\x00\x00\x01\x65\x88"
        video_sock = ChunkedVideoSocket([
            b"0;;video/h264;;1;;32;;720;;1280;;30;;1;;1\r\n",
            golden_header + golden_payload,
        ])
        with mock.patch("socket.create_connection", return_value=video_sock):
            with VideoStream.open("127.0.0.1", rotate="raw") as stream:
                frame = stream.read_frame()
        self.assertEqual(frame.width, 720)
        self.assertEqual(frame.height, 1280)
        self.assertEqual(frame.orientation, 1)
        self.assertEqual(frame.rotation_cw, 1)
        self.assertEqual(frame.rotation_degrees, 90)
        self.assertEqual(frame.pts_us, 100_000)
        self.assertEqual(frame.sequence, 42)
        self.assertTrue(frame.is_keyframe)
        self.assertTrue(frame.has_config)
        self.assertEqual(frame.data, golden_payload)

    def test_write_annexb_handles_short_writes(self):
        class ShortWriter:
            def __init__(self):
                self.buf = bytearray()

            def write(self, data):
                chunk = bytes(data[:2])
                self.buf.extend(chunk)
                return len(chunk)

            def flush(self):
                pass

        payload = b"\x00\x00\x00\x01\x65abcdef"
        video_sock = ChunkedVideoSocket([
            b"0;;video/h264;;1;;32;;590;;1280;;30;;1;;0\r\n",
            make_frame(payload),
        ])
        writer = ShortWriter()
        with mock.patch("socket.create_connection", return_value=video_sock):
            with VideoStream.open("127.0.0.1") as stream:
                stream.write_annexb(writer)
        self.assertEqual(bytes(writer.buf), payload)

    def test_payload_timeout_closes_stream(self):
        class TimeoutPayloadSocket(ChunkedVideoSocket):
            def recv(self, size):
                if self.chunks:
                    return super().recv(size)
                raise socket.timeout("timed out")

        header_only = make_frame(b"12345678")[:32]
        video_sock = TimeoutPayloadSocket([
            b"0;;video/h264;;1;;32;;590;;1280;;30;;1;;0\r\n",
            header_only,
        ])
        with mock.patch("socket.create_connection", return_value=video_sock):
            stream = VideoStream.open("127.0.0.1")
            with self.assertRaises(socket.timeout):
                stream.read_frame()
            self.assertTrue(video_sock.closed)
            self.assertIsNone(stream.read_frame())


if __name__ == "__main__":
    unittest.main()
