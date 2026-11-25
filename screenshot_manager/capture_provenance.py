"""Read ShotSense capture attribution from the file that entered the watcher."""
import ctypes
import os
import plistlib
import stat
import uuid


def apply_capture_context(trace, path, expected, state):
    if state == "historical":
        return trace
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC)
        try:
            current = os.fstat(descriptor)
            if not stat.S_ISREG(current.st_mode) or (
                current.st_dev, current.st_ino, current.st_size, current.st_mtime_ns
            ) != (expected.st_dev, expected.st_ino, expected.st_size, expected.st_mtime_ns):
                return trace
            get = ctypes.CDLL("/usr/lib/libSystem.B.dylib").fgetxattr
            get.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t,
                            ctypes.c_uint32, ctypes.c_int]
            get.restype = ctypes.c_ssize_t
            key = b"local.shotsense.capture"
            size = get(descriptor, key, None, 0, 0, 0)
            if not 0 < size <= 4096:
                return trace
            data = ctypes.create_string_buffer(size)
            if get(descriptor, key, data, size, 0, 0) != size:
                return trace
            metadata = plistlib.loads(data.raw)
        finally:
            os.close(descriptor)
        if not isinstance(metadata, dict):
            return trace
        capture_id = str(uuid.UUID(metadata["captureID"]))
        attribution = metadata["attribution"]
        if attribution not in ("verified-window-owner", "inferred-foreground", "unknown"):
            return trace
        trace = dict(trace, shotsense_capture_id=capture_id, shotsense_attribution=attribution)
        app = metadata.get("sourceApp")
        if (attribution != "unknown" and isinstance(app, str) and 0 < len(app) <= 128
                and app.isprintable() and app.strip() and app.casefold() != "unknown"):
            trace.update(chosen_app=app, chosen_source="shotsense-capture",
                         reason="ShotSense sampled the application when capture started or verified the window owner")
        return trace
    except (OSError, KeyError, TypeError, ValueError, AttributeError, OverflowError, plistlib.InvalidFileException):
        return trace
