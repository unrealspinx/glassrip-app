"""Metadata, artwork and lyrics for the GlassRip server.

Everything here is best effort: a failed lookup is logged and skipped, and never fails a
download that already produced audio.
"""

import difflib
import html
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

import logs

USER_AGENT = "GlassRip/1.3 (self-hosted personal audio server)"
HTTP_TIMEOUT = 6
MAX_RESPONSE = 4 * 1024 * 1024
EXTRAS_BUDGET = 20  # seconds for all artwork and lyrics lookups of one track

CANONICAL = ("spotify", "jiosaavn")  # sources whose titles and artwork are kept as they are
AUDIO_EXTENSIONS = {".m4a", ".mp3", ".aac", ".flac", ".opus", ".ogg", ".wav"}
VERSION_WORDS = {"remix", "live", "acoustic", "instrumental", "karaoke", "cover", "demo", "sped",
                 "slowed", "nightcore", "reverb", "8d", "edit", "mix", "version", "rework", "flip"}
LRC_TIMESTAMP = re.compile(r"\[\d{1,3}:\d{2}(?:[.:]\d{1,3})?\]")
WORD_STAMP = re.compile(r"<\d{1,3}:\d{2}(?:[.:]\d{1,3})?>")


def log(message):
    logs.log.info(message)


def warn(message):
    logs.log.warning(message)


# ---------------------------------------------------------------- filenames

_UNSAFE = re.compile(r'[\x00-\x1f\x7f<>:"/\\|?*]')


def safe_filename(stem, ext=".m4a", max_bytes=180):
    """A Unicode-friendly file name with no path separators, control characters or leading dots."""
    if ext.lower() not in AUDIO_EXTENSIONS:
        ext = ".m4a"
    text = unicodedata.normalize("NFC", str(stem or ""))
    text = _UNSAFE.sub(" ", text)
    text = re.sub(r"\s+", " ", text).strip(" .")
    text = text.encode("utf-8")[:max_bytes].decode("utf-8", errors="ignore").strip(" .")
    return (text or "Track") + ext.lower()


def display_name(track, fallback_stem):
    artists = track.get("artists") or []
    if track.get("title") and artists:
        return f"{artists[0]} - {track['title']}"
    return track.get("title") or fallback_stem


# ---------------------------------------------------------------- track metadata

def _clean(value):
    if isinstance(value, str):
        value = value.strip()
        return value or None
    if isinstance(value, list):
        items = [v for v in (_clean(v) for v in value) if v is not None]
        return items or None
    return value


def _as_int(value):
    try:
        number = int(value)
        return number if number > 0 else None
    except (TypeError, ValueError):
        return None


def compact(track):
    return {k: v for k, v in ((k, _clean(v)) for k, v in track.items()) if v is not None}


def spotify_track(workdir):
    """Canonical Spotify metadata from SpotDL's --save-file output."""
    for path in Path(workdir).glob("*.spotdl"):
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            song = data[0] if isinstance(data, list) and data else {}
        except (OSError, ValueError) as exc:
            warn(f"could not read SpotDL metadata: {exc}")
            return {}
        return compact({
            "title": song.get("name"),
            "artists": song.get("artists") or [song.get("artist")],
            "albumArtist": song.get("album_artist"),
            "album": song.get("album_name"),
            "releaseDate": song.get("date") or (str(song["year"]) if song.get("year") else None),
            "trackNumber": _as_int(song.get("track_number")),
            "trackCount": _as_int(song.get("tracks_count")),
            "discNumber": _as_int(song.get("disc_number")),
            "discCount": _as_int(song.get("disc_count")),
            "genres": song.get("genres"),
            "isrc": song.get("isrc"),
            "duration": song.get("duration"),
            "explicit": song.get("explicit"),
            "provider": "spotify",
            "sourceURL": song.get("url"),
            "audioSourceURL": song.get("download_url"),
            "coverURL": song.get("cover_url"),
        })
    return {}


def _strip_channel_suffix(name):
    if not name:
        return name
    return re.sub(r"(\s*-\s*Topic|VEVO)$", "", name).strip() or name


def youtube_track(workdir, url):
    """Metadata from yt-dlp's .info.json for YouTube and YouTube Music links."""
    for path in Path(workdir).glob("*.info.json"):
        try:
            info = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as exc:
            warn(f"could not read yt-dlp metadata: {exc}")
            return {}
        artists = info.get("artists") or ([info["artist"]] if info.get("artist") else None)
        if not artists:
            artists = [_strip_channel_suffix(info.get("creator") or info.get("uploader") or info.get("channel"))]
        date = info.get("release_date") or info.get("upload_date")
        if isinstance(date, str) and re.fullmatch(r"\d{8}", date):
            date = f"{date[:4]}-{date[4:6]}-{date[6:]}"
        elif info.get("release_year"):
            date = str(info["release_year"])
        host = (urllib.parse.urlsplit(url).hostname or "").lower()
        return compact({
            "title": info.get("track") or info.get("title"),
            "artists": artists,
            "album": info.get("album"),
            "albumArtist": info.get("album_artist"),
            "releaseDate": date,
            "trackNumber": _as_int(info.get("track_number")),
            "discNumber": _as_int(info.get("disc_number")),
            "genres": info.get("genres") or ([info["genre"]] if info.get("genre") else None),
            "duration": info.get("duration"),
            "provider": "youtube-music" if host == "music.youtube.com" else "youtube",
            "sourceURL": info.get("webpage_url") or url,
            "audioSourceURL": info.get("webpage_url") or url,
            "coverURL": info.get("thumbnail"),
        })
    return {}


