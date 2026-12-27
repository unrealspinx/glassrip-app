"""Artist and album pages for the app: YouTube Music (ytmusicapi), Wikipedia and an artist-signature service.

GET /artist?id=<channel ID>, or ?name=<artist>[&song=<one of their songs>]
GET /album?id=<browse ID>, or ?title=<album>&artist=<artist>[&song=<a song on it>&duration=<seconds>]

The page and its tracks come from YouTube Music, and tracks are the same results as GET /search, so the
app plays and saves them the usual way. The extras (the bio from Wikipedia when YouTube Music's description
isn't Wikipedia's, the signature, the album's audio-only versions) are fetched side by side within a few
seconds; any of them failing only leaves it out. server.py calls setup() with its YouTube Music client and
its search-result builder.
"""
import hashlib
import html
import re
import threading
import time
import unicodedata
import urllib.parse
from collections import OrderedDict
from concurrent.futures import ThreadPoolExecutor

import media

SIGNATURE_API = "https://artistsignature.velixir.run/v1/signatures"
WIKIPEDIA_API = "https://en.wikipedia.org/w/api.php"
CHANNEL_ID = re.compile(r"^UC[A-Za-z0-9_-]{22}$")
ALBUM_ID = re.compile(r"^MPRE[A-Za-z0-9_-]{8,40}$")
VIDEO_ID = re.compile(r"^[A-Za-z0-9_-]{11}$")
PAGE_ART = re.compile(r"^pg-[0-9a-f]{24}$")
CACHE_SECONDS = 6 * 3600
EXTRAS_SECONDS = 8  # the extras run side by side within this
WIKIMEDIA_FILE = re.compile(r"^https://upload\.wikimedia\.org/wikipedia/commons/([0-9a-f])/([0-9a-f]{2})/([^/?#]+)$")
CITATION = re.compile(r"\s*From Wikipedia \((https?://[^\s)]+)\)[^\n]*\s*$")
MUSIC_WORDS = re.compile(r"\b(singer|rapper|musician|songwriter|band|group|duo|trio|producer|dj|composer|vocalist|"
                         r"music|hip hop|rock|pop|record)\b", re.I)
ALBUM_WORDS = re.compile(r"\b(album|EP|extended play|mixtape|soundtrack|single|record)\b", re.I)
SENTENCE_END = re.compile(r"(?<=[.!?])\s+(?=[A-Z0-9\"“(])")
SIGNATURE_WORDS = {"signature", "signatures", "sig", "sign", "signed", "autograph", "of", "by", "s", "the"}

_hooks = {"client": None, "result": None, "remember_art": None}
_cache = OrderedDict()
_cache_lock = threading.Lock()
_extras = ThreadPoolExecutor(max_workers=4, thread_name_prefix="page-extras")


class NotFound(Exception):
    """No artist or album matches what was asked."""


class BadRequest(Exception):
    """An ID in the wrong form, or nothing to look for."""


def setup(client, result, remember_art):
    """`client()` returns a ytmusicapi.YTMusic; `result(...)` is server.result; `remember_art(key, url)` lets
    GET /art/<key> serve an image."""
    _hooks.update(client=client, result=result, remember_art=remember_art)


# ---------------------------------------------------------------- names

def normalize(text):
    """Lower case, without accents or punctuation, for comparing names. A name made only of symbols ("¥$")
    stays as it is, in lower case."""
    text = text or ""
    plain = unicodedata.normalize("NFKD", text).casefold()
    plain = "".join(c for c in plain if not unicodedata.combining(c))
    return " ".join(re.findall(r"[^\W_]+", plain)) or text.strip().casefold()


def base_title(title):
    """A title without its bracketed parts and featured artists: "luther (with SZA)" -> "luther"."""
    text = re.sub(r"\s*[\(\[][^\)\]]*[\)\]]", "", title or "")
    text = re.sub(r"\s+(?:feat\.?|ft\.?|featuring)\s.*$", "", text, flags=re.I)
    return normalize(text) or normalize(title)


def same_title(a, b):
    return bool(a and b) and base_title(a) == base_title(b)


