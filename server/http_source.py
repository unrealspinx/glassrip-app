"""Optional audio from an HTTPS addon the user adds: a personal manifest URL, asked for songs that already have
a YouTube video ID. GlassRip comes with no address and no key, and works the same without one.

The manifest is plain JSON and only read as data. Audio is identified by its bytes and FFprobe, never by the
provider's labels. The manifest URL can contain the user's key, so it is stored only in sources.json in
the per-user folder, never sent back to the app, and hidden in logs.
"""

import email.utils
import http.client
import ipaddress
import json
import os
import re
import secrets
import subprocess
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path

import cache
import logs
import media
from jiosaavn import reason

USER_AGENT = "GlassRip/1.5 (self-hosted personal audio server)"
ROLE = "audio-resolver"
MAX_SOURCES = 4
MAX_JSON = 256 * 1024
MAX_AUDIO = 400 * 1024 * 1024
MAX_ENTRIES = 3            # audio entries tried for one song
MANIFEST_SECONDS = 10
RESOLVE_SECONDS = 8
MEDIA_SECONDS = 90         # for one song's audio, all attempts together
SOCKET_SECONDS = 10        # without any data
FRESH = 5 * 60             # how long an answer's media links are used again
MISSING = 10 * 60          # how long the source isn't asked again for a song it doesn't have
UNUSABLE = 2 * 60          # the same after its audio for a song couldn't be used
DAY = 24 * 3600
LENGTH_TOLERANCE = 5.0     # seconds between the song's length and the audio's
# How long a tap waits for the source before the ordinary copy is used. The source's copy is finished
# in the background either way, so the next play of the song has it at once. With "fast", a song whose
# ordinary copy is already prepared doesn't wait at all.
WAITS = {"fast": 3, "lossless": 30}
LOSSLESS_CODECS = {"flac", "alac"}


class Problem(Exception):
    """status, code and message for the app; detail is the diagnostic behind them. Hides secrets and links."""

    def __init__(self, status, code, message, detail=None):
        message, detail = clean_text(message), clean_text(detail)
        super().__init__(message)
        self.status, self.code, self.message, self.detail = status, code, message, detail


def clean_text(text, limit=200):
    """Text from a provider or an error, safe to show and log: one line, short, without links or keys."""
    if not isinstance(text, str):
        return None
    text = re.sub(r"(?i)\b[a-z][a-z0-9+.-]*://\S+", "[link]", logs.redact(text))
    return re.sub(r"[\x00-\x1f\x7f\s]+", " ", text).strip()[:limit] or None


# ---------------------------------------------------------------- the provider's API
#
# Everything that depends on a provider's exact route and field names is in this section; the rest of the
# server only sees Entry and Resolution. The names below are the ones the test fixtures use. They stand in
# until they are matched with a real provider's documentation.

LIMITED_CODES = {"rate_limited", "quota_exceeded"}
MISSING_CODES = {"not_found", "unavailable"}


@dataclass(frozen=True)
class Entry:
    url: str
    label: str = ""             # only decides what is tried first
    needs_authorization: bool = False

    @property
    def claims_lossless(self):
        return bool(re.search(r"flac|alac|lossless|hi-?res|24.?bit", self.label, re.I))


@dataclass(frozen=True)
class Resolution:
    video: str
    entries: tuple
    authorization: str = None   # the header's value, for entries that need it
    remaining: int = None       # requests left, when the provider says
    reset: float = None         # when they are renewed: seconds from now, or a Unix time


def stream_path(video):
    """The route for a song's audio, relative to the manifest's folder."""
    return f"stream/{video}"


def read_resolution(answer):
    entries = []
    for raw in answer.get("streams") if isinstance(answer.get("streams"), list) else []:
        if isinstance(raw, dict) and isinstance(raw.get("url"), str):
            label = " ".join(v for v in (raw.get("quality"), raw.get("format")) if isinstance(v, str))
            entries.append(Entry(raw["url"].strip(), label[:80], raw.get("requiresAuth") is True))
    quota = answer.get("quota") if isinstance(answer.get("quota"), dict) else {}
    given = answer.get("authorization")
    return Resolution(answer.get("id") if isinstance(answer.get("id"), str) else "", tuple(entries),
                      given if isinstance(given, str) and given.isprintable() and 0 < len(given) <= 4096 else None,
                      _number(quota.get("remaining")), _number(quota.get("reset")))


