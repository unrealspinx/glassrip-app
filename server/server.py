#!/usr/bin/env python3
"""GlassRip companion server: a small media downloader for personal audio backup.

Run it on your computer, then point the GlassRip iPhone app at http://<computer-ip>:8000.
The HTTP contract is described in README.md ("Server API").

Environment variables
  RIP_TOKEN       optional shared secret; clients must send it in X-GlassRip-Token
  RIP_REMOTE_KEY  a long random key (24 characters or more) that turns on a second listener for use away
                  from home. It is on 127.0.0.1 only, for Tailscale Funnel or another HTTPS proxy on this
                  computer, and answers nothing without the key in X-GlassRip-Token.
  RIP_REMOTE_PORT that listener's port (default: RIP_PORT + 1)
  RIP_FUNNEL      set to 1 to publish that listener with Tailscale Funnel while the server runs
  YTDLP_BROWSER   optional browser name passed to yt-dlp --cookies-from-browser (e.g. firefox)
  RIP_PORT        optional port (default 8000)
  RIP_CACHE_DIR   optional folder for prepared audio (default: the user's cache folder, see README)
  RIP_CACHE_MB    optional size limit for that folder in MB (default 2048); oldest tracks go first
  RIP_SPOTIFY_MATCH  "spotdl" sends every Spotify link through SpotDL. By default the server first looks
                  for a YouTube Music song that clearly matches the Spotify track, and uses SpotDL
                  only when none does
  RIP_JIOSAAVN    set to 0 to turn the JioSaavn source off (default: on)
  JIOSAAVN_API_BASE_URL  optional address of another jiosaavn-api instance (default https://saavn.sumit.co)
  RIP_JIOSAAVN_QUALITY   auto (default, the best that works), 320, 160 or 96

The tray utility (tray_app.py) runs this same file with RIP_MANAGED=1, which makes the server
stop when its standard input closes, and RIP_INSTANCE, which /health echoes back.
"""

import base64
import hmac
import json
import logging
import os
import platform
import re
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from collections import Counter, OrderedDict, deque
from concurrent.futures import ThreadPoolExecutor, TimeoutError as FutureTimeout, wait as wait_futures
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from socketserver import TCPServer
from importlib import metadata
from pathlib import Path
from urllib.parse import parse_qs, quote, urlsplit

import cache
import http_source
import jiosaavn
import media
import music_folder
import online
import pages
import quality
import spares
from logs import ANSI, PRIORITY_FLAG, PRIORITY_NAME, log, raise_priority, redact, setup, severity

SERVER_VERSION = "1.6.1"
PORT = int(os.environ.get("RIP_PORT", "8000"))
TOKEN = os.environ.get("RIP_TOKEN", "").strip()
REMOTE_KEY = os.environ.get("RIP_REMOTE_KEY", "").strip()
REMOTE_PORT = int(os.environ.get("RIP_REMOTE_PORT") or PORT + 1)
REMOTE = {"server": None, "funnel": None, "problem": None}  # the running second listener, if any
BROWSER = os.environ.get("YTDLP_BROWSER", "").strip()
INSTANCE = os.environ.get("RIP_INSTANCE", "")
TIMEOUT_SECONDS = 15 * 60
MAX_BODY = 16 * 1024
TIDAL_MESSAGE = "Tidal links are accepted but not currently supported by this backend."

AUDIO_TYPES = {
    ".m4a": "audio/mp4", ".mp3": "audio/mpeg", ".aac": "audio/aac", ".flac": "audio/flac",
    ".opus": "audio/ogg", ".ogg": "audio/ogg", ".wav": "audio/wav",
}

PREP_SLOTS = threading.BoundedSemaphore(2)    # at most two preparations the user asked for at once,
PREFETCH_SLOT = threading.BoundedSemaphore(1)  # plus one for the next song in the app's queue
SOURCE_SLOTS = threading.BoundedSemaphore(2)  # a source's copies have their own, so a slow source delays nothing else
JOBS = OrderedDict()               # last few /download jobs, so older apps can read stage and metadata
JOBS_LOCK = threading.Lock()
MOTION_LOCK = threading.Lock()     # one animated artwork conversion at a time
STOPPING = threading.Event()
ACTIVE = set()                     # running yt-dlp/SpotDL processes
ACTIVE_LOCK = threading.Lock()
JOB_ID = re.compile(r"^[A-Za-z0-9-]{8,64}$")

CACHE = cache.Cache(cache.default_dir(), cache.default_limit())
PREP = {}                          # key -> stage of a preparation that is queued, running or failed
PREP_THREADS = set()
STREAMS = Counter()                # key -> open /stream responses
STATE_LOCK = threading.Lock()
STATE_CHANGED = threading.Condition(STATE_LOCK)  # wakes GET /tracks/<key>?wait= when a stage changes
LAST_ERROR = {}
ART_URLS = OrderedDict()           # key -> thumbnail URL from recent searches
ART_CACHE = OrderedDict()          # key -> (bytes, MIME type)
ART_HOSTS = ("ytimg.com", "googleusercontent.com", "ggpht.com", "saavncdn.com", "scdn.co", "mzstatic.com")  # last two: artist pictures
CHUNK = 64 * 1024
SPOTIFY_ID = re.compile(r"^[A-Za-z0-9]{22}$")
MUSIC = music_folder.MusicFolder(os.environ.get("RIP_MUSIC_FOLDER", "").strip() or None)
LOSSLESS_CODECS = ["alac"]          # what lossless copies are sent as (FLAC and others are converted); the app lists these
LOSSLESS = {}                      # key -> the lossless copy the app asked for last: {"key": "ll-...", tool, url, opus}
                                   # or a source's copy: {"key": "hs-...", "until": ..., "details": ...}, see source_status
SOURCES = http_source.Sources()    # HTTPS sources the user added; main() reads the saved ones
COPIES = ("ll-", "hs-")            # keys of a song's other copies: from the music folder, from a source
SOURCE_DETAILS_WAIT = 60           # seconds a source's copy of a pasted link waits for the ordinary copy's title
QUALITY_LOCK = threading.Lock()
QUALITY_PROBES = {}                # (key, etag) -> Event while one request measures a copy prepared before 1.6.0
QUALITY_KNOWN = {}                 # (key, etag) -> what that found, failures too, so polling doesn't measure again
SEEDS = OrderedDict()              # key -> title, artists, length and artwork of a recent search result
DETAILS = ThreadPoolExecutor(max_workers=4, thread_name_prefix="details")
DETAILS_GRACE = 6                  # seconds finished audio waits for details that are still being looked up
PREFETCH_DETAILS_GRACE = 20        # the same for the next song in the queue
NO_LYRICS = {"plain": None, "synced": None, "source": None, "syncedSource": None, "instrumental": False, "wordSync": False}
QUICK_SPOTIFY = os.environ.get("RIP_SPOTIFY_MATCH", "").strip().lower() != "spotdl"
MATCHES = cache.Matches(CACHE.root / "state" / "matches.json")
YOUTUBE_SESSION = cache.YouTubeSession(CACHE.root / "state" / "youtube-session.txt")
try:
    JIOSAAVN = jiosaavn.Client(os.environ.get("JIOSAAVN_API_BASE_URL"), os.environ.get("RIP_JIOSAAVN_QUALITY"),
                               os.environ.get("RIP_JIOSAAVN", "").strip().lower() not in ("0", "off", "false", "no"),
                               CACHE.root / "state" / "jiosaavn-links.json")
except ValueError as exc:
    sys.exit(f"{exc} Check JIOSAAVN_API_BASE_URL and RIP_JIOSAAVN_QUALITY.")
LOOKUPS = OrderedDict()            # key -> Lookup, newest last
LOOKUP_LOCK = threading.Lock()
LOOKUP_QUEUE = {"next": None, "ahead": [], "thread": None}  # "ahead": search results nobody asked for yet
LOOKUP_TTL = 15 * 60
_ahead = os.environ.get("RIP_LOOKAHEAD", "5").strip()
LOOKAHEAD = max(0, min(5, int(_ahead))) if _ahead.isdigit() else 5  # YouTube results looked up after a search; 0 turns it off
PREPARE_TOP = os.environ.get("RIP_PREPARE_TOP", "1").strip() != "0"  # prepare the first result's audio before a tap
PREPARE_TOP_DELAY = 1.5            # seconds without a newer search before that starts
TOP = {"timer": None, "opus": None}  # opus: what the app asked for last; None until its first /resolve


class Failure(Exception):
    def __init__(self, status, code, message, detail=None):
        super().__init__(message)
        self.status, self.code, self.message, self.detail = status, code, message, detail

    def payload(self):
        body = {"error": self.message, "code": self.code}
        if self.detail:
            body["detail"] = self.detail
        return body


# ---------------------------------------------------------------- routing

def host_matches(host, domain):
    return host == domain or host.endswith("." + domain)


def classify(url):
    """Return (tool, url) for a supported single-track link: tool is yt-dlp, spotdl, jiosaavn or tidal."""
    if not isinstance(url, str) or not url.strip():
        raise ValueError("Send JSON like {\"url\": \"https://...\"}.")
    url = url.strip()
    parts = urlsplit(url)
    host = (parts.hostname or "").lower()
    path = parts.path.rstrip("/")
    if parts.scheme not in ("http", "https") or not host:
        raise ValueError("The link must start with http:// or https://.")

    if host_matches(host, "youtube.com") or host_matches(host, "youtube-nocookie.com"):
        has_video = "v" in parse_qs(parts.query) or path.split("/")[1:2] in (["shorts"], ["live"], ["embed"])
        if not has_video:
            raise ValueError("Paste a link to a single YouTube video or song, not a playlist, album or channel.")
        return "yt-dlp", url
    if host == "youtu.be":
        if len(path) <= 1:
            raise ValueError("That youtu.be link has no video ID.")
        return "yt-dlp", url
    if host_matches(host, "tidal.com"):
        if "/track/" not in path + "/":
            raise ValueError("Paste a link to a single Tidal track, not an album or playlist.")
        return "tidal", url
    if host == "open.spotify.com":
        segments = [s for s in path.split("/") if s]
        if segments and segments[0].startswith("intl-"):
            segments = segments[1:]
        if len(segments) != 2 or segments[0] != "track" or not SPOTIFY_ID.match(segments[1]):
            raise ValueError("Paste a link to a single Spotify track (open.spotify.com/track/...).")
        return "spotdl", f"https://open.spotify.com/track/{segments[1]}"  # drops ?si= and anything else
    if host in ("jiosaavn.com", "www.jiosaavn.com"):
        if not jiosaavn.link_token(url):
            raise ValueError("Paste a link to a single JioSaavn song, not an album, playlist or artist.")
        return "jiosaavn", f"https://www.jiosaavn.com{path}"
    raise ValueError(f"Unsupported host '{host}'. Use a YouTube, YouTube Music, JioSaavn, Spotify or Tidal track link.")


def key_for(tool, url):
    """The track's stable key. A JioSaavn link names its song only through the API, unless it was seen before."""
    if tool != "jiosaavn":
        return cache.track_key(tool, url)
    try:
        return "js-" + JIOSAAVN.song_id(url)
    except jiosaavn.Problem as problem:
        raise Failure(problem.status, problem.code, problem.message, problem.detail)


# ---------------------------------------------------------------- tools

def js_runtimes():
    return [name for name in ("deno", "node", "bun") if shutil.which(name)]


def ytdlp_extra_args():
    """Options for yt-dlp, both direct and inside SpotDL. Deno is enabled by default; others must be named."""
    args = []
    for runtime in js_runtimes():
        if runtime != "deno":
            args += ["--js-runtimes", runtime]
    if BROWSER:
        args += ["--cookies-from-browser", BROWSER]
    return args


def build_command(tool, url, workdir):
    """SpotDL's command for a Spotify link. YouTube links use the two yt-dlp steps (ytdlp_command)."""
    if tool == "spotdl":
        cmd = [
            sys.executable, "-m", "spotdl", "download", url,
            "--audio", "youtube-music", "youtube",
            "--lyrics",  # none: media.py finds lyrics itself, and SpotDL would otherwise use Genius
            "--format", "m4a",
            "--output", str(Path(workdir) / "{artists} - {title}.{output-ext}"),
            "--save-file", str(Path(workdir) / "track.spotdl"),
            "--threads", "1",
        ]
        extra = ytdlp_extra_args()
        if extra:
            cmd += ["--yt-dlp-args", " ".join(shlex.quote(a) for a in extra)]
        return cmd
    raise ValueError(f"no single command for {tool}")


# yt-dlp asks YouTube as two apps by default. The TV app is sometimes given a pre-roll ad, and yt-dlp
# then waits ("Sleeping 5 seconds as required by the site"). The visionOS app gets the same audio
# formats without it, so it is asked alone first; the defaults remain the fallback.
FIRST_CLIENT = ["--extractor-args", "youtube:player_client=visionos"]
AAC_FORMAT = "bestaudio[ext=m4a]/bestaudio/best"
# YouTube's own Opus at about 77 kbps (itag 250): 40% smaller than its 128 kbps AAC and made from the same
# master, so nothing is converted twice. Only for apps that ask for it (GlassRip 1.4.4 and later, on an
# iPhone that can play it); a video without it falls back to AAC.
OPUS_FORMAT = "250/" + AAC_FORMAT
AUDIO = threading.local()  # AUDIO.opus: the preparation running on this thread was asked for Opus


def wants_opus():
    return getattr(AUDIO, "opus", False)