def has_artist(names, wanted):
    """Whether `wanted` (one name, or "A, B") shares a name with `names`."""
    have = {normalize(n) for n in names if n}
    asked = {normalize(n) for n in re.split(r",\s*|\s+&\s+", wanted or "") if n.strip()}
    return bool(have & asked) or normalize(wanted) in have


def close_duration(a, b, slack=5):
    return not a or not b or abs(float(a) - float(b)) <= slack


# ---------------------------------------------------------------- images

def resized(url, size):
    """A YouTube Music image at `size` by `size` pixels, cropped to a square from its middle."""
    if not url:
        return None
    head, _, tail = url.rpartition("/")
    if "=" in tail and ("googleusercontent.com" in url or "ggpht.com" in url):
        url = f"{head}/{tail.split('=')[0]}=w{size}-h{size}-p-l90-rj"
    return url


def page_art(url, size):
    """An art/ path the app loads through the computer (GET /art/pg-...)."""
    url = resized(url, size)
    if not url or not url.startswith("https://"):
        return None
    key = "pg-" + hashlib.sha1(url.encode()).hexdigest()[:24]
    _hooks["remember_art"](key, url)
    return f"art/{key}"


def largest(thumbnails):
    urls = [t.get("url") for t in thumbnails or [] if t.get("url")]
    return urls[-1] if urls else None


# ---------------------------------------------------------------- cache

def _cached(key):
    with _cache_lock:
        hit = _cache.get(key)
        if hit and time.time() - hit[0] < CACHE_SECONDS:
            _cache.move_to_end(key)
            return hit[1]
    return None


def _store(key, page):
    with _cache_lock:
        _cache[key] = (time.time(), page)
        _cache.move_to_end(key)
        while len(_cache) > 60:
            _cache.popitem(last=False)


def _gather(jobs):
    """Runs `jobs` ({name: callable}) side by side; a job that fails or runs past the time limit gives None."""
    futures = {name: _extras.submit(job) for name, job in jobs.items()}
    deadline = time.monotonic() + EXTRAS_SECONDS
    done = {}
    for name, future in futures.items():
        try:
            done[name] = future.result(timeout=max(0.1, deadline - time.monotonic()))
        except Exception as exc:  # a timeout, the network or a changed answer: the page goes on without it
            media.warn(f"page extra {name}: {type(exc).__name__}: {exc}")
            done[name] = None
    return done


# ---------------------------------------------------------------- results

def song(item, thumbnail=None, album=None, album_id=None):
    """A YouTube Music song as a search result, or None when it can't be played."""
    video = item.get("videoId")
    if not video or not VIDEO_ID.match(video) or item.get("isAvailable") is False:
        return None
    artists = [a for a in item.get("artists") or [] if a.get("name")]
    album_info = item.get("album") if isinstance(item.get("album"), dict) else {}
    thumb = thumbnail or resized(largest(item.get("thumbnails")), 400)
    found = _hooks["result"](video, item.get("title"), [a["name"] for a in artists], item.get("duration_seconds"),
                             "youtube-music", f"https://music.youtube.com/watch?v={video}", thumb,
                             album or album_info.get("name"), item.get("isExplicit"))
    found["albumId"] = album_id or album_info.get("id")
    found["artistRefs"] = [media.compact({"name": a["name"], "id": a.get("id")}) for a in artists]
    return media.compact(found)


def summary(item, kind):
    """An album, EP or single in an artist's lists."""
    browse = item.get("browseId")
    if not browse or not ALBUM_ID.match(browse):
        return None
    return media.compact({"id": browse, "title": item.get("title"), "year": item.get("year"),
                          "kind": item.get("type") or kind, "explicit": item.get("isExplicit"),
                          "artwork": page_art(largest(item.get("thumbnails")), 600)})


# ---------------------------------------------------------------- bio

def strip_citation(description):
    """(text, Wikipedia URL or None): YouTube Music's description without its "From Wikipedia (...)" line."""
    text = (description or "").strip()
    match = CITATION.search(text)
    if not match:
        return text or None, None
    return text[:match.start()].strip() or None, match.group(1)


