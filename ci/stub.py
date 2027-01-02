"""Answers like the computer's server, with invented pages, for the simulator screenshots.

Usage: python3 ci/stub.py PORT path/to/covers path/to/song.m4a
"""
import base64, json, re, sys, threading, time, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

import fixtures

covers = Path(sys.argv[2])
audio = Path(sys.argv[3]).read_bytes()
SLOW = 1.2
state = {"instance": uuid.uuid4().hex, "down": 0.0}


def song(number, title):
    return {"key": f"yt-stub{number:07d}", "url": f"https://music.youtube.com/watch?v=stub{number:07d}", "title": title,
            "artists": ["Sample Artist"], "duration": 180 + number, "trackNumber": number, "source": "youtube-music",
            "artwork": f"art/{'white' if number % 2 else 'stripes'}", "explicit": number % 3 == 0}


SONGS = [song(n, t) for n, t in enumerate(["Color Field", "White Room", "Night Shift", "Moving Tide", "Paper Boats", "Low Sun",
                                           "Harbor Lights", "Slow Train", "Glass Hour", "Long Way", "Quiet Street", "Last Bus"], 1)]
# The songs of the invented playlists, each with a length and the cover of its album. One can't be found.
LISTED = {}
for artist, title, album in [row for rows in fixtures.PLAYLISTS.values() for row in rows]:
    if title != "Not in the Catalogue":
        at = list(dict.fromkeys(a for rows in fixtures.PLAYLISTS.values() for _, _, a in rows)).index(album)
        number = 101 + list(fixtures.PLAYLISTS["Paper Mornings"]).index((artist, title, album))
        LISTED[artist, title] = {**song(number, title), "artists": [artist], "album": album, "duration": 150 + number % 7 * 23,
                                 "trackNumber": None, "artwork": f"art/p{at}", "cover": f"art/p{at}"}
ALBUMS = [{"id": f"MPREstub{n}", "title": t, "year": y, "kind": "Album", "artwork": f"art/{a}"}
          for n, (t, y, a) in enumerate([("Color Field", "2026", "stripes"), ("White Room", "2025", "white"), ("Night Shift", "2024", "dark")])]


def prepared(key):
    """A song ready to stream, as the server describes it: lossless, from a source, with its cover and lyrics."""
    found = next((s for s in SONGS if s["key"] == key), SONGS[0])
    listed = next((s for s in LISTED.values() if s["key"] == key), None)
    if listed:  # every third song has no lossless copy
        lossless = state.get("lossless") and int(key[-7:]) % 3 != 0
        return {"key": key, "stage": "ready", "filename": f"{listed['artists'][0]} - {listed['title']}.m4a", "contentType": "audio/mp4",
                "size": len(audio), "etag": '"stub"', "sourceURL": listed["url"], "lossless": bool(lossless),
                "track": {**{k: listed[k] for k in ("title", "artists", "album", "duration", "explicit")}, "sourceURL": listed["url"]},
                "lyrics": {"synced": fixtures.lyrics(), "syncedSource": "lrc.red", "wordSync": True},
                "artwork": {"mimeType": "image/jpeg", "base64": base64.b64encode((covers / f"{listed['artwork'][4:]}.jpg").read_bytes()).decode()},
                "audioQuality": {"classification": "lossless", "codec": "alac", "lossless": True, "bitDepth": 16, "sampleRate": 44100,
                                 "badge": "Lossless", "label": "Lossless \u00b7 16-bit/44.1 kHz"} if lossless
                else {"classification": "compressed", "codec": "opus", "label": "Opus"}}
    atmos = {"classification": "compressed", "codec": "eac3", "atmos": True, "badge": "Dolby Atmos", "detail": "E-AC-3 \u00b7 48 kHz",
             "label": "Dolby Atmos \u00b7 E-AC-3 \u00b7 48 kHz", "origin": "Music Folder"}
    opus = {"classification": "compressed", "codec": "opus", "label": "Opus"}
    return {"key": key, "stage": "ready", "filename": f"Sample Artist - {found['title']}.m4a", "contentType": "audio/mp4", "size": len(audio),
            "etag": '"stub"', "sourceURL": found["url"], "lossless": True,
            "track": {"title": found["title"], "artists": ["Sample Artist"], "album": "Screenshot Sessions", "duration": 120, "sourceURL": found["url"]},
            "lyrics": {"synced": fixtures.lyrics(), "syncedSource": "lrc.red", "wordSync": True},
            "artwork": {"mimeType": "image/jpeg", "base64": base64.b64encode((covers / "photo.jpg").read_bytes()).decode()},
            "audioQuality": (atmos if state.get("atmos") else opus) if key[-1] in "45" else {"classification": "lossless", "codec": "alac", "container": "m4a", "sourceCodec": "flac", "lossless": True,
                             "bitDepth": 16, "sampleRate": 44100, "channels": 2, "badge": "Lossless",
                             "label": "Lossless \u00b7 16-bit/44.1 kHz", "origin": "First Source", "originSeconds": 3.4}}


