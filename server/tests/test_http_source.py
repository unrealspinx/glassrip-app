"""HTTPS sources: the manifest, answers and errors, what is downloaded and sent where, and the way a source's copy
and the ordinary copy work together through the HTTP routes.

The provider is invented and local. Requests go through the real redirect, authorization and Range code; only
the TLS connection is replaced, by LocalTLS, which sends every https request to the stand-in on 127.0.0.1.
Nothing here touches the internet, and no address or key in this file is real."""

import http.client
import io
import json
import logging
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import cache  # noqa: E402
import http_source  # noqa: E402
import logs  # noqa: E402
import server  # noqa: E402

KEY = "fixture-key-0123456789"
MANIFEST_URL = f"https://addon.example.com/u/{KEY}/manifest.json"
AUTHORIZATION = "Bearer fixture-authorization-value"
VIDEO, OTHER = "srcAAAAAAA1", "srcBBBBBBB2"
MANIFEST = {"id": "com.example.fixture", "version": "1.2.0", "name": "Fixture Audio", "icon": "https://addon.example.com/i.png",
            "contentType": "music", "types": ["track"], "resources": ["stream", {"name": "search"}, "lyrics"]}
SECONDS = 8


class StandIn(BaseHTTPRequestHandler):
    """Every invented host at once, told apart by the Host header."""
    routes, requests = {}, []

    def log_message(self, *_):
        pass

    def do_GET(self):
        host = self.headers.get("Host", "").split(":")[0]
        StandIn.requests.append((host, self.path, dict(self.headers)))
        answer = StandIn.routes.get((host, self.path), (404, {}, b"{}"))
        if callable(answer):
            answer = answer(self)
            if answer is None:
                return
        status, headers, body = answer
        self.send_response(status)
        for name, value in headers.items():
            self.send_header(name, value)
        if "Content-Length" not in headers:
            self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def as_json(data, status=200, **headers):
    return status, {"Content-Type": "application/json", **{k.replace("_", "-"): v for k, v in headers.items()}}, json.dumps(data).encode()


def answer_for(video, *entries, **fields):
    streams = [{"url": f"https://media.example.net/{name}", "quality": label, "requiresAuth": auth} for name, label, auth in entries]
    return as_json({"id": video, "streams": streams, **fields})


def local_opener(port):
    class LocalTLS(urllib.request.HTTPSHandler):
        def https_open(self, req):
            return self.do_open(lambda host, timeout=None, **_: http.client.HTTPConnection("127.0.0.1", port, timeout=timeout), req)
    return http_source.make_opener(LocalTLS, urllib.request.ProxyHandler({}))


def make_audio(path, codec, seconds=SECONDS):
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", f"sine=frequency=440:duration={seconds}", "-ac", "2",
                    "-c:a", codec, "-metadata", "title=The provider's own title", str(path)], check=True)
    return path.read_bytes()


