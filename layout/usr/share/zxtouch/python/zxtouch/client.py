import base64
import binascii
import time
import socket
from operator import index
from zxtouch import tasktypes
from zxtouch import datahandler
from zxtouch import kbdtasktypes
from zxtouch import deviceinfotasktypes
from zxtouch import colorsearchtasktypes


class zxtouch:
    def __init__(self, ip):
        self.s = socket.socket()
        self._recv_buffer = bytearray()
        self.s.connect((str(ip), 6000))
        time.sleep(0.1)

    def _recv_line(self):
        """Receive one CRLF-terminated protocol line without losing extra bytes."""
        delimiter = b"\r\n"
        while True:
            delimiter_index = self._recv_buffer.find(delimiter)
            if delimiter_index >= 0:
                line_end = delimiter_index + len(delimiter)
                line = bytes(self._recv_buffer[:line_end])
                del self._recv_buffer[:line_end]
                return line

            chunk = self.s.recv(4096)
            if not chunk:
                raise ConnectionError("ZXTouch connection closed before a complete response header was received")
            self._recv_buffer.extend(chunk)
            if len(self._recv_buffer) > 1024 * 1024:
                raise RuntimeError("ZXTouch response header exceeds 1 MiB")

    def _recv_exact(self, size):
        """Receive exactly size bytes, preserving any following response bytes."""
        if size < 0:
            raise ValueError("size must not be negative")

        while len(self._recv_buffer) < size:
            remaining = size - len(self._recv_buffer)
            chunk = self.s.recv(remaining)
            if not chunk:
                raise ConnectionError(
                    "ZXTouch connection closed after {}/{} screenshot bytes".format(
                        len(self._recv_buffer), size
                    )
                )
            self._recv_buffer.extend(chunk)

        data = bytes(self._recv_buffer[:size])
        del self._recv_buffer[:size]
        return data

    def _recv_response(self):
        return datahandler.decode_socket_data(self._recv_line())

    def screenshot(self) -> bytes:
        """Return the current screen as JPEG bytes at its rendered size and orientation."""
        self.s.sendall(datahandler.format_socket_data(tasktypes.TASK_SCREENSHOT))

        header = self._recv_line()[:-2]
        fields = header.split(b";;")
        if not fields or fields[0] != b"0":
            error_message = "Unknown screenshot error"
            if len(fields) >= 2 and fields[1]:
                error_message = fields[1].decode("utf-8", errors="replace")
            raise RuntimeError("ZXTouch screenshot failed: {}".format(error_message))

        if len(fields) != 3:
            raise RuntimeError("Malformed ZXTouch screenshot response header")

        try:
            content_type = fields[1].decode("ascii")
            content_length = int(fields[2].decode("ascii"))
        except (UnicodeDecodeError, ValueError) as error:
            raise RuntimeError("Malformed ZXTouch screenshot response header") from error

        if content_type != "image/jpeg":
            raise RuntimeError("Unexpected ZXTouch screenshot content type: {}".format(content_type))
        if content_length <= 0:
            raise RuntimeError("Invalid ZXTouch screenshot content length: {}".format(content_length))

        return self._recv_exact(content_length)

    def touch(self, type, finger_index, x, y):
        """Send one touch in pixels from the top-left of the current screen image."""
        self.touch_with_list([{"type": type, "finger_index": finger_index, "x": x, "y": y}])

    def touch_with_list(self, touch_list: list):
        """Send simultaneous touches in the same coordinates as screenshot() and ocr()."""
        if not 1 <= len(touch_list) <= 9:
            raise ValueError("A touch packet must contain 1 to 9 events")

        events = []
        for event in touch_list:
            touch_type = index(event["type"])
            finger_index = index(event["finger_index"])
            if touch_type not in (0, 1, 2):
                raise ValueError("Touch type must be TOUCH_UP, TOUCH_DOWN, or TOUCH_MOVE")
            if not 0 <= finger_index <= 19:
                raise ValueError("Touch index must be between 0 and 19")
            x, y = float(event["x"]), float(event["y"])
            if not (0 <= x < 10000 and 0 <= y < 10000):
                raise ValueError("Touch coordinates must be between 0 and 10000 pixels (exclusive)")

            events.append("{:d}{:02d}{:05d}{:05d}".format(
                touch_type, finger_index, int(x * 10), int(y * 10)
            ))

        payload = str(len(events)) + "".join(events)
        self.s.sendall(datahandler.format_socket_data(tasktypes.TASK_PERFORM_TOUCH, payload))

    def switch_to_app(self, bundle_identifier):
        """Bring an application to foreground

        :param bundle_identifier: the bundle identifier of the application
        :return: Result tuple

        The format of the result tuple:
        result_tuple[0]: True if no error happens when executing the command on your device. False otherwise
        result_tuple[1]: error info if result_tuple[0] == False. Otherwise ""
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_PROCESS_BRING_FOREGROUND, bundle_identifier))
        return self._recv_response()

    def show_alert_box(self, title, content, duration):
        """Show alert box on device

        Args:
            title: title of the alert box
            content: content of the alert box
            duration: the time the alert box shows before disappear

        Returns:
            Result tuple: (success?, error_message/return value)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_SHOW_ALERT_BOX, title, content, duration))
        return self._recv_response()

    def run_shell_command(self, command, decode=True):
        """Run a shell command on the device and capture its exit code and output.

        :param command: command to pass to `sh -c`
        :param decode: if True (default), decode stdout/stderr as UTF-8 strings;
                       if False, return raw bytes
        :return: Result tuple:
                 (True, {"exit_code": int | None, "stdout": str | bytes, "stderr": str | bytes})
                 or (False, error_message) on spawn/timeout/protocol failure.
        """
        if not isinstance(command, str):
            command = str(command)
        if "\r\n" in command or "\x00" in command:
            raise ValueError("Shell command must not contain CRLF or NUL bytes")

        self.s.sendall(datahandler.format_socket_data(tasktypes.TASK_RUN_SHELL, command))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]

        fields = result[1]
        empty = "" if decode else b""
        if not fields:
            return True, {"exit_code": None, "stdout": empty, "stderr": empty}

        if len(fields) < 3:
            raise RuntimeError("Malformed ZXTouch shell response header")

        try:
            exit_code = int(fields[0])
            stdout_bytes = base64.b64decode(fields[1].encode("ascii"), validate=True)
            stderr_bytes = base64.b64decode(fields[2].encode("ascii"), validate=True)
        except (ValueError, UnicodeEncodeError, binascii.Error) as error:
            raise RuntimeError("Malformed ZXTouch shell response payload") from error

        if decode:
            stdout_value = stdout_bytes.decode("utf-8", errors="replace")
            stderr_value = stderr_bytes.decode("utf-8", errors="replace")
        else:
            stdout_value = stdout_bytes
            stderr_value = stderr_bytes

        return True, {
            "exit_code": exit_code,
            "stdout": stdout_value,
            "stderr": stderr_value,
        }

    def prompt_input(self, title="ZXTouch", message="", placeholder="", default_value=""):
        """Ask the user for text using a native alert.

        Returns:
            Result tuple: (success?, entered_text/error_message)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_PROMPT_INPUT, title, message, placeholder, default_value))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]
        return True, result[1][0] if len(result[1]) else ""

    def start_touch_recording(self):
        """Start recording touch events

        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_TOUCH_RECORDING_START))
        return self._recv_response()

    def stop_touch_recording(self):
        """Stop recording touch events

        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_TOUCH_RECORDING_STOP))
        return self._recv_response()

    def accurate_usleep(self, microseconds):
        """Don't know why, but python on ios will not sleep accurately sometimes. So you can use this to sleep

        :param microseconds: microseconds to sleep
        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_USLEEP, microseconds))
        return self._recv_response()

    def play_script(self, script_absolute_path):
        """Play a script

        :param script_absolute_path: the absolute path of the script
        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_PLAY_SCRIPT, script_absolute_path))
        return self._recv_response()

    def force_stop_script_play(self):
        """Force stopping playing current script"""
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_PLAY_SCRIPT_FORCE_STOP))
        return self._recv_response()

    def image_match(self, template_path, acceptable_value=0.8, max_try_times=2, scaleRation=0.8):
        """Get the coordinate of a image

        :param template_path: template path on your ios device
        :param acceptable_value: for a successful match, the acceptable value
        :param max_try_times: how many times you want to try with different size of the template
        :param scaleRation: for each time you try, what the template size should be

        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_TEMPLATE_MATCH, template_path, max_try_times,
                                                   acceptable_value, scaleRation))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]

        return True, {"x": result[1][0], "y": result[1][1], "width": result[1][2], "height": result[1][3]}

    def show_toast(self, toast_type, content, duration, position=0, fontSize=0):
        """Show toast on ios device

        :param type: type of the toast.
        :param content: content of the toast
        :param duration: duration of the toast
        :param position: position of the toast. 0 for top, 1 for bottom
        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_SHOW_TOAST, toast_type, content, duration, position,
                                                   fontSize))
        return self._recv_response()

    def pick_color(self, x, y):
        """Get the rgb value from the screen. The format returned is (red, green, blue)

        :param x: x coordinate of the point on the screen
        :param y: y coordinate of the point on the screen
        :return: Result tuple: (success?, error_message/dictionary that stores the result)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_COLOR_PICKER, x, y))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]

        return True, {"red": result[1][0], "green": result[1][1], "blue": result[1][2]}

    def search_color(self, region, red_min, red_max, green_min, green_max, blue_min, blue_max, pixel_to_skip = 0):
        """Search color from a region

        Args:
            region: a tuple containing start_x, start_y, width, height of the region to search. Format: (x, y, width, height)
            red_min: min value of the red color of the point to search.
            red_max: max value of the red color of the point to search.
            green_min: min value of the green color of the point to search.
            green_max: max value of the green color of the point to search.
            blue_min: min value of the blue color of the point to search.
            blue_max: max value of the blue color of the point to search.
            pixel_to_skip: how many pixel to skip when searching.
                            For example, if the value is 1, and the start point is (0,0). Then it will only search for (0, 0), (0, 2), (0, 4) .... (2, 0), (2, 2)
                            For example, if the value is 2, and the start point is (0,0). Then it will only search for (0, 0), (0, 3), (0, 5) .... (3, 0), (3, 2)

        Returns:
            Result tuple: (success?, error_message/return value)

            if the operation successes, the return value will be an array of texts in the region.
        """
        if len(region) != 4:
            raise RuntimeError("The format of the region should be (x, y, width, height)")
            return

        self.s.send(datahandler.format_socket_data(tasktypes.TASK_COLOR_SEARCHER, colorsearchtasktypes.SEARCH_RGB_SINGLE_POINT, region[0], region[1], region[2], region[3], red_min, red_max, green_min, green_max, blue_min, blue_max, pixel_to_skip))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]

        return True, {"x": result[1][0], "y": result[1][1], "red": result[1][2], "green": result[1][3], "blue": result[1][4]}



    def show_keyboard(self):
        """Show the keyboard

        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.send(
            datahandler.format_socket_data(tasktypes.TASK_KEYBOARDIMPL, kbdtasktypes.KEYBOARD_VIRTUAL_KEYBOARD, 2))
        return self._recv_response()

    def hide_keyboard(self):
        """hide the keyboard

        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.send(
            datahandler.format_socket_data(tasktypes.TASK_KEYBOARDIMPL, kbdtasktypes.KEYBOARD_VIRTUAL_KEYBOARD, 1))
        return self._recv_response()

    def paste_from_clipboard(self):
        """paste text from clip board

        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.send(
            datahandler.format_socket_data(tasktypes.TASK_KEYBOARDIMPL, kbdtasktypes.KEYBOARD_PASTE_FROM_CLIPBOARD))
        return self._recv_response()

    def get_text_from_clipboard(self):
        """Get text from clip board

        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.send(
            datahandler.format_socket_data(tasktypes.TASK_KEYBOARDIMPL, kbdtasktypes.KEYBOARD_GET_TEXT_FROM_CLIPBOARD))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]
        return True, result[1][0]

    def set_clipboard_text(self, text):
        """Set clipboard text

        :param text: text to set
        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.send(
            datahandler.format_socket_data(tasktypes.TASK_KEYBOARDIMPL, kbdtasktypes.KEYBOARD_SAVE_TEXT_TO_CLIPBOARD, text))
        return self._recv_response()

    def insert_text(self, text):
        """Insert text into the text field

        :param text: text to insert
        :return: Result tuple: (success?, error_message)
        """
        if not text:
            return True, ""

        i = 0
        n = len(text)
        while i < n:
            if text[i] == "\b":
                start = i
                while i < n and text[i] == "\b":
                    i += 1
                count = i - start
                self.s.send(
                    datahandler.format_socket_data(tasktypes.TASK_KEYBOARDIMPL, kbdtasktypes.KEYBOARD_DELETE_CHARACTERS,
                                                   count))
            else:
                start = i
                while i < n and text[i] != "\b":
                    i += 1
                chunk = text[start:i]
                self.s.send(
                    datahandler.format_socket_data(tasktypes.TASK_KEYBOARDIMPL, kbdtasktypes.KEYBOARD_INSERT_TEXT,
                                                   chunk))
            result = self._recv_response()
            if not result[0]:
                return False, result[1]
        return True, ""


    def move_cursor(self, offset):
        """Move the cursor on the text field

        :param offset: the related position you want to move. To move left, offset should be negative. For moving right, it should be positive.
        :return:
        """
        self.s.send(
            datahandler.format_socket_data(tasktypes.TASK_KEYBOARDIMPL, kbdtasktypes.KEYBOARD_MOVE_CURSOR, offset))
        return self._recv_response()

    def get_screen_size(self):
        """Get the rendered screen image size in pixels in its current orientation

        :return: Result tuple: (success?, error_message/dictionary that stores the result)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_GET_DEVICE_INFO,
                                                   deviceinfotasktypes.DEVICE_INFO_TASK_GET_SCREEN_SIZE))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]
        return True, {"width": result[1][0], "height": result[1][1]}

    def get_screen_orientation(self):
        """Get orientation of the screen

        :return: Result tuple: (success?, error_message/screen orientation(str, can be convert to int))
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_GET_DEVICE_INFO,
                                                   deviceinfotasktypes.DEVICE_INFO_TASK_GET_SCREEN_ORIENTATION))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]
        return True, result[1][0]

    def get_screen_scale(self):
        """Get screen scale

        :return: Result tuple: (success?, error_message/screen scale(str, can be convert to int))
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_GET_DEVICE_INFO,
                                                   deviceinfotasktypes.DEVICE_INFO_TASK_GET_SCREEN_SCALE))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]
        return True, result[1][0]

    def get_device_info(self):
        """Get information of the device

        :return: Result tuple: (success?, error_message/dictionary that stores device information)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_GET_DEVICE_INFO,
                                                   deviceinfotasktypes.DEVICE_INFO_TASK_GET_DEVICE_INFO))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]
        return True, {"name": result[1][0], "system_name": result[1][1], "system_version": result[1][2],
                      "model": result[1][3], "identifier_for_vendor": result[1][4]}

    def get_battery_info(self):
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_GET_DEVICE_INFO,
                                                   deviceinfotasktypes.DEVICE_INFO_TASK_GET_BATTERY_INFO))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]
        battery_state_return = int(result[1][0])
        battery_state_list = ["Unknown", "Unplugged", "Charging", "Full"]

        return True, {"battery_state": result[1][0], "battery_level": str(int(float(result[1][1]))),
                      "battery_state_string": battery_state_list[battery_state_return]}  # state: 0 unknown, 1 unplegged, 2 charging, 3 full

    def ocr(self, region, custom_words=[], minimum_height="", recognition_level=0, languages=[], auto_correct=0, debug_image_path=""):
        """Get text and its bounds in the same pixel coordinates as screenshot() and touch()

        Args:
            region: (x, y, width, height) in screen image pixels. Use (0, 0, 0, 0) for the full screen.
            custom_words: an array of strings to supplement the recognized languages at the word recognition stage.
            minimum_height: the minimum height of the text expected to be recognized, relative to the image height. The default value is 1/32
            recognition_level: a value that determines whether the request prioritizes accuracy or speed in text recognition. 0 means accurate. 1 means faster.
            languages: an array of languages to detect, in priority order.  Default: english. Use get_supported_ocr_languages() to get the language list.
            auto_correct: whether ocr engine applies language correction during the recognition process. 0 means no, 1 means yes
            debug_image_path: debug image path. If you DONT want the ocr engine to output the debug image, leave it blank

        Returns:
            Result tuple: (success?, error_message/return value)

            if the operation successes, the return value will be an array of texts in the region.
        """
        if len(region) != 4:
            raise RuntimeError("The format of the region should be (x, y, width, height)")
            return

        rect_data = ",,".join(map(str, region))
        custom_words_data = ",,".join(map(str, custom_words))
        languages_data = ",,".join(map(str, languages))

        self.s.send(datahandler.format_socket_data(tasktypes.TASK_TEXT_RECOGNIZER,
                                                   1, rect_data, custom_words_data, minimum_height, recognition_level,
                                                   languages_data, auto_correct, debug_image_path))

        result = self._recv_response()
        if not result[0]:
            return False, result[1]

        string_info_list = []
        raw_info_list = result[1]
        for raw_info in raw_info_list:
            if not raw_info:
                continue
            single_string_info = raw_info.split(",,")
            temp_dict = {"text": single_string_info[0], "x": single_string_info[1], "y": single_string_info[2],
                         "width": single_string_info[3], "height": single_string_info[4]}
            string_info_list.append(temp_dict)

        return True, string_info_list

    def get_supported_ocr_languages(self, recognition_level):
        """Get languages that can be recognized by ocr

        Args:
            recognition_level: a value that determines whether the request prioritizes accuracy or speed in text recognition. 0 means accurate. 1 means faster.

        Returns:
            Result tuple: (success?, error_message/return value)

            if the operation successes, the return value will be an array of available languages .
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_TEXT_RECOGNIZER,
                                                   2, recognition_level))

        result = self._recv_response()
        if not result[0]:
            return False, result[1]

        return True, result[1]

    def disconnect(self):
        self.s.close()
