"""Prints Spotify results as JSON. server.py runs this in its own process (see spares.py).

Usage: python spotify_search.py "title artist" ["another query" ...]   -> a list of track items
       python spotify_search.py --track <Spotify track ID>             -> {"item": {...}, "genres": [...]}
       python spotify_search.py --artist <name>                        -> {"name", "id", "image"} or null
Uses SpotDL's own Spotify client, so no account or API key is needed.
"""
import contextlib
import json
import os
import re
import sys
import time
import unicodedata
from pathlib import Path

MAX_AGE = 3 * 3600  # seconds a waiting process trusts its sign-in before it signs in again
_client = None
_signed_in = 0


def init():
    """Signs in to Spotify's API. worker.py calls this while waiting, so a job doesn't wait for it."""
    global _client, _signed_in
    if _client is not None and time.time() - _signed_in < MAX_AGE:
        return _client
    with contextlib.redirect_stdout(sys.stderr):  # keep library chatter out of the JSON
        from spotdl.utils.config import DEFAULT_CONFIG
        from spotdl.utils.spotify import SpotifyClient
        SpotifyClient.init(client_id=DEFAULT_CONFIG["client_id"], client_secret=DEFAULT_CONFIG["client_secret"],
                           user_auth=False, no_cache=True)
        _client = SpotifyClient()
        try:
            share_sign_in()
        except Exception as exc:  # each request signs in by itself instead, which takes seconds
            print(f"early Spotify sign-in failed: {type(exc).__name__}: {exc}", file=sys.stderr)
        _signed_in = time.time()
    return _client


def share_sign_in():
    """Signs in once for every request of this process.

    SpotDL's client (spotapi) signs in and downloads about 80 web player scripts for each search, only
    to read the names of Spotify's queries from them. Here that happens once, and the result becomes the
    starting value of every new client. The tokens still renew themselves when they expire.
    """
    import spotapi
    from spotapi.client import BaseClient
    for name in SHARED:  # start clean when an old sign-in is replaced
        setattr(BaseClient, name, _EMPTY.setdefault(name, getattr(BaseClient, name)))
    base = spotapi.Song().base
    base.get_session()
    base.get_client_token()
    base.raw_hashes = query_names(base)
    for name in SHARED:
        setattr(BaseClient, name, getattr(base, name))


SHARED = ("js_pack", "client_version", "access_token", "access_token_expires_at_ms", "client_token", "client_id",
          "device_id", "raw_hashes")
_EMPTY = {}


def query_names(base):
    """The query names and hashes from the web player's scripts, remembered on disk for each version of
    the player (RIP_SPOTIFY_QUERIES). Holds no tokens."""
    path = os.environ.get("RIP_SPOTIFY_QUERIES")
    try:
        kept = json.loads(Path(path).read_text(encoding="utf-8"))
        if kept["player"] == str(base.js_pack) and '"searchDesktop","query","' in kept["queries"]:
            return kept["queries"]
    except (OSError, ValueError, KeyError, TypeError):
        pass
    base.get_sha256_hash()
    queries = " ".join(dict.fromkeys(m[0] for m in re.finditer(
        r'"\w+","(?:query|mutation)","[0-9a-f]{64}"', str(base.raw_hashes))))
    if '"searchDesktop","query","' not in queries or '"getTrack","query","' not in queries:
        return base.raw_hashes  # the scripts look different now: keep everything, as spotapi does
    if path and base.js_pack:
        try:
            temp = Path(f"{path}.{os.getpid()}.tmp")
            temp.parent.mkdir(parents=True, exist_ok=True)
            temp.write_text(json.dumps({"player": str(base.js_pack), "queries": queries}), encoding="utf-8")
            os.replace(temp, path)
        except OSError:
            pass
    return queries


def plain(name):
    text = unicodedata.normalize("NFKD", str(name or "")).casefold()
    return re.sub(r"[\W_]+", " ", "".join(c for c in text if not unicodedata.combining(c))).strip()


def artist_picture(client, name):
    """The Spotify artist called exactly `name`, found through their songs (this client can't search for
    artists), with their largest picture."""
    found = client.search(name, type="track", limit=10) or {}
    for item in (found.get("tracks") or {}).get("items") or []:
        for artist in item.get("artists") or []:
            if artist.get("id") and plain(artist.get("name")) == plain(name):
                full = client.artist(artist["id"]) or {}
                images = sorted((i for i in full.get("images") or [] if i.get("url")), key=lambda i: -(i.get("width") or 0))
                return {"name": full.get("name") or artist.get("name"), "id": artist["id"],
                        "image": images[0]["url"] if images else None}
    return None


def main(args):
    client = init()
    with contextlib.redirect_stdout(sys.stderr):
        if args[:1] == ["--artist"]:
            result = artist_picture(client, args[1])
        elif args[:1] == ["--track"]:
            item = client.track(args[1])
            genres = []
            artists = (item or {}).get("artists") or []
            if artists and artists[0].get("id"):
                try:
                    genres = [g for g in client.artist(artists[0]["id"]).get("genres") or [] if g]
                except Exception:
                    pass
            result = {"item": item, "genres": genres}
        else:
            result = []
            for query in args:
                found = client.search(query, type="track", limit=10) or {}
                result += (found.get("tracks") or {}).get("items") or []
    print(json.dumps(result))


if __name__ == "__main__":
    import spotify_search  # the module worker.py already signed in, not a second copy of it
    spotify_search.main(sys.argv[1:])