class Provider(unittest.TestCase):
    """The stand-in, some real audio, and a clean set of routes for each test."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.tmp.cleanup)
        cls.audio = {}
        if shutil.which("ffmpeg"):
            for name, codec in (("flac", "flac"), ("m4a", "aac"), ("mp3", "libmp3lame")):
                cls.audio[name] = make_audio(Path(cls.tmp.name) / f"a.{name}", codec)
        cls.standin = ThreadingHTTPServer(("127.0.0.1", 0), StandIn)
        cls.standin.daemon_threads = True
        threading.Thread(target=cls.standin.serve_forever, daemon=True).start()
        cls.addClassCleanup(cls.standin.server_close)
        cls.addClassCleanup(cls.standin.shutdown)
        cls.opener = local_opener(cls.standin.server_address[1])

    def setUp(self):
        self.folder = Path(tempfile.mkdtemp(dir=self.tmp.name))
        StandIn.requests = []
        StandIn.routes = {("addon.example.com", f"/u/{KEY}/manifest.json"): as_json(MANIFEST)}
        self.sources = http_source.Sources(self.folder / "sources.json", self.opener)

    def route(self, name, answer, host="media.example.net"):
        StandIn.routes[(host, name)] = answer

    def stream(self, answer, video=VIDEO):
        self.route(f"/u/{KEY}/stream/{video}", answer, "addon.example.com")

    def asked(self, host="addon.example.com", part="/stream/"):
        return [path for h, path, _ in StandIn.requests if h == host and part in path]

    def problem(self, code, call, *args, **kwargs):
        with self.assertRaises(http_source.Problem) as caught:
            call(*args, **kwargs)
        self.assertEqual(caught.exception.code, code, caught.exception.detail)
        self.assertNotIn(KEY, f"{caught.exception.message} {caught.exception.detail}")
        return caught.exception


class Manifests(Provider):
    def manifest(self, answer):
        StandIn.routes[("addon.example.com", f"/u/{KEY}/manifest.json")] = answer

    def test_valid(self):
        found = self.sources.test_url(f"  {MANIFEST_URL}#x ")
        self.assertEqual(found, {"name": "Fixture Audio", "version": "1.2.0", "role": "audio-resolver",
                                 "capabilities": ["stream", "search", "lyrics"]})
        self.assertEqual(self.sources.public()["sources"], [], "testing doesn't add it")
        self.assertEqual(self.sources.add(MANIFEST_URL).name, "Fixture Audio")
        self.assertEqual({path for _, path, _ in StandIn.requests}, {f"/u/{KEY}/manifest.json"}, "nothing else is asked")

    def test_capabilities_as_an_object(self):
        fields = {k: v for k, v in MANIFEST.items() if k != "resources"}
        parsed = http_source.parse_manifest({**fields, "capabilities": {"stream": True, "search": False, "lyrics": True}})
        self.assertEqual(parsed["capabilities"], ["stream", "lyrics"])

    def test_invalid_json(self):
        for body, kind in ((b"{not json", "application/json"), (b"<html>hello</html>", "text/html"), (b"", "application/json"),
                           (b"[" * 100_000, "application/json")):
            self.manifest((200, {"Content-Type": kind}, body))
            self.problem("bad_manifest", self.sources.add, MANIFEST_URL)
        self.assertEqual(self.sources.items, [])

    def test_wrong_schema(self):
        for change in ({"id": None}, {"version": 3}, {"name": ""}, {"contentType": None}, {"types": []}, {"types": "track"},
                       {"types": [1]}, {"resources": None}, {"resources": ["search"]}, {"resources": "stream"}):
            self.manifest(as_json({**MANIFEST, **change}))
            self.problem("bad_manifest", self.sources.test_url, MANIFEST_URL)
        for other in ([], "x", 5, None):
            self.manifest(as_json(other))
            self.problem("bad_manifest", self.sources.test_url, MANIFEST_URL)

    def test_too_large(self):
        self.manifest(as_json({**MANIFEST, "extra": "x" * http_source.MAX_JSON}))
        self.assertIn("too large", self.problem("source_unavailable", self.sources.test_url, MANIFEST_URL).detail)

    def test_bad_key_and_missing(self):
        self.manifest(as_json({"error": "bad key"}, 401))
        self.problem("source_key", self.sources.test_url, MANIFEST_URL)
        self.manifest(as_json({}, 404))
        self.problem("source_missing", self.sources.test_url, MANIFEST_URL)

    def test_only_complete_https_addresses(self):
        for bad in (None, 5, "", "addon.example.com/m.json", "http://addon.example.com/m.json", "file:///etc/passwd", "https://",
                    "https://u:p@addon.example.com/m.json", "https://addon.example.com", "https://addon.example.com/a b.json",
                    "https://addon.example.com/m.json\r\nX: y", "https://[bad/m.json", "javascript:alert(1)"):
            self.assertNotIn("[link]", self.problem("bad_source_url", self.sources.test_url, bad).message)
        self.assertEqual(StandIn.requests, [])

    def test_no_redirect_to_plain_http(self):
        for target in ("http://addon.example.com/manifest.json", "https://192.168.1.1/admin", "https://localhost/x"):
            self.manifest((302, {"Location": target}, b""))
            self.problem("source_unavailable", self.sources.test_url, MANIFEST_URL)
        self.assertEqual({h for h, _, _ in StandIn.requests}, {"addon.example.com"})

    def test_routes_keep_the_key(self):
        self.assertEqual(http_source.route(MANIFEST_URL, "stream/abc"), f"https://addon.example.com/u/{KEY}/stream/abc")
        self.assertEqual(http_source.route("https://a.example.com/manifest.json?key=k1", "stream/abc"),
                         "https://a.example.com/stream/abc?key=k1")

    def test_kept_between_runs_and_hidden(self):
        source = self.sources.add(MANIFEST_URL, "  My\nsource ")
        self.sources.set_mode("lossless")
        self.sources.update(source.id, enabled=False)
        again = http_source.Sources(self.folder / "sources.json", self.opener)
        self.assertEqual([(s.name, s.url, s.enabled) for s in again.items], [("My source", MANIFEST_URL, False)])
        self.assertEqual(again.mode, "lossless")
        self.assertNotIn(KEY, json.dumps(again.public()))
        self.problem("source_exists", self.sources.add, MANIFEST_URL)
        self.sources.remove(source.id)
        self.assertNotIn(KEY, (self.folder / "sources.json").read_text())
        self.problem("unknown_source", self.sources.remove, source.id)

    def test_unreadable_file(self):
        path = self.folder / "broken.json"
        for text in ("{", "[]", '{"sources": [{"id": 1}]}', '{"sources": [{"id": "a", "url": "http://x/y", "name": "n", "enabled": true, "manifest": {}}]}'):
            path.write_text(text)
            self.assertEqual(http_source.Sources(path, self.opener).items, [])


class Answers(Provider):
    """What the stream route can answer, and how often it is asked."""

    def setUp(self):
        super().setUp()
        self.source = self.sources.add(MANIFEST_URL)

    def test_a_song_is_asked_for_once(self):
        self.stream(answer_for(VIDEO, ("a.flac", "FLAC", False)))
        results = []
        threads = [threading.Thread(target=lambda: results.append(self.source.resolve(VIDEO)[0])) for _ in range(8)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        self.assertEqual(len(results), 8)
        self.assertEqual(self.asked(), [f"/u/{KEY}/stream/{VIDEO}"])

    def test_only_video_ids(self):
        for bad in ("", None, "short", "../../../x", "abcdefghijk/", "abcdefghij?"):
            self.problem("bad_video", self.source.resolve, bad)
        self.assertEqual(self.asked(), [])

    def test_bad_key_stops_requests_until_tested(self):
        self.stream(as_json({"error": {"code": "unauthorized", "message": f"Key {KEY} is wrong, see https://x.example.com/{KEY}"}}, 401))
        self.problem("source_key", self.source.resolve, VIDEO)
        self.problem("source_key", self.source.resolve, OTHER)
        self.assertEqual(len(self.asked()), 1)
        status = self.sources.public()["sources"][0]["status"]
        self.assertEqual((status["state"], status["message"]), ("error", "The source refused your key. Check its manifest URL."))
        self.assertFalse(self.sources.usable(VIDEO))
        self.source.test()
        self.assertTrue(self.sources.usable(VIDEO))

    def test_missing_track(self):
        for n, answer in enumerate((as_json({}, 404), as_json({"error": {"code": "not_found", "message": "No such song"}}),
                                    as_json({"id": "missing0002", "streams": []}))):
            video = f"missing{n:04d}"
            self.stream(answer, video)
            for _ in range(2):
                self.problem("source_missing", self.source.resolve, video)
            self.assertEqual(len(self.asked(part=video)), 1, "not asked again right away")
        self.assertEqual(self.source.status[0], "ok", "a song it doesn't have is not a fault")
        self.assertTrue(self.source.usable(VIDEO), "other songs are still asked for")

    def test_rate_limit(self):
        self.stream(as_json({"error": "slow down"}, 429, Retry_After="120"))
        self.problem("source_limited", self.source.resolve, VIDEO)
        self.problem("source_resting", self.source.resolve, OTHER)
        self.assertEqual(len(self.asked()), 1)
        self.assertAlmostEqual(self.source.rest_until - time.monotonic(), 120, delta=5)
        self.assertEqual(self.source.status[0], "limited")
        self.source.test()
        self.assertFalse(self.source.usable(OTHER), "a working manifest doesn't lift the limit")

    def test_quota_exhausted(self):
        self.stream(as_json({"error": {"code": "quota_exceeded", "message": "Daily limit"}}))
        self.problem("source_limited", self.source.resolve, VIDEO)
        self.source.rest_until = 0
        self.stream(answer_for(OTHER, ("a.flac", "FLAC", False), quota={"remaining": 0, "reset": time.time() + 600}), OTHER)
        self.source.resolve(OTHER)
        self.assertTrue(self.source.usable(OTHER), "the last answer can still be used")
        self.assertFalse(self.source.usable(VIDEO))
        self.assertAlmostEqual(self.source.rest_until - time.monotonic(), 600, delta=5)

    def test_retry_after(self):
        when = time.strftime("%a, %d %b %Y %H:%M:%S GMT", time.gmtime(time.time() + 300))
        self.assertAlmostEqual(http_source.retry_after({"Retry-After": when}), 300, delta=5)
        self.assertEqual(http_source.retry_after({"Retry-After": "99999999"}), http_source.DAY)
        for bad in ({}, {"Retry-After": "soon"}):
            self.assertIsNone(http_source.retry_after(bad))

    def test_timeout_and_back_off(self):
        release = threading.Event()
        self.addCleanup(release.set)

        def stall(handler):
            release.wait(10)
        self.stream(stall)
        with mock.patch.object(http_source, "RESOLVE_SECONDS", 0.4):
            started = time.monotonic()
            self.problem("source_timeout", self.source.resolve, VIDEO)
            self.assertLess(time.monotonic() - started, 3)
        self.problem("source_resting", self.source.resolve, VIDEO)
        self.assertEqual(len(self.asked()), 1)

    def test_a_slow_drip_is_a_timeout_too(self):
        def drip(handler):
            handler.send_response(200)
            handler.send_header("Content-Length", "1000")
            handler.end_headers()
            for _ in range(50):
                try:
                    handler.wfile.write(b" ")
                except OSError:
                    return
                time.sleep(0.1)
        self.stream(drip)
        with mock.patch.object(http_source, "RESOLVE_SECONDS", 0.5):
            started = time.monotonic()
            self.problem("source_timeout", self.source.resolve, VIDEO)
            self.assertLess(time.monotonic() - started, 3)

    def test_unknown_answers(self):
        for answer in ((200, {}, b"<html>"), as_json([]), as_json({"streams": [{"url": "https://media.example.net/a"}]}),
                       as_json({"id": "../x", "streams": [{"url": "https://media.example.net/a"}]}), as_json({"error": {"message": "?"}})):
            self.source.rest_until = 0
            self.stream(answer)
            self.problem("source_bad_answer", self.source.resolve, VIDEO)
        self.source.rest_until = 0
        self.stream(as_json({}, 500))
        self.problem("source_unavailable", self.source.resolve, VIDEO)

    def test_nothing_secret_in_logs(self):
        out = io.StringIO()
        handler = logging.StreamHandler(out)
        handler.setFormatter(logs.LineFormatter())
        logs.log.addHandler(handler)
        self.addCleanup(logs.log.removeHandler, handler)
        self.addCleanup(logs.log.setLevel, logs.log.level)
        logs.log.setLevel(logging.INFO)
        self.stream(answer_for(VIDEO, ("a.flac", "FLAC", True), authorization=AUTHORIZATION))
        self.route("/a.flac", (500, {}, b""))
        self.problem("source_no_audio", self.source.fetch, VIDEO, self.folder)
        logs.log.info("asked %s with %s", MANIFEST_URL, AUTHORIZATION)
        try:
            raise ValueError(f"bad address {MANIFEST_URL}")
        except ValueError:
            logs.log.exception("unexpected")
        text = out.getvalue()
        self.assertIn("wasn't usable", text)
        self.assertIn("***", text)
        for secret in (KEY, AUTHORIZATION, "media.example.net/a.flac"):
            self.assertNotIn(secret, text)


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "needs FFmpeg")
class Downloads(Provider):
    def setUp(self):
        super().setUp()
        self.source = self.sources.add(MANIFEST_URL)

    def fetch(self, expected=SECONDS):
        return self.source.fetch(VIDEO, self.folder, expected)

    def headers_to(self, host):
        return [h for asked, _, h in StandIn.requests if asked == host]

    def test_flac_first_whatever_the_order(self):
        self.stream(answer_for(VIDEO, ("low.m4a", "AAC 256", False), ("a.flac", "FLAC 16/44.1", False)))
        self.route("/low.m4a", (200, {"Content-Type": "audio/mp4"}, self.audio["m4a"]))
        self.route("/a.flac", (200, {"Content-Type": "application/octet-stream"}, self.audio["flac"]))
        found = self.fetch()
        self.assertEqual((found.codec, found.container, found.lossless), ("flac", "flac", True))
        self.assertAlmostEqual(found.duration, SECONDS, delta=0.1)
        self.assertEqual(self.asked("media.example.net", "/"), ["/a.flac"])

    def test_labels_are_not_trusted(self):
        self.stream(answer_for(VIDEO, ("a.flac", "FLAC 24-bit", False)))
        self.route("/a.flac", (200, {"Content-Type": "audio/flac"}, self.audio["m4a"]))
        found = self.fetch()
        self.assertEqual((found.codec, found.lossless), ("aac", False))

    def test_wrong_media(self):
        self.stream(answer_for(VIDEO, ("page", "FLAC", False), ("song.mp3", "FLAC", False), ("junk", "FLAC", False)))
        self.route("/page", (200, {"Content-Type": "audio/flac"}, b"<html>sign in</html>" * 50))
        self.route("/song.mp3", (200, {"Content-Type": "audio/flac"}, self.audio["mp3"]))
        self.route("/junk", (200, {"Content-Type": "audio/flac"}, b"fLaC" + b"\x7f" * 5000))
        self.problem("source_no_audio", self.fetch)
        self.assertFalse(self.source.usable(VIDEO), "not downloaded again right away")
        self.assertEqual(list(self.folder.glob("source-*")), [])

    def test_wrong_length(self):
        self.stream(answer_for(VIDEO, ("a.flac", "FLAC", False)))
        self.route("/a.flac", (200, {}, self.audio["flac"]))
        self.assertIn("the song is 200s", self.problem("source_no_audio", self.fetch, 200).detail)

    def test_only_the_song_id_asked_for(self):
        self.route("/a.flac", (200, {}, self.audio["flac"]))
        self.stream(answer_for(OTHER, ("a.flac", "FLAC", False)))
        for expected in (SECONDS, None):  # the same length doesn't make it the same song
            self.source.rest_until = 0
            self.assertIn("not the song ID", self.problem("source_bad_answer", self.fetch, expected).detail)
        self.assertEqual(self.asked("media.example.net", "/"), [], "nothing downloaded")
        self.assertEqual(len(self.asked()), 2, "a wrong answer isn't remembered")
        self.stream(answer_for(VIDEO, ("a.flac", "FLAC", False)))
        self.source.rest_until = 0
        self.assertEqual(self.fetch().codec, "flac")

    def test_continues_with_a_range_request(self):
        data, cut = self.audio["flac"], len(self.audio["flac"]) // 3

        def media(handler):
            wanted = handler.headers.get("Range")
            if not wanted:  # the connection drops after a third
                return 200, {"ETag": '"v1"', "Content-Length": str(len(data))}, data[:cut]
            first = int(wanted[len("bytes="):-1])
            return 206, {"Content-Range": f"bytes {first}-{len(data) - 1}/{len(data)}"}, data[first:]
        self.stream(answer_for(VIDEO, ("a.flac", "FLAC", False)))
        self.route("/a.flac", media)
        found = self.fetch()
        self.assertEqual(found.path.read_bytes(), data)
        first, second = self.headers_to("media.example.net")
        self.assertNotIn("Range", first)
        self.assertEqual((second["Range"], second["If-Range"]), (f"bytes={cut}-", '"v1"'))

    def test_a_wrong_range_is_refused(self):
        data = self.audio["flac"]

        def media(handler):
            if not handler.headers.get("Range"):
                return 200, {"Content-Length": str(len(data))}, data[:5000]
            return 206, {"Content-Range": f"bytes 0-{len(data) - 1}/{len(data)}"}, data
        self.stream(answer_for(VIDEO, ("a.flac", "FLAC", False)))
        self.route("/a.flac", media)
        self.assertIn("another range", self.problem("source_no_audio", self.fetch).detail)

    def test_authorization_only_where_it_belongs(self):
        self.stream(answer_for(VIDEO, ("open.flac", "FLAC", False), ("private.flac", "FLAC", True), authorization=AUTHORIZATION))
        self.route("/open.flac", (404, {}, b""))
        self.route("/private.flac", (302, {"Location": "https://media.example.net/moved.flac"}, b""))
        self.route("/moved.flac", (302, {"Location": "https://cdn.example.org/final.flac"}, b""))
        self.route("/final.flac", (200, {}, self.audio["flac"]), "cdn.example.org")
        self.assertEqual(self.fetch().codec, "flac")
        sent = {(host, path): headers.get("Authorization") for host, path, headers in StandIn.requests}
        self.assertEqual(sent[("media.example.net", "/private.flac")], AUTHORIZATION)
        self.assertEqual(sent[("media.example.net", "/moved.flac")], AUTHORIZATION, "the same host")
        self.assertIsNone(sent[("media.example.net", "/open.flac")], "not asked for")
        self.assertIsNone(sent[("cdn.example.org", "/final.flac")], "another host")
        self.assertIsNone(sent[("addon.example.com", f"/u/{KEY}/stream/{VIDEO}")])

    def test_authorization_missing(self):
        self.stream(answer_for(VIDEO, ("private.flac", "FLAC", True)))
        self.assertIn("authorization", self.problem("source_no_audio", self.fetch).detail)
        self.assertEqual(self.headers_to("media.example.net"), [])

    def test_only_public_https_media(self):
        home = http_source.origin(MANIFEST_URL)
        for good in ("https://media.example.net/a", "https://addon.example.com/a", "https://8.8.8.8/a"):
            self.assertTrue(http_source.allowed(good, home), good)
        for bad in ("http://media.example.net/a", "https://127.0.0.1/a", "https://192.168.1.1/a", "https://10.0.0.5:8443/a", "https://[::1]/a",
                    "https://localhost/a", "https://router/a", "https://nas.local/a", "https://169.254.169.254/x", "file:///c:/x", "https://u:p@media.example.net/a"):
            self.assertFalse(http_source.allowed(bad, home), bad)
        self.assertTrue(http_source.allowed("https://192.168.1.9/a", ("192.168.1.9", 443)), "a source the user runs at home")

    def test_expired_links_are_looked_up_once_more(self):
        self.stream(answer_for(VIDEO, ("old.flac", "FLAC", False)))
        self.source.resolve(VIDEO)
        self.route("/old.flac", (403, {}, b""))
        self.stream(answer_for(VIDEO, ("new.flac", "FLAC", False)))
        self.route("/new.flac", (200, {}, self.audio["flac"]))
        self.assertEqual(self.fetch().codec, "flac")
        self.assertEqual(len(self.asked()), 2)


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "needs FFmpeg")
class Playing(Provider):
    """/resolve, /tracks and /stream as the app uses them, with an invented ordinary copy."""

    def setUp(self):
        super().setUp()
        self.ordinary, self.ordinary_seconds, self.ordinary_fails = [], 0, False
        real_fetch = server.fetch_track

        def fetch(tool, url, workdir, on_stage=lambda s: None, key=None):
            if tool == "source":
                return real_fetch(tool, url, workdir, on_stage, key)
            self.ordinary.append(key)
            on_stage("downloading")
            time.sleep(self.ordinary_seconds)
            if self.ordinary_fails:
                raise server.Failure(502, "upstream_forbidden", "YouTube refused the audio download (HTTP 403).")
            path = Path(workdir) / "track.m4a"
            path.write_bytes(self.audio["m4a"])
            return (path, {"title": "Song", "artists": ["Artist"], "album": "Album", "duration": SECONDS, "sourceURL": url},
                    {"plain": "la la", "synced": None}, None, "Artist - Song.m4a")

        self.store = cache.Cache(self.folder / "cache", 10**9)
        details = ({"title": "Song", "artists": ["Artist"], "album": "Album", "duration": SECONDS}, {"plain": "la la", "synced": None}, None)
        for patch in (mock.patch.object(server, "SOURCES", self.sources), mock.patch.object(server, "CACHE", self.store),
                      mock.patch.object(server, "PREP", {}), mock.patch.object(server, "LOSSLESS", {}), mock.patch.object(server, "SEEDS", server.OrderedDict()),
                      mock.patch.object(server, "LAST_ERROR", {}), mock.patch.object(server, "TOKEN", ""),
                      mock.patch.object(server, "MATCHES", cache.Matches(self.folder / "matches.json")),
                      mock.patch.object(server, "fetch_track", fetch), mock.patch.object(server, "find_motion", return_value=None),
                      mock.patch.object(server, "look_up_details", lambda track: details)):
            patch.start()
            self.addCleanup(patch.stop)
        self.addCleanup(self.wait_until_idle)
        self.app = server.Server(("127.0.0.1", 0), server.Handler)
        threading.Thread(target=self.app.serve_forever, daemon=True).start()
        self.addCleanup(self.app.server_close)
        self.addCleanup(self.app.shutdown)
        for video in (VIDEO, OTHER):
            server.remember_seed("yt-" + video, {"title": "Song", "artists": ["Artist"], "duration": SECONDS})

    def wait_until_idle(self):
        for thread in list(server.PREP_THREADS):
            thread.join(10)

    def call(self, path, body=None, headers=None):
        request = urllib.request.Request(f"http://127.0.0.1:{self.app.server_address[1]}{path}",
                                         data=json.dumps(body).encode() if body is not None else None, headers=headers or {})
        try:
            with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(request, timeout=30) as r:
                return r.status, r.headers, r.read()
        except urllib.error.HTTPError as e:
            with e:
                return e.code, e.headers, e.read()

    def ok(self, path, body=None):
        status, _, data = self.call(path, body)
        self.assertEqual(status, 200, data)
        return json.loads(data)

    def play(self, video=VIDEO, lossless=True, url=None, **extra):
        started = time.monotonic()
        state = self.ok("/resolve", {"url": url or f"https://music.youtube.com/watch?v={video}", "lossless": lossless, **extra})
        self.assertLess(time.monotonic() - started, 2, "the reply never waits for the source")
        while state["stage"] not in ("ready", "failed"):
            self.assertLess(time.monotonic() - started, 40, "never ready")
            state = self.ok(f"/tracks/{state['key']}?wait=5")
        self.took = time.monotonic() - started
        return state

    def streamed_codec(self, key):
        status, _, data = self.call(f"/stream/{key}")
        self.assertEqual(status, 200)
        path = self.folder / "streamed.m4a"
        path.write_bytes(data)
        return server.audio_codec(path)

    def add(self, mode="lossless"):
        answer = self.ok("/sources", {"url": MANIFEST_URL})
        self.ok("/sources/update", {"mode": mode})
        self.assertNotIn(KEY, json.dumps(answer))
        return answer["sources"][0]["id"]

    def offer(self, name="flac", video=VIDEO):
        self.stream(answer_for(video, ("a." + name, name.upper(), False)), video)
        self.route("/a." + name, (200, {}, self.audio[name]))

    def test_flac_plays_as_the_same_song(self):
        self.add()
        self.offer()
        state = self.play()
        self.assertEqual((state["key"], state.get("lossless"), state["contentType"]), ("yt-" + VIDEO, True, "audio/mp4"))
        self.assertEqual((state["track"]["title"], state["lyrics"]["plain"], state["filename"]), ("Song", "la la", "Artist - Song.m4a"))
        self.assertEqual(state["sourceURL"], f"https://music.youtube.com/watch?v={VIDEO}")
        self.assertEqual(self.streamed_codec(state["key"]), "alac")
        whole = self.call(f"/stream/{state['key']}")[2]
        self.assertTrue(cache.is_progressive(self.store.audio_path(self.store.get("hs-" + state["key"]))))
        status, headers, part = self.call(f"/stream/{state['key']}", headers={"Range": "bytes=100-299", "If-Range": state["etag"]})
        self.assertEqual((status, headers["Content-Range"], part), (206, f"bytes 100-299/{len(whole)}", whole[100:300]))
        again = self.play()
        self.assertEqual((again["key"], again["etag"]), (state["key"], state["etag"]), "the same library entry")
        self.assertEqual(len(self.asked()), 1, "a repeat asks for nothing")
        self.assertEqual({h for h, _, _ in StandIn.requests}, {"addon.example.com", "media.example.net"})
        self.assertEqual({p.rsplit("/", 1)[0] for p in self.asked(part="/")}, {f"/u/{KEY}", f"/u/{KEY}/stream"},
                         "no search, metadata or lyrics requests")

    def test_m4a_only(self):
        self.add()
        self.offer("m4a")
        state = self.play()
        self.assertNotIn("lossless", state)
        self.assertEqual(self.streamed_codec(state["key"]), "aac")
        self.assertIsNotNone(self.store.get("hs-" + state["key"]))

    def test_provider_problems_leave_ordinary_playback_alone(self):
        self.add()
        for n, answer in enumerate((as_json({}, 401), as_json({}, 404), as_json({}, 429, Retry_After="60"), as_json({}, 500), (200, {}, b"<html>"),
                                    answer_for(VIDEO, ("nowhere.flac", "FLAC", False)))):
            video = f"broken{n:05d}"
            source = self.sources.items[0]
            source.refused, source.rest_until = False, 0
            self.stream(answer, video)
            state = self.play(video)
            self.assertEqual((state["stage"], state["key"]), ("ready", "yt-" + video))
            self.assertNotIn("lossless", state)
            self.assertEqual(self.streamed_codec(state["key"]), "aac")
            self.assertLess(self.took, 5)
        self.assertEqual(server.LAST_ERROR, {}, "not shown as an error of the computer's")

    def test_a_stalled_source_costs_only_the_short_wait(self):
        release = threading.Event()
        self.addCleanup(release.set)
        self.add("fast")
        self.stream(lambda handler: release.wait(10) and None)
        with mock.patch.dict(http_source.WAITS, fast=0.6):
            state = self.play()
            self.assertEqual(state["stage"], "ready")
            self.assertNotIn("lossless", state)
            self.assertTrue(0.4 < self.took < 3, self.took)
            self.assertEqual(self.streamed_codec(state["key"]), "aac")
            other = self.play(OTHER, lossless=False)  # nothing is held up behind it
            self.assertEqual(other["stage"], "ready")

    def test_fast_start_never_delays_a_song_that_is_ready(self):
        release = threading.Event()
        self.addCleanup(release.set)
        self.play(lossless=False)  # prepared before the tap, as the first search result is
        self.add("fast")
        self.offer()
        audio = StandIn.routes[("media.example.net", "/a.flac")]
        self.route("/a.flac", lambda handler: release.wait(10) and audio)
        state = self.play()
        self.assertEqual((state["stage"], state.get("lossless")), ("ready", None))
        self.assertLess(self.took, 1)
        release.set()
        self.wait_until_idle()
        self.assertTrue(self.play()["lossless"], "finished meanwhile, for this play")

    def test_only_copies_of_a_source_that_is_on(self):
        second = MANIFEST_URL.replace("addon.", "second.")
        StandIn.routes[("second.example.com", f"/u/{KEY}/manifest.json")] = as_json(MANIFEST)
        first = self.add()
        self.ok("/sources", {"url": second})
        self.offer()
        key = self.play()["key"]
        self.assertEqual(self.store.get("hs-" + key)["source"], first)
        self.assertNotIn("source", self.ok(f"/tracks/{key}"))
        self.ok("/sources/update", {"id": first, "enabled": False})
        state = self.play()  # the second source, still on, has no such song
        self.assertNotIn("lossless", state)
        self.assertEqual(self.streamed_codec(key), "aac")
        self.assertEqual(len(self.asked("second.example.com")), 1)
        self.sources.items[1].missing.clear()
        self.route(f"/u/{KEY}/stream/{VIDEO}", answer_for(VIDEO, ("a.flac", "FLAC", False)), "second.example.com")
        self.assertTrue(self.play()["lossless"], "its own copy replaces the first one's")
        self.assertNotEqual(self.store.get("hs-" + key)["source"], first)

    def test_removed_while_its_audio_is_converted(self):
        source = self.add()
        self.offer()
        real_run = server.run_tool

        def run(tool, *args, **kwargs):
            answer = real_run(tool, *args, **kwargs)
            self.ok("/sources/remove", {"id": source})
            return answer
        with mock.patch.object(server, "run_tool", run):
            state = self.play()
            self.wait_until_idle()
        self.assertEqual((state["stage"], state.get("lossless")), ("ready", None))
        self.assertIsNone(self.store.get("hs-yt-" + VIDEO))

    def test_fast_start_has_the_source_copy_next_time(self):
        release = threading.Event()
        self.add("fast")
        self.offer()
        audio = StandIn.routes[("media.example.net", "/a.flac")]
        self.route("/a.flac", lambda handler: release.wait(10) and audio)
        with mock.patch.dict(http_source.WAITS, fast=0.3):
            first = self.play()
            self.assertNotIn("lossless", first)
            self.assertEqual(self.call(f"/stream/{first['key']}")[1]["ETag"], first["etag"])
            release.set()
            self.wait_until_idle()
            self.assertEqual(self.call(f"/stream/{first['key']}")[1]["ETag"], first["etag"], "a song never changes its copy while it plays")
            second = self.play()
        self.assertTrue(second["lossless"])
        rest = self.call(f"/stream/{first['key']}", headers={"Range": "bytes=50-", "If-Range": first["etag"]})
        self.assertEqual((rest[0], rest[1]["ETag"]), (206, first["etag"]), "an older transfer still gets the rest of its own file")
        self.assertEqual(len(self.asked()), 1)

    def test_the_source_can_play_what_youtube_refuses(self):
        self.ordinary_fails = True
        self.add()
        self.offer()
        self.assertEqual(self.play()["stage"], "ready")
        self.stream(as_json({}, 404), OTHER)
        state = self.play(OTHER)
        self.assertEqual((state["stage"], state["code"]), ("failed", "upstream_forbidden"), "both failed: the ordinary error is shown")

    def test_a_pasted_link_gets_its_title_from_the_ordinary_copy(self):
        server.SEEDS.clear()
        self.ordinary_seconds = 0.5
        self.add()
        self.offer()
        state = self.play(url=f"https://youtu.be/{VIDEO}")
        self.assertEqual((state["track"]["title"], state.get("lossless")), ("Song", True))

    def test_not_asked_without_a_reason(self):
        self.offer()
        self.play()
        self.assertEqual(StandIn.requests, [], "no source added")
        source = self.add()
        self.play(lossless=False)  # the iPhone's Lossless setting doesn't allow it on this network
        self.assertEqual(self.asked(), [])
        self.assertEqual(server.look_ahead([]), 0)
        self.play(url="https://open.spotify.com/track/4lAQfuREAHG8IC0PiiigBt")
        self.assertEqual(self.asked(), [], "no video ID is known for this one")
        self.ok("/sources/update", {"id": source, "enabled": False})
        self.play()
        self.assertEqual(self.asked(), [], "turned off")
        self.ok("/sources/update", {"id": source, "enabled": True})
        self.assertTrue(self.play()["lossless"])

    def test_a_matched_spotify_song(self):
        key = "sp-4lAQfuREAHG8IC0PiiigBt"
        server.MATCHES.put(key, {"video": VIDEO, "track": {"title": "Song", "artists": ["Artist"], "duration": SECONDS, "provider": "spotify"}})
        self.add()
        self.offer()
        state = self.play(url="https://open.spotify.com/track/4lAQfuREAHG8IC0PiiigBt")
        self.assertEqual((state["key"], state.get("lossless")), (key, True))

    def test_turned_off_or_removed(self):
        source = self.add()
        self.offer()
        key = self.play()["key"]
        self.ok("/sources/update", {"id": source, "enabled": False})
        self.assertNotIn("lossless", self.play())
        self.assertEqual(self.streamed_codec(key), "aac")
        self.ok("/sources/update", {"id": source, "enabled": True})
        self.assertTrue(self.play()["lossless"])
        self.assertEqual(self.ok("/sources/remove", {"id": source})["sources"], [])
        self.assertIsNone(self.store.get("hs-" + key), "its copies go with it")
        self.assertIsNotNone(self.store.get(key), "the ordinary copy stays")
        self.assertEqual(self.streamed_codec(key), "aac")
        self.assertNotIn("lossless", self.play())
        self.assertEqual(len(self.asked()), 1)
        self.assertEqual(self.call("/sources/remove", {"id": source})[0], 404)

    def test_removed_while_it_is_asked(self):
        release = threading.Event()
        self.addCleanup(release.set)
        source = self.add()
        self.offer()
        audio = StandIn.routes[("media.example.net", "/a.flac")]
        self.route("/a.flac", lambda handler: release.wait(10) and audio)
        self.ok("/resolve", {"url": f"https://music.youtube.com/watch?v={VIDEO}", "lossless": True})
        while not self.asked("media.example.net", "/a.flac"):
            time.sleep(0.02)
        self.ok("/sources/remove", {"id": source})
        release.set()
        self.wait_until_idle()
        self.assertIsNone(self.store.get("hs-yt-" + VIDEO))
        self.assertEqual(self.ok(f"/tracks/yt-{VIDEO}")["stage"], "ready")

    def test_routes(self):
        self.assertEqual(self.ok("/sources"), {"mode": "fast", "sources": []})
        self.assertIn("sources", self.ok("/health")["features"])
        tested = self.ok("/sources/test", {"url": MANIFEST_URL})
        self.assertEqual(tested["manifest"]["name"], "Fixture Audio")
        source = self.ok("/sources", {"url": MANIFEST_URL, "name": "Mine"})["sources"][0]
        self.assertEqual((source["name"], source["role"], source["address"], source["enabled"], source["status"]["state"]),
                         ("Mine", "audio-resolver", "addon.example.com", True, "ok"))
        self.assertEqual(self.ok("/sources/update", {"id": source["id"], "name": "Other"})["sources"][0]["name"], "Other")
        self.assertEqual(self.ok("/sources/test", {"id": source["id"]})["sources"][0]["status"]["state"], "ok")
        for path, body, status in (("/sources", {}, 400), ("/sources", {"url": "http://x.example.com/m.json"}, 400), ("/sources/update", {}, 400),
                                   ("/sources/update", {"mode": "x"}, 400), ("/sources/update", {"id": "nope", "enabled": False}, 404)):
            self.assertEqual(self.call(path, body)[0], status, (path, body))
        with mock.patch.object(server, "TOKEN", "secret-token"):
            self.assertEqual(self.call("/sources")[0], 401)
            self.assertEqual(self.call("/sources", {"url": MANIFEST_URL})[0], 401)


if __name__ == "__main__":
    unittest.main()