def ytdlp_command(step, source, workdir, client=FIRST_CLIENT, cookies=None, wanted=AAC_FORMAT):
    """yt-dlp in two steps, so the slower first one can run before the user taps Play.

    lookup    finds the audio formats and writes workdir/track.info.json; downloads nothing
    download  fetches the format chosen in that file into workdir/audio/. The site's required wait
              (available_at in the file) counts from the lookup, so it has often passed already.
    """
    wanted = wanted if step == "download" else AAC_FORMAT  # the download redoes the lookup's format choice
    common = ["--no-playlist", "--playlist-items", "1", "--format", wanted, "--no-progress", *ytdlp_extra_args()]
    if step == "lookup":
        session = ["--cookies", str(cookies)] if cookies else []
        return [sys.executable, "-m", "yt_dlp", *common, *client, *session, "--skip-download", "--write-info-json",
                "--paths", str(workdir), "--output", "track.%(ext)s", "--", source]
    return [sys.executable, "-m", "yt_dlp", *common, "--load-info-json", str(source), "--fixup", "never",
            "--paths", str(Path(workdir) / "audio"), "--output", "source.%(ext)s"]


def child_env():
    env = {k: v for k, v in os.environ.items() if k not in ("RIP_TOKEN", "RIP_REMOTE_KEY", "RIP_INSTANCE", "RIP_MANAGED")}
    env.update(PYTHONUTF8="1", PYTHONIOENCODING="utf-8", PYTHONUNBUFFERED="1", COLUMNS="300", NO_COLOR="1", TERM="dumb")
    return env


def last_error_line(output):
    lines = [ANSI.sub("", line).strip(" │┃|") for line in output.splitlines()]
    lines = [line.strip() for line in lines if line.strip()]
    errors = [line for line in lines if re.search(r"error|exception|forbidden|unable|failed|not found", line, re.I)]
    line = (errors or lines or ["no output"])[-1]
    return redact(line, TOKEN, REMOTE_KEY)[:300]


def diagnose(tool, output):
    """Turn tool output into a Failure with a short message and a diagnostic line."""
    text = ANSI.sub("", output)
    detail = last_error_line(output)
    name = "SpotDL" if tool == "spotdl" else "yt-dlp"
    if re.search(r"ffmpeg (is )?not (found|installed)|ffprobe and ffmpeg not found|FFmpegNotFound", text, re.I):
        return Failure(500, "ffmpeg_missing", "FFmpeg is not installed or not on PATH on the computer.", detail)
    if re.search(r"Postprocessing|FFmpegError|Conversion failed|ffmpeg exited", text, re.I):
        return Failure(500, "conversion_failed", "Converting the audio to M4A with FFmpeg failed.", detail)
    if "Unsupported URL" in text:
        return Failure(400, "unsupported_url", "yt-dlp does not support this link.", detail)
    if re.search(r"Sign in to confirm|confirm you.re not a bot", text, re.I):
        return Failure(502, "sign_in_required",
                       "YouTube asked for a sign-in. Set YTDLP_BROWSER on the computer to use browser cookies.", detail)
    if re.search(r"HTTP Error 403|403: Forbidden", text):
        hint = "" if js_runtimes() else " Install Deno or Node.js on the computer so yt-dlp can solve YouTube's checks."
        return Failure(502, "upstream_forbidden",
                       f"YouTube refused the audio download (HTTP 403), so this is a provider problem, not Spotify.{hint}",
                       detail)
    if re.search(r"Video unavailable|Private video|This video is not available|not available in your country", text, re.I):
        return Failure(502, "unavailable", "The matching YouTube audio is unavailable.", detail)
    if re.search(r"LookupError|No results found|Could not match|no match", text, re.I):
        return Failure(404, "no_match", "SpotDL found no matching audio on YouTube Music or YouTube for this track.", detail)
    if re.search(r"SpotifyException|spotipy|invalid_client|rate.?limit|HTTP Error 429|status code 429", text, re.I) and tool == "spotdl":
        return Failure(502, "spotify_metadata", "Spotify's metadata lookup failed or was rate-limited.", detail)
    if re.search(r"AudioProviderError|YT-DLP download error|DownloadError", text):
        return Failure(502, "provider_failed", "The YouTube download inside SpotDL failed.", detail)
    return Failure(502, "tool_failed", f"{name} did not produce an audio file.", detail)


def find_audio(workdir):
    files = [p for p in Path(workdir).rglob("*")
             if p.is_file() and p.suffix.lower() in AUDIO_TYPES and ".tagging." not in p.name]
    files.sort(key=lambda p: (p.suffix.lower() != ".m4a", -p.stat().st_size))
    return files[0] if files else None


