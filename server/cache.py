"""Streaming helpers for the GlassRip server: stable track keys, the prepared-audio cache,
HTTP byte ranges and an MP4 "faststart" rewrite so audio can play while it is still arriving.

Nothing here touches the network or starts processes, so it is easy to test.
"""

import hashlib
import json
import os
import re
import shutil
import struct
import sys
import threading
import time
from pathlib import Path
from urllib.parse import parse_qsl, urlencode, urlsplit

YOUTUBE_ID = re.compile(r"^[A-Za-z0-9_-]{11}$")
SPOTIFY_ID = re.compile(r"^[A-Za-z0-9]{22}$")
KEY = re.compile(r"^(?:ll-|hs-)?(?:yt-[A-Za-z0-9_-]{11}|sp-[A-Za-z0-9]{22}|js-[A-Za-z0-9_-]{4,32}|url-[0-9a-f]{24})$")
TRACKING_PARAMS = {"si", "feature", "pp", "t", "start", "list", "index", "ab_channel"}

# ---------------------------------------------------------------- track keys


def youtube_id(url):
    """The video ID of a youtube.com, music.youtube.com, m.youtube.com or youtu.be link, or None."""
    parts = urlsplit(url)
    host = (parts.hostname or "").lower()
    segments = [s for s in parts.path.split("/") if s]
    candidate = None
    if host == "youtu.be":
        candidate = segments[0] if segments else None
    elif host == "youtube.com" or host.endswith(".youtube.com") or host.endswith("youtube-nocookie.com"):
        query = dict(parse_qsl(parts.query))
        if "v" in query:
            candidate = query["v"]
        elif len(segments) >= 2 and segments[0] in ("shorts", "live", "embed", "v"):
            candidate = segments[1]
    return candidate if candidate and YOUTUBE_ID.match(candidate) else None


def normalized_url(url):
    parts = urlsplit(url.strip())
    query = sorted((k, v) for k, v in parse_qsl(parts.query) if k not in TRACKING_PARAMS and not k.startswith("utm_"))
    return f"{(parts.hostname or '').lower()}{parts.path.rstrip('/')}?{urlencode(query)}"


def track_key(tool, url):
    """A stable cache key: the provider's own track ID when there is one, otherwise a hash of the cleaned URL.

    YouTube and YouTube Music links to the same video share one key, because they are the same audio.
    """
    if tool == "spotdl":
        candidate = url.rstrip("/").rsplit("/", 1)[-1]
        if SPOTIFY_ID.match(candidate):
            return "sp-" + candidate
    elif tool == "yt-dlp":
        video = youtube_id(url)
        if video:
            return "yt-" + video
    return "url-" + hashlib.sha256(normalized_url(url).encode()).hexdigest()[:24]


# ---------------------------------------------------------------- byte ranges

class Unsatisfiable(Exception):
    """The Range header asks only for bytes past the end of the file (HTTP 416)."""


def parse_range(header, size):
    """(first, last) byte positions, inclusive, for a single `bytes=` range; None means send the whole file.

    Several ranges, other units or malformed headers are ignored, which RFC 9110 allows.
    """
    if not header:
        return None
    match = re.fullmatch(r"\s*bytes\s*=\s*(\d*)\s*-\s*(\d*)\s*", header)
    if not match or match.groups() == ("", ""):
        return None
    first, last = match.groups()
    if first == "":  # suffix: the final N bytes
        count = int(last)
        if count == 0 or size == 0:
            raise Unsatisfiable()
        return max(0, size - count), size - 1
    first = int(first)
    if last and int(last) < first:
        return None
    if first >= size:
        raise Unsatisfiable()
    return first, min(int(last), size - 1) if last else size - 1


# ---------------------------------------------------------------- MP4 faststart