# ---------------------------------------------------------------- HTTP helpers

def http_get(url, deadline, limit=MAX_RESPONSE, agent=USER_AGENT):
    remaining = deadline - time.monotonic()
    if remaining < 0.5:
        raise TimeoutError("time budget for extras used up")
    request = urllib.request.Request(url, headers={"User-Agent": agent, "Accept": "*/*"})
    with urllib.request.urlopen(request, timeout=min(HTTP_TIMEOUT, remaining)) as response:
        data = response.read(limit + 1)
    if len(data) > limit:
        raise ValueError("response too large")
    return data


def http_json(url, deadline, quiet=(404,)):
    """Parsed JSON, or None for a 404, a timeout, a rate limit or any other failure. `quiet` statuses aren't logged."""
    host = urllib.parse.urlsplit(url).hostname
    try:
        return json.loads(http_get(url, deadline))
    except urllib.error.HTTPError as exc:
        if exc.code not in quiet:
            warn(f"{host}: HTTP {exc.code}")
    except Exception as exc:  # network errors, timeouts, malformed JSON
        warn(f"{host}: {type(exc).__name__}: {exc}")
    return None


# ---------------------------------------------------------------- artwork

def image_type(data):
    if data[:3] == b"\xff\xd8\xff":
        return "image/jpeg"
    if data[:8] == b"\x89PNG\r\n\x1a\n":
        return "image/png"
    return None


def embedded_artwork(audio_path):
    try:
        from mutagen.mp4 import MP4
        covers = (MP4(audio_path).tags or {}).get("covr") or []
        data = bytes(covers[0]) if covers else b""
        return (data, image_type(data)) if image_type(data) else None
    except Exception as exc:
        warn(f"could not read embedded artwork: {exc}")
        return None


def square_jpeg(data, timeout=10):
    """Center-crop any image FFmpeg can read (JPEG, PNG, WebP) to a square JPEG."""
    if not shutil.which("ffmpeg"):
        return None
    try:
        result = subprocess.run(
            ["ffmpeg", "-v", "error", "-i", "pipe:0", "-vf",
             "crop='min(iw,ih)':'min(iw,ih)',scale='min(1000,iw)':-2",
             "-frames:v", "1", "-f", "image2pipe", "-c:v", "mjpeg", "-q:v", "3", "pipe:1"],
            input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout,
        )
        return result.stdout if image_type(result.stdout) == "image/jpeg" else None
    except Exception as exc:
        warn(f"artwork conversion failed: {exc}")
        return None


APPLE_ART = re.compile(r"^https://is\d-ssl\.mzstatic\.com/image/thumb/\S+/\d+x\d+bb\.(?:jpg|jpeg|png)$")


def album_name(name):
    """An album's name without Apple's and Spotify's " - Single" or " - EP"."""
    return normalize(re.sub(r"\s+-\s+(single|ep)$", "", str(name or ""), flags=re.I))


def apple_cover(track, deadline):
    """The song's album cover from Apple Music (1200 pixels square), or None. Only for a clear match: the same
    title and version, an artist in common, and the same album when the album is known, else a length within
    5 seconds. Never raises."""
    title = base_title(track.get("title") or "")
    artists = [normalize(a) for a in track.get("artists") or [] if normalize(a)]
    if not normalize(title) or not artists:
        return None
    found = http_json("https://itunes.apple.com/search?" + urllib.parse.urlencode(
        {"term": f"{title} {track['artists'][0]}", "media": "music", "entity": "song", "limit": 15}), deadline)
    album, duration = album_name(track.get("album")), track.get("duration")
    for item in (found.get("results") if isinstance(found, dict) else None) or []:
        if not isinstance(item, dict) or not APPLE_ART.match(str(item.get("artworkUrl100") or "")):
            continue
        name = item.get("trackName") or ""
        if normalize(base_title(name)) != normalize(title) or version_words(name) != version_words(track.get("title")):
            continue
        artist_text = normalize(item.get("artistName"))
        if not any(a in artist_text for a in artists):
            continue
        length = (item.get("trackTimeMillis") or 0) / 1000
        if duration and length and abs(duration - length) > 5:
            continue
        if album:
            if album_name(item.get("collectionName")) != album:
                continue
        elif not (duration and length):
            continue
        return re.sub(r"/\d+x\d+bb\.(?:jpg|jpeg|png)$", "/1200x1200bb.jpg", item["artworkUrl100"])
    return None


