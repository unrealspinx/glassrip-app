"""The optional music folder: scanning real FLAC/ALAC files made with FFmpeg, careful matching, and lossless
copies through /resolve, /tracks and /stream next to the song's ordinary copy. Needs FFmpeg on PATH."""

import hashlib
import json
import shutil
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
import music_folder  # noqa: E402
import server  # noqa: E402

FFMPEG = shutil.which("ffmpeg")


def make_audio(path, seconds, codec, title=None, artist=None, isrc=None):
    cmd = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", f"sine=frequency=440:duration={seconds}",
           "-ac", "2", "-c:a", codec]
    for key, value in (("title", title), ("artist", artist), ("ISRC", isrc)):
        if value:
            cmd += ["-metadata", f"{key}={value}"]
    subprocess.run(cmd + [str(path)], check=True)
    return path


@unittest.skipUnless(FFMPEG, "FFmpeg is not installed")
class Scanning(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        root = Path(cls.tmp.name)
        (root / "Album").mkdir()
        make_audio(root / "Album" / "01 Song.flac", 6, "flac", "Song", "Artist", "USABC1234567")
        make_audio(root / "Album" / "02 Other.m4a", 5, "alac", "Other (Live)", "Artist feat. Guest")
        make_audio(root / "lossy.m4a", 5, "aac", "Lossy", "Artist")
        (root / "notes.txt").write_text("not audio")
        cls.folder = music_folder.MusicFolder(root)
        cls.folder.start_scan()
        for _ in range(200):
            if not cls.folder.status()["scanning"]:
                break
            time.sleep(0.05)

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def test_finds_only_lossless_files(self):
        titles = sorted((e["title"], e["codec"]) for e in self.folder.entries)
        self.assertEqual(titles, [("Other (Live)", "alac"), ("Song", "flac")])
        song = next(e for e in self.folder.entries if e["title"] == "Song")
        self.assertEqual((song["bits"], song["rate"], song["isrc"]), (16, 44100, "USABC1234567"))
        self.assertAlmostEqual(song["duration"], 6, delta=0.1)
        self.assertEqual(music_folder.describe(song), "FLAC 16-bit / 44.1 kHz")
        self.assertEqual(self.folder.status()["tracks"], 2)

    def test_matching_is_careful(self):
        find = self.folder.find
        self.assertEqual(find({"title": "Song", "artists": ["Artist"], "duration": 7})["title"], "Song")
        self.assertEqual(find({"title": "Song (feat. Someone)", "artists": ["Artist", "Someone"], "duration": 6})["title"], "Song")
        self.assertEqual(find({"title": "Whatever", "artists": ["Nobody"], "isrc": "usabc1234567"})["title"], "Song")
        self.assertIsNone(find({"title": "Song", "artists": ["Artist"], "isrc": "USXYZ0000000", "duration": 6}))
        self.assertIsNone(find({"title": "Song", "artists": ["Artist"], "duration": 12}))  # another length
        self.assertIsNone(find({"title": "Song", "artists": ["Someone Else"], "duration": 6}))
        self.assertIsNone(find({"title": "Song (Remix)", "artists": ["Artist"], "duration": 6}))
        self.assertIsNone(find({"title": "Other", "artists": ["Artist"], "duration": 5}))  # the file is live
        self.assertEqual(find({"title": "Other (Live)", "artists": ["Guest"], "duration": 5})["codec"], "alac")
        self.assertIsNone(find({"title": "Lossy", "artists": ["Artist"], "duration": 5}))
        self.assertIsNone(find(None))

    def test_missing_folder_is_reported(self):
        folder = music_folder.MusicFolder(Path(self.tmp.name) / "nope")
        folder.start_scan()
        for _ in range(100):
            if not folder.status()["scanning"]:
                break
            time.sleep(0.02)
        self.assertIn("doesn't exist", folder.status()["error"])
        self.assertFalse(music_folder.MusicFolder(None).enabled)


@unittest.skipUnless(FFMPEG, "FFmpeg is not installed")
class LosslessHTTP(unittest.TestCase):
    KEY = "yt-dQw4w9WgXcQ"

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        root = Path(cls.tmp.name)
        cls.music = root / "music"
        cls.music.mkdir()
        cls.flac = make_audio(cls.music / "Artist - Song.flac", 8, "flac", "Song", "Artist")
        cls.flac_hash = hashlib.sha256(cls.flac.read_bytes()).hexdigest()
        cls.ordinary = make_audio(root / "ordinary.m4a", 8, "aac")
        cls.store = cache.Cache(root / "cache", 10**9)
        cls.folder = music_folder.MusicFolder(cls.music)
        real_fetch = server.fetch_track

        def fetch(tool, url, workdir, on_stage=lambda s: None, key=None):
            if tool == "local":
                return real_fetch(tool, url, workdir, on_stage, key)
            path = Path(workdir) / "track.m4a"
            shutil.copy(cls.ordinary, path)
            return path, {"title": "Song", "artists": ["Artist"]}, {"plain": None}, None, "Artist - Song.m4a"

        details = ({"title": "Song", "artists": ["Artist"], "album": "Album", "duration": 8},
                   {"plain": "la la", "synced": None, "source": "test"}, None)
        cls.patches = [mock.patch.object(server, "CACHE", cls.store), mock.patch.object(server, "MUSIC", cls.folder),
                       mock.patch.object(server, "fetch_track", fetch),
                       mock.patch.object(server, "look_up_details", lambda track: details),
                       mock.patch.object(server, "MOTIONS", server.OrderedDict()),
                       mock.patch.object(server, "find_motion", lambda track: None)]
        for p in cls.patches:
            p.start()
        cls.folder.start_scan()
        for _ in range(200):
            if not cls.folder.status()["scanning"]:
                break
            time.sleep(0.05)
        server.remember_seed(cls.KEY, {"title": "Song", "artists": ["Artist"], "duration": 8})
        cls.httpd = server.Server(("127.0.0.1", 0), server.Handler)
        threading.Thread(target=cls.httpd.serve_forever, daemon=True).start()
        cls.base = f"http://127.0.0.1:{cls.httpd.server_address[1]}"

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()
        for p in cls.patches:
            p.stop()
        with server.STATE_LOCK:
            server.LOSSLESS.clear()
            server.SEEDS.pop(cls.KEY, None)
        cls.tmp.cleanup()

    def call(self, path, body=None, headers=None):
        data = json.dumps(body).encode() if body is not None else None
        request = urllib.request.Request(self.base + path, data=data, headers={"Content-Type": "application/json", **(headers or {})})
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        try:
            with opener.open(request, timeout=60) as r:
                return r.status, r.headers, r.read()
        except urllib.error.HTTPError as e:
            return e.code, e.headers, e.read()

    def play(self, lossless):
        status, _, body = self.call("/resolve", {"url": "https://youtu.be/dQw4w9WgXcQ", "lossless": lossless})
        self.assertEqual(status, 200, body)
        for _ in range(300):
            state = json.loads(self.call(f"/tracks/{self.KEY}?wait=2")[2])
            if state["stage"] in ("ready", "failed"):
                return state
            time.sleep(0.05)
        self.fail("never ready")

    def codec_of_stream(self):
        status, headers, body = self.call(f"/stream/{self.KEY}")
        self.assertEqual(status, 200)
        path = Path(self.tmp.name) / "streamed.m4a"
        path.write_bytes(body)
        return server.audio_codec(path), headers["ETag"]

    def test_1_lossless_then_ordinary_then_lossless_again(self):
        state = self.play(True)
        self.assertEqual((state["stage"], state["key"], state.get("lossless")), ("ready", self.KEY, True))
        self.assertTrue(state["filename"].endswith(".m4a"))
        self.assertEqual(state["lyrics"]["plain"], "la la")
        codec, lossless_etag = self.codec_of_stream()
        self.assertEqual(codec, "alac")
        status, headers, body = self.call(f"/stream/{self.KEY}", headers={"Range": "bytes=0-99"})
        self.assertEqual((status, len(body)), (206, 100))
        self.assertEqual(hashlib.sha256(self.flac.read_bytes()).hexdigest(), self.flac_hash)  # only read

        state = self.play(False)  # e.g. on cellular with Wi-Fi Only: the ordinary copy, under the same key
        self.assertEqual((state["stage"], state["key"]), ("ready", self.KEY))
        self.assertNotIn("lossless", state)
        codec, etag = self.codec_of_stream()
        self.assertEqual(codec, "aac")
        self.assertNotEqual(etag, lossless_etag)

        state = self.play(True)  # both copies stay prepared; the lossless one is ready at once
        self.assertTrue(state.get("lossless"))
        self.assertEqual(self.codec_of_stream()[0], "alac")
        self.assertTrue(self.store.get("ll-" + self.KEY) and self.store.get(self.KEY))
        health = json.loads(self.call("/health")[2])
        self.assertEqual(health["musicFolder"]["tracks"], 1)
        self.assertIn("lossless", health["features"])

    def test_2_no_matching_file_plays_as_usual(self):
        server.remember_seed("yt-aaaaaaaaaaa", {"title": "Another Song", "artists": ["Artist"], "duration": 8})
        status, _, body = self.call("/resolve", {"url": "https://youtu.be/aaaaaaaaaaa", "lossless": True})
        self.assertEqual(status, 200)
        self.assertNotIn("lossless", json.loads(body))
        self.assertIsNone(server.lossless_for("yt-aaaaaaaaaaa"))

    def test_3_a_failed_lossless_copy_falls_back(self):
        server.remember_seed("yt-bbbbbbbbbbb", {"title": "Gone", "artists": ["Artist"], "duration": 8})
        with self.folder.lock:
            self.folder.entries.append({"path": str(self.music / "gone.flac"), "title": "Gone", "artist": "Artist",
                                        "album": None, "isrc": None, "duration": 8.0, "codec": "flac", "bits": 16, "rate": 44100})
        status, _, _ = self.call("/resolve", {"url": "https://youtu.be/bbbbbbbbbbb", "lossless": True})
        self.assertEqual(status, 200)
        for _ in range(300):
            state = json.loads(self.call("/tracks/yt-bbbbbbbbbbb?wait=2")[2])
            if state["stage"] == "ready":
                break
            time.sleep(0.05)
        self.assertEqual(state["stage"], "ready")
        self.assertNotIn("lossless", state)
        self.assertIsNone(server.lossless_for("yt-bbbbbbbbbbb"))

    def test_4_rescan_is_local_only_route(self):
        status, _, body = self.call("/music/rescan", {})
        self.assertEqual(status, 200)
        self.assertTrue(json.loads(body)["enabled"])


if __name__ == "__main__":
    unittest.main()