def kill_tree(process):
    """Ends a process this server started, including its own children (such as FFmpeg)."""
    if process.poll() is not None:
        return
    if os.name == "nt":
        subprocess.run(["taskkill", "/PID", str(process.pid), "/T", "/F"], stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    else:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass


def tool_options():
    """Popen settings for the tools: output and errors in one stream of text, logged line by line."""
    return dict(env=child_env(), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                encoding="utf-8", errors="replace", start_new_session=os.name != "nt",
                **({"creationflags": PRIORITY_FLAG} if PRIORITY_FLAG else {}))


def helper_options():
    """Popen settings for spotify_search.py: JSON on standard output, library messages apart."""
    options = dict(tool_options(), stderr=subprocess.PIPE)
    options["env"]["RIP_SPOTIFY_QUERIES"] = str(CACHE.root / "state" / "spotify-queries.json")
    return options


def register(process):
    with ACTIVE_LOCK:
        ACTIVE.add(process)


SPARES = spares.Spares({
    "yt-dlp": (["yt_dlp", "yt_dlp.extractor.youtube"], tool_options),
    "spotify": (["--init", "spotify_search:init", "spotify_search"], helper_options),
}, on_start=register)


def run_tool(tool, cmd, workdir, on_start=None):
    """Runs a tool, logging each output line as it arrives. Returns (exit code, output).

    yt-dlp runs in a process that imported it ahead of time (spares.py); on_start receives the process.
    """
    try:
        if cmd[:3] == [sys.executable, "-m", "yt_dlp"]:
            process = SPARES.start("yt-dlp", "yt_dlp", cmd[3:], workdir)
        else:
            process = subprocess.Popen(cmd, cwd=workdir, stdin=subprocess.DEVNULL, **tool_options())
    except OSError as exc:
        raise Failure(500, "tool_missing", f"Could not start {tool}.", str(exc))
    register(process)
    if on_start:
        on_start(process)
    lines = deque(maxlen=5000)

    def read():
        with process.stdout:
            for line in process.stdout:
                line = ANSI.sub("", line).rstrip()
                if line:
                    lines.append(line)
                    log.log(severity(line), "[%s] %s", tool, line)

    reader = threading.Thread(target=read, daemon=True)
    reader.start()
    try:
        if STOPPING.is_set():
            kill_tree(process)
        process.wait(timeout=TIMEOUT_SECONDS)
    except subprocess.TimeoutExpired:
        kill_tree(process)
        raise Failure(504, "timeout", "The download took too long and was stopped.")
    finally:
        reader.join(timeout=5)
        with ACTIVE_LOCK:
            ACTIVE.discard(process)
    return process.returncode, "\n".join(lines)


def run_download(tool, url, workdir):
    """Runs yt-dlp or SpotDL and returns the audio path. Retries once on YouTube's intermittent 403."""
    for attempt in (1, 2):
        cmd = build_command(tool, url, workdir)
        started = time.monotonic()
        exit_code, output = run_tool(tool, cmd, workdir)
        if STOPPING.is_set():
            raise Failure(503, "server_stopping", "The server was stopped during the download.")
        audio = find_audio(workdir)
        if audio:
            media.log(f"{tool} finished in {time.monotonic() - started:.0f}s: {audio.name}")
            return audio
        failure = diagnose(tool, output)
        log.error("%s produced no audio (attempt %d, exit code %s)", tool, attempt, exit_code)
        if failure.code != "upstream_forbidden" or attempt == 2:
            raise failure
        log.warning("YouTube answered 403; retrying once")
        for leftover in Path(workdir).iterdir():
            if leftover.is_file():
                leftover.unlink()


def tool_version(package):
    try:
        return metadata.version(package)
    except metadata.PackageNotFoundError:
        return None


def ffmpeg_version():
    if not shutil.which("ffmpeg"):
        return None
    try:
        first = subprocess.run(["ffmpeg", "-version"], capture_output=True, text=True, timeout=10).stdout
        return first.split("\n", 1)[0].replace("ffmpeg version ", "").split(" Copyright")[0].strip() or "unknown"
    except Exception:
        return "unknown"


FFMPEG_VERSION = ffmpeg_version()


# ---------------------------------------------------------------- preparing audio

def fetch_track(tool, url, workdir, on_stage=lambda stage: None, key=None):
    """Downloads, converts and tags one track in workdir. Returns (audio, track, lyrics, artwork, file name)."""
    if STOPPING.is_set():
        raise Failure(503, "server_stopping", "The server is stopping.")
    on_stage("downloading")
    media.log(f"{tool}: {url}")
    key = key or key_for(tool, url)
    if tool == "jiosaavn":
        return jiosaavn_audio(key, url, workdir, on_stage)
    if tool == "local":
        return local_audio(key, url, workdir, on_stage)
    if tool == "source":
        return source_audio(key, url, workdir, on_stage)
    if tool != "spotdl":
        return youtube_audio(key, url, workdir, on_stage, take_lookup(key))
    quick = quick_spotify(key, url, workdir, on_stage)
    if quick:
        return quick
    audio = run_download(tool, url, workdir)
    on_stage("metadata")
    track, lyrics, artwork, name = describe_track(media.spotify_track(workdir), audio)
    return audio, track, lyrics, artwork, name


def jiosaavn_audio(key, url, workdir, on_stage):
    """A JioSaavn song: its own metadata, and its AAC audio copied without converting it again."""
    try:
        song = JIOSAAVN.song(key[3:])
        track = {**song["track"], "sourceURL": song["track"].get("sourceURL") or url}
        details = DETAILS.submit(look_up_details, track)
        start_motion_early(key, details)

        def accept(source, song, kbps):
            try:
                audio = make_m4a(source, workdir)
            except Failure as failure:
                if failure.code == "ffmpeg_missing":
                    raise
                raise ValueError(f"not usable audio ({failure.detail})")
            length, expected = media.audio_duration(audio), track.get("duration")
            if not length:
                raise ValueError("the audio has no length")
            if expected and length < expected * 0.8 - 2:
                raise ValueError(f"only {length:.0f} of {expected:.0f} seconds")
            return audio
        audio = JIOSAAVN.fetch(song, workdir, accept, STOPPING.is_set)
    except jiosaavn.Problem as problem:
        raise Failure(problem.status, problem.code, problem.message, problem.detail)
    _, lyrics, artwork = wait_for_details(details, on_stage, key)
    return finish_audio(audio, track, lyrics, artwork, track.get("duration"))


def base_key(key):
    """The song's own key for a lossless copy's key ("ll-yt-..." -> "yt-...")."""
    return key[3:] if key.startswith(COPIES) else key


def known_track(key):
    """What the computer knows about a song before it has any audio for it: its ordinary prepared copy's
    details, or a recent search result."""
    meta = CACHE.get(key)
    return dict(meta["track"]) if meta and meta.get("track") else seed_track(key)


def local_audio(key, path, workdir, on_stage):
    """A lossless copy of a file in the music folder, as ALAC in M4A. The original is only read. The song's
    details come from its ordinary copy when there is one, so lyrics and artwork match what the app shows."""
    if not shutil.which("ffmpeg"):
        raise Failure(500, "ffmpeg_missing", "FFmpeg is not installed or not on PATH on the computer.")
    source = Path(path)
    if not source.is_file():
        raise Failure(404, "local_file_missing", "The lossless file is no longer in the music folder.", str(source))
    meta = CACHE.get(base_key(key))
    details = None
    if not (meta and meta.get("track")):
        seed = known_track(base_key(key)) or {"title": source.stem}
        details = DETAILS.submit(look_up_details, seed)
    AUDIO.source_quality = quality.inspect(source)  # what it is made from, for audioQuality's sourceCodec
    target = Path(workdir) / "track.m4a"
    codec = ["-c:a", "copy"] if source.suffix.lower() == ".m4a" else ["-c:a", "alac"]
    cmd = ["ffmpeg", "-hide_banner", "-nostdin", "-loglevel", "error", "-y", "-i", str(source),
           "-map", "0:a:0", "-vn", *codec, "-map_metadata", "-1", "-movflags", "+faststart", str(target)]
    exit_code, output = run_tool("ffmpeg", cmd, workdir)
    if exit_code != 0 or not target.is_file() or target.stat().st_size == 0:
        raise Failure(500, "conversion_failed", "Making an ALAC copy of the lossless file with FFmpeg failed.",
                      last_error_line(output))
    if details is None:
        artwork = (base64.b64decode(meta["artwork"]["base64"]), meta["artwork"]["mimeType"]) if meta.get("artwork") else None
        track, lyrics = dict(meta["track"]), dict(meta.get("lyrics") or NO_LYRICS)
    else:
        track, lyrics, artwork = wait_for_details(details, on_stage, key)
        track = track or {"title": source.stem}
    return finish_audio(target, track, lyrics, artwork, track.get("duration"))


# -- HTTPS sources the user added (http_source.py). The song's ordinary copy is always prepared beside the
# source's, so a source that is slow, limited or broken only costs the wait below.

def source_video(key):
    """The YouTube video ID already known for a song, or None. Never looks one up."""
    if key.startswith("yt-"):
        return key[3:]
    match = MATCHES.get(key) if key.startswith("sp-") else None
    return match["video"] if match and cache.YOUTUBE_ID.match(match["video"]) else None


def source_audio(key, url, workdir, on_stage):
    """A source's copy of a song, in M4A: FLAC becomes ALAC, ALAC and AAC are copied as they are. Its details
    are the ordinary copy's when that is ready, so the app shows the same song either way."""
    own = base_key(key)
    match = MATCHES.get(own) if own.startswith("sp-") else None
    known = known_track(own) or (match and match["track"])
    with STATE_LOCK:
        details = LOSSLESS.get(own, {}).pop("details", None)
    if details is None and known and not CACHE.get(own):
        details = DETAILS.submit(look_up_details, known)
    try:
        found, AUDIO.source = SOURCES.fetch(source_video(own), workdir, (known or {}).get("duration"), STOPPING.is_set)
    except http_source.Problem as problem:
        raise Failure(problem.status, problem.code, problem.message, problem.detail)
    AUDIO.source_quality = quality.inspect(found.path, found.container)
    target = Path(workdir) / "track.m4a"
    cmd = ["ffmpeg", "-hide_banner", "-nostdin", "-loglevel", "error", "-y", "-protocol_whitelist", "file",
           "-f", found.container, "-i", str(found.path), "-map", "0:a:0", "-vn",
           "-c:a", "alac" if found.codec == "flac" else "copy", "-map_metadata", "-1", "-movflags", "+faststart", str(target)]
    exit_code, output = run_tool("ffmpeg", cmd, workdir)
    length = media.audio_duration(target) if exit_code == 0 and target.is_file() else None
    if not length or abs(length - found.duration) > 2:
        raise Failure(502, "source_no_audio", "The source's audio for this song couldn't be used.",
                      last_error_line(output) if output else f"only {length or 0:.0f} of {found.duration:.0f} seconds are readable")
    meta, waited = CACHE.get(own), time.monotonic()
    while not meta and not known and preparing(own) and time.monotonic() - waited < SOURCE_DETAILS_WAIT:
        time.sleep(0.1)  # a pasted link: only the ordinary copy finds out what the song is called
    meta = CACHE.get(own)
    if meta and meta.get("track"):
        track, lyrics = dict(meta["track"]), dict(meta.get("lyrics") or NO_LYRICS)
        artwork = (base64.b64decode(meta["artwork"]["base64"]), meta["artwork"]["mimeType"]) if meta.get("artwork") else None
    elif known:
        track, lyrics, artwork = wait_for_details(details, on_stage, key) if details else ({}, dict(NO_LYRICS), None)
        track = dict(track or known)  # the ordinary copy may use the same details: change only a copy
    else:
        raise Failure(502, "source_no_details", "The song's title isn't known, so the source's audio wasn't used.")
    if track.get("duration") and abs(length - float(track["duration"])) > http_source.LENGTH_TOLERANCE:
        raise Failure(502, "source_no_audio", "The source's audio isn't this song's length.",
                      f"{length:.0f}s instead of {float(track['duration']):.0f}s")
    if not SOURCES.is_on(AUDIO.source):
        raise Failure(503, "source_off", "The source was turned off or removed.")
    return finish_audio(target, track, lyrics, artwork, track.get("duration"))


def running_details(key):
    """The details an early lookup is already finding for this song, without taking the lookup."""
    with LOOKUP_LOCK:
        lookup = LOOKUPS.get(key)
    return lookup.details if lookup and lookup.fresh() else None


def source_copy(key):
    """The prepared copy of a song from a source, or None if there is none or its source is off or removed."""
    meta = CACHE.get("hs-" + key)
    return meta if meta and SOURCES.is_on(meta.get("source")) else None


def source_status(key, choice):
    """A song's status while a source is asked for it too. Until choice["until"] the source's copy is waited
    for; after that, whichever copy is ready first is used. A source that fails is left out at once."""
    with STATE_LOCK:  # read before the cache: a copy is in the cache before its preparation is forgotten
        copy = dict(PREP.get(choice["key"]) or {})
    if meta := source_copy(key):
        lossless = {"lossless": True} if meta.get("codec") in http_source.LOSSLESS_CODECS else {}
        return dict(stored_status(choice["key"]) or {}, key=key, **lossless)
    own = stored_status(key)
    failed = copy.get("stage") in (None, "failed") or not SOURCES.enabled()
    late = time.monotonic() >= choice["until"]
    if failed or (late and own and own.get("stage") == "ready"):
        with STATE_LOCK:
            if LOSSLESS.get(key) is choice:
                del LOSSLESS[key]
        if not own:
            start_prepare(key, choice["tool"], choice["url"], opus=choice["opus"])
        return stored_status(key)
    if late and own and own.get("stage") != "failed":
        return own
    return dict(copy, key=key)


def forget_source_copies():
    """After a source was removed: its prepared copies go, and songs use their ordinary ones."""
    with STATE_LOCK:
        for key in [k for k, choice in LOSSLESS.items() if "until" in choice]:
            del LOSSLESS[key]
    CACHE.clear(streaming_keys(), "hs-")


def lossless_for(key):
    """The lossless copy's key when the app's last /resolve for this song got one, else None."""
    with STATE_LOCK:
        choice = LOSSLESS.get(key)
    if choice and "until" in choice and not source_copy(key):
        return None  # a source is still being asked; the ordinary copy can be playing meanwhile
    return choice["key"] if choice else None


def describe_track(track, audio=None):
    """Spotify titles for YouTube tracks when they match clearly, then artwork, lyrics and tags. Never raises."""
    if track.get("provider") not in media.CANONICAL:
        try:
            duration = (audio and media.audio_duration(audio)) or track.get("duration")
            track = media.match_spotify(track, duration, env=child_env(), search=spotify_helper)
        except Exception as exc:
            media.warn(f"Spotify title lookup failed: {type(exc).__name__}: {exc}")
    track, lyrics, artwork = media.enrich(track, audio)
    log_details(track, lyrics, artwork)
    name = media.safe_filename(media.display_name(track, audio.stem), audio.suffix) if audio else None
    return track, lyrics, artwork, name


def log_details(track, lyrics, artwork):
    media.log(f"metadata: title={'yes' if track.get('title') else 'no'} "
              f"artwork={'yes' if artwork else 'no'} plain lyrics={lyrics.get('source') or 'none'} "
              f"synced lyrics={lyrics.get('syncedSource') or 'none'}{' (word by word)' if lyrics.get('wordSync') else ''}")


def look_up_details(track):
    """Spotify titles (for YouTube tracks), artwork and lyrics, without the audio. Runs beside the download."""
    track = dict(track)
    if track.get("provider") not in media.CANONICAL:
        try:
            track = media.match_spotify(track, track.get("duration"), env=child_env(), search=spotify_helper)
        except Exception as exc:
            media.warn(f"Spotify title lookup failed: {type(exc).__name__}: {exc}")
    return media.enrich(track, None)


def spotify_helper(args, timeout=25):
    """spotify_search.py's JSON output, from a process that signed in ahead of time."""
    process = SPARES.start("spotify", "spotify_search", args)
    try:
        out, err = process.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        kill_tree(process)
        process.communicate()
        raise
    finally:
        with ACTIVE_LOCK:
            ACTIVE.discard(process)
    if process.returncode != 0:
        raise RuntimeError(last_error_line(err or "") if err else f"exit code {process.returncode}")
    return json.loads(out or "null")


# -- YouTube audio in two steps, with the details looked up at the same time

def lookup_audio(url, workdir, on_start=None):
    """yt-dlp step one: writes workdir/track.info.json. Raises a Failure if there is nothing to play.

    Asks as the visionOS app, in the YouTube session kept from last time, then in up to two new ones,
    because YouTube refuses the audio to some sessions. That is checked here, usually before the user
    taps Play. yt-dlp's default apps come last: they are slower and often carry a required wait.
    """
    info = Path(workdir) / "track.info.json"
    cookies = Path(workdir) / "session.txt"
    sessions = ["browser", "default"] if BROWSER else ["kept", "new", "new", "default"]
    not_found = False
    for session in sessions:
        cookies.unlink(missing_ok=True)
        lent = YOUTUBE_SESSION.lend(cookies) if session == "kept" else None
        if (session == "kept" and lent is None) or (session == "new" and not_found):
            continue
        info.unlink(missing_ok=True)
        exit_code, output = run_tool("yt-dlp", ytdlp_command(
            "lookup", url, workdir, [] if session == "default" else FIRST_CLIENT,
            cookies if session in ("kept", "new") else None), workdir, on_start)
        if STOPPING.is_set():
            raise Failure(503, "server_stopping", "The server was stopped during the download.")
        if session == "default":
            break
        if info.is_file() and not audio_refused(info):
            if session == "new":
                YOUTUBE_SESSION.keep(cookies)
            break
        if info.is_file():
            log.info("YouTube refuses this song's audio in the current session; asking again in a new one")
        else:
            not_found = session != "kept"
            log.info("yt-dlp: the visionOS app found no audio; asking again")
        YOUTUBE_SESSION.drop(lent)
    cookies.unlink(missing_ok=True)
    if not info.is_file():
        log.error("yt-dlp found no audio (exit code %s)", exit_code)
        raise diagnose("yt-dlp", output)
    return info


def audio_refused(info):
    """True if YouTube answers 403 to the request yt-dlp's download will make. Reads no audio. A refused
    address still serves its first megabyte, so asking for a few bytes would not show it."""
    try:
        found = json.loads(Path(info).read_text(encoding="utf-8"))
        request = urllib.request.Request(found["url"], headers={**(found.get("http_headers") or {}),
                                                                "Range": "bytes=0-10485759"})
        with urllib.request.urlopen(request, timeout=4):
            return False
    except urllib.error.HTTPError as exc:
        return exc.code == 403
    except (OSError, ValueError, KeyError, TypeError):
        return False  # unknown: the download itself will tell


def download_audio(info, workdir, video_url):
    """yt-dlp step two, then one FFmpeg pass. lookup_audio has checked the AAC address. If YouTube still
    answers 403, Opus falls back to AAC from the same lookup, then it looks the video up again (fresh
    addresses) and tries AAC once more."""
    folder = Path(workdir) / "audio"
    plan = ([OPUS_FORMAT] if wants_opus() else []) + [AAC_FORMAT, AAC_FORMAT]
    for attempt, wanted in enumerate(plan, 1):
        if attempt == len(plan):
            log.warning("YouTube answered 403; looking the video up again")
            info = lookup_audio(video_url, workdir)
        elif attempt > 1:
            log.warning("YouTube answered 403 for the Opus audio; trying AAC")
        shutil.rmtree(folder, ignore_errors=True)
        started = time.monotonic()
        exit_code, output = run_tool("yt-dlp", ytdlp_command("download", info, workdir, wanted=wanted), workdir)
        if STOPPING.is_set():
            raise Failure(503, "server_stopping", "The server was stopped during the download.")
        found = [p for p in folder.glob("source.*") if p.is_file() and p.suffix.lower() not in (".part", ".ytdl", ".json")]
        if found:
            media.log(f"yt-dlp downloaded {found[0].suffix[1:]} audio in {time.monotonic() - started:.1f}s")
            return make_m4a(found[0], workdir)
        failure = diagnose("yt-dlp", output)
        log.error("yt-dlp produced no audio (attempt %d, exit code %s)", attempt, exit_code)
        if failure.code != "upstream_forbidden" or attempt == len(plan):
            raise failure


def make_m4a(source, workdir):
    """One FFmpeg pass: AAC is copied as is, so is Opus when the app asked for it (into an MP4 file that keeps
    the .m4a name), other audio becomes AAC, and the index goes to the front."""
    if not shutil.which("ffmpeg"):
        raise Failure(500, "ffmpeg_missing", "FFmpeg is not installed or not on PATH on the computer.")
    target = Path(workdir) / "track.m4a"
    if source.suffix.lower() in (".m4a", ".mp4"):
        codec = ["-c:a", "copy"]
    elif source.suffix.lower() in (".webm", ".opus") and wants_opus():
        codec = ["-c:a", "copy", "-f", "mp4"]  # FFmpeg's .m4a writer refuses Opus; its MP4 writer takes it
    else:
        codec = ["-c:a", "aac", "-b:a", "192k"]
    cmd = ["ffmpeg", "-hide_banner", "-nostdin", "-loglevel", "error", "-y", "-i", str(source),
           "-map", "0:a:0", "-vn", *codec, "-movflags", "+faststart", str(target)]
    exit_code, output = run_tool("ffmpeg", cmd, workdir)
    if exit_code != 0 or not target.is_file() or target.stat().st_size == 0:
        raise Failure(500, "conversion_failed", "Converting the audio to M4A with FFmpeg failed.", last_error_line(output))
    source.unlink(missing_ok=True)
    return target


SPOTIFY_FIELDS = ("title", "artists", "album", "albumArtist", "releaseDate", "trackNumber", "trackCount",
                  "discNumber", "explicit", "isrc", "matched", "spotifyId")


def youtube_audio(key, video_url, workdir, on_stage, lookup=None, track=None):
    """Audio for a YouTube video, tagged with its details. `track` is final metadata (a Spotify match)
    when given; otherwise the video's own, improved by a Spotify title match. An early lookup, when
    there is one, has already done yt-dlp's first step and started the details."""
    on_stage("downloading")
    details = None
    if lookup and lookup.info:
        info = Path(shutil.copy(lookup.info, Path(workdir) / "track.info.json"))
        details, track = lookup.details, lookup.track if lookup.canonical else track
        media.log(f"prepare {key}: using the early lookup from {time.monotonic() - lookup.created:.0f}s ago")
        lookup.discard()
    else:
        seed = track or seed_track(key)
        if seed:  # a search result or Spotify's metadata: the details need not wait for yt-dlp
            details = DETAILS.submit(look_up_details, seed)
        info = lookup_audio(video_url, workdir)
    base = media.youtube_track(workdir, video_url)
    if details is None:  # a pasted YouTube link: the title is known now
        details = DETAILS.submit(look_up_details, base)
    if key:
        start_motion_early(key, details)
    audio = download_audio(info, workdir, video_url)
    found, lyrics, artwork = wait_for_details(details, on_stage, key)
    length = (track or seed_track(key) or base).get("duration")  # what the lyrics were matched against
    if track:
        final = dict(track)
    else:
        final = dict(base)
        if found.get("matched"):
            final.update({k: found[k] for k in SPOTIFY_FIELDS if k in found})
    return finish_audio(audio, final, lyrics, artwork, length)


def is_prefetch(key):
    with STATE_LOCK:
        return bool((PREP.get(key) or {}).get("prefetch"))


def start_motion_early(key, future):
    """Once the details name the album, its animated artwork is searched while the audio still downloads."""
    def found(done):
        track = {} if done.cancelled() or done.exception() else done.result()[0]
        if track.get("album") and track.get("artists"):
            start_track_motion(key, track)
    future.add_done_callback(found)


def wait_for_details(future, on_stage, key=None):
    """The details, waiting at most DETAILS_GRACE seconds once the audio is ready, or
    PREFETCH_DETAILS_GRACE for the next song in the queue, which nobody is waiting for yet."""
    if not future.done():
        on_stage("metadata")
    started = time.monotonic()
    while not future.done():
        limit = PREFETCH_DETAILS_GRACE if is_prefetch(key) else DETAILS_GRACE
        left = started + limit - time.monotonic()  # shorter from the moment the user taps the song
        if left <= 0:
            break
        wait_futures([future], timeout=min(left, 0.25))
    try:
        return future.result(timeout=0)
    except FutureTimeout:
        media.warn(f"artwork and lyrics were still being looked up {time.monotonic() - started:.0f}s after the audio was ready; "
                   "the track goes out without them (Update Details in the app can add them later)")
    except Exception as exc:
        media.warn(f"details failed: {type(exc).__name__}: {exc}")
    return {}, dict(NO_LYRICS), None


def finish_audio(audio, track, lyrics, artwork, matched_length):
    """Tags the finished audio before anything is published. Returns (audio, track, lyrics, artwork, name)."""
    duration = media.audio_duration(audio)
    if duration:
        track["duration"] = round(float(duration), 2)
        if lyrics.get("synced") and matched_length and abs(duration - float(matched_length)) > 3:
            media.log(f"synced lyrics dropped: they matched a {float(matched_length):.0f}s track, the audio is {duration:.0f}s")
            lyrics = {**lyrics, "synced": None, "syncedSource": None, "wordSync": False}
    media.tag_audio(audio, track, lyrics.get("plain"), artwork)
    track.pop("coverURL", None)
    log_details(track, lyrics, artwork)
    return audio, track, lyrics, artwork, media.safe_filename(media.display_name(track, audio.stem), audio.suffix)


# -- Spotify links: a quick YouTube Music match first, SpotDL when nothing clearly matches

def quick_match(key):
    """(YouTube Music URL, Spotify metadata) for a Spotify track, or None. Remembered between runs."""
    remembered = MATCHES.get(key)
    if remembered:
        media.log(f"Spotify match for {key}: remembered {remembered['video']}")
        return music_url(remembered["video"]), dict(remembered["track"])
    started = time.monotonic()
    try:
        found = spotify_helper(["--track", key[3:]]) or {}
        item = found.get("item") or {}
        names = [a.get("name") for a in item.get("artists") or [] if a.get("name")]
        if not item.get("name") or not names or not item.get("duration_ms"):
            return None
        candidates, _ = search(f"{media.base_title(item['name'])} {names[0]}", 5)
    except Exception as exc:
        media.warn(f"quick Spotify match failed ({type(exc).__name__}: {exc}); using SpotDL")
        return None
    chosen = media.pick_youtube(item, candidates)
    if not chosen:
        media.log(f"Spotify match for {key}: no YouTube Music song clearly matches; using SpotDL")
        return None
    video = chosen["key"][3:]
    track = {**media.spotify_fields(item, found.get("genres")), "duration": item["duration_ms"] / 1000,
             "provider": "spotify", "sourceURL": f"https://open.spotify.com/track/{key[3:]}",
             "audioSourceURL": music_url(video)}
    MATCHES.put(key, {"video": video, "track": track})
    media.log(f"Spotify match for {key}: {chosen.get('title')} ({video}) in {time.monotonic() - started:.1f}s")
    return music_url(video), dict(track)


def music_url(video):
    return f"https://music.youtube.com/watch?v={video}"


def quick_spotify(key, url, workdir, on_stage):
    """A Spotify track through the quick match, or None to use SpotDL instead."""
    if not QUICK_SPOTIFY:
        return None
    lookup = take_lookup(key)
    if lookup and lookup.info:
        video_url, track = lookup.video_url, lookup.track
    else:
        match = quick_match(key)
        if not match:
            return None
        (video_url, track), lookup = match, None
    try:
        return youtube_audio(key, video_url, workdir, on_stage, lookup, track)
    except Failure as failure:
        if failure.code != "unavailable":
            raise
        MATCHES.forget(key)
        media.warn("the matched YouTube Music song is unavailable; trying SpotDL")
        for leftover in Path(workdir).iterdir():
            shutil.rmtree(leftover, ignore_errors=True) if leftover.is_dir() else leftover.unlink(missing_ok=True)
        return None


# -- Early lookups: yt-dlp's first step and the details, started before the user taps Play

def lookup_root():
    return CACHE.root / "lookups"


def seed_track(key):
    """What a recent search said about this result, or None."""
    with STATE_LOCK:
        seed = SEEDS.get(key)
        return dict(seed) if seed else None


def remember_seed(key, seed):
    with STATE_LOCK:
        SEEDS[key] = media.compact(seed)
        SEEDS.move_to_end(key)
        while len(SEEDS) > 300:
            SEEDS.popitem(last=False)


class Lookup:
    """yt-dlp's first step and the details for one track, done before (or while) the user taps Play."""

    def __init__(self, key, tool, url):
        self.key, self.tool, self.video_url = key, tool, url
        self.track = seed_track(key)
        self.canonical = False  # True when `track` is the final metadata (a Spotify match)
        self.info = self.details = None
        self.done = threading.Event()
        self.created = time.monotonic()
        lookup_root().mkdir(parents=True, exist_ok=True)
        self.folder = Path(tempfile.mkdtemp(prefix="lookup-", dir=lookup_root()))

    def run(self):
        started = time.monotonic()
        try:
            if self.tool == "spotdl":
                match = quick_match(self.key)
                if not match:
                    return
                (self.video_url, self.track), self.canonical = match, True
            if self.track:
                self.details = DETAILS.submit(look_up_details, self.track)
            info = lookup_audio(self.video_url, self.folder)
            if not self.details:
                self.details = DETAILS.submit(look_up_details, media.youtube_track(self.folder, self.video_url))
            self.info = info
            media.log(f"lookup {self.key}: ready for a tap after {time.monotonic() - started:.1f}s")
        except Failure as failure:
            log.info("lookup %s: %s (the tap will try again)", self.key, failure.message)
        except Exception:
            log.exception("lookup %s: unexpected error", self.key)
        finally:
            self.done.set()

    def fresh(self):
        return time.monotonic() - self.created < LOOKUP_TTL

    def discard(self):
        shutil.rmtree(self.folder, ignore_errors=True)


def preparing(key):
    with STATE_LOCK:
        state = PREP.get(key)
        return bool(state) and state.get("stage") != "failed"


def request_lookup(key, tool, url):
    """POST /lookup. One lookup runs at a time; a newer request replaces one that is only queued,
    and always goes before the search results that are waiting to be looked up."""
    if CACHE.get(key):
        return "prepared"
    if preparing(key):
        return "preparing"
    with LOOKUP_LOCK:
        existing = LOOKUPS.get(key)
        if existing and existing.fresh():
            return "ready" if existing.done.is_set() else "running"
        LOOKUP_QUEUE["next"] = (key, tool, url)
        start_lookup_thread()
    return "queued"


def start_lookup_thread():
    """Called with LOOKUP_LOCK held."""
    thread = LOOKUP_QUEUE["thread"]
    if thread is None or not thread.is_alive():
        thread = LOOKUP_QUEUE["thread"] = threading.Thread(target=run_lookups, daemon=True, name="lookups")
        thread.start()


def look_ahead(results):
    """Looks up the first YouTube results of a search, one at a time, so a tap on any of them skips
    yt-dlp's first step (about 2 s). A newer search replaces the ones still waiting."""
    picks = [(r["key"], "yt-dlp", r["url"]) for r in results
             if str(r.get("key", "")).startswith("yt-") and r.get("url") and not r.get("prepared")][:LOOKAHEAD]
    with LOOKUP_LOCK:
        LOOKUP_QUEUE["ahead"] = [p for p in picks if not (p[0] in LOOKUPS and LOOKUPS[p[0]].fresh())]
        if LOOKUP_QUEUE["ahead"]:
            start_lookup_thread()
    return len(LOOKUP_QUEUE["ahead"])


def prepare_top(results):
    """Prepares the first result's audio shortly after a search, so tapping it starts at once. A newer
    search cancels it before it starts. It uses the slot of the queue's next song, so it never delays a tap."""
    with STATE_LOCK:
        if TOP["timer"]:
            TOP["timer"].cancel()
            TOP["timer"] = None
        top = results[0] if results else {}
        key, opus = str(top.get("key", "")), TOP["opus"]
        if not PREPARE_TOP or opus is None or not key.startswith("yt-") or not top.get("url") or top.get("prepared"):
            return False
        TOP["timer"] = timer = threading.Timer(PREPARE_TOP_DELAY, start_top, (key, top["url"], opus))
        timer.daemon = True
    timer.start()
    return True


def start_top(key, url, opus):
    if STOPPING.is_set() or CACHE.get(key) or (MUSIC.enabled and MUSIC.find(known_track(key))):
        return  # a song in the music folder is played from there instead
    if start_prepare(key, "yt-dlp", url, prefetch=True, opus=opus):
        log.info("preparing the first search result before a tap (%s)", key)


def run_lookups():
    while not STOPPING.is_set():
        with LOOKUP_LOCK:
            job, LOOKUP_QUEUE["next"] = LOOKUP_QUEUE["next"], None
            if job is None and LOOKUP_QUEUE["ahead"]:
                job = LOOKUP_QUEUE["ahead"].pop(0)
            if job is None:
                LOOKUP_QUEUE["thread"] = None
                return
            key = job[0]
            if CACHE.get(key) or preparing(key) or (key in LOOKUPS and LOOKUPS[key].fresh()):
                continue
            lookup = LOOKUPS[key] = Lookup(*job)
            stale = [k for k, v in LOOKUPS.items() if not v.fresh()] + list(LOOKUPS)[:-(LOOKAHEAD + 2)]
            for old in dict.fromkeys(stale):
                if old != key and LOOKUPS[old].done.is_set():
                    LOOKUPS.pop(old).discard()
        lookup.run()


def take_lookup(key):
    """The early lookup for key, waiting for it if it is still running; None if there is none."""
    with LOOKUP_LOCK:
        lookup = LOOKUPS.get(key)
    if not lookup or not lookup.fresh():
        return None
    if not lookup.done.wait(timeout=120):
        return None
    with LOOKUP_LOCK:
        if LOOKUPS.get(key) is lookup:
            del LOOKUPS[key]
    if not lookup.info:
        lookup.discard()
        return None
    return lookup


def artwork_payload(artwork):
    return {"mimeType": artwork[1], "base64": base64.b64encode(artwork[0]).decode()} if artwork else None


def remember_error(message):
    LAST_ERROR.update(message=message, time=time.time())


def set_prep(key, **fields):
    with STATE_CHANGED:
        PREP.setdefault(key, {"key": key}).update(fields, updated=time.time())
        STATE_CHANGED.notify_all()


def streaming_keys():
    with STATE_LOCK:
        return {key for key, count in STREAMS.items() if count > 0}


def acquire_slot(key):
    """A preparation slot. The next song in the app's queue waits for its own slot, so it never delays
    a song the user tapped; if the user taps it while it waits, it moves to a normal slot."""
    while not STOPPING.is_set():
        with STATE_LOCK:
            prefetch = (PREP.get(key) or {}).get("prefetch")
        slot = SOURCE_SLOTS if key.startswith("hs-") else PREFETCH_SLOT if prefetch else PREP_SLOTS
        if slot.acquire(timeout=0.25):
            return slot
    raise Failure(503, "server_stopping", "The server is stopping.")


def prepare_worker(key, tool, url, opus=False):
    """Background preparation for /resolve: download, tag, make progressive, then publish to the cache."""
    started = time.monotonic()
    AUDIO.opus, AUDIO.source, AUDIO.source_quality = opus, None, None
    try:
        slot = acquire_slot(key)
        try:
            with tempfile.TemporaryDirectory(prefix="glassrip-") as workdir:
                audio, track, lyrics, artwork, name = fetch_track(
                    tool, url, workdir, lambda stage: set_prep(key, stage=stage), key)
                moved = cache.faststart(audio) if audio.suffix.lower() == ".m4a" else False
                if audio.suffix.lower() == ".m4a" and not cache.is_progressive(audio):
                    log.warning("%s: the M4A index is still at the end; playback may wait for more data", key)
                measured = measure_quality(key, audio)
                meta = CACHE.put(key, audio, {
                    "filename": name, "contentType": AUDIO_TYPES.get(audio.suffix.lower(), "application/octet-stream"),
                    "sourceURL": url, "track": track, "lyrics": lyrics, "artwork": artwork_payload(artwork),
                    "codec": audio_codec(audio), "source": AUDIO.source,
                    **({"audioQuality": measured} if measured is not None else {})})
        finally:
            slot.release()
        with STATE_CHANGED:
            PREP.pop(key, None)
            STATE_CHANGED.notify_all()
        start_track_motion(base_key(key), track)
        media.log(f"prepared {key} in {time.monotonic() - started:.1f}s: {name} ({meta['size']} bytes, "
                  f"{quality_text(meta.get('audioQuality')) or meta.get('codec') or 'audio'}{', index moved to the front' if moved else ''})")
        removed = CACHE.evict(in_use=streaming_keys())
        if removed:
            media.log(f"cache: removed {removed} least recently used track(s) to stay under the size limit")
    except Failure as failure:
        if tool == "source":  # not an error for the user: the ordinary copy plays, and Sources shows what happened
            log.info("source: %s plays its ordinary copy (%s: %s%s)", base_key(key), failure.code, failure.message,
                     f" | {failure.detail}" if failure.detail else "")
        else:
            log.error("prepare %s failed after %.1fs: %s: %s%s", key, time.monotonic() - started, failure.code,
                      failure.message, f" | {failure.detail}" if failure.detail else "")
            remember_error(failure.message)
        set_prep(key, stage="failed", **failure.payload())
    except Exception:
        log.exception("prepare %s: unexpected error", key)
        if tool != "source":
            remember_error("Unexpected error while preparing a track. See the log.")
        set_prep(key, stage="failed", error="The server hit an unexpected error. See its log.", code="internal_error")
    finally:
        with STATE_LOCK:
            PREP_THREADS.discard(threading.current_thread())


def measure_quality(key, audio):
    """audioQuality for a finished copy, with what it was made from when it was converted. None if it couldn't
    be measured; the copy is measured again the first time its status is asked for."""
    try:
        found = quality.combine(quality.inspect(audio), getattr(AUDIO, "source_quality", None))
        change = quality.changed_depth(found, getattr(AUDIO, "source_quality", None))
    except Exception:  # never worth failing a song over
        log.exception("%s: measuring the audio quality failed", key)
        return None
    if change:
        log.warning("%s: converting changed the audio (%s)", key, change)
    return found


def quality_text(found):
    """"Hi-Res Lossless · 24-bit/96 kHz, from FLAC" for the log, or None."""
    if not found or not found.get("label"):
        return None
    source = found.get("sourceCodec")
    return found["label"] + (f", {found.get('codec')} from {source}" if source and source != found.get("codec") else "")


def stored_quality(meta):
    """A cached copy's audioQuality. Copies prepared before 1.6.0 have none: they are measured once, by one
    request at a time, and the answer is saved in their metadata. None while it can't be known."""
    if "audioQuality" in meta:
        return meta["audioQuality"]
    token = (meta.get("key"), meta.get("etag"))
    with QUALITY_LOCK:
        if token in QUALITY_KNOWN:
            return QUALITY_KNOWN[token]
        waiting = QUALITY_PROBES.get(token)
        if not waiting:
            QUALITY_PROBES[token] = threading.Event()
    if waiting:
        waiting.wait(5)
        with QUALITY_LOCK:
            return QUALITY_KNOWN.get(token)
    found = None
    try:
        found = quality.inspect(CACHE.audio_path(meta))
        if found is not None:
            CACHE.update(meta["key"], {"audioQuality": found}, meta.get("etag"))
            log.info("measured %s prepared earlier: %s", meta["key"], quality_text(found) or "quality unknown")
    except Exception:
        log.exception("%s: measuring the audio quality failed", meta.get("key"))
    finally:
        with QUALITY_LOCK:
            if len(QUALITY_KNOWN) > 5000:
                QUALITY_KNOWN.clear()
            QUALITY_KNOWN[token] = found
            QUALITY_PROBES.pop(token).set()
    return found


def audio_codec(path):
    """"opus" or "aac" for an MP4 file, from its sample description; None if it can't tell."""
    try:
        from mutagen.mp4 import MP4
        codec = (MP4(path).info.codec or "").lower()
    except Exception:
        return None
    return "opus" if codec == "opus" else "aac" if codec.startswith("mp4a") else "alac" if codec == "alac" else codec or None


def start_prepare(key, tool, url, prefetch=False, opus=False):
    """Starts a preparation unless one is already queued or running for this key. `prefetch` marks the
    next song in the app's queue, which uses its own slot; `opus` asks for YouTube's Opus audio."""
    with STATE_LOCK:
        current = PREP.get(key)
        if current and current.get("stage") != "failed":
            if current.get("prefetch") and not prefetch:
                current["prefetch"] = False  # the user tapped it: no more waiting behind the queue's slot
            return False
        PREP[key] = {"key": key, "stage": "queued", "sourceURL": url, "updated": time.time(), "prefetch": prefetch}
        thread = threading.Thread(target=prepare_worker, args=(key, tool, url, opus), daemon=True, name=f"prepare {key}")
        PREP_THREADS.add(thread)
    thread.start()
    return True


def track_status(key):
    """Stage plus, once ready, metadata, lyrics and artwork. None if the key is unknown. When the app asked
    for this song's lossless copy, that copy's status, under the song's own key. If making the lossless copy
    failed, the ordinary copy is prepared instead, so the song still plays."""
    with STATE_LOCK:
        choice = LOSSLESS.get(key)
    if not choice:
        return stored_status(key)
    if "until" in choice:
        return source_status(key, choice)
    status = stored_status(choice["key"])
    if status and status.get("stage") == "failed":
        with STATE_LOCK:
            LOSSLESS.pop(key, None)
        log.warning("lossless %s failed (%s); preparing the ordinary copy instead", key, status.get("error"))
        if not CACHE.get(key):
            start_prepare(key, choice["tool"], choice["url"], opus=choice["opus"])
        return stored_status(key)
    return dict(status, key=key, lossless=True) if status else None


def stored_status(key):
    for attempt in (1, 2):
        meta = CACHE.get(key)
        if meta:
            public = {k: meta.get(k) for k in ("key", "filename", "contentType", "size", "etag", "sourceURL",
                                               "track", "lyrics", "artwork")}
            return dict(public, stage="ready", audioQuality=stored_quality(meta))
        with STATE_LOCK:
            state = PREP.get(key)
            if state:
                return dict(state)
    return None  # checked the cache again: it may have become ready between the two looks


def wait_status(key, seconds):
    """track_status, after waiting up to `seconds` for a preparation's stage to change (long polling)."""
    status = track_status(key)
    if not status or seconds <= 0 or status.get("stage") in ("ready", "failed"):
        return status
    stage, deadline = status.get("stage"), time.monotonic() + seconds
    with STATE_LOCK:
        asking = "until" in LOSSLESS.get(key, {})
    if asking:  # two copies and a time limit can change the answer, so it is worked out again as it goes
        while status and status.get("stage") == stage and time.monotonic() < deadline and not STOPPING.is_set():
            with STATE_CHANGED:
                STATE_CHANGED.wait(0.2)
            status = track_status(key)
        return status
    inner = lossless_for(key) or key
    with STATE_CHANGED:
        while not STOPPING.is_set():
            state = PREP.get(inner)
            remaining = deadline - time.monotonic()
            if not state or state.get("stage") != stage or remaining <= 0:
                break
            STATE_CHANGED.wait(min(remaining, 1))
    return track_status(key)


def read_chunks(f, length):
    """Yields the requested bytes of an open file. A separate function so tests can slow it down."""
    while length > 0:
        chunk = f.read(min(CHUNK, length))
        if not chunk:
            break
        length -= len(chunk)
        yield chunk


# ---------------------------------------------------------------- search

_YTMUSIC = None
_YTMUSIC_LOCK = threading.Lock()


def remember_art(key, url):
    with STATE_LOCK:
        ART_URLS[key] = url
        ART_URLS.move_to_end(key)
        while len(ART_URLS) > 500:
            ART_URLS.popitem(last=False)


def result(video_id, title, artists, duration, source, url, thumbnail=None, album=None, explicit=None):
    key = "yt-" + video_id
    if thumbnail:
        remember_art(key, thumbnail)
    if thumbnail and "googleusercontent.com" in thumbnail:
        cover = re.sub(r"=w\d+-h\d+", "=w1200-h1200", thumbnail)  # YouTube Music album art, larger
    else:
        cover = f"https://i.ytimg.com/vi/{video_id}/hqdefault.jpg"
    remember_seed(key, {"title": title, "artists": [a for a in artists if a] or None, "album": album,
                        "duration": duration, "explicit": explicit, "sourceURL": url, "coverURL": cover,
                        "provider": "youtube-music" if source == "youtube-music" else "youtube"})
    return {k: v for k, v in {
        "key": key, "url": url, "title": title, "artists": [a for a in artists if a] or None, "album": album,
        "duration": duration, "explicit": explicit, "source": source, "artwork": f"art/{key}",
        "prepared": CACHE.get(key) is not None}.items() if v is not None}


def ytmusic():
    """The shared ytmusicapi client (installed with SpotDL). No account or API key."""
    global _YTMUSIC
    from ytmusicapi import YTMusic
    with _YTMUSIC_LOCK:
        if _YTMUSIC is None:
            _YTMUSIC = YTMusic()
        return _YTMUSIC


def search_music(query, limit):
    """Songs from YouTube Music, with their album's and artists' IDs for the app's album and artist pages."""
    found = []
    for item in ytmusic().search(query, filter="songs", limit=limit):
        video = item.get("videoId")
        if not video or not cache.YOUTUBE_ID.match(video):
            continue
        thumbs = item.get("thumbnails") or []
        thumb = re.sub(r"=w\d+-h\d+", "=w400-h400", thumbs[-1]["url"]) if thumbs and thumbs[-1].get("url") else None
        album = item.get("album") or {}
        song = result(video, item.get("title"), [a.get("name") for a in item.get("artists") or []],
                      item.get("duration_seconds"), "youtube-music", f"https://music.youtube.com/watch?v={video}",
                      thumb, album.get("name"), item.get("isExplicit"))
        if pages.ALBUM_ID.match(album.get("id") or ""):
            song["albumId"] = album["id"]
        refs = [media.compact({"name": a.get("name"), "id": a.get("id")}) for a in item.get("artists") or [] if a.get("name")]
        if refs:
            song["artistRefs"] = refs
        found.append(song)
    return found[:limit]


def search_youtube(query, limit):
    """Videos from YouTube through yt-dlp's search, used when YouTube Music search is unavailable."""
    cmd = [sys.executable, "-m", "yt_dlp", "--flat-playlist", "--dump-single-json", "--no-warnings",
           *(["--cookies-from-browser", BROWSER] if BROWSER else []), "--", f"ytsearch{limit}:{query}"]
    try:
        done = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace",
                              env=child_env(), stdin=subprocess.DEVNULL, timeout=40,
                              **({"creationflags": PRIORITY_FLAG} if PRIORITY_FLAG else {}))
    except subprocess.TimeoutExpired:
        raise Failure(504, "search_timeout", "YouTube search took too long.")
    if done.returncode != 0:
        raise Failure(502, "search_failed", "YouTube search failed.", last_error_line(done.stdout + done.stderr))
    entries = (json.loads(done.stdout or "{}").get("entries") or [])
    found = []
    for item in entries:
        video = item.get("id")
        if not video or not cache.YOUTUBE_ID.match(video) or not item.get("duration"):
            continue  # skips live streams and anything without a fixed length
        found.append(result(video, item.get("title"), [media._strip_channel_suffix(item.get("channel") or item.get("uploader"))],
                            item.get("duration"), "youtube", f"https://www.youtube.com/watch?v={video}",
                            f"https://i.ytimg.com/vi/{video}/mqdefault.jpg"))
    return found