def find_artwork(track, audio_path, deadline):
    """Returns (bytes, mime type) or None. Apple Music's cover first, as it is often the cleanest; then
    SpotDL/Spotify artwork, then the source's own cover or thumbnail."""
    try:
        apple = apple_cover(track, deadline)
        data = http_get(apple, deadline, limit=10 * 1024 * 1024) if apple else b""
        if image_type(data):
            log("artwork from Apple Music")
            return data, image_type(data)
    except Exception as exc:
        warn(f"Apple Music artwork skipped: {type(exc).__name__}: {exc}")
    if audio_path and track.get("provider") == "spotify":
        art = embedded_artwork(audio_path)
        if art:
            return art
    url = track.get("coverURL")
    if not url:
        return None
    try:
        data = http_get(url, deadline, limit=10 * 1024 * 1024)
    except Exception as exc:
        warn(f"artwork download failed: {exc}")
        return None
    if (track.get("provider") in CANONICAL or track.get("matched")) and image_type(data):
        return data, image_type(data)
    squared = square_jpeg(data)  # YouTube thumbnails are often 16:9 or WebP
    if squared:
        return squared, "image/jpeg"
    return (data, image_type(data)) if image_type(data) else None


# ---------------------------------------------------------------- lyrics

def normalize(text):
    """Lower case, without accents or punctuation, in any script."""
    text = unicodedata.normalize("NFKD", str(text or "")).lower().replace("&", " and ")
    text = "".join(c for c in text if not unicodedata.combining(c))
    return re.sub(r"[\W_]+", " ", text).strip()


def base_title(title):
    """Title without featured artists or remaster notes, for searching and comparing."""
    title = re.sub(r"\s*[\(\[](feat|ft|with|featuring)\.?\s[^\)\]]*[\)\]]", "", title or "", flags=re.I)
    title = re.sub(r"\s*-\s*(\d{4}\s*)?remaster(ed)?(\s*\d{4})?.*$", "", title, flags=re.I)
    title = re.sub(r"\s*[\(\[](\d{4}\s*)?remaster(ed)?(\s*\d{4})?[\)\]]", "", title, flags=re.I)
    return title.strip()


def version_words(title):
    return set(normalize(title).split()) & VERSION_WORDS


def is_synced(lrc):
    return bool(lrc) and len(LRC_TIMESTAMP.findall(lrc)) >= 3


def lrc_to_plain(lrc):
    lines = [LRC_TIMESTAMP.sub("", WORD_STAMP.sub("", line)).strip() for line in lrc.splitlines()]
    lines = [line for line in lines if not re.match(r"^\[[a-z]+:.*\]$", line, re.I)]
    return "\n".join(lines).strip() or None


def score_candidate(candidate, track, duration):
    """A match score for one LRCLIB result, or None if it is the wrong song."""
    if not isinstance(candidate, dict):
        return None
    title = track.get("title") or ""
    wanted = normalize(base_title(title))
    got = normalize(base_title(candidate.get("trackName") or candidate.get("name") or ""))
    if not wanted or not got:
        return None
    title_ratio = 1.0 if wanted == got else difflib.SequenceMatcher(None, wanted, got).ratio()
    if title_ratio < 0.85:
        return None
    if version_words(title) != version_words(candidate.get("trackName") or ""):
        return None  # remix, live, sped-up... must match the requested version
    artist_text = normalize(candidate.get("artistName"))
    artists = [normalize(a) for a in track.get("artists") or [] if normalize(a)]
    if not artists or not any(a in artist_text or difflib.SequenceMatcher(None, a, artist_text).ratio() >= 0.85
                              for a in artists):
        return None
    score = title_ratio * 50 + 20
    their = candidate.get("duration")
    if duration and isinstance(their, (int, float)):
        diff = abs(float(their) - float(duration))
        if diff > 8:
            return None
        score -= diff * 2
    album = normalize(track.get("album"))
    if album and difflib.SequenceMatcher(None, album, normalize(candidate.get("albumName"))).ratio() >= 0.8:
        score += 5
    if is_synced(candidate.get("syncedLyrics")):
        score += 3
    if candidate.get("plainLyrics"):
        score += 1
    return score


def pick_lyrics(candidates, track, duration):
    scored = [(score_candidate(c, track, duration), c) for c in candidates or []]
    scored = [(s, c) for s, c in scored if s is not None]
    return max(scored, key=lambda item: item[0])[1] if scored else None


def lrclib(track, duration, deadline):
    title, artists = track.get("title"), track.get("artists") or []
    if not title or not artists:
        return None
    candidates = []
    if duration:
        params = {"track_name": title, "artist_name": artists[0], "duration": round(duration)}
        if track.get("album"):
            params["album_name"] = track["album"]
        exact = http_json("https://lrclib.net/api/get?" + urllib.parse.urlencode(params), deadline)
        if isinstance(exact, dict):
            candidates.append(exact)
    if not candidates:
        found = http_json("https://lrclib.net/api/search?" + urllib.parse.urlencode(
            {"track_name": base_title(title), "artist_name": artists[0]}), deadline)
        if isinstance(found, list):
            candidates.extend(found[:25])
    return pick_lyrics(candidates, track, duration)


