"""Offline tests for streaming: track keys, byte ranges, faststart, the prepared-audio cache and the HTTP routes."""

import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import cache  # noqa: E402
import server  # noqa: E402


def box(kind, payload):
    return struct.pack(">I4s", 8 + len(payload), kind) + payload


def fake_mp4(audio=b"A" * 3000 + b"B" * 3000):
    """ftyp, mdat, then moov with one stco table pointing at two chunks inside mdat, like FFmpeg's default layout."""
    ftyp = box(b"ftyp", b"M4A \x00\x00\x02\x00isomiso2")
    mdat_start = len(ftyp)
    offsets = [mdat_start + 8, mdat_start + 8 + 3000]
    stco = box(b"stco", struct.pack(">II", 0, len(offsets)) + b"".join(struct.pack(">I", o) for o in offsets))
    moov = box(b"moov", box(b"mvhd", b"\x00" * 20) + box(b"trak", box(b"mdia", box(b"minf", box(b"stbl", stco))))
               + box(b"udta", b"tags stay the same"))
    return ftyp + box(b"mdat", audio) + moov, audio


def chunk_offsets(data):
    at = data.index(b"stco") + 4 + 4
    count = struct.unpack_from(">I", data, at)[0]
    return [struct.unpack_from(">I", data, at + 4 + 4 * i)[0] for i in range(count)]


class Keys(unittest.TestCase):
    def test_same_video_same_key(self):
        urls = ["https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=RD1&t=30", "https://music.youtube.com/watch?v=dQw4w9WgXcQ",
                "https://youtu.be/dQw4w9WgXcQ?si=abc", "https://m.youtube.com/shorts/dQw4w9WgXcQ"]
        self.assertEqual({cache.track_key("yt-dlp", u) for u in urls}, {"yt-dQw4w9WgXcQ"})

    def test_case_matters_and_spotify(self):
        self.assertNotEqual(cache.track_key("yt-dlp", "https://youtu.be/dQw4w9WgXcQ"),
                            cache.track_key("yt-dlp", "https://youtu.be/DQW4W9WGXCQ"))
        key = cache.track_key("spotdl", "https://open.spotify.com/track/4lAQfuREAHG8IC0PiiigBt")
        self.assertEqual(key, "sp-4lAQfuREAHG8IC0PiiigBt")
        self.assertTrue(cache.KEY.match(key))

    def test_fallback_hash_ignores_tracking(self):
        a = cache.track_key("yt-dlp", "https://www.youtube.com/watch?v=short&utm_source=x")
        b = cache.track_key("yt-dlp", "https://www.youtube.com/watch?v=short")
        self.assertEqual(a, b)
        self.assertTrue(a.startswith("url-") and cache.KEY.match(a))

    def test_shared_cases_match_the_app(self):
        """Tests/TrackIDTests/cases.json is also checked by the app's TrackID tests."""
        cases = json.loads((Path(__file__).resolve().parents[2] / "Tests" / "TrackIDTests" / "cases.json").read_text())
        for link, expected in cases:
            try:
                tool, url = server.classify(link)
            except ValueError:
                self.assertIsNone(expected, link)
                continue
            key = cache.track_key(tool, url) if tool != "tidal" else None
            if expected is None:
                self.assertFalse(key and key.startswith(("yt-", "sp-")), f"{link} -> {key}")
            else:
                self.assertEqual(key, expected, link)

    def test_keys_cannot_escape(self):
        for bad in ["../etc", "yt-..%2F..%2Fabc", "yt-abc/../../x", "sp-", "yt-dQw4w9WgXcQ/x"]:
            self.assertIsNone(cache.KEY.match(bad), bad)


class Ranges(unittest.TestCase):
    def test_ranges(self):
        self.assertIsNone(cache.parse_range(None, 100))
        self.assertEqual(cache.parse_range("bytes=0-", 100), (0, 99))
        self.assertEqual(cache.parse_range("bytes=10-19", 100), (10, 19))
        self.assertEqual(cache.parse_range("bytes=90-500", 100), (90, 99))
        self.assertEqual(cache.parse_range("bytes=-30", 100), (70, 99))
        self.assertEqual(cache.parse_range("bytes=-500", 100), (0, 99))
        self.assertIsNone(cache.parse_range("bytes=5-1", 100))         # invalid: ignored
        self.assertIsNone(cache.parse_range("bytes=0-1,5-9", 100))     # several ranges: whole file
        self.assertIsNone(cache.parse_range("items=0-1", 100))
        for bad in ("bytes=100-", "bytes=500-600", "bytes=-0"):
            with self.assertRaises(cache.Unsatisfiable):
                cache.parse_range(bad, 100)