def search(query, limit):
    """YouTube Music songs first; plain YouTube search if that fails or finds nothing."""
    try:
        found = search_music(query, limit)
        if found:
            return found, "youtube-music"
    except Exception as exc:  # ytmusicapi missing, network trouble or a changed response
        log.warning("YouTube Music search unavailable (%s: %s); using YouTube search", type(exc).__name__, exc)
    return search_youtube(query, limit), "youtube"


pages.setup(client=ytmusic, result=result, remember_art=remember_art)


def search_jiosaavn(query, limit, timeout):
    """JioSaavn songs as (raw songs, results). Raises jiosaavn.Problem."""
    songs = JIOSAAVN.search(query, limit, timeout)
    results = []
    for song in songs:
        key, track = "js-" + song["id"], song["track"]
        if not track.get("sourceURL"):
            continue  # nothing the app could ask for
        if song["thumbnail"]:
            remember_art(key, song["thumbnail"])
        results.append(media.compact({
            "key": key, "url": track["sourceURL"], "title": track["title"], "artists": track.get("artists"),
            "album": track.get("album"), "duration": track.get("duration"), "explicit": track.get("explicit"),
            "source": "jiosaavn", "artwork": f"art/{key}" if song["thumbnail"] else None,
            "qualities": sorted(song["media"]), "hasLyrics": song["hasLyrics"], "prepared": CACHE.get(key) is not None}))
    return songs, results


