"""One log format for the headless server and the tray utility.

The server writes complete lines to stdout: "2026-12-25 21:04:05 INFO    message".
In a terminal you read them directly; the tray utility reads the same lines through a pipe.
"""

import logging
import os
import re
import sys

log = logging.getLogger("glassrip")

LINE = re.compile(r"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) (DEBUG|INFO|WARNING|ERROR|CRITICAL)\s+(.*)$")
ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
_ERROR = re.compile(r"\bERROR\b|Traceback \(most recent|^\w*(Error|Exception)\b|\w+Error:")
_WARNING = re.compile(r"\bWARN(ING)?\b", re.I)


# Windows: the server and the tools it starts run above Normal priority by default, so a game or a large
# download competing for the processor delays a song less. It doesn't make the network faster.
# RIP_PRIORITY chooses normal, abovenormal (default) or high; none needs administrator rights, and
# Windows doesn't pass the priority on to a program's own children (FFmpeg under yt-dlp stays Normal).
PRIORITIES = {"normal": 0x00000020, "abovenormal": 0x00008000, "high": 0x00000080}
PRIORITY_NAMES = {"normal": "Normal", "abovenormal": "Above Normal", "high": "High"}


def priority_level(value=None):
    value = str(value if value is not None else os.environ.get("RIP_PRIORITY", "")).lower()
    value = value.replace(" ", "").replace("_", "").replace("-", "")
    return value if value in PRIORITIES else "abovenormal"


PRIORITY = priority_level()
PRIORITY_NAME = PRIORITY_NAMES[PRIORITY]
PRIORITY_FLAG = PRIORITIES[PRIORITY] if os.name == "nt" and PRIORITY != "normal" else 0


def raise_priority():
    """Put this process at the chosen priority (Windows); returns True when it changed."""
    if not PRIORITY_FLAG:
        return False
    try:
        import ctypes
        kernel = ctypes.windll.kernel32
        kernel.GetCurrentProcess.restype = ctypes.c_void_p  # a 64-bit handle; ctypes would cut it to 32 bits
        kernel.SetPriorityClass.argtypes = (ctypes.c_void_p, ctypes.c_uint32)
        return bool(kernel.SetPriorityClass(kernel.GetCurrentProcess(), PRIORITY_FLAG))
    except (AttributeError, OSError):
        return False


class LineFormatter(logging.Formatter):
    """Prefixes every line, so tracebacks stay parseable, and hides the secrets."""

    def __init__(self, *secrets):
        super().__init__()
        self.secrets = secrets

    def format(self, record):
        text = record.getMessage()
        if record.exc_info:
            text += "\n" + self.formatException(record.exc_info)
        prefix = f"{self.formatTime(record, '%Y-%m-%d %H:%M:%S')} {record.levelname:<7} "
        return "\n".join(prefix + line for line in redact(text, *self.secrets).splitlines() or [""])


_HIDDEN = set()  # secrets that became known while running, such as a source's key


def hide(secret):
    """Hides this text in every log line from now on."""
    if secret:
        _HIDDEN.add(secret)


def redact(text, *secrets):
    for secret in sorted((*secrets, *_HIDDEN), key=lambda s: -len(s or "")):  # longest first: one can contain another
        if secret:
            text = text.replace(secret, "***")
    return text


def severity(line):
    """Severity of a raw line printed by yt-dlp, SpotDL, FFmpeg, pip or a crashing Python."""
    if _ERROR.search(line):
        return logging.ERROR
    return logging.WARNING if _WARNING.search(line) else logging.INFO


def setup(*secrets):
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", errors="replace", line_buffering=True)
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(LineFormatter(*secrets))
    log.handlers[:] = [handler]
    log.setLevel(logging.INFO)
    log.propagate = False