def read_error(answer):
    """(code, message) of an error answer; both None when it isn't one."""
    error = answer.get("error") if isinstance(answer, dict) else None
    if isinstance(error, dict):
        code = error.get("code")
        return code if isinstance(code, str) else "error", clean_text(error.get("message"))
    return ("error", clean_text(error)) if error else (None, None)


# ---------------------------------------------------------------- addresses

def _number(value):
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) and 0 <= value < 1e12 else None


def https_parts(url):
    """The parts of an https address without a user name or odd characters, or None."""
    if not isinstance(url, str) or not 0 < len(url) <= 8192 or not url.isascii() or re.search(r"[\x00-\x20\x7f\\]", url):
        return None
    try:
        parts = urllib.parse.urlsplit(url)
        valid = parts.scheme == "https" and parts.hostname and (parts.port or 443)
    except ValueError:
        return None
    return parts if valid and parts.username is None and parts.password is None else None


def origin(url):
    parts = https_parts(url)
    return (parts.hostname.lower(), parts.port or 443) if parts else None


def public_host(host):
    """False for this computer and addresses inside a home network, which a provider has no reason to name."""
    try:
        return ipaddress.ip_address(host).is_global
    except ValueError:
        return "." in host and not host.endswith((".localhost", ".local", ".lan", ".internal", ".home.arpa"))


def allowed(url, home):
    """Whether audio may be fetched from `url`: https, on the public internet or on the source's own host."""
    parts = https_parts(url)
    return bool(parts) and (origin(url) == home or public_host(parts.hostname.lower()))


def clean_manifest_url(url):
    """The manifest URL as it is used, or a Problem that says what is wrong with it."""
    url = url.strip() if isinstance(url, str) else ""
    parts = https_parts(url)
    if not parts:
        raise Problem(400, "bad_source_url", "The manifest URL must be a complete https address.")
    if parts.path in ("", "/"):
        raise Problem(400, "bad_source_url", "This is only a website's address. Paste the whole manifest URL.")
    return urllib.parse.urlunsplit(parts._replace(fragment=""))


def route(manifest_url, path):
    """An addon route beside the manifest. A key in the URL's folder, or in its query, stays part of it."""
    parts = urllib.parse.urlsplit(manifest_url)
    return urllib.parse.urlunsplit(parts._replace(path=parts.path.rsplit("/", 1)[0] + "/" + path, fragment=""))


def hide(manifest_url):
    """Keeps the parts of a manifest URL that can be a key out of the logs from now on."""
    parts = urllib.parse.urlsplit(manifest_url)
    folder = parts.path.rsplit("/", 1)[0]
    values = [v for _, v in urllib.parse.parse_qsl(parts.query)]
    for segment in [*parts.path.split("/")[:-1], *values]:
        for form in (segment, urllib.parse.unquote(segment)):
            if len(form) >= 8:
                logs.hide(form)
    for whole in (manifest_url, folder if len(folder) > 4 else None, parts.query):
        logs.hide(whole)


# ---------------------------------------------------------------- requests

class _Redirects(urllib.request.HTTPRedirectHandler):
    """Every hop must be https and not lead into the home network. Authorization follows only within one host."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        here = origin(req.full_url)
        if not allowed(newurl, here):
            raise urllib.error.URLError("redirected to an address that isn't allowed")
        following = super().redirect_request(req, fp, code, msg, headers, newurl)
        given = req.unredirected_hdrs.get("Authorization")
        if following and given and origin(newurl) == here:
            following.add_unredirected_header("Authorization", given)
        return following


def make_opener(*handlers):
    return urllib.request.build_opener(_Redirects, *handlers)


def read_pieces(response, limit, deadline, stopping=lambda: False):
    """The body in the pieces it arrives in, so that a slow drip can't outlast the deadline."""
    size = 0
    while piece := response.read1(256 * 1024):
        size += len(piece)
        if size > limit:
            raise ValueError("the answer is too large")
        if stopping():
            raise ValueError("the server is stopping")
        if time.monotonic() > deadline:
            raise TimeoutError("it took too long")
        yield piece