def search_source(query, limit, source):
    """(results, source, notice) for the app's source choice. "auto" asks JioSaavn first and falls back to
    YouTube Music when it can't be reached or none of its leading results has the words searched for."""
    notice = None
    if source == "jiosaavn" or (source == "auto" and JIOSAAVN.enabled and not JIOSAAVN.resting()):
        try:
            songs, results = search_jiosaavn(query, limit, jiosaavn.API_TIMEOUT if source == "jiosaavn" else jiosaavn.AUTO_TIMEOUT)
            if source == "jiosaavn":
                return results, "jiosaavn", None
            if results and jiosaavn.suitable(query, songs):
                close = {"js-" + s["id"] for s in songs if jiosaavn.matches(query, s)}
                return sorted(results, key=lambda r: r["key"] not in close), "jiosaavn", None  # closest first
            log.info("JioSaavn has no close match for this search; using YouTube Music")
        except jiosaavn.Problem as problem:
            if source == "jiosaavn":
                raise Failure(problem.status, problem.code, problem.message, problem.detail)
            log.warning("JioSaavn search failed: %s (%s); using YouTube Music", problem.message, problem.detail)
    if source == "auto" and JIOSAAVN.enabled and JIOSAAVN.resting():
        notice = "JioSaavn isn't available right now, so these results are from YouTube."
    found, used = search(query, limit)
    return found, used, notice