def late(answer, asked):
    """Songs 6 to 8 are sent before their cover and lyrics, as the server does since 1.8. Song 8 turns out to have no lyrics."""
    number = answer["key"][-7:]
    if number not in ("0000006", "0000007", "0000008"):
        return answer
    if asked.get("details") == ["1"]:
        time.sleep(4 if number == "0000007" else 10)
        return {**answer, "lyrics": {}} if number == "0000008" else answer
    return {**answer, "lyrics": {}, "artwork": None, "detailsPending": True}


TOKEN = "00000000-0000-4000-8000-000000000000"


def sources():
    atmos = state.get("atmosSources", {})
    return {"mode": "lossless", "atmosOrder": [name for name, has in atmos.items() if has], "sources": [
        {"id": name, "name": name, "atmos": atmos.get(name), "role": "audio-resolver", "address": address, "enabled": on, "status": state.get("sources", {}).get(name)}
        for name, address, on in (("First Source", "one.example.test", True), ("Second \u00b7 Another", "addon.second.example.test", True),
                                  ("Third Source", "three.example.test", False))]}


class Handler(BaseHTTPRequestHandler):
    server_version = "GlassRip/stub"

    def reply(self, status, kind, data):
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def json(self, status, answer):
        self.reply(status, "application/json", json.dumps(answer).encode())

    def down(self):
        """While "restarting", connections are dropped, as from a stopped server."""
        if time.monotonic() < state["down"]:
            self.close_connection = True
            return True

    def do_GET(self):
        if self.down():
            return
        path = urlsplit(self.path).path
        if path == "/health":
            answer = {"ok": True, "server": "stub", "instance": state["instance"],
                      "features": ["search", "resolve", "stream", "wait", "pages", "restart", "lossless", "audioQuality", "atmos"]}
            if state.get("took"):
                answer["restarted"] = {"seconds": state["took"], "message": f"Your computer finished in {state['took']:.0f} seconds."}
            return self.json(200, answer)
        if path == "/artist":
            return self.json(200, {"id": "UCstub", "name": "Sample Artist", "cover": "art/stripes", "songs": SONGS[:5], "albums": ALBUMS,
                                   "logo": "art/logo",
                                   "bio": "Sample Artist is an invented singer who appears only in these screenshots. " * 4})
        if path == "/album":
            title = {"White": "white", "Night": "dark", "Harbor": "photo"}.get(next((w for w in ("White", "Night", "Harbor") if w in self.path), ""), "stripes")
            state["album"] = title
            return self.json(200, {"id": "MPREstub", "title": "Screenshot Sessions", "kind": "Album", "year": "2026",
                                   "artists": [{"name": "Sample Artist"}], "artwork": f"art/{title}", "tracks": SONGS,
                                   "released": "2026-02-13", "copyright": "\u2117 2026 Invented Records", "digitalMaster": True,
                                   "about": "Screenshot Sessions is an invented album. It has twelve songs that nobody has recorded, and a drawn cover."})
        if path == "/album/motion" and state.get("album") == "photo":  # the one album page with animated artwork
            return self.reply(200, "video/mp4", Path(__file__).with_name("motion.mp4").read_bytes())
        if path == "/search":
            quick = "quick=1" in self.path  # clean songs first; the explicit version of the first one follows
            time.sleep(0.2 if quick else 3)
            first = {**SONGS[0], "explicit": not quick, "key": "yt-stub000000C" if quick else SONGS[0]["key"]}
            return self.json(200, {"source": "youtube-music", "results": [first] + SONGS[1:], **({"more": True} if quick else {})})
        if path == "/radio":
            return self.json(200, {"results": list(LISTED.values())[3:]})
        if path == "/import":
            name = "Paper Mornings"
            return self.json(200, {"id": "0" * 22, "title": name, "owner": "Sample Listener", "artwork": "art/p1", "total": 12,
                                   "share": "https://open.spotify.com/playlist/" + "0" * 22,
                                   "songs": [{"title": t, "artists": [a], "album": b, "duration": 200, "explicit": False} for a, t, b in fixtures.PLAYLISTS[name]]})
        if path == "/1/validate-token":  # ListenBrainz's, with an invented listener
            known = self.headers.get("Authorization") == f"Token {TOKEN}"
            return self.json(200, {"code": 200, "valid": known, "message": "Token valid.", "user_name": "sample_listener"} if known
                             else {"code": 200, "valid": False, "message": "Token invalid."})
        if path == "/sources":
            return self.json(200, sources())
        if path == "/tracks/yt-stub0000005/motion":  # the one song with animated artwork
            return self.reply(200, "video/mp4", Path(__file__).with_name("motion.mp4").read_bytes())
        if path == "/tracks/yt-stub0000006/motion":  # found a while after the song started
            time.sleep(7)
            return self.reply(200, "video/mp4", Path(__file__).with_name("motion.mp4").read_bytes())
        if path.startswith("/tracks/") and path.count("/") == 2:
            return self.json(200, late(prepared(path.rpartition("/")[2]), parse_qs(urlsplit(self.path).query)))
        if path.startswith("/stream/"):
            return self.stream()
        if path == "/art/logo":
            return self.reply(200, "image/png", (covers / "logo.png").read_bytes())
        if path.startswith("/art/"):
            picture = covers / f"{path.rpartition('/')[2]}.jpg"
            if picture.exists():
                return self.reply(200, "image/jpeg", picture.read_bytes())
        self.json(404, {"error": "Not in this stub.", "code": "none"})

    def stream(self):
        asked = re.match(r"bytes=(\d+)-(\d*)", self.headers.get("Range") or "")
        first = int(asked[1]) if asked else 0
        last = min(int(asked[2]) if asked and asked[2] else len(audio) - 1, len(audio) - 1)
        self.send_response(206 if asked else 200)
        self.send_header("Content-Type", "audio/mp4")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("ETag", '"stub"')
        if asked:
            self.send_header("Content-Range", f"bytes {first}-{last}/{len(audio)}")
        self.send_header("Content-Length", str(last - first + 1))
        self.end_headers()
        self.wfile.write(audio[first:last + 1])

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if self.down():
            return
        if urlsplit(self.path).path == "/restart":
            self.json(200, {"restarting": True, "instance": state["instance"], "usualSeconds": 4})
            state.update(instance=uuid.uuid4().hex, down=time.monotonic() + 4, took=4.0)
            return
        if urlsplit(self.path).path == "/1/submit-listens":
            if self.headers.get("Authorization") != f"Token {TOKEN}":
                return self.json(401, {"code": 401, "error": "Invalid authorization token."})
            print("listenbrainz:", self.headers.get("User-Agent"), body.decode(), flush=True)
            return self.json(200, {"status": "ok"})
        if urlsplit(self.path).path == "/sources/atmos":
            time.sleep(3)
            name = json.loads(body)["id"]
            state.setdefault("atmosSources", {})[name] = not name.startswith("Third")
            return self.json(200, sources())
        if urlsplit(self.path).path == "/sources/test":
            time.sleep(1)
            name = json.loads(body)["id"]
            works = name == "First Source"
            state.setdefault("sources", {})[name] = {"state": "ok", "message": "Connected"} if works else {"state": "error", "message": "Didn't answer within 10 seconds"}
            return self.json(200, sources()) if works or name.startswith("Second") else self.json(502, {"error": f"{name} didn't answer within 10 seconds.", "code": "source_timeout"})
        if urlsplit(self.path).path == "/match":
            time.sleep(.5)
            return self.json(200, {"results": [{"song": LISTED.get((s["artists"][0], s["title"]))} for s in json.loads(body)["songs"]]})
        if urlsplit(self.path).path == "/resolve":
            asked = json.loads(body or b"{}")
            video = re.search(r"v=([\w-]{11})", asked.get("url") or "")
            if video:
                state["atmos"] = asked.get("atmos") is True
                state["lossless"] = bool(asked.get("lossless"))
                if int(video[1][-7:]) > 100:
                    time.sleep(SLOW)  # long enough to see the downloads run
                return self.json(200, late(prepared("yt-" + video[1]), {}) if asked.get("late") else prepared("yt-" + video[1]))
        self.json(404, {"error": "Not in this stub.", "code": "none"})

    def log_message(self, *args):
        pass


ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