def get_json(opener, url, seconds):
    """(HTTP status, headers, JSON or None if the body isn't JSON). Raises Problem if there is no usable answer."""
    deadline = time.monotonic() + seconds
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Accept": "application/json",
                                                   "Accept-Encoding": "identity"})
    try:
        try:
            response = opener.open(request, timeout=seconds)
        except urllib.error.HTTPError as exc:
            response = exc
        with response:
            body = b"".join(read_pieces(response, MAX_JSON, deadline))
            status, headers = response.status, response.headers
    except (OSError, http.client.HTTPException, ValueError) as exc:
        if isinstance(getattr(exc, "reason", exc), TimeoutError):
            raise Problem(504, "source_timeout", "The source took too long to answer.")
        raise Problem(502, "source_unavailable", "The source can't be reached from your computer.",
                      str(exc) if isinstance(exc, ValueError) else reason(exc))
    try:
        return status, headers, json.loads(body)
    except (ValueError, RecursionError):
        return status, headers, None


def retry_after(headers):
    """Seconds from a Retry-After header, or None."""
    value = (headers.get("Retry-After") or "").strip()
    if value.isdigit():
        return min(int(value), DAY)
    try:
        return min(max(email.utils.parsedate_to_datetime(value).timestamp() - time.time(), 0), DAY)
    except (TypeError, ValueError, OverflowError):
        return None


# ---------------------------------------------------------------- the manifest

def parse_manifest(data):
    """The manifest's fields this server uses. Raises Problem when it isn't one this version supports."""
    def wrong(what):
        return Problem(422, "bad_manifest", f"This isn't a manifest GlassRip supports: {what}.")

    if not isinstance(data, dict):
        raise wrong("it isn't a JSON object")
    clean = {}
    for name, limit in (("id", 128), ("version", 40), ("name", 60), ("contentType", 80)):
        clean[name] = clean_text(data.get(name), limit)
        if not clean[name]:
            raise wrong(f'"{name}" is missing')
    types = data.get("types")
    if not isinstance(types, list) or not types or not all(isinstance(t, str) for t in types):
        raise wrong('"types" must be a list of names')
    listed = data.get("resources", data.get("capabilities"))
    if isinstance(listed, dict):
        listed = [name for name, on in listed.items() if on]
    if not isinstance(listed, list):
        raise wrong('"resources" is missing')
    names = {(r.get("name") if isinstance(r, dict) else r) for r in listed if isinstance(r, (str, dict))}
    clean["capabilities"] = [c for c in ("stream", "search", "lyrics") if c in names]
    if "stream" not in names:
        raise wrong("it doesn't offer audio streams")
    return clean


def fetch_manifest(opener, url):
    status, headers, data = get_json(opener, url, MANIFEST_SECONDS)
    if status in (401, 403):
        raise Problem(502, "source_key", "The source refused this URL. Check that your personal manifest URL is complete.",
                      f"HTTP {status}")
    if status in (404, 410):
        raise Problem(502, "source_missing", "There is no manifest at this URL.", f"HTTP {status}")
    if status == 429:
        raise Problem(502, "source_limited", "The source is limiting requests. Try again later.", "HTTP 429")
    if status != 200:
        raise Problem(502, "source_unavailable", "The source answered with an error.", f"HTTP {status}")
    if data is None:
        raise Problem(422, "bad_manifest", "This URL doesn't return JSON, so it isn't a manifest.",
                      headers.get("Content-Type"))
    return parse_manifest(data)


# ---------------------------------------------------------------- the audio

@dataclass(frozen=True)
class Audio:
    path: Path
    container: str       # FFmpeg's name for it: flac or mov
    codec: str
    duration: float

    @property
    def lossless(self):
        return self.codec in LOSSLESS_CODECS


def container(head):
    """What a file's first bytes say it is, or None if it is neither FLAC nor M4A."""
    return "flac" if head[:4] == b"fLaC" else "mov" if head[4:8] == b"ftyp" else None