def artwork_for(key):
    """Thumbnail bytes for a search result, fetched by the computer so the iPhone only talks to it."""
    with STATE_LOCK:
        if key in ART_CACHE:
            ART_CACHE.move_to_end(key)
            return ART_CACHE[key]
        url = ART_URLS.get(key) or (f"https://i.ytimg.com/vi/{key[3:]}/mqdefault.jpg" if key.startswith("yt-") else "")
    host = (urlsplit(url).hostname or "").lower()
    if urlsplit(url).scheme != "https" or not any(host == h or host.endswith("." + h) for h in ART_HOSTS):
        return None
    try:
        data = media.http_get(url, time.monotonic() + media.HTTP_TIMEOUT, limit=2 * 1024 * 1024)
    except (OSError, ValueError) as exc:  # the app shows its placeholder
        log.info("artwork for %s: %s", key, jiosaavn.reason(exc))
        return None
    kind = media.image_type(data) if data else None
    if not kind:
        return None
    with STATE_LOCK:
        ART_CACHE[key] = (data, kind)
        while len(ART_CACHE) > 120:
            ART_CACHE.popitem(last=False)
    return data, kind


# ---------------------------------------------------------------- jobs (POST /download, for older apps)

def set_job(job_id, **fields):
    if not job_id:
        return
    with JOBS_LOCK:
        job = JOBS.setdefault(job_id, {"job": job_id})
        job.update(fields, updated=time.time())
        JOBS.move_to_end(job_id)
        while len(JOBS) > 8:
            JOBS.popitem(last=False)


def get_job(job_id):
    with JOBS_LOCK:
        job = JOBS.get(job_id)
        return dict(job) if job else None


def describe(job_id, stage, track, audio=None):
    """For /refresh: looks up titles, artwork and lyrics, publishes them in the job and starts the animated artwork search."""
    track, lyrics, artwork, name = describe_track(track, audio)
    publish_job(job_id, stage, track, lyrics, artwork, name)
    return name


def publish_job(job_id, stage, track, lyrics, artwork, name):
    set_job(job_id, stage=stage, filename=name, track=track, lyrics=lyrics, motion="pending",
            artwork=artwork_payload(artwork))
    if job_id:
        threading.Thread(target=add_motion, args=(job_id, track), daemon=True).start()


def find_motion(track):
    """The album's animated artwork as MP4 bytes, or None. One conversion at a time; never raises."""
    try:
        with MOTION_LOCK:
            return media.find_motion(track)
    except Exception as exc:
        media.warn(f"animated artwork failed: {type(exc).__name__}: {exc}")
        return None


def add_motion(job_id, track):
    """Runs beside the transfer, so a slow search never delays the audio."""
    clip = find_motion(track)
    set_job(job_id, motion="ready" if clip else "none", motion_clip=clip)


MOTIONS = OrderedDict()  # key -> MP4 bytes, None (no animated artwork) or "pending"; only the last few


ALBUM_MOTIONS = OrderedDict()  # (album, artist) -> MP4 bytes, None (none on Apple Music) or "pending"; only the last few


def start_album_motion(album, artist):
    """Looks for an album's Apple Music animated artwork unless that is known already. Returns its key."""
    key = tuple(" ".join(text.lower().split()) for text in (album, artist))
    with STATE_LOCK:
        if key in ALBUM_MOTIONS:
            return key
        ALBUM_MOTIONS[key] = "pending"
        while len(ALBUM_MOTIONS) > 8:
            ALBUM_MOTIONS.popitem(last=False)
    threading.Thread(target=finish_album_motion, args=(key, album, artist), daemon=True).start()
    return key


def finish_album_motion(key, album, artist):
    clip = None
    try:
        if shutil.which("ffmpeg"):
            with MOTION_LOCK:
                clip = media.apple_motion({"album": album, "artists": [artist]})
    except Exception as exc:
        media.warn(f"album animated artwork failed: {type(exc).__name__}: {exc}")
    with STATE_LOCK:
        if key in ALBUM_MOTIONS:
            ALBUM_MOTIONS[key] = clip


def start_track_motion(key, track):
    """Looks for a prepared track's animated artwork unless that's known already. The phone asks for it
    at GET /tracks/<key>/motion once it has saved the audio."""
    with STATE_LOCK:
        if key in MOTIONS:
            return
        MOTIONS[key] = "pending"
        while len(MOTIONS) > 8:
            MOTIONS.popitem(last=False)
    threading.Thread(target=finish_track_motion, args=(key, track), daemon=True).start()


def finish_track_motion(key, track):
    clip = find_motion(track)
    with STATE_LOCK:
        if key in MOTIONS:
            MOTIONS[key] = clip


# ---------------------------------------------------------------- HTTP

QUIET_PATHS = ("/jobs/", "/tracks/", "/art/", "/stream/", "/lookup")  # polled often, or logged by their handlers
SOURCE_ROUTES = ("/sources", "/sources/test", "/sources/update", "/sources/remove")
ROUTES = ("GET /health, GET /search?q=, GET /search/artist?q=, GET /artist, GET /album, GET /album/motion, GET or POST /sources, POST /lookup, POST /resolve, GET /tracks/<key>, "
          "GET /tracks/<key>/motion, GET or HEAD /stream/<key>, POST /refresh, POST /download")