def _boxes(read, start, end):
    """Yields (type, position, size, header size) for the boxes between start and end."""
    pos = start
    while pos + 8 <= end:
        head = read(pos, 16)
        size, kind = struct.unpack(">I4s", head[:8])
        header = 8
        if size == 1:
            size, header = struct.unpack(">Q", head[8:16])[0], 16
        elif size == 0:
            size = end - pos
        if size < header or pos + size > end:
            raise ValueError(f"malformed MP4 box {kind!r} at {pos}")
        yield kind, pos, size, header
        pos += size


def top_level_boxes(path):
    path = Path(path)
    size = path.stat().st_size
    with path.open("rb") as f:
        def read(pos, count):
            f.seek(pos)
            return f.read(count)
        return list(_boxes(read, 0, size))


def is_progressive(path):
    """True when the MP4 index (moov) comes before the audio (mdat), so playback can start early."""
    kinds = [kind for kind, *_ in top_level_boxes(path)]
    if b"moof" in kinds:  # fragmented MP4 is progressive by design
        return True
    return b"moov" in kinds and b"mdat" in kinds and kinds.index(b"moov") < kinds.index(b"mdat")


def _shift_chunk_offsets(moov, header, shift):
    """Rewrites the stco/co64 chunk offsets inside a moov box held in memory."""
    def read(pos, count):
        return bytes(moov[pos:pos + count])

    def walk(start, end):
        for kind, pos, size, head in _boxes(read, start, end):
            body = pos + head
            if kind in (b"trak", b"mdia", b"minf", b"stbl"):
                walk(body, pos + size)
            elif kind in (b"stco", b"co64"):
                width, fmt = (4, ">I") if kind == b"stco" else (8, ">Q")
                count = struct.unpack_from(">I", moov, body + 4)[0]
                if body + 8 + count * width > pos + size:
                    raise ValueError("chunk offset table is truncated")
                for i in range(count):
                    at = body + 8 + i * width
                    value = shift(struct.unpack_from(fmt, moov, at)[0])
                    if width == 4 and value > 0xFFFFFFFF:
                        raise OverflowError("file too large for a 32-bit chunk offset table")
                    struct.pack_into(fmt, moov, at, value)

    walk(header, len(moov))


def faststart(path):
    """Moves the moov box in front of the audio data, like FFmpeg's -movflags +faststart, without re-encoding.

    Tags, artwork and lyrics live inside moov and move with it unchanged. Returns True if the file changed.
    """
    path = Path(path)
    boxes = top_level_boxes(path)
    kinds = [kind for kind, *_ in boxes]
    if b"moof" in kinds or b"moov" not in kinds or b"mdat" not in kinds:
        return False
    _, moov_pos, moov_size, _ = next(b for b in boxes if b[0] == b"moov")
    mdat_pos = next(b for b in boxes if b[0] == b"mdat")[1]
    if moov_pos < mdat_pos:
        return False
    with path.open("rb") as f:
        f.seek(moov_pos)
        moov = bytearray(f.read(moov_size))
    header = 16 if struct.unpack_from(">I", moov, 0)[0] == 1 else 8
    # Everything from the first mdat up to the old moov position moves forward by moov's size.
    _shift_chunk_offsets(moov, header, lambda o: o + moov_size if mdat_pos <= o < moov_pos else o)
    temp = path.with_name(path.name + ".faststart")
    try:
        with path.open("rb") as src, temp.open("wb") as out:
            def copy(pos, size):
                src.seek(pos)
                remaining = size
                while remaining:
                    chunk = src.read(min(remaining, 1 << 20))
                    if not chunk:
                        raise ValueError("file ended early")
                    out.write(chunk)
                    remaining -= len(chunk)
            for kind, pos, size, _ in boxes:
                if pos < mdat_pos:
                    copy(pos, size)
            out.write(moov)
            for kind, pos, size, _ in boxes:
                if pos >= mdat_pos and kind != b"moov":
                    copy(pos, size)
        os.replace(temp, path)
    finally:
        if temp.exists():
            temp.unlink()
    return True


# ---------------------------------------------------------------- prepared-audio cache

