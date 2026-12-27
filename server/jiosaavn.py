"""JioSaavn as a source, through the unofficial jiosaavn-api project (MIT, https://github.com/sumitkolhe/jiosaavn-api).

Only that API's JSON is used; none of its code is copied. Every request goes from this computer, never
from the iPhone. Audio and artwork are only fetched from JioSaavn's own media hosts.
"""

import html
import http.client
import json
import os
import re
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import OrderedDict
from pathlib import Path

import media

DEFAULT_API = "https://saavn.sumit.co"
USER_AGENT = "GlassRip/1.4 (self-hosted personal audio server)"
QUALITIES = ("auto", "320", "160", "96")  # preferred kbps; "auto" is the best that works
MEDIA_HOSTS = ("saavncdn.com",)
SONG_ID = re.compile(r"^[A-Za-z0-9_-]{4,32}$")
TOKEN = re.compile(r"^[A-Za-z0-9_,-]{4,40}$")  # real links end in tokens like "QBA9eDF,bgI"
API_TIMEOUT = 10
AUTO_TIMEOUT = 6           # for a search that has YouTube Music to fall back on
PAUSE = 60                 # seconds Auto search leaves the API alone after it could not be reached
MAX_JSON = 4 * 1024 * 1024
MAX_AUDIO = 200 * 1024 * 1024
MEDIA_SECONDS = 180        # for one song's audio, all attempts together
FRESH = 10 * 60            # how long a song's details and media links are used again


class Problem(Exception):
    """status, code and message for the app; detail is the diagnostic behind them."""

    def __init__(self, status, code, message, detail=None):
        super().__init__(message)
        self.status, self.code, self.message, self.detail = status, code, message, detail


def unavailable(detail):
    return Problem(502, "jiosaavn_unavailable", "The JioSaavn API can't be reached from your computer right now.", detail)


# ---------------------------------------------------------------- links and settings

def clean_base(url):
    """The API address without a trailing slash, or ValueError with a message for the user."""
    text = str(url or "").strip().rstrip("/") or DEFAULT_API
    try:
        parts = urllib.parse.urlsplit(text)
        valid = parts.scheme in ("http", "https") and parts.hostname and (parts.port or 1)
    except ValueError:
        valid = False
    if not valid or parts.username or parts.password or parts.query or parts.fragment or re.search(r"\s", text):
        raise ValueError("The JioSaavn API address must look like https://example.com.")
    return text[:-4] if text.endswith("/api") else text


def clean_quality(value):
    value = str(value or "").strip().lower() or "auto"
    if value not in QUALITIES:
        raise ValueError("The JioSaavn quality must be auto, 320, 160 or 96.")
    return value


def link_token(url):
    """The token at the end of a jiosaavn.com song link, or None. It is not the song's ID."""
    parts = urllib.parse.urlsplit(url)
    host = (parts.hostname or "").lower()
    segments = [s for s in parts.path.split("/") if s]
    if host not in ("jiosaavn.com", "www.jiosaavn.com") or len(segments) != 3 or segments[0] != "song":
        return None
    return segments[2] if TOKEN.match(segments[2]) else None


def allowed_media(url):
    """An https address on JioSaavn's media hosts, or None."""
    if not isinstance(url, str):
        return None
    url = re.sub(r"^http://", "https://", url.strip())
    try:
        parts = urllib.parse.urlsplit(url)
        host, port = (parts.hostname or "").lower(), parts.port
    except ValueError:
        return None
    known = any(host == h or host.endswith("." + h) for h in MEDIA_HOSTS)
    return url if parts.scheme == "https" and known and port in (None, 443) and not parts.username else None


# ---------------------------------------------------------------- the API's songs

def _text(value):
    return (html.unescape(value).strip() or None) if isinstance(value, str) else None


def _list(value):
    return [v for v in value if isinstance(v, dict)] if isinstance(value, list) else []


def _dict(value):
    return value if isinstance(value, dict) else {}


def _number(value):
    try:
        number = float(value)
    except (TypeError, ValueError):
        return None
    return number if 0 < number < 86400 else None


def _bitrate(entry):
    match = re.match(r"\s*(\d+)", str(entry.get("quality") or ""))
    return int(match[1]) if match else 0