def inspect(path, expected=None):
    """What FFprobe finds in a downloaded file. Raises ValueError unless it is FLAC or M4A audio of the right length."""
    with path.open("rb") as f:
        kind = container(f.read(12))
    if not kind:
        raise ValueError("the file isn't FLAC or M4A")
    cmd = ["ffprobe", "-hide_banner", "-v", "error", "-protocol_whitelist", "file", "-f", kind,  # reads only this file
           "-show_entries", "stream=codec_type,codec_name:format=duration", "-of", "json", str(path)]
    try:
        done = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=20,
                              stdin=subprocess.DEVNULL, **({"creationflags": logs.PRIORITY_FLAG} if logs.PRIORITY_FLAG else {}))
        found = json.loads(done.stdout or "{}")
        codec = next(s["codec_name"] for s in found["streams"] if s.get("codec_type") == "audio")
        length = float(found["format"]["duration"])
    except FileNotFoundError:
        raise ValueError("FFprobe isn't installed on the computer")
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError, StopIteration):
        raise ValueError("FFprobe found no readable audio in the file")
    if codec not in LOSSLESS_CODECS | {"aac"}:
        raise ValueError(f"the audio is {codec}, not FLAC, ALAC or AAC")
    if not length > 0 or (expected and abs(length - float(expected)) > LENGTH_TOLERANCE):
        raise ValueError(f"the audio is {length:.0f}s long" + (f", the song is {float(expected):.0f}s" if expected else ""))
    return Audio(path, kind, codec, length)


# ---------------------------------------------------------------- one source