def lyrics_ovh(track, deadline):
    title, artists = track.get("title"), track.get("artists") or []
    if not title or not artists:
        return None
    url = "https://api.lyrics.ovh/v1/{}/{}".format(
        urllib.parse.quote(artists[0], safe=""), urllib.parse.quote(base_title(title), safe=""))
    data = http_json(url, deadline)
    text = data.get("lyrics") if isinstance(data, dict) else None
    if not isinstance(text, str):
        return None
    text = re.sub(r"^Paroles de la chanson .*?\r?\n", "", text.strip()).replace("\r\n", "\n").strip()
    return text or None


CREDIT_LINE = re.compile(r"^(作词|作詞|作曲|编曲|編曲|制作人|製作人|混音|母带|录音|监制|出品|发行)")


def clean_netease(lrc):
    """Keeps timed lines only, without NetEase's credit lines. None for instrumentals or untimed text."""
    if not isinstance(lrc, str) or "纯音乐" in lrc:
        return None
    lines = [line.strip() for line in lrc.splitlines() if LRC_TIMESTAMP.match(line.strip())]
    lines = [line for line in lines if not CREDIT_LINE.match(LRC_TIMESTAMP.sub("", line).strip())]
    text = "\n".join(lines)
    return text if is_synced(text) else None


def netease(track, duration, deadline):
    """Synced lyrics from NetEase Cloud Music in LRCLIB's result shape, or None."""
    title, artists = track.get("title"), track.get("artists") or []
    if not title or not artists:
        return None
    found = http_json("https://music.163.com/api/search/get?" + urllib.parse.urlencode(
        {"s": f"{base_title(title)} {artists[0]}", "type": 1, "limit": 10}), deadline)
    songs = ((found.get("result") or {}).get("songs") if isinstance(found, dict) else None) or []
    scored = []
    for song in songs:
        if not isinstance(song, dict) or not isinstance(song.get("duration"), (int, float)):
            continue
        candidate = {"id": song.get("id"), "trackName": song.get("name"), "duration": song["duration"] / 1000,
                     "artistName": ", ".join(str(a.get("name")) for a in song.get("artists") or []),
                     "albumName": (song.get("album") or {}).get("name")}
        score = score_candidate(candidate, track, duration)
        if score is not None:
            scored.append((score, candidate))
    for _, candidate in sorted(scored, key=lambda item: -item[0])[:3]:
        data = http_json("https://music.163.com/api/song/lyric?" + urllib.parse.urlencode(
            {"id": candidate["id"], "lv": 1, "kv": 0, "tv": -1}), deadline)
        synced = clean_netease((data.get("lrc") or {}).get("lyric")) if isinstance(data, dict) else None
        if synced:
            return {**candidate, "syncedLyrics": synced}
    return None


def lyrics_ovh_match(track, duration, deadline):
    text = lyrics_ovh(track, deadline)
    return {"plainLyrics": text} if text else None


def find_lyrics(track, duration, deadline):
    """{"plain", "synced", "source", "syncedSource", "instrumental", "wordSync"}; empty values mean not found.

    Sources are tried in order until synced lyrics are found; the first plain text is kept as the fallback.
    Word times are looked up meanwhile, and replace the line times when they fit them (see word_lyrics.py).
    """
    import word_lyrics  # it uses this module's helpers
    words = word_lyrics.Lookup(track, duration, deadline)
    result = {"plain": None, "synced": None, "source": None, "syncedSource": None, "instrumental": False, "wordSync": False}
    for name, source in (("LRCLIB", lrclib), ("NetEase", netease), ("lyrics.ovh", lyrics_ovh_match)):
        if result["synced"] or (name == "lyrics.ovh" and result["plain"]):
            break
        try:
            match = source(track, duration, deadline)
        except Exception as exc:  # one broken source must not stop the next
            warn(f"{name} lyrics failed: {type(exc).__name__}: {exc}")
            continue
        if not match:
            log(f"{name}: no matching lyrics")
            continue
        if match.get("instrumental"):
            result["instrumental"] = True
            break
        their, synced, plain = match.get("duration"), match.get("syncedLyrics"), match.get("plainLyrics")
        in_sync = not duration or not isinstance(their, (int, float)) or abs(their - duration) <= 3
        if is_synced(synced) and in_sync:
            result["synced"], result["syncedSource"] = synced.strip(), name
        elif is_synced(synced):
            log(f"{name} synced lyrics skipped: {their}s vs audio {duration:.0f}s")
        if not result["plain"]:
            text = plain.strip() if isinstance(plain, str) and plain.strip() else lrc_to_plain(synced or "")
            if text:
                result["plain"], result["source"] = text, name
    if result["plain"]:
        result["instrumental"] = False
    if not result["instrumental"]:
        timed = words.result(result["synced"], result["plain"])
        if timed:
            result["synced"], result["syncedSource"] = timed
            result["wordSync"] = True
            if not result["plain"]:
                result["plain"], result["source"] = lrc_to_plain(timed[0]), timed[1]
    return result


# ---------------------------------------------------------------- Spotify titles

VIDEO_NOTE = re.compile(r"\s*[\(\[][^\)\]]*\b(official|lyrics?|audio|video|visuali[sz]er|hd|4k|mv)\b[^\)\]]*[\)\]]", re.I)