def wikipedia_bio(name):
    """The introduction of the artist's English Wikipedia article, or None. Only a page described as a
    musician's counts, never a disambiguation page."""
    candidates = [name, f"{name} (musician)", f"{name} (rapper)", f"{name} (singer)", f"{name} (band)"]
    query = urllib.parse.urlencode({
        "action": "query", "prop": "extracts|description|pageprops", "ppprop": "disambiguation",
        "exintro": 1, "exlimit": "max", "explaintext": 1, "redirects": 1, "format": "json", "formatversion": 2,
        "titles": "|".join(candidates)})
    data = media.http_json(f"{WIKIPEDIA_API}?{query}", time.monotonic() + EXTRAS_SECONDS)
    found = (data or {}).get("query") or {}
    renamed = {n["from"]: n["to"] for n in found.get("normalized") or []}
    redirected = {r["from"]: r["to"] for r in found.get("redirects") or []}
    pages = {p.get("title"): p for p in found.get("pages") or []}
    for title in candidates:
        title = renamed.get(title, title)
        page = pages.get(redirected.get(title, title))
        if not page or page.get("missing") or "disambiguation" in (page.get("pageprops") or {}):
            continue
        extract = (page.get("extract") or "").strip()
        if extract and MUSIC_WORDS.search(page.get("description") or ""):
            return extract
    return None


def shortened(text, sentences=3, limit=420):
    """The first few sentences of `text`, for an album's short description. Wikipedia's notes in brackets go."""
    text = re.sub(r"\s*\[(?:\d+|[a-z]|citation needed)\]", "", (text or "").strip()).split("\n")[0].strip()
    kept = []
    for sentence in SENTENCE_END.split(text):
        if kept and (len(kept) >= sentences or len(" ".join(kept)) + len(sentence) > limit):
            break
        kept.append(sentence)
    return " ".join(kept) or None


def wikipedia_album(title, artist):
    """The start of the album's English Wikipedia article, or None. Only an article described as a record
    and naming the artist counts."""
    title = re.sub(r"\s*[(\[](?:deluxe|expanded|remaster|anniversary)[^)\]]*[)\]]\s*$", "", title or "", flags=re.I).strip()
    if not title or not artist:
        return None
    candidates = [f"{title} ({artist} album)", f"{title} (album)", f"{title} (EP)", f"{title} (mixtape)", title]
    query = urllib.parse.urlencode({
        "action": "query", "prop": "extracts|description|pageprops", "ppprop": "disambiguation",
        "exintro": 1, "exlimit": "max", "explaintext": 1, "redirects": 1, "format": "json", "formatversion": 2,
        "titles": "|".join(candidates)})
    data = media.http_json(f"{WIKIPEDIA_API}?{query}", time.monotonic() + EXTRAS_SECONDS)
    found = (data or {}).get("query") or {}
    renamed = {n["from"]: n["to"] for n in found.get("normalized") or []}
    redirected = {r["from"]: r["to"] for r in found.get("redirects") or []}
    pages = {p.get("title"): p for p in found.get("pages") or []}
    for name in candidates:
        name = renamed.get(name, name)
        page = pages.get(redirected.get(name, name))
        if not page or page.get("missing") or "disambiguation" in (page.get("pageprops") or {}):
            continue
        extract = (page.get("extract") or "").strip()
        about = f"{page.get('description') or ''} {extract[:300]}"
        if extract and ALBUM_WORDS.search(page.get("description") or extract[:200]) and normalize(artist) in normalize(about):
            return shortened(extract)
    return None


def album_about(data, artist):
    """A short description of the album: YouTube Music's own text (often Wikipedia's), else Wikipedia's."""
    text, _ = strip_citation(data.get("description"))
    return shortened(text) if text else wikipedia_album(data.get("title"), artist)


# ---------------------------------------------------------------- signature

def file_words(url):
    """The words of a Wikimedia file's name, without its extension or words like "signature"."""
    name = urllib.parse.unquote(url.split("?")[0].rsplit("/", 1)[-1]).rsplit(".", 1)[0]
    return [w for w in normalize(name.replace("_", " ")).split() if w not in SIGNATURE_WORDS]