class Source:
    def __init__(self, record, opener):
        self.id, self.url, self.name = record["id"], record["url"], record["name"]
        self.enabled, self.manifest = record["enabled"], record["manifest"]
        self.opener = opener
        self.lock = threading.Lock()
        self.gates = [threading.Lock() for _ in range(16)]  # the same song is asked for once at a time
        self.resolved = {}       # video ID -> (use until, Resolution)
        self.missing = {}        # video ID -> not asked again until
        self.rest_until = 0.0    # rate limits and outages: nothing is asked before this
        self.refused = False     # the key was refused: nothing is asked until the source is tested or replaced
        self.failures = 0
        self.status = ("untested", None, None)
        hide(self.url)

    def record(self):
        return {"id": self.id, "url": self.url, "name": self.name, "enabled": self.enabled, "manifest": self.manifest}

    def public(self):
        """For the app. The address is only the host, because the rest can contain the key."""
        state, message, when = self.status
        return media.compact({
            "id": self.id, "name": self.name, "role": ROLE, "address": urllib.parse.urlsplit(self.url).hostname,
            "version": self.manifest.get("version"), "capabilities": self.manifest.get("capabilities")}) | {
            "enabled": self.enabled, "status": media.compact({"state": state, "message": message, "time": when})}

    def note(self, state, message):
        self.status = (state, message, time.time())

    def failed(self, problem, rest=None, state="error"):
        """Records a problem and returns it. `rest` seconds without requests; None backs off longer each time."""
        with self.lock:
            if rest is None:
                self.failures += 1
                rest = min(30 * 2 ** (self.failures - 1), 600)
            self.rest_until = max(self.rest_until, time.monotonic() + rest)
        self.note(state, problem.message)
        return problem

    def test(self):
        """Reads the manifest again. A key that was refused, or an outage, is forgotten when that works."""
        try:
            self.manifest = fetch_manifest(self.opener, self.url)
        except Problem as problem:
            self.note("limited" if problem.code == "source_limited" else "error", problem.message)
            raise
        with self.lock:
            if self.failures and self.status[0] != "limited":  # a request limit isn't over because this worked
                self.failures, self.rest_until = 0, 0.0
            self.refused = False
        self.note("ok", "Connected.")

    def problem(self, video):
        """Why the source shouldn't be asked for this song now, or None."""
        now = time.monotonic()
        with self.lock:
            if self.refused:
                return Problem(502, "source_key", "The source refused your key. Check its manifest URL.")
            if now < self.rest_until:
                return Problem(503, "source_resting", "The source isn't asked right now, after an earlier limit or error.")
            if now < self.missing.get(video, 0):
                return Problem(404, "source_missing", "The source has no audio for this song.")
        return None

    def usable(self, video):
        with self.lock:
            known = self.resolved.get(video)
        return bool(known and time.monotonic() < known[0]) or not self.problem(video)

    def skip(self, video, seconds):
        now = time.monotonic()
        with self.lock:
            self.missing = {k: v for k, v in self.missing.items() if v > now}
            self.missing[video] = now + seconds
            self.resolved.pop(video, None)

    def resolve(self, video, fresh=False):
        """(Resolution, whether it is one remembered from before). One request at most, and none while resting."""
        if not cache.YOUTUBE_ID.match(video or ""):
            raise Problem(400, "bad_video", "The source needs a song with a YouTube video ID.")
        with self.gates[hash(video) % len(self.gates)]:
            now = time.monotonic()
            with self.lock:
                known = self.resolved.get(video)
            if known and now < known[0] and not fresh:
                return known[1], True
            if problem := self.problem(video):
                raise problem
            try:
                status, headers, answer = get_json(self.opener, route(self.url, stream_path(video)), RESOLVE_SECONDS)
            except Problem as problem:
                raise self.failed(problem)
            resolution = self.judge(video, status, headers, answer)
            with self.lock:
                self.failures = 0
                self.resolved = {k: v for k, v in self.resolved.items() if v[0] > now}
                self.resolved[video] = (time.monotonic() + FRESH, resolution)
                if resolution.remaining == 0:  # this answer still counts; the next request would not
                    self.rest_until = time.monotonic() + self.until(resolution.reset, 15 * 60)
            return resolution, False

    @staticmethod
    def until(reset, otherwise):
        if reset is None:
            return otherwise
        return min(max(reset - time.time() if reset > 1e9 else reset, 1), DAY)

    def judge(self, video, status, headers, answer):
        """The Resolution in an answer. Raises Problem, and decides how long the source is left alone."""
        code, said = read_error(answer)
        detail = " · ".join(filter(None, [f"HTTP {status}", said]))
        if status == 401:
            with self.lock:
                self.refused = True
            raise self.failed(Problem(502, "source_key", "The source refused your key. Check its manifest URL.", detail), rest=0)
        if status in (402, 429) or code in LIMITED_CODES:
            raise self.failed(Problem(503, "source_limited", "The source's request limit is reached for now.", detail),
                              rest=max(retry_after(headers) or 60, 1), state="limited")
        if status in (404, 410) or code in MISSING_CODES:
            self.skip(video, MISSING)
            self.note("ok", "It has no audio for the last song asked.")
            raise Problem(404, "source_missing", "The source has no audio for this song.", detail)
        if status != 200:
            raise self.failed(Problem(502, "source_unavailable", "The source answered with an error.", detail))
        if not isinstance(answer, dict) or code:
            raise self.failed(Problem(502, "source_bad_answer", "The source sent an answer GlassRip doesn't know.", said))
        resolution = read_resolution(answer)
        if resolution.video != video:  # however well the length matches, another ID is another song
            raise self.failed(Problem(502, "source_bad_answer", "The source sent an answer GlassRip doesn't know.",
                                      "not the song ID asked for"))
        if not resolution.entries:
            self.skip(video, MISSING)
            self.note("ok", "It has no audio for the last song asked.")
            raise Problem(404, "source_missing", "The source has no audio for this song.", "no audio listed")
        logs.hide(resolution.authorization)
        return resolution

    def fetch(self, video, folder, expected=None, stopping=lambda: False):
        """Saves the song's audio in `folder`: the first entry FFprobe finds to be lossless, else the first usable
        one. Media links remembered from before may have expired; then the song is asked for once more."""
        deadline = time.monotonic() + MEDIA_SECONDS
        last = "no audio listed"
        for attempt in (1, 2):
            resolution, remembered = self.resolve(video, fresh=attempt == 2)
            best, expired = None, False
            for number, entry in enumerate(sorted(resolution.entries, key=lambda e: not e.claims_lossless)[:MAX_ENTRIES]):
                if best and not entry.claims_lossless:
                    break
                target = Path(folder) / f"source-{attempt}-{number}"
                started = time.monotonic()
                try:
                    size = self.download(entry, resolution.authorization, target, deadline, stopping)
                    audio = inspect(target, expected)
                except (OSError, http.client.HTTPException, ValueError) as exc:
                    if isinstance(exc, urllib.error.HTTPError):
                        exc.close()
                        expired = expired or exc.code in (401, 403, 404, 410)
                    last = clean_text(str(exc) if isinstance(exc, ValueError) else reason(exc))
                    media.log(f"source {self.name}: an audio entry for {video} wasn't usable: {last}")
                    target.unlink(missing_ok=True)
                    if stopping() or time.monotonic() > deadline:
                        break
                    continue
                media.log(f"source {self.name}: {audio.codec} for {video}, {size} bytes in {time.monotonic() - started:.1f}s")
                if audio.lossless:
                    best = audio
                    break
                best = best or audio
            if best:
                self.note("ok", "Working.")
                return best
            if not (remembered and expired) or stopping() or time.monotonic() > deadline:
                break
        self.skip(video, UNUSABLE)
        self.note("error", "Its audio for the last song couldn't be used.")
        raise Problem(502, "source_no_audio", "The source's audio for this song couldn't be used.", last)

    def download(self, entry, authorization, target, deadline, stopping):
        """Downloads one media file completely, continuing with a Range request if it is cut off. Returns its size."""
        if not allowed(entry.url, origin(self.url)):
            raise ValueError("its address isn't allowed")
        if entry.needs_authorization and not authorization:
            raise ValueError("it needs an authorization the source didn't give")
        size, total, tag = 0, None, None
        with target.open("wb") as out:
            for attempt in (1, 2, 3):
                request = urllib.request.Request(entry.url, headers={
                    "User-Agent": USER_AGENT, "Accept": "audio/*, video/mp4, */*;q=0.1", "Accept-Encoding": "identity"})
                if entry.needs_authorization:
                    request.add_unredirected_header("Authorization", authorization)  # see _Redirects
                if size:
                    request.add_header("Range", f"bytes={size}-")
                    if tag:
                        request.add_header("If-Range", tag)
                try:
                    with self.opener.open(request, timeout=SOCKET_SECONDS) as response:
                        given = response.headers
                        if size and response.status == 206:
                            sent = re.fullmatch(rf"bytes {size}-\d+/(\d+|\*)", (given.get("Content-Range") or "").strip())
                            if not sent or (total and sent[1] not in ("*", str(total))):
                                raise ValueError("it answered with another range than the one asked for")
                            total = total or (int(sent[1]) if sent[1] != "*" else None)
                        elif response.status == 200:  # the first answer, or the whole file again
                            size = 0
                            out.seek(0)
                            out.truncate()
                            length = given.get("Content-Length") or ""
                            total = int(length) if length.isdigit() else None
                            tag = given.get("ETag") if (given.get("ETag") or "").startswith('"') else None
                            if total and total > MAX_AUDIO:
                                raise ValueError("the file is too large")
                        else:
                            raise ValueError(f"HTTP {response.status}")
                        head = b""
                        for piece in read_pieces(response, MAX_AUDIO - size, deadline, stopping):
                            out.write(piece)
                            size += len(piece)
                            if len(head) < 12 and size - len(piece) == len(head):  # still at the file's start
                                head += piece[:12 - len(head)]
                                if len(head) >= 12 and not container(head):
                                    raise ValueError(f"the file isn't FLAC or M4A ({given.get('Content-Type') or 'no content type'})")
                    if size and (total is None or size == total):
                        return size
                    cut_off = ValueError(f"incomplete ({size} of {total} bytes)")
                except urllib.error.HTTPError:
                    raise
                except (OSError, http.client.HTTPException) as exc:
                    cut_off = exc
                if not size or attempt == 3 or stopping() or time.monotonic() > deadline:
                    raise cut_off
        raise ValueError("incomplete")