def guesses(track):
    """Possible {"title", "artists"} readings: as given, then "Artist - Title" as video titles are written."""
    title = VIDEO_NOTE.sub("", track.get("title") or "").strip()
    options = [{"title": title, "artists": track.get("artists") or []}] if title else []
    if " - " in title:
        artist, name = title.split(" - ", 1)
        options.insert(0, {"title": name.strip(), "artists": [artist.strip()] + (track.get("artists") or [])})
    return options


def pick_spotify(items, track, duration):
    best = None
    # Music videos often have an intro or outro, so they may run well past the song.
    longer = 120 if re.search(r"\bvideo\b", track.get("title") or "", re.I) else 15
    for item in items if isinstance(items, list) else []:
        if not isinstance(item, dict) or not item.get("name"):
            continue
        seconds = (item.get("duration_ms") or 0) / 1000
        candidate = {"trackName": item["name"], "albumName": (item.get("album") or {}).get("name"),
                     "artistName": ", ".join(str(a.get("name")) for a in item.get("artists") or [])}
        for guess in guesses(track):
            score = score_candidate(candidate, {**guess, "album": track.get("album")}, None)
            extra = duration - seconds if duration and seconds else 0
            if score is None or not -15 <= extra <= longer:
                continue
            score -= min(abs(extra), 30)
            by = [normalize(a.get("name") or "") for a in (item.get("album") or {}).get("artists") or []]
            if normalize(candidate["albumName"] or "") != normalize(item["name"]) and set(by) & {
                    normalize(a.get("name") or "") for a in item.get("artists") or []}:
                score += 2  # between equal recordings, prefer the artist's album over the single
            # Spotify often lists the clean version beside the explicit one, with the same title and length.
            if isinstance(track.get("explicit"), bool):
                score -= 4 if item.get("explicit") is not track["explicit"] else 0
            elif item.get("explicit") is True:
                score += 1  # not known which one this is: the original, not its clean edit
            if best is None or score > best[0]:
                best = (score, item)
    return best[1] if best else None


def ytmusic_explicit(track, duration, search=None):
    """The explicit flag YouTube Music shows for the same song, when Spotify had no clear match. Never raises."""
    try:
        if search is None:
            from ytmusicapi import YTMusic
            search = lambda query: YTMusic().search(query, filter="songs", limit=5)
        for guess in guesses(track):
            if not guess["artists"]:
                continue
            title, artists = normalize(base_title(guess["title"])), {normalize(a) for a in guess["artists"]}
            for item in search(f"{base_title(guess['title'])} {guess['artists'][0]}") or []:
                found = {normalize(a.get("name") or "") for a in item.get("artists") or []}
                length = item.get("duration_seconds")
                if (normalize(base_title(item.get("title") or "")) == title and found & artists
                        and isinstance(item.get("isExplicit"), bool)
                        and not (duration and length and abs(duration - length) > 8)):
                    return item["isExplicit"]
    except Exception as exc:
        warn(f"YouTube Music explicit lookup failed: {type(exc).__name__}: {exc}")
    return None


def run_spotify_search(args, env=None, timeout=25):
    """spotify_search.py's JSON output. server.py replaces this with a version that uses a warm process."""
    result = subprocess.run([sys.executable, str(Path(__file__).with_name("spotify_search.py")), *args],
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            env=env, timeout=timeout)
    return json.loads(result.stdout or b"null")


def spotify_fields(item, genres=None):
    """Track fields from a Spotify API track item."""
    album = item.get("album") or {}
    images = [i for i in album.get("images") or [] if isinstance(i, dict) and i.get("url")]
    cover = max(images, key=lambda i: i.get("width") or 0)["url"] if images else None
    released = album.get("release_date")
    names = lambda people: [a.get("name") for a in people or [] if a.get("name")]
    return compact({
        "title": item.get("name"), "artists": names(item.get("artists")), "album": album.get("name"),
        "albumArtist": ", ".join(names(album.get("artists"))), "releaseDate": None if str(released).startswith("0000") else released,
        "trackNumber": _as_int(item.get("track_number")), "trackCount": _as_int(album.get("total_tracks")) or None,
        "discNumber": _as_int(item.get("disc_number")), "explicit": item.get("explicit"),
        "isrc": (item.get("external_ids") or {}).get("isrc"), "coverURL": cover, "genres": genres or None,
        "spotifyId": item.get("id")})


def match_spotify(track, duration, env=None, timeout=25, search=None):
    """Replaces a YouTube title, artist and album with Spotify's when one track clearly matches. Never raises.
    `search(queries)` returns Spotify track items; by default spotify_search.py runs in a new process."""
    queries = [f"{base_title(g['title'])} {g['artists'][0]}" for g in guesses(track) if g["artists"]]
    if not queries:
        return track
    try:
        found = search(queries) if search else run_spotify_search(queries, env=env, timeout=timeout)
        item = pick_spotify(found or [], track, duration)
    except Exception as exc:
        warn(f"Spotify title lookup failed: {type(exc).__name__}: {exc}")
        return track
    if not item:
        log("Spotify titles: no confident match, keeping the original title")
        if track.get("explicit") is None:
            explicit = ytmusic_explicit(track, duration)
            if explicit is not None:
                log(f"explicit flag from YouTube Music: {explicit}")
                return {**track, "explicit": explicit}
        return track
    log(f"Spotify titles: matched {item['name']}")
    fields = spotify_fields(item)
    fields.pop("genres", None)
    return {**track, **fields, "matched": True}