class Handler(BaseHTTPRequestHandler):
    server_version = f"GlassRip/{SERVER_VERSION}"
    sending = False  # audio headers already sent, so an error can no longer be JSON

    def token_ok(self):
        return not TOKEN or hmac.compare_digest(self.headers.get("X-GlassRip-Token", "").encode(), TOKEN.encode())

    def log_request(self, code="-", size="-"):
        code = int(code)
        path = urlsplit(self.path).path
        client = self.client_address[0]
        if code < 400 and (path.startswith(QUIET_PATHS) or (path == "/health" and client == "127.0.0.1")):
            return
        level = logging.INFO if code < 400 else logging.WARNING
        log.log(level, "%s %s from %s: HTTP %d", self.command, path, client, code)

    def log_message(self, format, *args):
        log.warning("%s: %s", self.client_address[0], format % args)

    def deny(self, head=False):
        self.send_json(401, {"error": "Missing or wrong token. Check the token in the app.",
                             "code": "bad_token", "token_required": True}, head)

    # -- GET and HEAD

    def do_HEAD(self):
        path = urlsplit(self.path).path
        if not path.startswith("/stream/"):
            return self.send_json(405, {"error": "HEAD is only supported for /stream/<key>.", "code": "bad_method"}, True)
        if not self.token_ok():
            return self.deny(True)
        self.stream(path[len("/stream/"):], head=True)

    def do_GET(self):
        parts = urlsplit(self.path)
        path = parts.path
        known = path in ("/health", "/search", "/search/artist", "/artist", "/album", "/album/motion", "/sources") or path.startswith(("/jobs/", "/tracks/", "/stream/", "/art/"))
        if not known:
            return self.send_json(404, {"error": f"Not found. Use {ROUTES}.", "code": "not_found"})
        if not self.token_ok():
            return self.deny()
        if path == "/health":
            answer = self.health()
            if self.client_address[0] == "127.0.0.1" and not isinstance(self, RemoteHandler):
                answer["online"] = online_status()  # for the tray utility
            return self.send_json(200, answer)
        if path == "/sources":
            return self.send_json(200, SOURCES.public())
        if path == "/search":
            return self.search(parse_qs(parts.query))
        if path == "/search/artist":
            return self.artist_hit(parse_qs(parts.query))
        if path == "/album/motion":
            return self.album_motion(parse_qs(parts.query))
        if path in ("/artist", "/album"):
            return self.music_page(path[1:], parse_qs(parts.query))
        if path.startswith("/stream/"):
            return self.stream(path[len("/stream/"):])
        if path.startswith("/tracks/") and path.endswith("/motion"):
            return self.track_motion(path[len("/tracks/"):-len("/motion")])
        if path.startswith("/tracks/"):
            key = path[len("/tracks/"):]
            try:  # ?wait=N: answer as soon as the stage changes, or after N seconds (at most 25)
                wait = min(max(float((parse_qs(parts.query).get("wait") or ["0"])[0]), 0), 25)
            except ValueError:
                wait = 0
            status = wait_status(key, wait) if cache.KEY.match(key) else None
            if not status:
                return self.send_json(404, {"error": "This track isn't prepared on the computer.", "code": "not_prepared"})
            return self.send_json(200, status)
        if path.startswith("/art/"):
            key = path[len("/art/"):]
            known_art = (key.startswith(("yt-", "js-")) and cache.KEY.match(key)) or pages.PAGE_ART.match(key)
            art = artwork_for(key) if known_art else None
            if not art:
                return self.send_json(404, {"error": "No artwork for this result.", "code": "no_artwork"})
            self.send_response(200)
            self.send_header("Content-Type", art[1])
            self.send_header("Content-Length", str(len(art[0])))
            self.send_header("Cache-Control", "max-age=86400")
            self.end_headers()
            return self.wfile.write(art[0])
        job_id, _, part = path[len("/jobs/"):].partition("/")
        job = get_job(job_id) if part in ("", "motion") else None
        if not job:
            return self.send_json(404, {"error": "Unknown or expired job.", "code": "unknown_job"})
        clip = job.pop("motion_clip", None)
        if part != "motion":
            return self.send_json(200, job)
        if clip:
            return self.send_bytes(200, "video/mp4", clip)
        if job.get("motion") == "none" or job.get("stage") == "failed":
            return self.send_json(404, {"error": "This album has no animated artwork.", "code": "no_motion"})
        self.send_json(202, {"motion": "pending"})

    def track_motion(self, key):
        meta = CACHE.get(key) if cache.KEY.match(key) else None
        with STATE_LOCK:
            known = key in MOTIONS
            clip = MOTIONS.get(key)
        if not known:
            if not meta:
                with STATE_LOCK:
                    preparing = (PREP.get(key) or {}).get("stage") not in (None, "failed")
                if preparing:  # the app asks while the audio is still being prepared; the search starts once the details name the album
                    return self.send_json(202, {"motion": "pending"})
                return self.send_json(404, {"error": "This track isn't prepared on the computer.", "code": "not_prepared"})
            start_track_motion(key, meta.get("track") or {})  # prepared before this server started
            clip = "pending"
        if isinstance(clip, bytes):
            return self.send_bytes(200, "video/mp4", clip)
        if clip == "pending":
            return self.send_json(202, {"motion": "pending"})
        return self.send_json(404, {"error": "This album has no animated artwork.", "code": "no_motion"})

    def album_motion(self, query):
        """GET /album/motion?album=&artist=: the album's Apple Music animated artwork for the album page. Never
        Spotify's canvas: that one changes from song to song."""
        album, artist = ((query.get(k) or [""])[0].strip()[:200] for k in ("album", "artist"))
        if not album or not artist:
            return self.send_json(400, {"error": "Give the album and the artist.", "code": "bad_request"})
        key = start_album_motion(album, artist)
        with STATE_LOCK:
            clip = ALBUM_MOTIONS.get(key)
        if isinstance(clip, bytes):
            return self.send_bytes(200, "video/mp4", clip)
        if clip == "pending":
            return self.send_json(202, {"motion": "pending"})
        return self.send_json(404, {"error": "This album has no animated artwork.", "code": "no_motion"})

    def health(self):
        size, count = CACHE.usage()
        with STATE_LOCK:
            preparing = [{"key": k, "stage": v.get("stage")} for k, v in PREP.items()
                         if v.get("stage") != "failed" and not k.startswith("hs-")]  # the same song's ordinary copy counts
            streams = sum(STREAMS.values())
        return {
            "ok": True,
            "server": SERVER_VERSION,
            "python": platform.python_version(),
            "yt_dlp": tool_version("yt-dlp"),
            "spotdl": tool_version("spotdl"),
            "mutagen": tool_version("mutagen"),
            "ytmusicapi": tool_version("ytmusicapi"),
            "ffmpeg": FFMPEG_VERSION is not None,
            "ffmpeg_version": FFMPEG_VERSION,
            "js_runtimes": js_runtimes(),
            "cookies_from_browser": bool(BROWSER),
            "token_required": bool(TOKEN),
            "instance": INSTANCE,
            "losslessCodecs": LOSSLESS_CODECS,
            "features": ["jobs", "metadata", "artwork", "lyrics", "search", "resolve", "stream", "motion", "refresh",
                         "lookup", "wait", "prefetch", "jiosaavn", "pages", "lossless", "sources", "audioQuality"],
            "musicFolder": MUSIC.status(),
            "jiosaavn": {"enabled": JIOSAAVN.enabled, "api": JIOSAAVN.base, "quality": JIOSAAVN.quality,
                         "lastError": JIOSAAVN.last_error},
            "spotify_match": "quick" if QUICK_SPOTIFY else "spotdl",
            "cache": {"dir": str(CACHE.root), "bytes": size, "tracks": count, "limitBytes": CACHE.limit},
            "activity": {"preparing": preparing, "streams": streams, "lastError": LAST_ERROR.get("message")},
        }

    def music_page(self, kind, query):
        """GET /artist and GET /album: a page from YouTube Music for the app's artist and album views."""
        asked = {k: (query.get(k) or [""])[0].strip()[:200] or None for k in ("id", "name", "song", "title", "artist", "duration")}
        try:
            duration = float(asked["duration"]) if asked["duration"] else None
        except ValueError:
            duration = None
        started = time.monotonic()
        try:
            if kind == "artist":
                page = pages.artist_page(asked["id"], asked["name"], asked["song"])
            else:
                page = pages.album_page(asked["id"], asked["title"], asked["artist"], asked["song"], duration)
        except pages.BadRequest as problem:
            return self.send_json(400, {"error": str(problem), "code": "bad_query"})
        except pages.NotFound as problem:
            log.info("%s page: %s", kind, problem)
            return self.send_json(404, {"error": str(problem), "code": "no_page"})  # not "not_found": that means no such route
        except Exception as exc:  # ytmusicapi missing, network trouble or a changed response
            log.warning("%s page failed: %s: %s", kind, type(exc).__name__, exc)
            return self.send_json(502, {"error": "YouTube Music couldn't be reached for this page.",
                                        "code": "page_failed", "detail": f"{type(exc).__name__}: {exc}"[:300]})
        log.info("%s page %s (%.1f s)", kind, pages.describe(page), time.monotonic() - started)
        self.send_json(200, page)

    def artist_hit(self, query):
        """GET /search/artist?q=: the artist named exactly that, shown above the songs; {"artist": null} if none."""
        text = (query.get("q") or [""])[0].strip()
        if not 0 < len(text) <= 100:
            return self.send_json(400, {"error": "Type 1 to 100 characters to search.", "code": "bad_query"})
        started = time.monotonic()
        try:
            hit = pages.artist_hit(text, spotify=lambda name: spotify_helper(["--artist", name], timeout=12))
        except Exception as exc:  # ytmusicapi missing, network trouble or a changed response
            log.warning("artist search failed: %s: %s", type(exc).__name__, exc)
            return self.send_json(502, {"error": "YouTube Music couldn't be reached for this artist.",
                                        "code": "page_failed", "detail": f"{type(exc).__name__}: {exc}"[:300]})
        log.info("artist search %r: %s (%.1f s)", text[:80],
                 f"{hit['name']}, picture from {hit.get('imageSource', 'nowhere')}" if hit else "no artist by that name",
                 time.monotonic() - started)
        self.send_json(200, {"artist": hit})

    def search(self, query):
        text = (query.get("q") or [""])[0].strip()
        if not 0 < len(text) <= 200:
            return self.send_json(400, {"error": "Type 1 to 200 characters to search.", "code": "bad_query"})
        try:
            limit = max(1, min(25, int((query.get("limit") or ["15"])[0])))
        except ValueError:
            limit = 15
        source = (query.get("source") or ["youtube"])[0]  # older apps send none and only know YouTube's results
        if source not in ("auto", "jiosaavn", "youtube"):
            return self.send_json(400, {"error": "The source must be auto, jiosaavn or youtube.", "code": "bad_query"})
        started = time.monotonic()
        try:
            found, source, notice = search_source(text, limit, source)
        except Failure as failure:
            log.error("search failed: %s%s", failure.message, f" | {failure.detail}" if failure.detail else "")
            remember_error(failure.message)
            return self.send_json(failure.status, failure.payload())
        log.info("search %r: %d results from %s in %.1fs", text[:80], len(found), source, time.monotonic() - started)
        if LOOKAHEAD and (ahead := look_ahead(found)):
            log.info("looking up the first %d YouTube results before a tap", ahead)
        prepare_top(found)
        self.send_json(200, media.compact({"query": text, "source": source, "notice": notice}) | {"results": found})

    def stream(self, key, head=False):
        """Serves prepared audio with byte ranges, for AVPlayer and for resuming an interrupted transfer.
        A song whose last /resolve chose its lossless copy gets that copy (it has its own ETag)."""
        if cache.KEY.match(key) and not key.startswith(COPIES):
            copy, asked = lossless_for(key), self.headers.get("If-Range")
            if copy and not (asked and asked == (CACHE.get(key) or {}).get("etag")):  # else: the rest of the ordinary copy
                key = copy
        meta = CACHE.get(key) if cache.KEY.match(key) else None
        if not meta:
            return self.send_json(404, {"error": "This track isn't prepared on the computer. Play it again to prepare it.",
                                        "code": "not_prepared"}, head)
        path = CACHE.audio_path(meta)
        size = path.stat().st_size
        try:
            wanted = cache.parse_range(self.headers.get("Range"), size)
        except cache.Unsatisfiable:
            self.send_response(416)
            self.send_header("Content-Range", f"bytes */{size}")
            data = json.dumps({"error": "The requested range is outside the file.", "code": "bad_range"}).encode()
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            return None if head else self.wfile.write(data)
        if wanted and self.headers.get("If-Range") and self.headers.get("If-Range") != meta.get("etag"):
            wanted = None  # the file changed since the client's partial copy: send all of it
        first, last = wanted or (0, size - 1)
        length = last - first + 1 if size else 0
        self.send_response(206 if wanted else 200)
        self.send_header("Content-Type", meta.get("contentType") or "audio/mp4")
        self.send_header("Content-Length", str(length))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("ETag", meta.get("etag", ""))
        self.send_header("Cache-Control", "no-cache")
        if wanted:
            self.send_header("Content-Range", f"bytes {first}-{last}/{size}")
        self.end_headers()
        if head:
            return
        CACHE.touch(key)
        with STATE_LOCK:
            STREAMS[key] += 1
        sent = 0
        started = time.monotonic()
        what = f"bytes {first}-{last}/{size}" if wanted else f"{size} bytes"
        log.info("stream %s to %s: %s", key, self.client_address[0], what)
        try:
            with path.open("rb") as f:
                f.seek(first)
                for chunk in read_chunks(f, length):
                    self.wfile.write(chunk)
                    sent += len(chunk)
            log.info("stream %s finished: %d bytes in %.1fs", key, sent, time.monotonic() - started)
        except (ConnectionError, OSError) as exc:
            log.info("stream %s: client disconnected after %d of %d bytes (%s)", key, sent, length, type(exc).__name__)
        finally:
            with STATE_LOCK:
                STREAMS[key] -= 1
                if STREAMS[key] <= 0:
                    del STREAMS[key]

    # -- POST

    def read_json(self):
        """The request body as a dict, or None after an error reply."""
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = -1
        if not 0 < length <= MAX_BODY:
            self.send_json(400, {"error": "Send a small JSON body like {\"url\": \"https://...\"}.", "code": "bad_request"})
            return None
        raw = self.rfile.read(length)  # read before replying, or Windows may reset the connection
        if not self.token_ok():
            self.deny()
            return None
        try:
            body = json.loads(raw)
        except json.JSONDecodeError:
            self.send_json(400, {"error": "The request body is not valid JSON.", "code": "bad_request"})
            return None
        if not isinstance(body, dict):
            self.send_json(400, {"error": "Send JSON like {\"url\": \"https://...\"}.", "code": "bad_request"})
            return None
        return body

    def do_POST(self):
        path = urlsplit(self.path).path
        if path == "/cache/clear":
            return self.clear_cache()
        if path == "/music/rescan":
            return self.rescan_music()
        if path not in ("/download", "/resolve", "/refresh", "/lookup", *SOURCE_ROUTES):
            return self.send_json(404, {"error": f"Not found. Use {ROUTES}.", "code": "not_found"})
        body = self.read_json()
        if body is None:
            return
        if path == "/refresh":
            return self.refresh(body)
        if path in SOURCE_ROUTES:
            return self.change_sources(path, body)
        try:
            tool, url = classify(body.get("url"))
        except ValueError as exc:
            return self.send_json(400, {"error": str(exc), "code": "unsupported_link"})
        if path == "/resolve":
            return self.resolve(tool, url, body.get("prefetch") is True, body.get("audio") == "opus",
                                body.get("lossless") is True)
        if path == "/lookup":
            return self.lookup(tool, url)
        self.download(tool, url, body)

    def clear_cache(self):
        """Used by the tray utility on this computer: removes prepared audio that is not streaming now."""
        if self.client_address[0] != "127.0.0.1":
            return self.send_json(403, {"error": "The cache can only be cleared from this computer.", "code": "local_only"})
        if not self.token_ok():
            return self.deny()
        removed, skipped = CACHE.clear(streaming_keys())
        log.info("prepared-audio cache cleared: %d track(s) removed, %d kept because they are streaming", removed, skipped)
        self.send_json(200, {"removed": removed, "skipped": skipped})

    def resolve(self, tool, url, prefetch=False, opus=False, lossless=False):
        """Prepares a track for streaming. `prefetch` is the next song in the app's queue; `opus` says the
        app can play Opus; `lossless` says the iPhone's Lossless setting allows it on its current network,
        so a matching file in the music folder is used. A copy already prepared is sent as it is."""
        if tool == "tidal":
            return self.send_json(501, Failure(501, "tidal_unsupported", TIDAL_MESSAGE).payload())
        try:
            key = key_for(tool, url)
        except Failure as failure:
            log.error("resolve failed: %s%s", failure.message, f" | {failure.detail}" if failure.detail else "")
            remember_error(failure.message)
            return self.send_json(failure.status, failure.payload())
        why = " (next in the queue)" if prefetch else ""
        TOP["opus"] = opus
        if self.resolve_lossless(key, tool, url, prefetch, opus, lossless, why):
            return self.send_json(200, track_status(key) or {"key": key, "stage": "queued", "lossless": True})
        if lossless:
            self.resolve_source(key, tool, url, prefetch, opus, why)
        if CACHE.get(key):
            CACHE.touch(key)
            log.info("resolve %s%s: already prepared on this computer", key, why)
        elif start_prepare(key, tool, url, prefetch, opus):
            via = "JioSaavn" if tool == "jiosaavn" else "Spotify match or SpotDL" if tool == "spotdl" and QUICK_SPOTIFY else "SpotDL" if tool == "spotdl" else "yt-dlp"
            log.info("resolve %s%s: preparing with %s", key, why, via)
        else:
            log.info("resolve %s%s: already being prepared", key, why)
        self.send_json(200, track_status(key) or {"key": key, "stage": "queued"})

    def resolve_lossless(self, key, tool, url, prefetch, opus, wanted, why):
        """Uses the music folder's file for this song when the app allows lossless now and one clearly
        matches. Returns False to prepare the song as usual. Remembers the choice for /tracks and /stream."""
        entry = MUSIC.find(known_track(key)) if wanted and MUSIC.enabled else None
        with STATE_LOCK:
            if not entry:
                LOSSLESS.pop(key, None)
                return False
            LOSSLESS[key] = {"key": "ll-" + key, "tool": tool, "url": url, "opus": opus}
        inner = "ll-" + key
        what = f"{music_folder.describe(entry)}, {Path(entry['path']).name}"
        if CACHE.get(inner):
            CACHE.touch(inner)
            log.info("resolve %s%s: lossless copy already prepared (%s)", key, why, what)
        elif start_prepare(inner, "local", entry["path"], prefetch):
            log.info("resolve %s%s: preparing a lossless copy from the music folder (%s)", key, why, what)
        else:
            log.info("resolve %s%s: lossless copy already being prepared", key, why)
        return True

    def resolve_source(self, key, tool, url, prefetch, opus, why):
        """Has the user's sources asked for this song too, when they may have it. The ordinary copy is prepared as
        usual beside it. Nothing is asked here: the reply to the app never waits for a source."""
        video = source_video(key) if SOURCES.enabled() else None
        copy = "hs-" + key
        ready = source_copy(key) if video else None
        if not video or not (ready or SOURCES.usable(video)):
            return
        mode = "lossless" if prefetch else SOURCES.mode
        wait = 0 if mode == "fast" and CACHE.get(key) else http_source.WAITS[mode]  # ready to play: don't delay it
        with STATE_LOCK:
            LOSSLESS[key] = {"key": copy, "tool": tool, "url": url, "opus": opus, "until": time.monotonic() + wait,
                             "details": running_details(key)}
        if ready:
            CACHE.touch(copy)
            log.info("resolve %s%s: a source's copy is already prepared", key, why)
        elif start_prepare(copy, "source", url, prefetch):
            log.info("resolve %s%s: asking the added sources too, for up to %d s", key, why, wait)

    def change_sources(self, path, body):
        """POST /sources (add), /sources/test, /sources/update and /sources/remove. A manifest URL arrives in the
        body only, and is never sent back."""
        source_id = body.get("id") if isinstance(body.get("id"), str) else None
        try:
            if path == "/sources":
                SOURCES.add(body.get("url"), body.get("name"))
            elif path == "/sources/remove":
                SOURCES.remove(source_id)
                forget_source_copies()
            elif path == "/sources/update":
                if source_id:
                    SOURCES.update(source_id, body.get("name"), body.get("enabled"))
                if "mode" in body or not source_id:
                    SOURCES.set_mode(body.get("mode"))
            elif source_id:
                SOURCES.find(source_id).test()
            else:
                return self.send_json(200, {"manifest": SOURCES.test_url(body.get("url"))})
        except http_source.Problem as problem:
            log.info("sources: %s%s", problem.message, f" | {problem.detail}" if problem.detail else "")
            return self.send_json(problem.status, Failure(problem.status, problem.code, problem.message, problem.detail).payload())
        self.send_json(200, SOURCES.public())

    def rescan_music(self):
        """Used by the tray utility on this computer: reads the music folder again."""
        if self.client_address[0] != "127.0.0.1":
            return self.send_json(403, {"error": "The music folder can only be rescanned from this computer.", "code": "local_only"})
        if not self.token_ok():
            return self.deny()
        started = MUSIC.start_scan()
        self.send_json(200, dict(MUSIC.status(), started=started))

    def lookup(self, tool, url):
        """Starts finding a track's audio and details before the user taps Play. Sends no audio."""
        if tool == "tidal":
            return self.send_json(501, Failure(501, "tidal_unsupported", TIDAL_MESSAGE).payload())
        key = cache.track_key(tool, url)
        if tool == "jiosaavn":  # quick enough to start with the tap
            return self.send_json(200, {"lookup": "skipped"})
        if tool == "spotdl" and not QUICK_SPOTIFY:
            return self.send_json(200, {"key": key, "lookup": "skipped"})
        state = request_lookup(key, tool, url)
        log.info("lookup %s: %s", key, state)
        self.send_json(200, {"key": key, "lookup": state})

    def download(self, tool, url, body):
        """POST /download from GlassRip 1.1 and older: the whole file in one response."""
        job_id = body.get("job") if isinstance(body.get("job"), str) and JOB_ID.match(body["job"]) else None
        if tool == "tidal":
            failure = Failure(501, "tidal_unsupported", TIDAL_MESSAGE)
            set_job(job_id, stage="failed", **failure.payload())
            return self.send_json(failure.status, failure.payload())

        set_job(job_id, stage="queued")
        started = time.monotonic()
        log.info("download request from %s", self.client_address[0])
        try:
            with PREP_SLOTS, tempfile.TemporaryDirectory(prefix="glassrip-") as workdir:
                audio, track, lyrics, artwork, name = fetch_track(
                    tool, url, workdir, lambda stage: set_job(job_id, stage=stage))
                publish_job(job_id, "sending", track, lyrics, artwork, name)
                self.send_file(audio, name, job_id)
                set_job(job_id, stage="done")
                log.info("request finished in %.1fs", time.monotonic() - started)
        except Failure as failure:
            log.error("failed after %.1fs: %s: %s%s", time.monotonic() - started, failure.code, failure.message,
                      f" | {failure.detail}" if failure.detail else "")
            remember_error(failure.message)
            set_job(job_id, stage="failed", **failure.payload())
            self.send_json(failure.status, failure.payload())
        except ConnectionError:
            log.warning("the phone disconnected before the transfer finished")
            set_job(job_id, stage="failed", error="The phone disconnected during the transfer.", code="disconnected")
        except Exception:
            log.exception("unexpected error")
            failure = Failure(500, "internal_error", "The server hit an unexpected error. See its log.")
            set_job(job_id, stage="failed", **failure.payload())
            if not self.sending:
                self.send_json(failure.status, failure.payload())

    def refresh(self, body):
        """Fresh titles, artwork and lyrics for a track the phone already has. Sends no audio."""
        text = lambda key: body[key].strip()[:300] if isinstance(body.get(key), str) else None
        given = body.get("artists") if isinstance(body.get("artists"), list) else []
        artists = [a.strip()[:200] for a in given if isinstance(a, str) and a.strip()][:10]
        job_id, title, duration = text("job"), text("title"), body.get("duration")
        if not title or not job_id or not JOB_ID.match(job_id):
            return self.send_json(400, {"error": "Send a title and a job id.", "code": "bad_request"})
        log.info("song info refresh from %s", self.client_address[0])
        track = {"title": title, "artists": artists, "album": text("album"),
                 "duration": duration if isinstance(duration, (int, float)) and duration > 0 else None}
        key = text("key") or ""
        if key.startswith("js-") and cache.KEY.match(key):  # JioSaavn's own details stay the ones shown
            track["provider"] = "jiosaavn"
            try:
                track = {**track, **JIOSAAVN.song(key[3:])["track"]}
            except jiosaavn.Problem as problem:
                log.warning("JioSaavn details unavailable: %s; keeping the saved title", problem.message)
        describe(job_id, "done", media.compact(track))
        job = get_job(job_id) or {}
        job.pop("motion_clip", None)
        self.send_json(200, job)

    def send_file(self, path, name, job_id):
        size = path.stat().st_size
        self.sending = True
        encoded = quote(name, safe="")
        fallback = name.encode("ascii", "replace").decode().replace('"', "'").replace("?", "_")
        self.send_response(200)
        self.send_header("Content-Type", AUDIO_TYPES.get(path.suffix.lower(), "application/octet-stream"))
        self.send_header("Content-Length", str(size))
        self.send_header("X-Filename", encoded)
        self.send_header("Content-Disposition", f"attachment; filename=\"{fallback}\"; filename*=UTF-8''{encoded}")
        if job_id:
            self.send_header("X-GlassRip-Job", job_id)
        self.end_headers()
        with path.open("rb") as f:
            shutil.copyfileobj(f, self.wfile)
        media.log(f"sent {name} ({size} bytes)")

    def send_json(self, status, payload, head=False):
        self.send_bytes(status, "application/json", json.dumps(payload).encode(), head)

    def send_bytes(self, status, content_type, data, head=False):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if not head:
            self.wfile.write(data)


