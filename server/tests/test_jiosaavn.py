"""JioSaavn: field handling, media choice, search fallback and the HTTP routes, against a local stand-in
for the API and its media host. Nothing here touches the internet; the songs are invented."""
import json
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import cache  # noqa: E402
import jiosaavn  # noqa: E402
import media  # noqa: E402
import server  # noqa: E402

CDN = "https://aac.saavncdn.com/1/"
PAGE = "https://www.jiosaavn.com/song/glass-harbor/OgwhbhtDRwM"


def raw_song(**fields):
    """The shape of SongModel in the jiosaavn-api source."""
    return {"id": "3IoDK8qI", "name": "Glass &amp; Harbor", "type": "song", "year": "2024", "releaseDate": "2024-03-01",
            "duration": 6, "label": "Made Up", "explicitContent": False, "playCount": 1_000_000, "language": "hindi",
            "hasLyrics": False, "lyricsId": None, "url": PAGE, "copyright": None,
            "album": {"id": "1", "name": "Invented &quot;Album&quot;", "url": None},
            "artists": {"primary": [{"id": "1", "name": "First Artist"}], "featured": [{"id": "2", "name": "Guest"}], "all": []},
            "image": [{"quality": q, "url": f"https://c.saavncdn.com/{q}.jpg"} for q in ("500x500", "50x50", "150x150")],
            "downloadUrl": [{"quality": q, "url": f"{CDN}{q}.mp4"} for q in ("96kbps", "320kbps", "12kbps", "160kbps")],
            **fields}