def comparable(text):
    """Text for comparing titles and names. Scripts that normalize() would erase are only case-folded."""
    return normalize(text) or re.sub(r"\s+", " ", unicodedata.normalize("NFKC", str(text or ""))).casefold().strip()


def pick_youtube(item, candidates, tolerance=3):
    """The search result that is clearly the same recording as a Spotify track, or None.

    Same title (ignoring featured artists and remaster notes), the same version words (remix, live,
    edit...), the Spotify track's first artist among the result's artists, a length within a few
    seconds, and the same explicit flag when both sides give one. The first such result wins.
    """
    title = comparable(base_title(item.get("name")))
    artists = [comparable(a.get("name")) for a in item.get("artists") or [] if a.get("name")]
    seconds = (item.get("duration_ms") or 0) / 1000
    if not title or not artists or not artists[0] or not seconds:
        return None
    words = version_words(item.get("name"))
    for candidate in candidates or []:
        their_title = comparable(base_title(candidate.get("title")))
        theirs = [comparable(a) for a in candidate.get("artists") or []]
        length = candidate.get("duration")
        if their_title != title or version_words(candidate.get("title")) != words:
            continue
        if not any(artists[0] == a or (len(artists[0]) > 3 and artists[0] in a) for a in theirs):
            continue
        if not isinstance(length, (int, float)) or abs(length - seconds) > tolerance:
            continue
        if isinstance(item.get("explicit"), bool) and isinstance(candidate.get("explicit"), bool) \
                and item["explicit"] != candidate["explicit"]:
            continue
        return candidate
    return None


# ---------------------------------------------------------------- animated artwork

def web_page(url, deadline):
    return http_get(url, deadline, limit=8 * 1024 * 1024, agent="Mozilla/5.0").decode("utf-8", "replace")


def apple_host(url):
    parts = urllib.parse.urlsplit(url)
    return parts.scheme == "https" and (parts.hostname or "").endswith(".itunes.apple.com")


def motion_playlist(page, album, artists):
    """The tall (3:4) motion artwork playlist on an Apple Music album page, if the page is the right album."""
    found = re.search(r'<meta property="og:title" content="([^"]*)"', page)
    heading = normalize(html.unescape(found.group(1))) if found else ""
    heading = re.sub(r" on apple music$", "", heading)
    name, _, by = heading.rpartition(" by ")
    if not name or difflib.SequenceMatcher(None, name, normalize(album)).ratio() < 0.85:
        return None
    if not any(normalize(a) and normalize(a) in by for a in artists):
        return None
    start = page.find('"tallVideoArtwork":{"dictionary":{"motion')
    urls = re.findall(r'https:[^"\\]+?\.m3u8', page[start:start + 3000]) if start >= 0 else []
    return urls[0] if urls and apple_host(urls[0]) else None


def pick_variant(playlist, base):
    """The smallest H.264 version at least 1100 pixels tall."""
    lines, options = playlist.splitlines(), []
    for line, following in zip(lines, lines[1:]):
        size = re.search(r"RESOLUTION=\d+x(\d+)", line)
        if line.startswith("#EXT-X-STREAM-INF") and "avc1" in line and size and int(size.group(1)) >= 1100:
            rate = re.search(r"[:,]BANDWIDTH=(\d+)", line)
            options.append((int(rate.group(1)) if rate else 0, urllib.parse.urljoin(base, following.strip())))
    url = min(options)[1] if options else None
    return url if url and apple_host(url) else None


def to_motion_clip(source, deadline, seconds=29):
    """Converts a video URL into the 900x1200 (3:4) looping MP4 the app shows, cropping rather than squashing."""
    with tempfile.TemporaryDirectory(prefix="glassrip-motion-") as folder:
        clip = Path(folder) / "motion.mp4"
        subprocess.run(["ffmpeg", "-v", "error", "-i", source, "-t", str(seconds), "-an",
                        "-vf", "scale=900:1200:force_original_aspect_ratio=increase,crop=900:1200,setsar=1",
                        "-c:v", "libx264", "-preset", "veryfast", "-crf", "24", "-pix_fmt", "yuv420p",
                        "-movflags", "+faststart", str(clip)],
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                       timeout=max(5, deadline - time.monotonic()), check=True)
        return clip.read_bytes()


def find_motion(track):
    """Animated artwork as a looping 3:4 MP4, or None: Apple Music's first, then the song's Spotify canvas
    when a Spotify sign-in is saved on this PC. Never raises."""
    if not shutil.which("ffmpeg"):
        return None
    return apple_motion(track) or spotify_canvas(track)