class Faststart(unittest.TestCase):
    def test_moves_moov_and_fixes_offsets(self):
        data, audio = fake_mp4()
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "a.m4a"
            path.write_bytes(data)
            self.assertFalse(cache.is_progressive(path))
            self.assertTrue(cache.faststart(path))
            out = path.read_bytes()
            self.assertTrue(cache.is_progressive(path))
            self.assertEqual(len(out), len(data))
            self.assertIn(b"tags stay the same", out)
            first, second = chunk_offsets(out)
            self.assertEqual(out[first:first + 3000], b"A" * 3000)
            self.assertEqual(out[second:second + 3000], b"B" * 3000)
            self.assertFalse(cache.faststart(path), "a second run changes nothing")

    @unittest.skipUnless(shutil.which("ffmpeg"), "needs FFmpeg")
    def test_real_m4a_with_tags_decodes_identically(self):
        from mutagen.mp4 import MP4, MP4Cover, MP4FreeForm
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "tone.m4a"
            subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "sine=frequency=440:duration=20",
                            "-c:a", "aac", "-b:a", "128k", str(path)], check=True)
            tags = MP4(path)
            tags["\xa9nam"], tags["\xa9lyr"] = ["Tone"], ["invented words"]
            tags["covr"] = [MP4Cover(b"\xff\xd8\xff" + b"0" * 2000, imageformat=MP4Cover.FORMAT_JPEG)]
            tags["----:com.apple.iTunes:ISRC"] = [MP4FreeForm(b"XX0000000000")]
            tags.save()

            def decoded(p):
                return subprocess.run(["ffmpeg", "-v", "error", "-i", str(p), "-map", "0:a", "-f", "md5", "-"],
                                      capture_output=True, text=True, check=True).stdout.strip()
            before = decoded(path)
            self.assertFalse(cache.is_progressive(path), "FFmpeg puts moov last by default")
            self.assertTrue(cache.faststart(path))
            self.assertTrue(cache.is_progressive(path))
            self.assertEqual(decoded(path), before)
            after = MP4(path)
            self.assertEqual((after["\xa9nam"], after["\xa9lyr"]), (["Tone"], ["invented words"]))
            self.assertEqual(bytes(after["----:com.apple.iTunes:ISRC"][0]), b"XX0000000000")
            # The first 30% of the file already plays: a progressive player can start early.
            head = Path(tmp) / "head.m4a"
            head.write_bytes(path.read_bytes()[: int(path.stat().st_size * 0.3)])
            probe = subprocess.run(["ffmpeg", "-v", "quiet", "-i", str(head), "-map", "0:a", "-f", "s16le", "-"], capture_output=True)
            self.assertGreater(len(probe.stdout), 44100 * 2 * 3, "at least 3 seconds decoded from the first 30%")


