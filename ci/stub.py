"""Answers like the computer's server, with invented pages, for the simulator screenshots.

Usage: python3 ci/stub.py PORT path/to/covers path/to/song.m4a
"""
import base64, json, re, sys, threading, time, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

import fixtures

covers = Path(sys.argv[2])
audio = Path(sys.argv[3]).read_bytes()
state = {"instance": uuid.uuid4().hex, "down": 0.0}


def song(number, title):
    return {"key": f"yt:stub{number:07d}", "url": f"https://music.youtube.com/watch?v=stub{number:07d}", "title": title,
            "artists": ["Sample Artist"], "duration": 180 + number, "trackNumber": number, "source": "youtube-music",
            "artwork": f"art/{'white' if number % 2 else 'stripes'}", "explicit": number % 3 == 0}


SONGS = [song(n, t) for n, t in enumerate(["Color Field", "White Room", "Night Shift", "Moving Tide", "Paper Boats", "Low Sun",
                                           "Harbor Lights", "Slow Train", "Glass Hour", "Long Way", "Quiet Street", "Last Bus"], 1)]
ALBUMS = [{"id": f"MPREstub{n}", "title": t, "year": y, "kind": "Album", "artwork": f"art/{a}"}
          for n, (t, y, a) in enumerate([("Color Field", "2026", "stripes"), ("White Room", "2025", "white"), ("Night Shift", "2024", "dark")])]


def prepared(key):
    """A song ready to stream, as the server describes it: lossless, from a source, with its cover and lyrics."""
    found = next((s for s in SONGS if s["key"].replace(":", "-") == key), SONGS[0])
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
            return self.json(200, {"id": "MPREstub", "title": "Screenshot Sessions", "kind": "Album", "year": "2026",
                                   "artists": [{"name": "Sample Artist"}], "artwork": f"art/{title}", "tracks": SONGS,
                                   "released": "2026-02-13", "copyright": "\u2117 2026 Invented Records", "digitalMaster": True,
                                   "about": "Screenshot Sessions is an invented album. It has twelve songs that nobody has recorded, and a drawn cover."})
        if path == "/sources":
            return self.json(200, {"mode": "lossless", "sources": [
                {"id": name, "name": name, "role": "audio-resolver", "address": "sources.example.test", "enabled": on}
                for name, on in (("First Source", True), ("Second Source", True), ("Third Source", False))]})
        if path == "/tracks/yt-stub0000005/motion":  # the one song with animated artwork
            return self.reply(200, "video/mp4", Path(__file__).with_name("motion.mp4").read_bytes())
        if path.startswith("/tracks/") and path.count("/") == 2:
            return self.json(200, prepared(path.rpartition("/")[2]))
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
        if urlsplit(self.path).path == "/resolve":
            asked = json.loads(body or b"{}")
            video = re.search(r"v=([\w-]{11})", asked.get("url") or "")
            if video:
                state["atmos"] = asked.get("atmos") is True
                return self.json(200, prepared("yt-" + video[1]))
        self.json(404, {"error": "Not in this stub.", "code": "none"})

    def log_message(self, *args):
        pass


ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