def apple_motion(track, budget=40):
    """A short looping 3:4 MP4 of the album's animated artwork on Apple Music, or None. Never raises."""
    album, artists = track.get("album"), track.get("artists") or []
    if not album or not artists:
        return None
    deadline = time.monotonic() + budget
    try:
        results = web_page("https://music.apple.com/us/search?" + urllib.parse.urlencode(
            {"term": f"{album} {artists[0]}"}), deadline)
        albums = re.findall(r"https://music\.apple\.com/us/album/[^\"\\?<> ]+/\d+", results)
        for page_url in list(dict.fromkeys(albums))[:4]:
            master = motion_playlist(web_page(page_url, deadline), album, artists)
            variant = pick_variant(http_get(master, deadline).decode("utf-8", "replace"), master) if master else None
            if not variant:
                continue
            data = to_motion_clip(variant, deadline)
            log(f"animated artwork found on Apple Music ({len(data) // 1024} KB)")
            return data
        log("no animated artwork on Apple Music for this album")
    except Exception as exc:
        warn(f"Apple Music animated artwork skipped: {type(exc).__name__}: {exc}")
    return None


# Spotify canvas, the fallback. It needs the owner's own Spotify sign-in (the sp_dc cookie), saved on this PC
# by canvas_setup.py; without it nothing here runs. The cookie goes only to open.spotify.com, the token only
# to the canvas service, redirects are never followed, and neither is ever logged.

CANVAS_SERVICE = "https://spclient.wg.spotify.com/canvaz-cache/v0/canvases"
SPOTIFY_TOKEN = {"value": None, "expires": 0.0, "warned": False}


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


_PRIVATE = urllib.request.build_opener(_NoRedirect)


def spotify_cookie_file():
    override = os.environ.get("RIP_SPOTIFY_COOKIE_FILE")
    if override:
        return Path(override)
    return Path(os.environ.get("LOCALAPPDATA") or Path.home() / "AppData/Local") / "GlassRip" / "spotify_sp_dc.txt"


def spotify_cookie():
    try:
        value = spotify_cookie_file().read_text(encoding="utf-8").strip()
    except OSError:
        return ""
    return value if re.fullmatch(r"[A-Za-z0-9_\-]{20,400}", value) else ""


def spotify_id(track):
    """The Spotify track ID of a track, from its matched details or its Spotify link."""
    if re.fullmatch(r"[A-Za-z0-9]{22}", str(track.get("spotifyId") or "")):
        return track["spotifyId"]
    found = re.search(r"open\.spotify\.com/track/([A-Za-z0-9]{22})", str(track.get("sourceURL") or ""))
    return found.group(1) if found else None


def canvas_host(url):
    parts = urllib.parse.urlsplit(url)
    return parts.scheme == "https" and (parts.hostname or "").endswith(".scdn.co") and parts.path.endswith(".mp4")


def _private_get(url, headers, deadline, data=None):
    remaining = deadline - time.monotonic()
    if remaining < 0.5:
        raise TimeoutError("time budget for the canvas used up")
    request = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0", **headers}, data=data)
    with _PRIVATE.open(request, timeout=min(HTTP_TIMEOUT, remaining)) as response:
        body = response.read(MAX_RESPONSE + 1)
    if len(body) > MAX_RESPONSE:
        raise ValueError("response too large")
    return body


def _find_key(obj, key):
    if isinstance(obj, dict):
        for k, v in obj.items():
            found = v if k == key else _find_key(v, key)
            if found is not None:
                return found
    elif isinstance(obj, list):
        for v in obj:
            found = _find_key(v, key)
            if found is not None:
                return found
    return None


def spotify_token(cookie, track_id, deadline):
    """A signed-in web player token, reused until it nearly expires. None if the sign-in no longer works."""
    if SPOTIFY_TOKEN["value"] and time.time() < SPOTIFY_TOKEN["expires"] - 60:
        return SPOTIFY_TOKEN["value"]
    page = _private_get(f"https://open.spotify.com/embed/track/{track_id}", {"Cookie": f"sp_dc={cookie}"}, deadline)
    found = re.search(rb'<script id="__NEXT_DATA__"[^>]*>(.*?)</script>', page, re.S)
    data = json.loads(found.group(1)) if found else {}
    token = _find_key(data, "accessToken")
    if not token or _find_key(data, "isAnonymous") is True:
        if not SPOTIFY_TOKEN["warned"]:
            warn("Spotify canvas skipped: the saved Spotify sign-in no longer works. Run canvas_setup.py again.")
            SPOTIFY_TOKEN["warned"] = True
        return None
    expires = _find_key(data, "accessTokenExpirationTimestampMs")
    SPOTIFY_TOKEN.update(value=token, warned=False,
                         expires=(expires / 1000) if isinstance(expires, (int, float)) else time.time() + 1800)
    return token


def _varint(n):
    out = b""
    while True:
        low, n = n & 0x7F, n >> 7
        out += bytes([low | 0x80]) if n else bytes([low])
        if not n:
            return out