def named_for(url, artist):
    """Whether a file is named for exactly this artist: "SZA_sig.svg" for SZA, "Kanyewestsignature.svg" for
    Kanye West, but not "Francis_Drake_Signature.svg" or "Drake_Bell_signature.png" for Drake."""
    wanted = [w for w in normalize(artist).split() if w != "the"]
    words = file_words(url)
    if not wanted or not words:
        return False
    joined, name = "".join(words), "".join(wanted)
    return words == wanted or joined == name or any(joined == name + s for s in ("signature", "autograph", "sig"))


def signature_for(artist):
    """{"url", "aspect"}: the artist's handwritten signature as an image with transparency, or None. The
    service matches names loosely, so only a file named for this artist is taken. An SVG is given as the
    PNG Wikimedia renders of it; the iPhone loads it from Wikimedia itself, which refuses scripts."""
    data = media.http_json(f"{SIGNATURE_API}?artist={urllib.parse.quote(artist)}", time.monotonic() + EXTRAS_SECONDS)
    best, best_score = None, -1
    for sig in (data or {}).get("signatures") or []:
        asset = sig.get("asset") or {}
        source = (asset.get("url") or "").split("?")[0]
        match = WIKIMEDIA_FILE.match(source)
        if not match or not named_for(source, artist):
            continue
        kind = (asset.get("format") or source.rsplit(".", 1)[-1]).lower()
        if kind == "svg":
            a, ab, file = match.groups()
            image, rank = f"https://upload.wikimedia.org/wikipedia/commons/thumb/{a}/{ab}/{file}/960px-{file}.png", 2
        elif kind == "png":
            image, rank = source, 1
        else:
            continue  # a photo or scan keeps its paper, so it can't be drawn as ink
        license_ = sig.get("license") or {}
        known = 2 if str(license_.get("name", "")).lower() == "pd-signature" else 1 if license_.get("status") == "known" else 0
        score = known * 10 + rank
        if score > best_score:
            width, height = asset.get("width") or 0, asset.get("height") or 0
            aspect = round(width / height, 3) if width > 0 and height > 0 else None
            best, best_score = media.compact({"url": image, "aspect": aspect}), score
    return best


# ---------------------------------------------------------------- finding by name

def find_artist(name, song_title=None):
    """The YouTube Music channel ID for an artist's name: from one of their songs when given, otherwise an
    artist search, taking only an exact name."""
    client = _hooks["client"]()
    wanted = normalize(name)
    if song_title:
        for item in client.search(f"{song_title} {name}", filter="songs", limit=5):
            if not same_title(item.get("title"), song_title):
                continue
            for artist in item.get("artists") or []:
                if normalize(artist.get("name")) == wanted and CHANNEL_ID.match(artist.get("id") or ""):
                    return artist["id"]
    for item in client.search(name, filter="artists", limit=5):
        if normalize(item.get("artist")) == wanted and CHANNEL_ID.match(item.get("browseId") or ""):
            return item["browseId"]
    return None


def find_album(title, artist, song_title=None, duration=None):
    """The browse ID of an album: from a song on it when given (title, artist and length must agree), otherwise
    an album search with the same title and artist."""
    client = _hooks["client"]()
    if song_title:
        for item in client.search(f"{song_title} {artist or ''}".strip(), filter="songs", limit=5):
            album = item.get("album") or {}
            names = [a.get("name") for a in item.get("artists") or []]
            if (same_title(item.get("title"), song_title) and (not artist or has_artist(names, artist))
                    and close_duration(item.get("duration_seconds"), duration)
                    and (not title or same_title(album.get("name"), title)) and ALBUM_ID.match(album.get("id") or "")):
                return album["id"]
    if title:
        for item in client.search(f"{title} {artist or ''}".strip(), filter="albums", limit=5):
            names = [a.get("name") for a in item.get("artists") or []]
            if same_title(item.get("title"), title) and (not artist or has_artist(names, artist)) \
                    and ALBUM_ID.match(item.get("browseId") or ""):
                return item["browseId"]
    return None