class RemoteHandler(Handler):
    """The listener for use away from home. Requests from the internet reach it through a proxy on this
    computer, so they all come from 127.0.0.1: only the key counts, and it is checked before anything else."""

    timeout = 120  # seconds without any data before a connection is dropped
    refused, refused_logged = 0, 0.0

    def token_ok(self):
        sent = self.headers.get("X-GlassRip-Token", "").encode()
        return len(REMOTE_KEY) >= 24 and hmac.compare_digest(sent, REMOTE_KEY.encode())

    def parse_request(self):
        if not super().parse_request():
            return False
        if self.token_ok():
            return True
        self.close_connection = True
        self.send_json(401, {"error": "Missing or wrong key. Scan the code in the GlassRip tray again.",
                             "code": "bad_token", "token_required": True}, self.command == "HEAD")
        return False

    def clear_cache(self):
        self.send_json(403, {"error": "The cache can only be cleared on the computer.", "code": "local_only"})

    def log_request(self, code="-", size="-"):
        if int(code) != 401:
            return super().log_request(code, size)
        cls = RemoteHandler  # public addresses get scanned: one line a minute is enough
        cls.refused += 1
        if time.monotonic() - cls.refused_logged > 60:
            log.warning("online access: refused %d request(s) without the right key", cls.refused)
            cls.refused, cls.refused_logged = 0, time.monotonic()


class Server(ThreadingHTTPServer):
    allow_reuse_address = os.name != "nt"  # on Windows this would let two servers share the port silently
    daemon_threads = True

    def server_bind(self):
        """HTTPServer also looks up this computer's DNS name here, which can delay startup by a minute."""
        TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]

    def handle_error(self, request, client_address):
        if isinstance(sys.exc_info()[1], ConnectionError):
            log.warning("%s disconnected", client_address[0])
        else:
            log.exception("unexpected error while serving %s", client_address[0])


def lan_address():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        try:
            s.connect(("10.255.255.255", 1))  # no packets are sent; this just picks the LAN interface
            return s.getsockname()[0]
        except OSError:
            return "127.0.0.1"


def stop_when_stdin_closes(server):
    """Tray mode: a closed pipe means Stop was clicked, or the tray utility is gone."""
    try:
        while sys.stdin.buffer.readline() not in (b"", b"stop\n"):
            pass
    except (OSError, ValueError):
        pass
    stop(server)


def kill_active():
    with ACTIVE_LOCK:
        running = list(ACTIVE)
    for process in running:
        kill_tree(process)


def stop(server):
    log.info("stopping")
    STOPPING.set()
    MUSIC.stop.set()
    SPARES.close()
    kill_active()
    stop_remote()
    server.shutdown()


def start_remote():
    """The second listener. A problem here never stops the server at home."""
    if len(REMOTE_KEY) < 24:
        REMOTE["problem"] = "The online key is too short. Use at least 24 random characters."
        return log.error("online access is off: %s", REMOTE["problem"])
    try:
        remote = Server(("127.0.0.1", REMOTE_PORT), RemoteHandler)
    except (OSError, OverflowError) as exc:
        REMOTE["problem"] = f"Port {REMOTE_PORT} is used by another program. Choose another port in Settings."
        return log.error("online access is off: %s (%s)", REMOTE["problem"], exc)
    REMOTE["server"] = remote
    threading.Thread(target=remote.serve_forever, daemon=True).start()
    log.info("online access: listening on 127.0.0.1:%d, key required", REMOTE_PORT)
    if os.environ.get("RIP_FUNNEL") == "1":  # only now, so nobody else's program can be behind the address
        REMOTE["funnel"] = online.Funnel(REMOTE_PORT)
        REMOTE["funnel"].start()


def stop_remote():
    if REMOTE["funnel"]:
        REMOTE["funnel"].stop()
    if REMOTE["server"]:
        REMOTE["server"].shutdown()


def online_status():
    if REMOTE["problem"]:
        return {"state": "error", "address": None, "link": None, "message": REMOTE["problem"]}
    return REMOTE["funnel"].status() if REMOTE["funnel"] else {"state": "off", "address": None, "link": None, "message": ""}


def main():
    setup(TOKEN, REMOTE_KEY)
    if raise_priority():
        log.info("running at %s priority (RIP_PRIORITY: normal, abovenormal or high)", PRIORITY_NAME)
    log.info("GlassRip server %s (Python %s)", SERVER_VERSION, platform.python_version())
    log.info("yt-dlp %s, SpotDL %s, FFmpeg %s, JS runtime %s", tool_version("yt-dlp") or "MISSING",
             tool_version("spotdl") or "MISSING", FFMPEG_VERSION or "MISSING", ", ".join(js_runtimes()) or "MISSING")
    for package in ("yt-dlp", "spotdl"):
        if not tool_version(package):
            log.warning("%s is not installed. Run: python -m pip install -r requirements.txt", package)
    if not FFMPEG_VERSION:
        log.warning("FFmpeg was not found on PATH; downloads will fail until it is installed.")
    if not js_runtimes():
        log.warning("No JavaScript runtime (Deno or Node.js) was found; YouTube may refuse downloads.")
    try:
        CACHE.root.mkdir(parents=True, exist_ok=True)
        CACHE.clean_temp()
        shutil.rmtree(lookup_root(), ignore_errors=True)  # early lookups from an earlier run
        size, count = CACHE.usage()
        log.info("prepared-audio cache: %s (%d tracks, %.0f of %.0f MB)", CACHE.root, count, size / 2**20, CACHE.limit / 2**20)
    except OSError as exc:
        log.error("Could not use the cache folder %s: %s. Set RIP_CACHE_DIR to another folder.", CACHE.root, exc)
        sys.exit(1)
    try:
        server = Server(("0.0.0.0", PORT), Handler)
    except OSError as exc:
        log.error("Could not listen on port %d: %s. Another program, or another GlassRip server, is using it.", PORT, exc)
        sys.exit(1)
    global SOURCES
    SOURCES = http_source.Sources(http_source.default_file())
    if SOURCES.items:
        log.info("sources: %s", ", ".join(f"{s.name} ({'on' if s.enabled else 'off'})" for s in SOURCES.items))
    log.info("listening on 0.0.0.0:%d (token %s)", PORT, "on" if TOKEN else "off")
    if MUSIC.enabled:
        log.info("music folder: %s (read only; lossless copies go to the prepared-audio cache)", MUSIC.root)
        MUSIC.start_scan()
    log.info("enter http://%s:%d in the app%s", lan_address(), PORT,
             "" if os.environ.get("RIP_MANAGED") else ". Press Ctrl+C to stop.")
    log.info("keep this server on your home network; never forward its port to the internet%s",
             "" if TOKEN else ", and set a token if others share your Wi-Fi")
    if REMOTE_KEY:
        start_remote()
    if os.environ.get("RIP_MANAGED"):
        threading.Thread(target=stop_when_stdin_closes, args=(server,), daemon=True).start()
    SPARES.warm("yt-dlp")  # import the tools now, so the first song doesn't wait for it
    SPARES.warm("spotify")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        STOPPING.set()
        SPARES.close()
        kill_active()
        stop_remote()
    server.server_close()
    with STATE_LOCK:
        preparing = list(PREP_THREADS)
    for thread in preparing:  # let interrupted preparations remove their temporary folders
        thread.join(timeout=5)
    log.info("server stopped")


if __name__ == "__main__":
    main()