def canvas_request(track_id):
    """The canvas service's protobuf request for one track."""
    uri = f"spotify:track:{track_id}".encode()
    entity = b"\x0a" + _varint(len(uri)) + uri
    return b"\x0a" + _varint(len(entity)) + entity


def canvas_video(reply):
    """The first MP4 canvas URL in the service's reply on an allowed host, or None (images are skipped)."""
    for url in re.findall(rb"https://[\x21-\x7e]+", reply):
        url = url.decode("ascii", "replace")
        if canvas_host(url):
            return url
    return None


def spotify_canvas(track, budget=25):
    """The song's Spotify canvas as a looping 3:4 MP4, or None. Never raises."""
    track_id, cookie = spotify_id(track), spotify_cookie()
    if not track_id or not cookie:
        return None
    deadline = time.monotonic() + budget
    try:
        token = spotify_token(cookie, track_id, deadline)
        if not token:
            return None
        reply = _private_get(CANVAS_SERVICE, {"Authorization": f"Bearer {token}",
                                              "Content-Type": "application/x-protobuf",
                                              "Accept": "application/protobuf"}, deadline, canvas_request(track_id))
        video = canvas_video(reply)
        if not video:
            log("no Spotify canvas for this song")
            return None
        data = to_motion_clip(video, deadline)
        log(f"animated artwork found as a Spotify canvas ({len(data) // 1024} KB)")
        return data
    except urllib.error.HTTPError as exc:
        if exc.code in (401, 403):
            SPOTIFY_TOKEN["value"] = None
        warn(f"Spotify canvas skipped: HTTP {exc.code}")
    except Exception as exc:
        warn(f"Spotify canvas skipped: {type(exc).__name__}")
    return None


# ---------------------------------------------------------------- tagging

def audio_duration(path):
    try:
        from mutagen import File
        info = File(path)
        return float(info.info.length) if info and info.info else None
    except Exception:
        return None


def tag_audio(path, track, plain_lyrics, artwork):
    """Adds artwork, lyrics, ISRC and matched Spotify titles to an M4A. Works on a copy, so a failure leaves the file untouched."""
    path = Path(path)
    if path.suffix.lower() != ".m4a":
        return False
    temp = path.with_name(path.stem + ".tagging.m4a")
    try:
        from mutagen.mp4 import MP4, MP4Cover, MP4FreeForm
        shutil.copyfile(path, temp)
        audio = MP4(temp)
        if audio.tags is None:
            audio.add_tags()
        tags = audio.tags
        if artwork and "covr" not in tags:
            kind = MP4Cover.FORMAT_PNG if artwork[1] == "image/png" else MP4Cover.FORMAT_JPEG
            tags["covr"] = [MP4Cover(artwork[0], imageformat=kind)]
        tags.pop("\xa9lyr", None)  # only lyrics from the sources above are kept
        if plain_lyrics:
            tags["\xa9lyr"] = [plain_lyrics]
        # Spotify's names replace whatever the source had; otherwise only missing tags are filled in.
        trusted = track.get("matched") or track.get("provider") in CANONICAL
        number = (track.get("trackNumber"), track.get("trackCount") or 0)
        disc = (track.get("discNumber"), track.get("discCount") or 0)
        for key, value in (("\xa9nam", track.get("title")), ("\xa9ART", ", ".join(track.get("artists") or [])),
                           ("\xa9alb", track.get("album")), ("aART", track.get("albumArtist")),
                           ("\xa9day", track.get("releaseDate")), ("\xa9gen", ", ".join(track.get("genres") or [])),
                           ("trkn", [number] if number[0] else None), ("disk", [disc] if disc[0] else None)):
            if value and (trusted or key not in tags):
                tags[key] = value if isinstance(value, list) else [value]
        if track.get("isrc") and "----:com.apple.iTunes:ISRC" not in tags:
            tags["----:com.apple.iTunes:ISRC"] = [MP4FreeForm(track["isrc"].encode())]
        if "\xa9gen" in tags and not any(str(g).strip() for g in tags["\xa9gen"]):
            del tags["\xa9gen"]  # SpotDL writes an empty genre when Spotify has none
        audio.save()
        os.replace(temp, path)
        return True
    except Exception as exc:
        warn(f"tagging skipped: {type(exc).__name__}: {exc}")
        return False
    finally:
        if temp.exists():
            temp.unlink()


def enrich(track, audio_path, budget=EXTRAS_BUDGET):
    """Artwork, lyrics and tags for a finished download, or for a known track without audio (None). Never raises."""
    deadline = time.monotonic() + budget
    lyrics = {"plain": None, "synced": None, "source": None, "syncedSource": None, "instrumental": False, "wordSync": False}
    artwork = None
    try:
        duration = (audio_path and audio_duration(audio_path)) or track.get("duration")
        if duration:
            track["duration"] = round(float(duration), 2)
        artwork = find_artwork(track, audio_path, deadline)
        lyrics = find_lyrics(track, duration, deadline)
        if audio_path:
            tag_audio(audio_path, track, lyrics["plain"], artwork)
    except Exception as exc:
        warn(f"extras failed: {type(exc).__name__}: {exc}")
    track.pop("coverURL", None)
    return track, lyrics, artwork