# ---------------------------------------------------------------- the user's sources

def default_file():
    """Beside the tray utility's settings.json, which that utility rewrites as a whole."""
    from controller import data_dir
    return data_dir() / "sources.json"


class Sources:
    """The sources the user added, kept in one file. Without a file, nothing is kept between runs."""

    def __init__(self, path=None, opener=None):
        self.path = Path(path) if path else None
        self.opener = opener or make_opener()
        self.lock = threading.RLock()
        self.items = []
        self.mode = "fast"
        if self.path:
            self.load()

    def load(self):
        try:
            data = json.loads(self.path.read_text(encoding="utf-8"))
            items = []
            for raw in data["sources"][:MAX_SOURCES]:
                items.append(Source({"id": str(raw["id"]), "url": clean_manifest_url(raw["url"]),
                                     "name": clean_text(raw["name"], 60) or "Source", "enabled": raw["enabled"] is True,
                                     "manifest": dict(raw["manifest"])}, self.opener))
            self.items, self.mode = items, data.get("mode") if data.get("mode") in WAITS else "fast"
        except FileNotFoundError:
            pass
        except (OSError, ValueError, KeyError, TypeError, Problem) as exc:  # never says what is in the file
            media.warn(f"sources.json could not be read ({type(exc).__name__}), so no sources are in use")

    def save(self):
        if not self.path:
            return
        temp = self.path.with_name(self.path.name + ".tmp")
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            with os.fdopen(os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w", encoding="utf-8") as f:
                json.dump({"mode": self.mode, "sources": [s.record() for s in self.items]}, f, indent=2)
            os.replace(temp, self.path)
        except OSError as exc:
            raise Problem(500, "sources_not_saved", "The computer couldn't save its sources.", type(exc).__name__)

    def public(self):
        with self.lock:
            return {"mode": self.mode, "sources": [s.public() for s in self.items]}

    def find(self, source_id):
        with self.lock:
            for source in self.items:
                if source.id == source_id:
                    return source
        raise Problem(404, "unknown_source", "This source isn't on the computer any more.")

    def enabled(self):
        with self.lock:
            return [s for s in self.items if s.enabled]

    def is_on(self, source_id):
        return any(s.id == source_id for s in self.enabled())

    def usable(self, video):
        """The enabled sources worth asking for this song now."""
        return [s for s in self.enabled() if s.usable(video)]

    def test_url(self, url):
        """What the manifest at `url` says, without adding it."""
        url = clean_manifest_url(url)
        hide(url)
        manifest = fetch_manifest(self.opener, url)
        return {"name": manifest["name"], "version": manifest["version"], "capabilities": manifest["capabilities"],
                "role": ROLE}

    def add(self, url, name=None):
        url = clean_manifest_url(url)
        hide(url)

        def check():
            if any(s.url == url for s in self.items):
                raise Problem(409, "source_exists", "This source is already added.")
            if len(self.items) >= MAX_SOURCES:
                raise Problem(409, "too_many_sources", f"You can add up to {MAX_SOURCES} sources. Remove one first.")
        with self.lock:
            check()
        manifest = fetch_manifest(self.opener, url)
        with self.lock:
            check()
            source = Source({"id": secrets.token_hex(6), "url": url, "name": clean_text(name, 60) or manifest["name"],
                             "enabled": True, "manifest": manifest}, self.opener)
            source.note("ok", "Connected.")
            self.items.append(source)
            try:
                self.save()
            except Problem:
                self.items.remove(source)
                raise
        media.log(f"source added: {source.name} ({source.public()['address']})")
        return source

    def update(self, source_id, name=None, enabled=None):
        with self.lock:
            source = self.find(source_id)
            source.name = clean_text(name, 60) or source.name
            if isinstance(enabled, bool):
                source.enabled = enabled
            self.save()
        return source

    def set_mode(self, mode):
        if mode not in WAITS:
            raise Problem(400, "bad_mode", "The mode must be fast or lossless.")
        with self.lock:
            self.mode = mode
            self.save()

    def remove(self, source_id):
        with self.lock:
            source = self.find(source_id)
            source.enabled = False  # for a song it is being asked for right now
            self.items.remove(source)
            self.save()
        media.log(f"source removed: {source.name}")

    def fetch(self, video, folder, expected=None, stopping=lambda: False):
        """(Audio, source ID) from the first enabled source that has the song. Raises Problem if none does."""
        last = Problem(404, "source_missing", "No source has audio for this song.")
        for source in self.usable(video):
            try:
                audio = source.fetch(video, folder, expected, stopping)
            except Problem as problem:
                last = problem
                continue
            if source.enabled:
                return audio, source.id
            last = Problem(503, "source_off", "The source was turned off or removed.")
        raise last