# ---------------------------------------------------------------- the artist at the top of a search

SPOTIFY_IMAGE = re.compile(r"^https://i\.scdn\.co/image/[0-9a-f]{20,64}$")
APPLE_IMAGE = re.compile(r"^https://is\d-ssl\.mzstatic\.com/image/thumb/\S+$")


def spotify_picture(spotify, name):
    """(name as Spotify writes it, picture) from `spotify(name)`, the warm Spotify helper, or None."""
    found = spotify(name) if spotify else None
    if isinstance(found, dict) and normalize(found.get("name")) == normalize(name) and SPOTIFY_IMAGE.match(found.get("image") or ""):
        return found["name"], found["image"]
    return None


def apple_picture(name):
    """(name, picture) for the Apple Music artist called exactly `name`, or None: the artist page's own
    image, as a 600-pixel square."""
    deadline = time.monotonic() + EXTRAS_SECONDS
    found = media.http_json("https://itunes.apple.com/search?" + urllib.parse.urlencode(
        {"term": name, "entity": "musicArtist", "limit": 5}), deadline)
    for item in (found.get("results") if isinstance(found, dict) else None) or []:
        link = item.get("artistLinkUrl") or ""
        if normalize(item.get("artistName")) != normalize(name) or not link.startswith("https://music.apple.com/"):
            continue
        image = re.search(r'<meta property="og:image" content="([^"]+)"', media.web_page(link, deadline))
        url = html.unescape(image[1]) if image else ""
        if not APPLE_IMAGE.match(url):
            return None  # no picture of their own: Apple shows a stand-in
        return item["artistName"], re.sub(r"/\d+x\d+\w*\.(?:jpg|jpeg|png|webp)$", "/600x600cc.jpg", url)
    return None


def artist_hit(query, spotify=None):
    """The artist whose name is exactly what was searched, for the top of the search results: their YouTube
    Music ID for the page, and a picture from Spotify, else Apple Music, else YouTube Music. None when no
    artist has that name."""
    wanted = normalize(query)
    if not wanted:
        return None
    cached = _cached(("hit", wanted))
    if cached is not None:
        return cached or None
    match = None
    for item in _hooks["client"]().search(query, filter="artists", limit=5):
        if normalize(item.get("artist")) == wanted and CHANNEL_ID.match(item.get("browseId") or ""):
            match = item
            break
    if not match:
        _store(("hit", wanted), {})
        return None
    name, picture, source = match["artist"], None, None
    for where, find in (("spotify", lambda: spotify_picture(spotify, name)), ("apple-music", lambda: apple_picture(name))):
        try:
            found = find()
        except Exception as exc:  # a missing sign-in, the network or a changed page: try the next one
            media.warn(f"{where} artist picture: {type(exc).__name__}: {exc}")
            found = None
        if found:
            (name, picture), source = found, where
            break
    if not picture and largest(match.get("thumbnails")):
        picture, source = largest(match["thumbnails"]), "youtube-music"
    hit = media.compact({"name": name, "id": match["browseId"], "image": page_art(picture, 600), "imageSource": source})
    _store(("hit", wanted), hit)
    return hit


# ---------------------------------------------------------------- pages

def artist_page(channel=None, name=None, song_title=None):
    if channel and not CHANNEL_ID.match(channel):
        raise BadRequest("That isn't a YouTube Music artist ID.")
    if not channel and not name:
        raise BadRequest("Give an artist's ID or name.")
    channel = channel or find_artist(name, song_title)
    if not channel:
        raise NotFound(f"YouTube Music has no artist called {name}.")
    cached = _cached(("artist", channel))
    if cached:
        return cached
    try:
        data = _hooks["client"]().get_artist(channel)
    except KeyError as missing:  # ytmusicapi finds nothing at the ID
        raise NotFound("YouTube Music has no such artist.") from missing
    name = data.get("name") or name
    bio, wikipedia = strip_citation(data.get("description"))
    jobs = {"signature": lambda: signature_for(name)}
    if not wikipedia:  # YouTube Music's text is the artist's own, or missing: Wikipedia's comes first
        jobs["wikipedia"] = lambda: wikipedia_bio(name)
    extras = _gather(jobs)
    lists = {k: (data.get(k) or {}).get("results") or [] for k in ("songs", "albums", "singles")}
    page = media.compact({
        "id": channel, "name": name,
        "cover": page_art(largest(data.get("thumbnails")), 1200),
        "bio": extras.get("wikipedia") or bio,
        "signature": extras.get("signature"),
        "songs": [s for s in (song(i) for i in lists["songs"]) if s],
        "albums": [a for a in (summary(i, "Album") for i in lists["albums"]) if a],
        "singles": [a for a in (summary(i, "Single") for i in lists["singles"]) if a],
        "share": f"https://music.youtube.com/channel/{channel}"})
    for key in ("songs", "albums", "singles"):
        page.setdefault(key, [])
    _store(("artist", channel), page)
    return page