class Fields(unittest.TestCase):
    def test_normalized(self):
        song = jiosaavn.normalize_song(raw_song())
        track = song["track"]
        self.assertEqual((track["title"], track["artists"], track["album"], track["albumArtist"], track["provider"]),
                         ("Glass & Harbor", ["First Artist", "Guest"], 'Invented "Album"', "First Artist", "jiosaavn"))
        self.assertEqual((song["token"], song["thumbnail"], track["coverURL"]),
                         ("OgwhbhtDRwM", "https://c.saavncdn.com/150x150.jpg", "https://c.saavncdn.com/500x500.jpg"))

    def test_missing_and_null_fields(self):
        song = jiosaavn.normalize_song({"id": "3IoDK8qI", "name": "Only a Title", "album": None, "artists": None, "image": None,
                                        "downloadUrl": None, "duration": None, "url": None, "year": None})
        self.assertEqual(song["track"], {"title": "Only a Title", "provider": "jiosaavn"})
        self.assertEqual(song["media"], {})
        song = jiosaavn.normalize_song(raw_song(artists={"primary": [None, {"name": None}]}, image=[None, "x"], downloadUrl=["x", {}]))
        self.assertNotIn("artists", song["track"])
        for bad in (None, "x", {}, {"id": "../../x", "name": "T"}, {"id": "3IoDK8qI", "name": ""}, {"id": 5, "name": "T"}):
            self.assertIsNone(jiosaavn.normalize_song(bad))

    def test_only_jiosaavn_media_hosts(self):
        self.assertEqual(jiosaavn.allowed_media("http://aac.saavncdn.com/a.mp4"), "https://aac.saavncdn.com/a.mp4")
        for bad in ("https://evil.example/a.mp4", "https://saavncdn.com.evil.example/a", "https://notsaavncdn.com/a", "file:///etc/passwd",
                    "https://127.0.0.1/a", "https://aac.saavncdn.com:8443/a", "https://u:p@aac.saavncdn.com/a", "https://[bad", None):
            self.assertIsNone(jiosaavn.allowed_media(bad), bad)
        follow = jiosaavn._MediaRedirects().redirect_request
        request = urllib.request.Request(CDN + "a.mp4")
        self.assertIsNotNone(follow(request, None, 302, "", {}, "https://b.saavncdn.com/a.mp4"))
        for bad in ("http://192.168.1.1/admin", "http://aac.saavncdn.com/a.mp4", "https://evil.example/a"):
            with self.assertRaises(urllib.error.URLError):
                follow(request, None, 302, "", {}, bad)

    def test_media_order(self):
        links = {96: "c", 320: "a", 12: "d", 160: "b"}
        order = lambda quality: [kbps for kbps, _ in jiosaavn.media_order(links, quality)]
        self.assertEqual(order("auto"), [320, 160, 96, 12])
        self.assertEqual(order("160"), [160, 96, 12, 320])

    def test_links_and_settings(self):
        self.assertEqual(server.classify(PAGE + "/?autoplay=1#x"), ("jiosaavn", PAGE))
        self.assertEqual(server.classify("https://www.jiosaavn.com/song/kesariya-rangu/QBA9eDF,bgI")[0], "jiosaavn")
        self.assertEqual(jiosaavn.link_token("https://www.jiosaavn.com/song/kesariya-rangu/QBA9eDF,bgI"), "QBA9eDF,bgI")
        for bad in ("https://www.jiosaavn.com/album/x/abcdefgh", "https://www.jiosaavn.com/", "https://evil.jiosaavn.com.example/song/a/abcdefgh"):
            with self.assertRaises(ValueError):
                server.classify(bad)
        self.assertEqual(jiosaavn.clean_base(" http://localhost:3000/api/ "), "http://localhost:3000")
        self.assertEqual(jiosaavn.clean_base(""), jiosaavn.DEFAULT_API)
        for bad in ("ftp://x", "saavn", "https://u:p@x", "https://x/?a=1", "https://x:99999"):
            with self.assertRaises(ValueError):
                jiosaavn.clean_base(bad)

    def test_suitable(self):
        songs = [jiosaavn.normalize_song(raw_song())]
        self.assertTrue(jiosaavn.suitable("glass harbor first artist", songs))
        self.assertTrue(jiosaavn.suitable("first artist", songs), "a search for an artist")
        self.assertFalse(jiosaavn.suitable("completely different words", songs))
        self.assertFalse(jiosaavn.suitable("glass harbor", []))
        # Shapes seen in real answers for Western songs: covers whose album names the original artist,
        # karaoke versions that name it in the title, and covers JioSaavn tags as instrumental.
        def one(name, artist, album="", language="english", plays=5_000_000):
            return [jiosaavn.normalize_song(raw_song(name=name, language=language, album={"name": album}, playCount=plays,
                                                     artists={"primary": [{"name": artist}]}))]
        tribute = one("Love Story", "SleepTherapy", "Deep Sleep Taylor Swift Tribute", "instrumental")
        self.assertFalse(jiosaavn.suitable("taylor swift love story", tribute))
        self.assertFalse(jiosaavn.suitable("love story", tribute))
        karaoke = one("Believer (Originally Perfomed By Imagine Dragons) (Melody Karaoke Version)", "ZZang KARAOKE")
        self.assertFalse(jiosaavn.suitable("believer imagine dragons", karaoke))
        self.assertTrue(jiosaavn.suitable("believer karaoke", one("Believer (Karaoke)", "ZZang KARAOKE")))
        # A 3:38 upload under Queen's name, 2025, 42 plays; and covers that name the song exactly.
        self.assertFalse(jiosaavn.suitable("bohemian rhapsody queen", one("Bohemian Rhapsody", "Queen", language="haryanvi", plays=42)))
        self.assertFalse(jiosaavn.suitable("smells like teen spirit", one("Smells Like Teen Spirit", "Jack Trammell", plays=529)))
        self.assertFalse(jiosaavn.suitable("believer", one("Believer", "Aish", plays=31492)))
        self.assertFalse(jiosaavn.suitable("believer", one("Believer", "Aish", plays=None)))
        self.assertTrue(jiosaavn.suitable("arijit singh", one("Tu Mil Jaaye", "Arijit Singh", language="hindi")))
        self.assertTrue(jiosaavn.suitable("kesariya arijit", one("Kesariya", "Arijit Singh", language="hindi")))