class CacheFolder(unittest.TestCase):
    def test_put_get_evict_clear(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = cache.Cache(Path(tmp) / "c", limit_bytes=25_000)
            source = Path(tmp) / "src.m4a"
            for n, key in enumerate(["yt-aaaaaaaaaaa", "yt-AAAAAAAAAAA", "yt-bbbbbbbbbbb"]):
                source.write_bytes(bytes([n]) * 10_000)
                meta = store.put(key, source, {"filename": f"{n}.m4a"})
                self.assertEqual(store.get(key)["etag"], meta["etag"])
                time.sleep(0.02)
            self.assertNotEqual(store.stem("yt-aaaaaaaaaaa").lower(), store.stem("yt-AAAAAAAAAAA").lower())
            store.touch("yt-aaaaaaaaaaa")  # most recently used now
            self.assertEqual(store.evict(), 1)
            self.assertIsNone(store.get("yt-AAAAAAAAAAA"), "the least recently used track goes first")
            self.assertIsNotNone(store.get("yt-aaaaaaaaaaa"))
            self.assertEqual(store.clear(in_use={"yt-bbbbbbbbbbb"}), (1, 1))
            self.assertIsNotNone(store.get("yt-bbbbbbbbbbb"))

    def test_incomplete_entries_are_not_cached(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = cache.Cache(tmp, 10**9)
            (Path(tmp) / f"{store.stem('yt-ccccccccccc')}.m4a").write_bytes(b"partial")  # no JSON: not ready
            self.assertIsNone(store.get("yt-ccccccccccc"))
            Path(tmp, "x.m4a.tmp").write_bytes(b"leftover")
            store.clean_temp()
            self.assertFalse(Path(tmp, "x.m4a.tmp").exists())


class StreamingHTTP(unittest.TestCase):
    """The real handler with a temporary cache and a fake preparation step."""

    KEY = "yt-dQw4w9WgXcQ"

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.store = cache.Cache(Path(cls.tmp.name) / "cache", 10**9)
        cls.audio, _ = fake_mp4(os.urandom(200_000))
        cls.gate = threading.Event()

        def fake_fetch(tool, url, workdir, on_stage=lambda s: None, key=None):
            on_stage("downloading")
            if "fail" in url or "FAILFAILFAI" in url:
                raise server.Failure(502, "upstream_forbidden", "YouTube refused the audio download (HTTP 403).")
            cls.gate.wait(10)
            on_stage("metadata")
            path = Path(workdir) / "Artist - Song.m4a"
            path.write_bytes(cls.audio)
            return path, {"title": "Song", "artists": ["Artist"]}, {"plain": None}, None, "Artist - Song.m4a"

        cls.patches = [mock.patch.object(server, "CACHE", cls.store), mock.patch.object(server, "fetch_track", fake_fetch),
                       mock.patch.object(server, "MOTIONS", server.OrderedDict()),  # other classes play the same song ID
                       mock.patch.object(server, "find_motion", lambda track: b"MP4-clip" if track.get("title") == "Song" else None),
                       mock.patch.object(server, "search", lambda q, n: ([server.result(
                           "dQw4w9WgXcQ", "Song", ["Artist"], 212, "youtube-music", "https://music.youtube.com/watch?v=dQw4w9WgXcQ")],
                           "youtube-music"))]
        for p in cls.patches:
            p.start()
        cls.httpd = server.Server(("127.0.0.1", 0), server.Handler)
        threading.Thread(target=cls.httpd.serve_forever, daemon=True).start()
        cls.base = f"http://127.0.0.1:{cls.httpd.server_address[1]}"

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()
        for p in cls.patches:
            p.stop()
        cls.tmp.cleanup()

    def call(self, path, body=None, method=None, headers=None):
        data = json.dumps(body).encode() if body is not None else None
        request = urllib.request.Request(self.base + path, data=data, method=method,
                                         headers={"Content-Type": "application/json", **(headers or {})})
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        try:
            with opener.open(request, timeout=30) as r:
                return r.status, r.headers, r.read()
        except urllib.error.HTTPError as e:
            return e.code, e.headers, e.read()

    def test_8a_motion_is_pending_while_the_song_is_still_being_prepared(self):
        key = "yt-bbbbbbbbbbb"
        with server.STATE_LOCK:
            server.PREP[key] = {"key": key, "stage": "downloading"}
        try:
            self.assertEqual(self.call(f"/tracks/{key}/motion")[0], 202)
            with server.STATE_LOCK:
                server.PREP[key]["stage"] = "failed"
            self.assertEqual(self.call(f"/tracks/{key}/motion")[0], 404)
        finally:
            with server.STATE_LOCK:
                server.PREP.pop(key, None)

    def test_8b_album_motion_is_apple_music_only(self):
        with server.STATE_LOCK:
            server.ALBUM_MOTIONS.clear()
        asked = []

        def apple(track):
            asked.append(track)
            return b"APPLE-clip"

        with mock.patch.object(server.media, "apple_motion", apple), \
             mock.patch.object(server.media, "spotify_canvas", side_effect=AssertionError("canvas must not be used")), \
             mock.patch.object(server.shutil, "which", return_value="ffmpeg"):
            for _ in range(100):
                status, headers, body = self.call("/album/motion?album=Late%20Registration&artist=Kanye%20West")
                if status != 202:
                    break
                time.sleep(0.05)
        self.assertEqual((status, headers["Content-Type"], body), (200, "video/mp4", b"APPLE-clip"))
        self.assertEqual(asked, [{"album": "Late Registration", "artists": ["Kanye West"]}])
        self.assertEqual(self.call("/album/motion?album=Only")[0], 400)

    def test_8_animated_artwork_for_a_streamed_track(self):
        self.prepare()
        for _ in range(100):
            status, headers, body = self.call(f"/tracks/{self.KEY}/motion")
            if status != 202:
                break
            time.sleep(0.05)
        self.assertEqual((status, headers["Content-Type"], body), (200, "video/mp4", b"MP4-clip"))
        self.assertEqual(self.call("/tracks/yt-aaaaaaaaaaa/motion")[0], 404)
        with server.STATE_LOCK:
            server.MOTIONS.clear()  # as after a restart: the cached track still gets its clip
        self.assertEqual(self.call(f"/tracks/{self.KEY}/motion")[0], 202)
        for _ in range(100):
            if self.call(f"/tracks/{self.KEY}/motion")[0] == 200:
                break
            time.sleep(0.05)
        self.assertEqual(self.call(f"/tracks/{self.KEY}/motion")[0], 200)
        self.assertEqual(self.call("/tracks/../motion")[0], 404)

    def test_9_clear_cache_from_this_computer(self):
        self.prepare()
        status, _, body = self.call("/cache/clear", {})
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"removed": 1, "skipped": 0})
        self.assertIsNone(self.store.get(self.KEY))
        self.assertEqual(self.call(f"/stream/{self.KEY}")[0], 404)

    def prepare(self):
        self.gate.set()
        status, _, body = self.call("/resolve", {"url": "https://youtu.be/dQw4w9WgXcQ"})
        self.assertEqual(status, 200)
        for _ in range(100):
            state = json.loads(self.call(f"/tracks/{self.KEY}")[2])
            if state["stage"] == "ready":
                return state
            time.sleep(0.05)
        self.fail(f"never became ready: {state}")

    def test_1_resolve_stages_then_ready(self):
        self.gate.clear()
        status, _, body = self.call("/resolve", {"url": "https://music.youtube.com/watch?v=dQw4w9WgXcQ"})
        first = json.loads(body)
        self.assertEqual((status, first["key"]), (200, self.KEY))
        self.assertIn(first["stage"], ("queued", "downloading"))
        again = json.loads(self.call("/resolve", {"url": "https://youtu.be/dQw4w9WgXcQ"})[2])
        self.assertIn(again["stage"], ("queued", "downloading"), "a second resolve joins the same preparation")
        self.assertEqual(self.call(f"/stream/{self.KEY}")[0], 404, "nothing streams before it is ready")
        state = self.prepare()
        self.assertEqual((state["track"]["title"], state["size"], state["filename"]), ("Song", len(self.audio), "Artist - Song.m4a"))
        self.assertTrue(cache.is_progressive(self.store.audio_path(self.store.get(self.KEY))), "published file is faststart")

    def test_2_full_head_and_ranges(self):
        self.prepare()
        progressive = self.store.audio_path(self.store.get(self.KEY)).read_bytes()
        status, headers, body = self.call(f"/stream/{self.KEY}")
        self.assertEqual((status, headers["Accept-Ranges"], int(headers["Content-Length"])), (200, "bytes", len(progressive)))
        self.assertEqual((headers["Content-Type"], body), ("audio/mp4", progressive))
        status, headers, body = self.call(f"/stream/{self.KEY}", method="HEAD")
        self.assertEqual((status, body, int(headers["Content-Length"])), (200, b"", len(progressive)))
        status, headers, body = self.call(f"/stream/{self.KEY}", headers={"Range": "bytes=100-199"})
        self.assertEqual((status, headers["Content-Range"], body), (206, f"bytes 100-199/{len(progressive)}", progressive[100:200]))
        status, headers, body = self.call(f"/stream/{self.KEY}", headers={"Range": "bytes=-10"})
        self.assertEqual((status, body), (206, progressive[-10:]))
        status, headers, body = self.call(f"/stream/{self.KEY}", headers={"Range": f"bytes={len(progressive)}-"})
        self.assertEqual((status, headers["Content-Range"]), (416, f"bytes */{len(progressive)}"))
        etag = headers.get("ETag") or self.store.get(self.KEY)["etag"]
        status, _, body = self.call(f"/stream/{self.KEY}", headers={"Range": "bytes=5-", "If-Range": etag})
        self.assertEqual((status, body), (206, progressive[5:]))
        status, _, body = self.call(f"/stream/{self.KEY}", headers={"Range": "bytes=5-", "If-Range": '"other"'})
        self.assertEqual((status, body), (200, progressive), "a changed file is sent whole")

    def test_3_missing_bad_keys_and_tokens(self):
        self.assertEqual(json.loads(self.call("/stream/yt-zzzzzzzzzzz")[2])["code"], "not_prepared")
        self.assertEqual(self.call("/stream/yt-zzzzzzzzzzz", method="HEAD")[0], 404)
        self.assertEqual(self.call("/stream/..%2F..%2Fsecret")[0], 404)
        self.assertEqual(self.call("/tracks/nonsense")[0], 404)
        with mock.patch.object(server, "TOKEN", "s3cret"):
            for path, method in (("/stream/" + self.KEY, None), ("/stream/" + self.KEY, "HEAD"), ("/search?q=x", None),
                                 ("/tracks/" + self.KEY, None)):
                status, _, body = self.call(path, method=method, headers={"X-GlassRip-Token": "wrong"})
                self.assertEqual(status, 401, path)
            self.assertEqual(self.call("/resolve", {"url": "https://youtu.be/dQw4w9WgXcQ"},
                                       headers={"X-GlassRip-Token": "wrong"})[0], 401)

    def test_4_failure_is_reported_and_retried(self):
        status, _, body = self.call("/resolve", {"url": "https://youtu.be/FAILFAILFAI"})
        key = json.loads(body)["key"]
        for _ in range(100):
            state = json.loads(self.call(f"/tracks/{key}")[2])
            if state["stage"] == "failed":
                break
            time.sleep(0.05)
        self.assertEqual((state["stage"], state["code"]), ("failed", "upstream_forbidden"))
        self.assertIn(json.loads(self.call("/resolve", {"url": "https://youtu.be/FAILFAILFAI"})[2])["stage"],
                      ("queued", "downloading", "failed"))

    def test_5_search_tidal_and_health(self):
        with mock.patch.object(server, "LOOKAHEAD", 0), mock.patch.object(server, "PREPARE_TOP", False):  # stays offline
            found = json.loads(self.call("/search?q=song")[2])
        self.assertEqual((found["results"][0]["key"], found["results"][0]["artwork"]), (self.KEY, f"art/{self.KEY}"))
        self.assertEqual(self.call("/search?q=")[0], 400)
        self.assertEqual(json.loads(self.call("/resolve", {"url": "https://tidal.com/browse/track/1"})[2])["code"],
                         "tidal_unsupported")
        info = json.loads(self.call("/health")[2])
        self.assertTrue({"search", "resolve", "stream"} <= set(info["features"]))
        self.assertIn("cache", info)

    def test_6_disconnect_mid_stream_is_harmless(self):
        self.prepare()
        import socket
        with socket.create_connection(("127.0.0.1", self.httpd.server_address[1])) as s:
            s.sendall(f"GET /stream/{self.KEY} HTTP/1.0\r\n\r\n".encode())
            s.recv(1000)
        self.assertEqual(self.call(f"/stream/{self.KEY}", headers={"Range": "bytes=0-9"})[0], 206)
        for _ in range(50):  # the server notices the closed connection on its next write
            if not server.streaming_keys():
                break
            time.sleep(0.1)
        self.assertEqual(server.streaming_keys(), set(), "the stream count goes back to zero")


if __name__ == "__main__":
    unittest.main()