def audio_versions(playlist_id, tracks):
    """The album's audio-only video IDs in album order. YouTube Music lists an album's music videos, whose
    sound and length can differ from the album cut; the album's audio playlist has the album cut. A track
    whose title doesn't line up keeps its own ID."""
    if not playlist_id:
        return None
    listed = _hooks["client"]().get_playlist(playlist_id, limit=None).get("tracks") or []
    ids = []
    for index, track in enumerate(tracks):
        other = listed[index] if index < len(listed) else {}
        same = same_title(other.get("title"), track.get("title")) and VIDEO_ID.match(other.get("videoId") or "")
        ids.append(other["videoId"] if same else track.get("videoId"))
    return ids


def album_page(browse=None, title=None, artist=None, song_title=None, duration=None):
    if browse and not ALBUM_ID.match(browse):
        raise BadRequest("That isn't a YouTube Music album ID.")
    if not browse and not (title or song_title):
        raise BadRequest("Give an album's ID, or its title and artist.")
    browse = browse or find_album(title, artist, song_title, duration)
    if not browse:
        raise NotFound(f"YouTube Music has no album called {title or song_title}.")
    cached = _cached(("album", browse))
    if cached:
        return cached
    try:
        data = _hooks["client"]().get_album(browse)
    except KeyError as missing:  # ytmusicapi finds nothing at the ID
        raise NotFound("YouTube Music has no such album.") from missing
    tracks = data.get("tracks") or []
    first_artist = next((a["name"] for a in data.get("artists") or [] if a.get("name")), artist)
    extras = _gather({"audio": lambda: audio_versions(data.get("audioPlaylistId"), tracks),
                      "about": lambda: album_about(data, first_artist)})
    ids = extras.get("audio") or []
    art = largest(data.get("thumbnails"))
    thumb = resized(art, 400)
    results = []
    for index, item in enumerate(tracks):
        if index < len(ids) and ids[index]:
            item = dict(item, videoId=ids[index])
        found = song(item, thumbnail=thumb, album=data.get("title"), album_id=browse)
        if found:
            found["trackNumber"] = item.get("trackNumber") or index + 1
            results.append(found)
    page = media.compact({
        "id": browse, "title": data.get("title"), "kind": data.get("type") or "Album", "year": data.get("year"),
        "artists": [media.compact({"name": a["name"], "id": a.get("id")}) for a in data.get("artists") or [] if a.get("name")],
        "artwork": page_art(art, 1200), "duration": data.get("duration_seconds"), "explicit": data.get("isExplicit"),
        "about": extras.get("about"), "tracks": results, "share": f"https://music.youtube.com/browse/{browse}"})
    page.setdefault("tracks", [])
    page.setdefault("artists", [])
    _store(("album", browse), page)
    return page


def describe(page):
    """A short line for the log."""
    if "tracks" in page:
        return f"{page.get('title')}: {len(page['tracks'])} tracks, description {'yes' if page.get('about') else 'no'}"
    return (f"{page.get('name')}: {len(page.get('songs', []))} songs, {len(page.get('albums', []))} albums, "
            f"{len(page.get('singles', []))} singles, bio {'yes' if page.get('bio') else 'no'}, "
            f"signature {'yes' if page.get('signature') else 'no'}")