class StandIn(BaseHTTPRequestHandler):
    """/api/... answers like the API; /media/<name> answers like the media host."""
    state = {}

    def log_message(self, *_):
        pass

    def do_GET(self):
        state, parts = StandIn.state, urllib.parse.urlsplit(self.path)
        query = dict(urllib.parse.parse_qsl(parts.query))
        state["requests"].append(parts.path)
        state.setdefault("queries", []).append(parts.query)
        if parts.path.startswith("/media/"):
            kind, body = state["media"].get(parts.path[7:], (404, b""))
            if isinstance(kind, int):
                return self.answer(kind, "text/plain", body)
            return self.answer(200, kind, body)
        if state["status"] != 200:
            return self.answer(state["status"], "text/plain", b"no")
        if state.get("body") is not None:
            return self.answer(200, "application/json", state["body"])
        songs = state["songs"]
        if parts.path == "/api/search/songs":
            return self.reply({"total": len(songs), "start": 0, "results": songs})
        wanted = query.get("link", "").rsplit("/", 1)[-1] if parts.path == "/api/songs" else parts.path.rsplit("/", 1)[-1]
        found = [s for s in songs if s and wanted in (s["id"], (s.get("url") or "").rsplit("/", 1)[-1])]
        return self.reply(found) if found else self.answer(404, "application/json", b'{"success":false,"message":"song not found"}')

    def reply(self, data):
        self.answer(200, "application/json", json.dumps({"success": True, "data": data}).encode())

    def answer(self, status, kind, body):
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def listen(handler):
    running = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    running.daemon_threads = True
    threading.Thread(target=running.serve_forever, daemon=True).start()
    return running, f"http://127.0.0.1:{running.server_address[1]}"