def default_dir():
    if os.environ.get("RIP_CACHE_DIR"):
        return Path(os.environ["RIP_CACHE_DIR"]).expanduser()
    if os.name == "nt":
        return Path(os.environ.get("LOCALAPPDATA") or Path.home() / "AppData" / "Local") / "GlassRip" / "prepared"
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Caches" / "GlassRip" / "prepared"
    return Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "glassrip" / "prepared"


def default_limit():
    try:
        return max(50, int(os.environ.get("RIP_CACHE_MB", "2048"))) * 1024 * 1024
    except ValueError:
        return 2048 * 1024 * 1024


def file_digest(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


class Cache:
    """Prepared audio on the computer, one `<stem>.<ext>` plus `<stem>.json` per track.

    The stem is a hash of the key, because YouTube and Spotify IDs are case-sensitive and
    Windows file names are not. A track counts as cached only when both files exist; the JSON
    is written last, and a cached audio file is never modified afterwards.
    """

    def __init__(self, root, limit_bytes):
        self.root = Path(root)
        self.limit = limit_bytes
        self.lock = threading.Lock()

    @staticmethod
    def stem(key):
        return hashlib.sha1(key.encode()).hexdigest()[:24]

    def meta_path(self, key):
        return self.root / f"{self.stem(key)}.json"

    def audio_path(self, meta):
        return self.root / meta["file"]

    def get(self, key):
        """The stored metadata for a complete cached track, or None."""
        try:
            meta = json.loads(self.meta_path(key).read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return None
        if not isinstance(meta, dict) or meta.get("key") != key or not isinstance(meta.get("file"), str):
            return None
        if "/" in meta["file"] or "\\" in meta["file"] or not self.audio_path(meta).is_file():
            return None
        return meta

    def put(self, key, audio, meta):
        """Copies finished audio into the cache, then writes its metadata. Returns the stored metadata."""
        self.root.mkdir(parents=True, exist_ok=True)
        ext = Path(audio).suffix.lower() or ".m4a"
        target = self.root / f"{self.stem(key)}{ext}"
        temp = target.with_name(target.name + ".tmp")
        shutil.copyfile(audio, temp)
        os.replace(temp, target)
        stat = target.stat()
        meta = dict(meta, key=key, file=target.name, size=stat.st_size,
                    etag=f'"{file_digest(target)[:20]}"', prepared=time.time())
        meta_temp = self.meta_path(key).with_name(self.meta_path(key).name + ".tmp")
        meta_temp.write_text(json.dumps(meta, ensure_ascii=False), encoding="utf-8")
        os.replace(meta_temp, self.meta_path(key))
        return meta

    def update(self, key, changes, etag):
        """Adds fields to a cached track's metadata, rewriting only its JSON; the audio is never touched. Does
        nothing if the track is gone or was replaced since (another etag). Returns the new metadata or None."""
        with self.lock:
            meta = self.get(key)
            if not meta or meta.get("etag") != etag:
                return None
            meta = dict(meta, **changes)
            path = self.meta_path(key)
            temp = path.with_name(f"{path.name}.{threading.get_ident()}.tmp")
            try:
                temp.write_text(json.dumps(meta, ensure_ascii=False), encoding="utf-8")
                os.replace(temp, path)
            except OSError:  # Windows: being read at this moment. It is tried again another time
                temp.unlink(missing_ok=True)
                return None
            return meta

    def touch(self, key):
        """Marks a track as recently used, for the least-recently-used cleanup."""
        try:
            os.utime(self.meta_path(key))
        except OSError:
            pass

    def entries(self):
        """(last used, key, bytes, metadata path, audio path) for every complete cached track."""
        found = []
        for meta_path in self.root.glob("*.json"):
            try:
                meta = json.loads(meta_path.read_text(encoding="utf-8"))
                audio = self.root / meta["file"]
                found.append((meta_path.stat().st_mtime, meta["key"], audio.stat().st_size + meta_path.stat().st_size,
                              meta_path, audio))
            except (OSError, ValueError, KeyError, TypeError):
                continue
        return sorted(found)

    def usage(self):
        entries = self.entries()
        return sum(e[2] for e in entries), len(entries)

    def _remove(self, meta_path, audio):
        try:
            audio.unlink(missing_ok=True)  # Windows refuses while a stream has the file open
        except OSError:
            return False
        meta_path.unlink(missing_ok=True)
        return True

    def evict(self, in_use=()):
        """Removes the least recently used tracks until the cache fits its limit. Returns how many went."""
        with self.lock:
            entries = self.entries()
            total = sum(e[2] for e in entries)
            removed = 0
            for _, key, size, meta_path, audio in entries:
                if total <= self.limit:
                    break
                if key in in_use:
                    continue
                if self._remove(meta_path, audio):
                    total -= size
                    removed += 1
            return removed

    def clear(self, in_use=(), prefix=""):
        """Removes every cached track that is not being streamed, or only those whose key starts with `prefix`.
        Returns (removed, skipped)."""
        removed = skipped = 0
        with self.lock:
            for _, key, _, meta_path, audio in self.entries():
                if not key.startswith(prefix):
                    continue
                if key not in in_use and self._remove(meta_path, audio):
                    removed += 1
                else:
                    skipped += 1
        return removed, skipped

    def clean_temp(self):
        """Deletes leftovers of copies that were interrupted, for example by a crash."""
        for pattern in ("*.tmp", "*.faststart"):
            for leftover in self.root.glob(pattern):
                try:
                    leftover.unlink()
                except OSError:
                    pass


class YouTubeSession:
    """One anonymous YouTube session (yt-dlp's cookie file) that is known to work, kept between runs.

    YouTube gives every new visitor a session, and refuses whole songs (HTTP 403) to some of them: the
    same session is always accepted or always refused. So a session that worked is used again, and one
    that was refused is dropped. Every job works on its own copy. Never used with YTDLP_BROWSER, so the
    browser's cookies are never written here.
    """

    def __init__(self, path):
        self.path = Path(path)
        self.lock = threading.Lock()

    def lend(self, target):
        """Copies the kept session to `target`. Returns what was copied, or None if there is none."""
        with self.lock:
            try:
                data = self.path.read_bytes()
                Path(target).write_bytes(data)
                return data
            except OSError:
                return None

    def keep(self, source):
        """Keeps the session in `source` for the next songs."""
        with self.lock:
            try:
                data = Path(source).read_bytes()
                self.path.parent.mkdir(parents=True, exist_ok=True)
                temp = self.path.with_name(self.path.name + ".tmp")
                temp.write_bytes(data)
                os.replace(temp, self.path)
            except OSError:
                pass

    def drop(self, lent):
        """Forgets the kept session if it is still the one that was refused."""
        with self.lock:
            try:
                if lent is not None and self.path.read_bytes() == lent:
                    self.path.unlink()
            except OSError:
                pass


class Matches:
    """Spotify track -> the YouTube Music video that matched it, kept between runs (at most `limit`)."""

    def __init__(self, path, limit=2000):
        self.path, self.limit = Path(path), limit
        self.lock = threading.Lock()
        self.data = None

    def _load(self):
        if self.data is None:
            try:
                loaded = json.loads(self.path.read_text(encoding="utf-8"))
                self.data = loaded if isinstance(loaded, dict) else {}
            except (OSError, ValueError):
                self.data = {}
        return self.data

    def _save(self):
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            temp = self.path.with_suffix(".tmp")
            temp.write_text(json.dumps(self.data, ensure_ascii=False), encoding="utf-8")
            os.replace(temp, self.path)
        except OSError:
            pass  # only a memory; the next run looks the match up again

    def get(self, key):
        with self.lock:
            entry = self._load().get(key)
            return dict(entry) if isinstance(entry, dict) and entry.get("video") and entry.get("track") else None

    def put(self, key, entry):
        with self.lock:
            data = self._load()
            data.pop(key, None)
            data[key] = entry
            while len(data) > self.limit:
                data.pop(next(iter(data)))
            self._save()

    def forget(self, key):
        with self.lock:
            if self._load().pop(key, None) is not None:
                self._save()
