"""An optional folder of lossless music the user already has: FLAC files, and ALAC in M4A files.

Off until RIP_MUSIC_FOLDER names a folder. The folder is only read: files are never changed, moved or
deleted. A background scan reads each file's tags; a song the app plays is matched to a file by ISRC, or by
title, artist, version and length, and only when the match is clear. The server then makes an ALAC copy of
that file in its own prepared-audio cache, kept apart from the song's ordinary AAC or Opus copy.
"""

import os
import threading
import time
from pathlib import Path

import media

EXTENSIONS = {".flac", ".m4a"}
DURATION_TOLERANCE = 3.0  # seconds between the song's length and the file's


def _first(tags, *names):
    for name in names:
        value = tags.get(name) if tags is not None else None
        if isinstance(value, (list, tuple)):
            value = value[0] if value else None
        if isinstance(value, bytes):
            value = value.decode("utf-8", "replace")
        if value is not None and str(value).strip():
            return str(value).strip()
    return None


def read_file(path):
    """One file's details, or None if it isn't lossless audio this understands. Never raises."""
    try:
        if path.suffix.lower() == ".flac":
            from mutagen.flac import FLAC
            audio = FLAC(path)
            tags = audio.tags or {}
            title, artist = _first(tags, "title"), _first(tags, "artist", "albumartist")
            album, isrc = _first(tags, "album"), _first(tags, "isrc")
            codec, bits = "flac", getattr(audio.info, "bits_per_sample", None)
        else:
            from mutagen.mp4 import MP4
            audio = MP4(path)
            if (audio.info.codec or "").lower() != "alac":
                return None  # AAC in M4A isn't lossless
            tags = audio.tags or {}
            title, artist = _first(tags, "\xa9nam"), _first(tags, "\xa9ART", "aART")
            album, isrc = _first(tags, "\xa9alb"), _first(tags, "----:com.apple.iTunes:ISRC")
            codec, bits = "alac", getattr(audio.info, "bits_per_sample", None)
    except Exception:
        return None
    if not title:
        title = path.stem.split(" - ", 1)[-1]
        if not artist and " - " in path.stem:
            artist = path.stem.split(" - ", 1)[0]
    return {"path": str(path), "title": title, "artist": artist or "", "album": album, "isrc": (isrc or "").upper() or None,
            "duration": round(float(audio.info.length or 0), 2) or None, "codec": codec, "bits": bits,
            "rate": getattr(audio.info, "sample_rate", None)}


def _names(text):
    return " " + media.comparable(text) + " "


def matches(entry, track):
    """True when the file is clearly this recording: same ISRC, or the same title, version, an artist in
    common and the same length (within DURATION_TOLERANCE seconds, when the song's length is known)."""
    isrc = (track.get("isrc") or "").upper()
    if isrc and entry.get("isrc"):
        return isrc == entry["isrc"]
    title = track.get("title") or ""
    if not title or media.comparable(media.base_title(title)) != media.comparable(media.base_title(entry["title"])):
        return False
    if media.version_words(title) != media.version_words(entry["title"]):
        return False
    artists = [media.comparable(a) for a in (track.get("artists") or []) if media.comparable(a)]
    have = _names(entry.get("artist"))
    if not artists or not any(f" {a} " in have for a in artists):
        return False
    length = track.get("duration")
    if length and entry.get("duration"):
        return abs(float(length) - entry["duration"]) <= DURATION_TOLERANCE
    return not length  # a file without a length only matches a song without one


class MusicFolder:
    def __init__(self, folder):
        self.root = Path(folder).expanduser() if folder else None
        self.entries = []
        self.lock = threading.Lock()
        self.scanning = False
        self.scanned_at = None
        self.error = None
        self.stop = threading.Event()

    @property
    def enabled(self):
        return self.root is not None

    def status(self):
        with self.lock:
            return {"enabled": self.enabled, "folder": str(self.root) if self.root else None, "tracks": len(self.entries),
                    "scanning": self.scanning, "scannedAt": self.scanned_at, "error": self.error}

    def start_scan(self):
        """Scans in the background. Returns False when there is no folder or a scan is already running."""
        with self.lock:
            if not self.enabled or self.scanning:
                return False
            self.scanning = True
        threading.Thread(target=self._scan, daemon=True, name="music folder scan").start()
        return True

    def _scan(self):
        started, found, error = time.monotonic(), [], None
        try:
            if not self.root.is_dir():
                error = f"The music folder {self.root} doesn't exist or isn't a folder."
            else:
                for folder, _, files in os.walk(self.root):
                    if self.stop.is_set():
                        break
                    for name in files:
                        if Path(name).suffix.lower() in EXTENSIONS and not name.startswith("."):
                            entry = read_file(Path(folder) / name)
                            if entry:
                                found.append(entry)
        except OSError as exc:
            error = f"The music folder couldn't be read: {exc}"
        with self.lock:
            if error is None or not self.entries:
                self.entries = found if error is None else []
            self.scanning, self.scanned_at, self.error = False, time.time(), error
        if error:
            media.warn(f"music folder: {error}")
        else:
            media.log(f"music folder: {len(found)} lossless file(s) found in {time.monotonic() - started:.1f}s")

    def find(self, track):
        """The best matching file for a track (its details), or None. Closest length wins among matches."""
        if not track:
            return None
        with self.lock:
            found = [e for e in self.entries if matches(e, track)]
        if not found:
            return None
        length = track.get("duration") or 0
        return min(found, key=lambda e: abs((e.get("duration") or 0) - float(length)))


def describe(entry):
    """Like "FLAC 24-bit / 96 kHz"."""
    bits = f"{entry['bits']}-bit" if entry.get("bits") else None
    rate = f"{entry['rate'] / 1000:g} kHz" if entry.get("rate") else None
    return " ".join(filter(None, [entry["codec"].upper(), " / ".join(filter(None, [bits, rate]))]))