@unittest.skipUnless(shutil.which("ffmpeg"), "needs FFmpeg")
class Routes(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.audio = {}
        for name, seconds in (("full", 6), ("preview", 2)):
            path = Path(cls.tmp.name) / f"{name}.mp4"
            subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", f"sine=duration={seconds}", "-c:a", "aac", str(path)], check=True)
            cls.audio[name] = path.read_bytes()
        cls.api, cls.api_url = listen(StandIn)
        cls.app, cls.app_url = listen(server.Handler)

    @classmethod
    def tearDownClass(cls):
        for running in (cls.api, cls.app):
            running.shutdown()
            running.server_close()
        cls.tmp.cleanup()

    def setUp(self):
        self.folder = Path(tempfile.mkdtemp(dir=self.tmp.name))
        self.tokens = self.folder / "links.json"
        StandIn.state = {"status": 200, "requests": [], "media": {"320": ("audio/mp4", self.audio["full"])},
                         "songs": [self.song()]}
        self.client = jiosaavn.Client(self.api_url, tokens=self.tokens)
        lyrics = {**server.NO_LYRICS, "plain": "invented words", "source": "LRCLIB"}
        self.youtube = mock.Mock(return_value=([server.result("dQw4w9WgXcQ", "Tube", ["A"], 5, "youtube-music", "https://youtu.be/dQw4w9WgXcQ")], "youtube-music"))
        for patch in (mock.patch.object(server, "JIOSAAVN", self.client), mock.patch.object(server, "CACHE", cache.Cache(self.folder / "c", 10**9)),
                      mock.patch.object(server, "PREP", {}), mock.patch.object(server, "LOOKAHEAD", 0), mock.patch.object(server, "TOKEN", ""), mock.patch.object(server, "search", self.youtube),
                      # else a search's delayed preparation runs after these patches end, with the real yt-dlp
                      mock.patch.object(server, "PREPARE_TOP", False), mock.patch.object(server, "MOTIONS", server.OrderedDict()),
                      mock.patch.object(server, "find_motion", return_value=None), mock.patch.object(server.media, "find_lyrics", return_value=lyrics),
                      mock.patch.object(server.media, "find_artwork", return_value=None),
                      mock.patch.object(server.media, "match_spotify", side_effect=AssertionError("JioSaavn titles are kept")),
                      mock.patch.object(jiosaavn, "allowed_media", lambda url: url if isinstance(url, str) and url.startswith(self.api_url) else None),
                      mock.patch.object(jiosaavn, "MEDIA_OPENER", urllib.request.build_opener())):
            patch.start()
            self.addCleanup(patch.stop)

    def song(self, names=("96", "320", "160"), **fields):
        return raw_song(downloadUrl=[{"quality": f"{n}kbps", "url": f"{self.api_url}/media/{n}"} for n in names], image=[], **fields)

    def call(self, path, body=None, headers=None):
        request = urllib.request.Request(self.app_url + path, headers=headers or {}, data=json.dumps(body).encode() if body else None)
        try:
            with urllib.request.urlopen(request, timeout=20) as r:
                return r.status, r.read(), r.headers
        except urllib.error.HTTPError as exc:
            with exc:
                return exc.code, exc.read(), exc.headers

    def json(self, *args, **named):
        status, body, _ = self.call(*args, **named)
        return status, json.loads(body)

    def play(self, url=PAGE):
        status, state = self.json("/resolve", {"url": url})
        self.assertEqual(status, 200, state)
        deadline = time.monotonic() + 30
        while state.get("stage") not in ("ready", "failed") and time.monotonic() < deadline:
            state = self.json(f"/tracks/{state['key']}?wait=5")[1]
        return state

    def media_requests(self):
        return [p[7:] for p in StandIn.state["requests"] if p.startswith("/media/")]

    def test_link_to_stream_with_ranges(self):
        state = self.play()
        self.assertEqual((state["stage"], state["key"], state["track"]["title"], state["track"]["provider"]),
                         ("ready", "js-3IoDK8qI", "Glass & Harbor", "jiosaavn"), state)
        self.assertEqual(self.media_requests(), ["320"])
        status, whole, headers = self.call("/stream/js-3IoDK8qI")
        self.assertEqual((status, headers["Content-Type"], headers["Accept-Ranges"], len(whole)), (200, "audio/mp4", "bytes", state["size"]))
        self.assertLess(whole.index(b"moov"), whole.index(b"mdat"))
        status, part, headers = self.call("/stream/js-3IoDK8qI", headers={"Range": "bytes=1000-1999"})
        self.assertEqual((status, part, headers["Content-Range"]), (206, whole[1000:2000], f"bytes 1000-1999/{len(whole)}"))
        self.assertEqual(self.call("/stream/js-3IoDK8qI", headers={"Range": "bytes=99999999-"})[0], 416)
        from mutagen.mp4 import MP4
        tags = MP4(server.CACHE.audio_path(server.CACHE.get("js-3IoDK8qI")))
        self.assertEqual((tags["\xa9nam"], tags["\xa9ART"], tags["\xa9lyr"]), (["Glass & Harbor"], ["First Artist, Guest"], ["invented words"]))

    def test_known_link_plays_again_while_the_api_is_down(self):
        self.play()
        StandIn.state["status"] = 500
        StandIn.state["requests"].clear()
        again = jiosaavn.Client(self.api_url, tokens=self.tokens)  # as after a restart
        with mock.patch.object(server, "JIOSAAVN", again):
            self.assertEqual(self.play(PAGE + "?autoplay=1")["stage"], "ready")
        self.assertEqual(StandIn.state["requests"], [])

    def test_next_quality_when_one_fails(self):
        StandIn.state["media"] = {"320": (403, b""), "160": ("text/html", b"<html>"), "96": ("audio/mp4", self.audio["full"])}
        self.assertEqual(self.play()["stage"], "ready")
        self.assertEqual(self.media_requests(), ["320", "160", "96"])

    def test_previews_and_broken_files_are_never_published(self):
        StandIn.state["media"] = {"320": ("audio/mp4", self.audio["preview"]), "160": ("audio/mp4", b"not audio"), "96": ("audio/mp4", b"")}
        state = self.play()
        self.assertEqual((state["stage"], state["code"]), ("failed", "jiosaavn_no_audio"))
        self.assertIsNone(server.CACHE.get("js-3IoDK8qI"))
        self.assertEqual(len(self.media_requests()), 6, "each link once, then once more after a fresh lookup")
        self.assertNotIn("/media/", state["detail"])

    def test_expired_links_are_looked_up_again(self):
        self.client.search("glass", 5)
        StandIn.state["songs"] = [self.song(names=("321",))]
        StandIn.state["media"] = {"321": ("audio/mp4", self.audio["full"])}
        self.assertEqual(self.play()["stage"], "ready")
        self.assertEqual(self.media_requests(), ["320", "160", "96", "321"])

    def test_missing_album_artist_and_length(self):
        StandIn.state["songs"] = [self.song(album=None, artists=None, duration=None)]
        self.assertEqual(self.play()["stage"], "ready")

    def test_search_sources(self):
        StandIn.state["songs"] = [None, self.song(), self.song(names=(), id="noMedia1")]
        status, found = self.json("/search?q=glass+harbor&source=auto")
        self.assertEqual((status, found["source"], [r["key"] for r in found["results"]]), (200, "jiosaavn", ["js-3IoDK8qI"]))
        self.assertEqual((found["results"][0]["qualities"], found["results"][0]["source"]), ([96, 160, 320], "jiosaavn"))
        self.youtube.assert_not_called()
        StandIn.state["songs"] = [self.song(id="cover123", name="Glass Harbor (Karaoke)"), self.song()]
        found = self.json("/search?q=glass+harbor&source=auto")[1]
        self.assertEqual([r["key"] for r in found["results"]], ["js-3IoDK8qI", "js-cover123"], "the closest match comes first")
        self.assertEqual([r["key"] for r in self.json("/search?q=glass+harbor&source=jiosaavn")[1]["results"]],
                         ["js-cover123", "js-3IoDK8qI"], "JioSaavn's own order when JioSaavn was chosen")
        self.assertEqual(self.json("/search?q=unrelated+words+here&source=auto")[1]["source"], "youtube-music")
        self.assertEqual(self.json("/search?q=glass&source=youtube")[1]["source"], "youtube-music")
        self.assertEqual(self.json("/search?q=glass")[1]["source"], "youtube-music", "older apps only know YouTube's keys")
        self.assertEqual(self.json("/search?q=glass&source=tape")[0], 400)

    def test_api_problems(self):
        for status, body, code in ((500, None, "jiosaavn_unavailable"), (429, None, "jiosaavn_busy"), (200, b"<html>", "jiosaavn_bad_answer"),
                                   (200, b'{"success":false}', "jiosaavn_bad_answer")):
            StandIn.state.update(status=status, body=body)
            self.client.paused_until = 0
            with self.subTest(status=status, body=body):
                answer = self.json("/search?q=glass&source=jiosaavn")
                self.assertEqual((answer[0] >= 500, answer[1]["code"]), (True, code))
                auto = self.json("/search?q=glass&source=auto")
                self.assertEqual((auto[0], auto[1]["source"]), (200, "youtube-music"))
        StandIn.state.update(status=500, body=None)
        self.client.paused_until = 0
        self.assertIn("JioSaavn", self.json("/search?q=glass&source=auto")[1]["notice"])
        StandIn.state["requests"].clear()
        self.json("/search?q=glass&source=auto")
        self.assertEqual(StandIn.state["requests"], [], "a failing API is left alone for a minute")

    def test_connection_check(self):
        self.assertIn("working", self.client.check())
        StandIn.state["songs"] = []
        with self.assertRaises(jiosaavn.Problem):
            self.client.check()

    def test_unknown_link_and_turned_off(self):
        StandIn.state["songs"] = []
        self.assertEqual(self.json("/resolve", {"url": PAGE})[1]["code"], "jiosaavn_not_found")
        self.client.enabled = False
        self.assertEqual(self.json("/resolve", {"url": PAGE})[1]["code"], "jiosaavn_off")
        self.assertEqual(self.json("/search?q=glass&source=auto")[1]["source"], "youtube-music")

    def test_token_on_every_route(self):
        with mock.patch.object(server, "TOKEN", "right-token"):
            for path, body in (("/search?q=glass&source=jiosaavn", None), ("/resolve", {"url": PAGE}), ("/art/js-3IoDK8qI", None),
                               ("/tracks/js-3IoDK8qI", None), ("/stream/js-3IoDK8qI", None)):
                self.assertEqual(self.call(path, body, {"X-GlassRip-Token": "wrong"})[0], 401, path)
        self.assertEqual(StandIn.state["requests"], [])
        self.assertEqual(self.call("/art/js-3IoDK8qI")[0], 404)

    def test_search_asks_for_the_first_page(self):
        self.client.search("glass", 5)
        self.assertIn("page=1", StandIn.state["queries"][-1])

    def test_update_details_keeps_jiosaavn_titles(self):
        status, job = self.json("/refresh", {"job": "job-12345678", "title": "Old", "key": "js-3IoDK8qI"})
        self.assertEqual((status, job["track"]["title"], job["track"]["album"]), (200, "Glass & Harbor", 'Invented "Album"'))
        StandIn.state["status"] = 500
        self.client.songs.clear()
        self.assertEqual(self.json("/refresh", {"job": "job-12345678", "title": "Saved", "key": "js-3IoDK8qI"})[1]["track"]["title"], "Saved")


if __name__ == "__main__":
    unittest.main()