def normalize_song(raw):
    """One API song as GlassRip's fields, or None if it has no usable ID or title. Any other field may be missing."""
    if not isinstance(raw, dict):
        return None
    song_id, title = raw.get("id"), _text(raw.get("name"))
    if not isinstance(song_id, str) or not SONG_ID.match(song_id) or not title:
        return None
    people = _dict(raw.get("artists"))
    primary = [_text(a.get("name")) for a in _list(people.get("primary"))]
    featured = [_text(a.get("name")) for a in _list(people.get("featured"))]
    artists = list(dict.fromkeys(a for a in primary + featured if a))
    images = sorted(_list(raw.get("image")), key=_bitrate)  # "500x500": the leading number is the width
    covers = [u for u in (allowed_media(i.get("url")) for i in images) if u]
    links = {}
    for entry in _list(raw.get("downloadUrl")):
        address = allowed_media(entry.get("url"))
        if address and _bitrate(entry):
            links.setdefault(_bitrate(entry), address)
    page = raw.get("url") if isinstance(raw.get("url"), str) else ""
    released = raw.get("releaseDate") or raw.get("year")
    plays = raw.get("playCount")
    return {
        "id": song_id, "token": link_token(page), "plays": plays if isinstance(plays, int) and plays >= 0 else None, "media": links, "hasLyrics": raw.get("hasLyrics") is True,
        "thumbnail": covers[len(covers) // 2] if covers else None,
        "track": media.compact({
            "title": title, "artists": artists, "albumArtist": next((a for a in primary if a), None),
            "album": _text(_dict(raw.get("album")).get("name")), "duration": _number(raw.get("duration")),
            "releaseDate": str(released) if released else None, "language": _text(raw.get("language")),
            "explicit": raw.get("explicitContent") if isinstance(raw.get("explicitContent"), bool) else None,
            "provider": "jiosaavn", "coverURL": covers[-1] if covers else None,
            "sourceURL": page if link_token(page) else None}),
    }


def media_order(links, quality="auto"):
    """(kbps, address) pairs to try: best first, or the preferred quality, then lower ones, then higher ones."""
    if quality == "auto":
        return sorted(links.items(), reverse=True)
    wanted = int(quality)
    return sorted(links.items(), key=lambda item: (item[0] > wanted, abs(item[0] - wanted)))


COVER_WORDS = media.VERSION_WORDS | {"originally", "perfomed", "performed", "tribute", "lofi", "lullaby", "piano"}
MIN_PLAYS = 100_000  # in live answers, real releases had millions of plays; covers and re-uploads had at most ~31,000


def matches(query, song):
    """True if a song looks like what was searched for, for Auto search:
    - most of the query's words are in its title and artists, or all of them are in its artists. The album
      doesn't count, because covers often name the original artist there.
    - it isn't a karaoke, cover, instrumental or other version that wasn't asked for.
    - it has been played at least MIN_PLAYS times on JioSaavn, which re-uploads under a famous name don't reach.
    A wrong "no" only means Auto shows YouTube Music's results instead."""
    words = set(media.normalize(query).split())
    track = song["track"]
    title = set(media.normalize(track["title"]).split())
    artists = set(media.normalize(" ".join(track.get("artists", []))).split())
    if (song.get("plays") or 0) < MIN_PLAYS or (title & COVER_WORDS) - words:
        return False
    if track.get("language") == "instrumental" and "instrumental" not in words:
        return False
    return bool(words) and (words <= artists or (bool(title & words) and len(words & (title | artists)) >= 0.6 * len(words)))


def suitable(query, songs):
    """True if one of the first ten results matches the query."""
    return any(matches(query, song) for song in songs[:10])


# ---------------------------------------------------------------- requests

class _MediaRedirects(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if not allowed_media(newurl) or not newurl.startswith("https://"):
            raise urllib.error.URLError("redirected away from JioSaavn's media hosts")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


MEDIA_OPENER = urllib.request.build_opener(_MediaRedirects)


def reason(exc):
    """A short diagnostic without any address, because media links can carry temporary parameters."""
    if isinstance(exc, urllib.error.HTTPError):
        return f"HTTP {exc.code}"
    cause = getattr(exc, "reason", None) or exc
    text = f"{type(cause).__name__}: {cause}"
    if "SSL" in text or "TLS" in text or isinstance(cause, ConnectionResetError):
        text += ". Security software or a network filter on the computer may be blocking this site."
    return text[:300]


class Client:
    def __init__(self, base=DEFAULT_API, quality="auto", enabled=True, tokens=None):
        self.base, self.quality, self.enabled = clean_base(base), clean_quality(quality), enabled
        self.tokens_file = Path(tokens) if tokens else None
        self.lock = threading.Lock()
        self.slots = threading.BoundedSemaphore(4)  # requests to the API at once
        self.songs = OrderedDict()   # ID -> (time, song)
        self.tokens = None           # link token -> ID, kept between runs so known links work without the API
        self.paused_until = 0.0
        self.last_error = None

    # -- the API

    def get(self, path, timeout=API_TIMEOUT, **query):
        """The `data` of an API answer. Raises Problem."""
        if not self.enabled:
            raise Problem(503, "jiosaavn_off", "JioSaavn is turned off on your computer.")
        url = f"{self.base}/api{path}" + (f"?{urllib.parse.urlencode(query)}" if query else "")
        request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Accept": "application/json"})
        try:
            with self.slots, urllib.request.urlopen(request, timeout=timeout) as response:
                body = response.read(MAX_JSON + 1)
            answer = json.loads(body) if len(body) <= MAX_JSON else None
        except urllib.error.HTTPError as exc:
            exc.close()
            if exc.code == 404:
                raise Problem(404, "jiosaavn_not_found", "JioSaavn has no song for this link.", "HTTP 404")
            if exc.code == 429:
                raise self.failed(Problem(503, "jiosaavn_busy", "The JioSaavn API is limiting requests. Try again in a minute.",
                                          "HTTP 429"), pause=True)
            if exc.code == 400:
                raise self.failed(Problem(502, "jiosaavn_refused", "The JioSaavn API didn't accept the request.", "HTTP 400"))
            raise self.failed(unavailable(f"HTTP {exc.code}"), pause=True)
        except (OSError, http.client.HTTPException) as exc:
            raise self.failed(unavailable(reason(exc)), pause=True)
        except ValueError:
            answer = None
        if not isinstance(answer, dict) or answer.get("success") is not True:
            raise self.failed(Problem(502, "jiosaavn_bad_answer", "The JioSaavn API sent an unexpected answer.",
                                      "not the JSON this server knows"))
        return answer.get("data")

    def failed(self, problem, pause=False):
        self.last_error = f"{problem.message} ({problem.detail})" if problem.detail else problem.message
        if pause:
            self.paused_until = time.monotonic() + PAUSE
        return problem

    def resting(self):
        return time.monotonic() < self.paused_until

    def search(self, query, limit, timeout=API_TIMEOUT):
        data = self.get("/search/songs", timeout, query=query, page=1, limit=limit)  # JioSaavn counts pages from 1
        songs = [normalize_song(raw) for raw in _list(_dict(data).get("results"))]
        self.paused_until = 0.0
        return self.remember([s for s in songs if s and s["media"]])[:limit]  # without media it can't be played

    def song(self, song_id, fresh=False):
        with self.lock:
            when, known = self.songs.get(song_id, (0, None))
        if known and not fresh and time.monotonic() - when < FRESH:
            return known
        return self.first(self.get("/songs/" + urllib.parse.quote(song_id, safe="")), song_id)

    def song_id(self, url):
        """The stable song ID behind a jiosaavn.com link, asking the API only for links not seen before."""
        token = link_token(url)
        if not token:
            raise Problem(400, "unsupported_link", "Paste a link to a single JioSaavn song.")
        with self.lock:
            known = self.load_tokens().get(token)
        if known:
            return known
        song = self.first(self.get("/songs", link=f"https://www.jiosaavn.com/song/x/{token}"))
        with self.lock:
            self.load_tokens()[token] = song["id"]
            self.save_tokens()
        return song["id"]

    def first(self, data, song_id=None):
        songs = [s for s in (normalize_song(raw) for raw in _list(data)) if s and song_id in (None, s["id"])]
        if not songs:
            raise Problem(404, "jiosaavn_not_found", "JioSaavn has no details for this song.")
        return self.remember(songs[:1])[0]

    def remember(self, songs):
        with self.lock:
            known, before = self.load_tokens(), len(self.tokens)
            for song in songs:
                self.songs[song["id"]] = (time.monotonic(), song)
                self.songs.move_to_end(song["id"])
                if song["token"]:
                    known[song["token"]] = song["id"]
            while len(self.songs) > 300:
                self.songs.popitem(last=False)
            if len(known) != before:
                self.save_tokens()
        return songs

    def load_tokens(self):
        if self.tokens is None:
            try:
                data = json.loads(self.tokens_file.read_text(encoding="utf-8"))
                self.tokens = {k: v for k, v in data.items() if isinstance(v, str) and SONG_ID.match(v)}
            except (OSError, ValueError, AttributeError):
                self.tokens = {}
        return self.tokens

    def save_tokens(self):
        while len(self.tokens) > 5000:
            self.tokens.pop(next(iter(self.tokens)))
        if not self.tokens_file:
            return
        try:
            self.tokens_file.parent.mkdir(parents=True, exist_ok=True)
            temp = self.tokens_file.with_suffix(".tmp")
            temp.write_text(json.dumps(self.tokens), encoding="utf-8")
            os.replace(temp, self.tokens_file)
        except OSError:
            pass  # only a memory; the next run asks the API again

    # -- the audio

    def fetch(self, song, folder, accept, stopping=lambda: False):
        """Saves the song's audio in `folder` and returns what `accept(path, song, kbps)` makes of it.

        Tries each listed quality once. If none works, the media links may have expired: the song is
        looked up again and the new links are tried once. `accept` raises ValueError to refuse a file.
        """
        deadline = time.monotonic() + MEDIA_SECONDS
        last = "the API listed no playable audio"
        for attempt in (1, 2):
            if attempt == 2:
                try:
                    song = self.song(song["id"], fresh=True)
                except Problem as problem:
                    last = f"{last}; looking the song up again failed: {problem.message}"
                    break
            for kbps, address in media_order(song["media"], self.quality):
                if stopping():
                    raise Problem(503, "server_stopping", "The server was stopped during the download.")
                if time.monotonic() > deadline:
                    raise self.failed(Problem(504, "timeout", "JioSaavn's audio took too long to arrive.", last))
                target = Path(folder) / f"jiosaavn-{kbps}.mp4"
                try:
                    started = time.monotonic()
                    size = self.save(address, target, deadline, stopping)
                    media.log(f"jiosaavn {song['id']}: {kbps} kbps, {size} bytes in {time.monotonic() - started:.1f}s")
                    return accept(target, song, kbps)
                except (OSError, http.client.HTTPException, ValueError) as exc:
                    last = f"{kbps} kbps: {exc if isinstance(exc, ValueError) else reason(exc)}"
                    media.warn(f"jiosaavn {song['id']}: {last}")
                    target.unlink(missing_ok=True)
        raise self.failed(Problem(502, "jiosaavn_no_audio", "JioSaavn's audio for this song isn't available right now.", last))

    @staticmethod
    def save(address, target, deadline, stopping):
        """Downloads one media file completely, or raises. Returns its size."""
        request = urllib.request.Request(address, headers={"User-Agent": USER_AGENT, "Accept": "audio/*, video/mp4"})
        with MEDIA_OPENER.open(request, timeout=15) as response:
            kind = (response.headers.get("Content-Type") or "").split(";")[0].strip().lower()
            if response.status != 200:
                raise ValueError(f"HTTP {response.status}")
            if not (kind.startswith("audio/") or kind in ("video/mp4", "application/octet-stream", "binary/octet-stream")):
                raise ValueError(f"not audio ({kind or 'no content type'})")
            length = response.headers.get("Content-Length")
            expected = int(length) if length and length.isdigit() else None
            if expected and expected > MAX_AUDIO:
                raise ValueError("the file is too large")
            size = 0
            with target.open("wb") as out:
                while chunk := response.read(256 * 1024):
                    size += len(chunk)
                    if size > MAX_AUDIO:
                        raise ValueError("the file is too large")
                    if stopping() or time.monotonic() > deadline:
                        raise ValueError("stopped before it was complete")
                    out.write(chunk)
        if not size or (expected is not None and size != expected):
            raise ValueError(f"incomplete ({size} of {expected} bytes)")
        return size

    def check(self):
        """A line for the tray's connection check: one small search."""
        started = time.monotonic()
        if not self.search("Kesariya", 5):  # how it looks when JioSaavn refuses the API itself
            raise Problem(502, "jiosaavn_empty", "The JioSaavn API answered, but returned no songs.", "empty test search")
        return f"JioSaavn API is working (answered in {time.monotonic() - started:.1f}s)."
