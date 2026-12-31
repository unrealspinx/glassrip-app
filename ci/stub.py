"""Answers like the computer's server, with invented pages, for the simulator screenshots.

Usage: python3 ci/stub.py PORT path/to/covers
"""
import json, sys, threading, time, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

covers = Path(sys.argv[2])
state = {"instance": uuid.uuid4().hex, "down": 0.0}


def song(number, title):
    return {"key": f"yt:stub{number:07d}", "url": f"https://music.youtube.com/watch?v=stub{number:07d}", "title": title,
            "artists": ["Sample Artist"], "duration": 180 + number, "trackNumber": number, "source": "youtube-music",
            "artwork": f"art/{'white' if number % 2 else 'stripes'}", "explicit": number % 3 == 0}


SONGS = [song(n, t) for n, t in enumerate(["Color Field", "White Room", "Night Shift", "Moving Tide", "Paper Boats", "Low Sun",
                                           "Harbor Lights", "Slow Train", "Glass Hour", "Long Way", "Quiet Street", "Last Bus"], 1)]
ALBUMS = [{"id": f"MPREstub{n}", "title": t, "year": y, "kind": "Album", "artwork": f"art/{a}"}
          for n, (t, y, a) in enumerate([("Color Field", "2026", "stripes"), ("White Room", "2025", "white"), ("Night Shift", "2024", "dark")])]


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
                      "features": ["search", "resolve", "stream", "pages", "restart"]}
            if state.get("took"):
                answer["restarted"] = {"seconds": state["took"], "message": f"Your computer finished in {state['took']:.0f} seconds."}
            return self.json(200, answer)
        if path == "/artist":
            return self.json(200, {"id": "UCstub", "name": "Sample Artist", "cover": "art/stripes", "songs": SONGS[:5], "albums": ALBUMS,
                                   "logo": "art/logo",
                                   "bio": "Sample Artist is an invented singer who appears only in these screenshots. " * 4})
        if path == "/album":
            title = {"White": "white", "Night": "dark"}.get(next((w for w in ("White", "Night") if w in self.path), ""), "stripes")
            return self.json(200, {"id": "MPREstub", "title": "Screenshot Sessions", "kind": "Album", "year": "2026",
                                   "artists": [{"name": "Sample Artist"}], "artwork": f"art/{title}", "tracks": SONGS,
                                   "released": "2026-02-13", "copyright": "\u2117 2026 Invented Records", "digitalMaster": True,
                                   "about": "Screenshot Sessions is an invented album. It has twelve songs that nobody has recorded, and a drawn cover."})
        if path == "/sources":
            return self.json(200, {"mode": "fast", "sources": [
                {"id": name, "name": name, "role": "audio-resolver", "address": "example.test", "enabled": on}
                for name, on in (("First Source", True), ("Second Source", True), ("Third Source", False))]})
        if path == "/art/logo":
            return self.reply(200, "image/png", (covers / "logo.png").read_bytes())
        if path.startswith("/art/"):
            picture = covers / f"{path.rpartition('/')[2]}.jpg"
            if picture.exists():
                return self.reply(200, "image/jpeg", picture.read_bytes())
        self.json(404, {"error": "Not in this stub.", "code": "none"})

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if self.down():
            return
        if urlsplit(self.path).path == "/restart":
            self.json(200, {"restarting": True, "instance": state["instance"], "usualSeconds": 4})
            state.update(instance=uuid.uuid4().hex, down=time.monotonic() + 4, took=4.0)
            return
        self.json(404, {"error": "Not in this stub.", "code": "none"})

    def log_message(self, *args):
        pass


ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
