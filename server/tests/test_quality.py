"""Audio quality read from the files themselves: small real files made with FFmpeg (noise, so 24-bit files really
use 24 bits), read by mutagen and by FFprobe, which must agree; the classification and the exact text the app
shows; a FLAC -> ALAC copy that keeps every bit; and audioQuality through /resolve and /tracks, for new copies and
copies prepared before it existed. Needs FFmpeg and FFprobe."""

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
import http_source  # noqa: E402
import music_folder  # noqa: E402
import quality  # noqa: E402
import server  # noqa: E402

TOOLS = shutil.which("ffmpeg") and shutil.which("ffprobe")


def make(path, rate, *codec, seconds=1, channels=2, title=None, artist=None):
    """Pink noise, so the low bits of a 24-bit file aren't empty."""
    cmd = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
           "-i", f"anoisesrc=color=pink:amplitude=0.2:seed=7:sample_rate={rate}:duration={seconds}",
           "-ac", str(channels), *codec]
    for key, value in (("title", title), ("artist", artist)):
        if value:
            cmd += ["-metadata", f"{key}={value}"]
    subprocess.run(cmd + [str(path)], check=True)
    return path


def pcm_md5(path):
    """MD5 of the decoded samples as 32-bit PCM, to compare audio regardless of codec."""
    out = subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-i", str(path), "-map", "0:a:0",
                          "-c:a", "pcm_s32le", "-f", "md5", "-"], capture_output=True, text=True, check=True).stdout
    return out.strip()


FLAC16 = ("-c:a", "flac", "-sample_fmt", "s16")
FLAC24 = ("-c:a", "flac", "-sample_fmt", "s32", "-bits_per_raw_sample", "24")


@unittest.skipUnless(TOOLS, "FFmpeg and FFprobe are not installed")
class RealFiles(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        root = Path(cls.tmp.name)
        cls.files = {
            "flac16_44": make(root / "a.flac", 44100, *FLAC16),
            "flac24_44": make(root / "b.flac", 44100, *FLAC24),
            "flac24_48": make(root / "c.flac", 48000, *FLAC24),
            "flac24_192": make(root / "d.flac", 192000, *FLAC24, channels=1),
            "alac16_44": make(root / "e.m4a", 44100, "-c:a", "alac", "-sample_fmt", "s16p"),
            "alac24_96": make(root / "f.m4a", 96000, "-c:a", "alac", "-sample_fmt", "s32p"),
            "aac": make(root / "g.m4a", 44100, "-c:a", "aac", "-b:a", "128k"),
            "aac96": make(root / "h.m4a", 96000, "-c:a", "aac", "-b:a", "256k"),
            "opus": make(root / "i.m4a", 48000, "-c:a", "libopus", "-b:a", "96k", "-f", "mp4"),
            "flac_in_mp4": make(root / "j.m4a", 96000, *FLAC24, "-f", "mp4"),
        }
        (root / "text.m4a").write_text("not audio")
        cls.files["invalid"] = root / "text.m4a"
        cls.found = {name: quality.inspect(path) for name, path in cls.files.items()}  # mutagen, as the server does
        cls.probed = {name: quality.probe(path) for name, path in cls.files.items()}  # FFprobe

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def check(self, name, classification, codec, depth, rate, label, spoken=None, container="m4a", evidence="mutagen"):
        found = self.found[name]
        self.assertEqual((found["classification"], found["codec"], found["bitDepth"], found["sampleRate"],
                          found["container"], found["label"], found["evidence"]),
                         (classification, codec, depth, rate, container, label, evidence), name)
        self.assertEqual(found["lossless"], classification in ("lossless", "hires"))
        if spoken:
            self.assertEqual(found["spokenLabel"], spoken)

    def test_flac(self):
        self.check("flac16_44", "lossless", "flac", 16, 44100, "Lossless · 16-bit/44.1 kHz",
                   "Lossless, 16-bit, 44.1 kilohertz", container="flac")
        self.check("flac24_44", "hires", "flac", 24, 44100, "Hi-Res Lossless · 24-bit/44.1 kHz", container="flac")
        self.check("flac24_48", "hires", "flac", 24, 48000, "Hi-Res Lossless · 24-bit/48 kHz", container="flac")
        self.check("flac24_192", "hires", "flac", 24, 192000, "Hi-Res Lossless · 24-bit/192 kHz",
                   "Hi-Res Lossless, 24-bit, 192 kilohertz", container="flac")
        self.assertEqual((self.found["flac24_192"]["channels"], self.found["flac16_44"]["channels"]), (1, 2))
        self.assertEqual(self.found["flac24_44"]["badge"], "Hi-Res Lossless")
        self.assertEqual(self.found["flac24_44"]["detail"], "24-bit/44.1 kHz")
        self.check("flac_in_mp4", "hires", "flac", 24, 96000, "Hi-Res Lossless · 24-bit/96 kHz", evidence="ffprobe")

    def test_alac(self):
        self.check("alac16_44", "lossless", "alac", 16, 44100, "Lossless · 16-bit/44.1 kHz")
        self.check("alac24_96", "hires", "alac", 24, 96000, "Hi-Res Lossless · 24-bit/96 kHz",
                   "Hi-Res Lossless, 24-bit, 96 kilohertz")
        self.assertGreater(self.probed["alac24_96"]["bitrate"], 0)  # FFprobe measures it for ALAC in M4A,
        self.assertIsNone(self.found["alac24_96"]["bitrate"])  # mutagen only knows the nominal rate: left out

    def test_compressed_is_never_lossless(self):
        self.check("aac", "compressed", "aac", None, 44100, "AAC")
        self.check("aac96", "compressed", "aac", None, 96000, "AAC")  # a high sample rate doesn't make it Hi-Res
        self.check("opus", "compressed", "opus", None, 48000, "Opus")
        self.assertIsNone(self.found["aac"]["badge"])
        self.assertGreater(self.found["aac96"]["bitrate"], 100000)  # a high bitrate doesn't either

    def test_both_readers_agree(self):
        fields = ("classification", "codec", "container", "bitDepth", "sampleRate", "channels", "label", "spokenLabel")
        for name in self.files:
            if name != "invalid":
                self.assertEqual({k: self.found[name][k] for k in fields}, {k: self.probed[name][k] for k in fields}, name)
                if name != "flac_in_mp4":  # read by FFprobe either way
                    self.assertEqual((self.found[name]["evidence"], self.probed[name]["evidence"]), ("mutagen", "ffprobe"))

    def test_invalid_and_missing_are_unknown(self):
        self.check("invalid", "unknown", None, None, None, None, container=None, evidence="ffprobe")  # mutagen: not audio
        missing = quality.inspect(Path(self.tmp.name) / "missing.flac")
        self.assertEqual((missing["classification"], missing["label"], missing["lossless"]), ("unknown", None, False))
        with mock.patch.object(quality.shutil, "which", return_value=None):
            self.assertIsNone(quality.probe(self.files["aac"]))  # no FFprobe: can't know for now, tried again later
            self.assertIsNone(quality.inspect(self.files["invalid"]))
            self.assertEqual(quality.inspect(self.files["aac"])["label"], "AAC")  # headers need no FFprobe

    def test_flac_to_alac_keeps_every_bit(self):
        """The same FFmpeg arguments the music folder and sources use for their ALAC copies."""
        for name in ("flac24_192", "flac16_44"):
            source = self.files[name]
            target = Path(self.tmp.name) / f"{name}.m4a"
            subprocess.run(["ffmpeg", "-hide_banner", "-nostdin", "-loglevel", "error", "-y", "-i", str(source),
                            "-map", "0:a:0", "-vn", "-c:a", "alac", "-map_metadata", "-1", "-movflags", "+faststart",
                            str(target)], check=True)
            output = quality.combine(quality.inspect(target), self.found[name])
            self.assertEqual(quality.probe(target)["bitDepth"], output["bitDepth"])
            self.assertEqual((output["codec"], output["sourceCodec"], output["container"]), ("alac", "flac", "m4a"))
            self.assertEqual((output["bitDepth"], output["sampleRate"]), (self.found[name]["bitDepth"], self.found[name]["sampleRate"]))
            self.assertEqual(output["classification"], self.found[name]["classification"])
            self.assertIsNone(quality.changed_depth(output, self.found[name]))
            self.assertEqual(pcm_md5(target), pcm_md5(source))


class Rules(unittest.TestCase):
    def test_boundaries(self):
        cases = [("flac", 16, 44100, "lossless"), ("flac", 16, 48000, "lossless"), ("alac", 24, 44100, "hires"),
                 ("alac", 24, 48000, "hires"), ("flac", 16, 88200, "hires"), ("flac", None, 96000, "hires"),
                 ("flac", None, 44100, "lossless"), ("alac", None, None, "lossless"), ("aac", None, 96000, "compressed"),
                 ("opus", None, 48000, "compressed"), ("mp3", None, 44100, "compressed"), (None, None, None, "unknown"),
                 ("pcm_s16le", 16, 44100, "unknown")]
        for codec, depth, rate, expected in cases:
            self.assertEqual(quality.classify(codec, depth, rate), quality.Quality(expected), (codec, depth, rate))

    def test_labels(self):
        self.assertEqual(quality.record("flac", "flac", None, 44100)["label"], "Lossless · 44.1 kHz")
        self.assertEqual(quality.record("alac", "m4a")["label"], "Lossless · ALAC")
        self.assertEqual(quality.record("alac", "m4a")["spokenLabel"], "Lossless, ALAC")
        self.assertEqual(quality.record("flac", "flac", None, 176400)["label"], "Hi-Res Lossless · 176.4 kHz")
        self.assertEqual(quality.record("alac", "m4a", 24, 88200)["label"], "Hi-Res Lossless · 24-bit/88.2 kHz")
        self.assertIsNone(quality.record(None)["label"])

    def test_unknown_bit_depth_is_not_guessed(self):
        """A real FLAC always states its depth, so this uses edited FFprobe output."""
        found = quality.from_ffprobe({"streams": [{"codec_type": "audio", "codec_name": "flac", "sample_rate": "44100",
                                                   "channels": 2, "bits_per_raw_sample": "0", "sample_fmt": "s32"}],
                                      "format": {"format_name": "flac"}})
        self.assertEqual((found["classification"], found["bitDepth"], found["label"]), ("lossless", None, "Lossless · 44.1 kHz"))
        for odd in ("N/A", None, "abc", "64"):
            found = quality.from_ffprobe({"streams": [{"codec_type": "audio", "codec_name": "alac", "bits_per_raw_sample": odd}]})
            self.assertIsNone(found["bitDepth"], odd)
            self.assertEqual(found["label"], "Lossless · ALAC")
        self.assertEqual(quality.from_ffprobe({"streams": [{"codec_type": "video", "codec_name": "mjpeg"}]})["classification"], "unknown")
        self.assertEqual(quality.from_ffprobe({})["classification"], "unknown")

    def test_a_copy_of_compressed_audio_is_not_lossless(self):
        made = quality.combine(quality.record("alac", "m4a", 16, 44100), quality.record("aac", "m4a", None, 44100))
        self.assertEqual((made["classification"], made["lossless"], made["codec"], made["sourceCodec"], made["label"]),
                         ("compressed", False, "alac", "aac", "AAC"))

    def test_shared_cases_match_the_server(self):
        """Tests/AudioQualityTests/cases.json is what the app's Swift test decodes; it must be what this server sends."""
        path = Path(__file__).resolve().parents[2] / "Tests" / "AudioQualityTests" / "cases.json"
        cases = json.loads(path.read_text(encoding="utf-8"))
        self.assertGreaterEqual(len(cases), 8)
        for case in cases:
            i = case["input"]
            made = quality.record(i["codec"], i["container"], i["bitDepth"], i["sampleRate"], i["channels"], i["bitrate"])
            if i.get("sourceCodec"):
                made = quality.combine(made, quality.record(i["sourceCodec"]))
            self.assertEqual(case["record"], made, i)
            self.assertEqual(case["losslessBadge"], made["badge"])

    def test_changed_depth_is_reported(self):
        self.assertEqual(quality.changed_depth(quality.record("alac", "m4a", 16, 44100), quality.record("flac", "flac", 24, 44100)),
                         "bit depth 24 -> 16")
        self.assertIsNone(quality.combine(None, quality.record("flac", "flac", 24, 44100)))


@unittest.skipUnless(TOOLS, "FFmpeg and FFprobe are not installed")
class ThroughTheServer(unittest.TestCase):
    """A 24-bit/96 kHz FLAC in the music folder and an ordinary AAC copy of the same song, through HTTP."""
    KEY = "yt-dQw4w9WgXcQ"

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        root = Path(cls.tmp.name)
        cls.music = root / "music"
        cls.music.mkdir()
        cls.flac = make(cls.music / "Artist - Song.flac", 96000, *FLAC24, seconds=2, title="Song", artist="Artist")
        cls.ordinary = make(root / "ordinary.m4a", 44100, "-c:a", "aac", "-b:a", "128k", seconds=2)
        cls.store = cache.Cache(root / "cache", 10**9)
        cls.folder = music_folder.MusicFolder(cls.music)
        real_fetch = server.fetch_track

        def fetch(tool, url, workdir, on_stage=lambda s: None, key=None):
            if tool in ("local", "source"):  # the music folder's and a source's copies: the real code
                return real_fetch(tool, url, workdir, on_stage, key)
            path = Path(workdir) / "track.m4a"
            shutil.copy(cls.ordinary, path)
            return path, {"title": "Song", "artists": ["Artist"]}, {"plain": None}, None, "Artist - Song.m4a"

        details = ({"title": "Song", "artists": ["Artist"], "album": "Album", "duration": 2},
                   {"plain": None, "synced": None, "source": None}, None)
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
        server.remember_seed(cls.KEY, {"title": "Song", "artists": ["Artist"], "duration": 2})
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
        with server.QUALITY_LOCK:
            server.QUALITY_KNOWN.clear()
        cls.tmp.cleanup()

    def call(self, path, body=None):
        data = json.dumps(body).encode() if body is not None else None
        request = urllib.request.Request(self.base + path, data=data, headers={"Content-Type": "application/json"})
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        try:
            with opener.open(request, timeout=60) as r:
                return r.status, json.loads(r.read() or b"null")
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read() or b"null")

    def play(self, lossless, url="https://youtu.be/dQw4w9WgXcQ", key=KEY):
        status, body = self.call("/resolve", {"url": url, "lossless": lossless})
        self.assertEqual(status, 200, body)
        for _ in range(300):
            state = self.call(f"/tracks/{key}?wait=2")[1]
            if state["stage"] in ("ready", "failed"):
                return state
            time.sleep(0.05)
        self.fail("never ready")

    def test_1_lossless_and_ordinary_copies(self):
        state = self.play(True)
        self.assertEqual((state["stage"], state["key"]), ("ready", self.KEY))
        q = state["audioQuality"]
        self.assertEqual((q["classification"], q["codec"], q["container"], q["sourceCodec"], q["bitDepth"],
                          q["sourceBitDepth"], q["sampleRate"], q["label"]),
                         ("hires", "alac", "m4a", "flac", 24, 24, 96000, "Hi-Res Lossless · 24-bit/96 kHz"))
        self.assertEqual(self.store.get("ll-" + self.KEY)["audioQuality"]["label"], q["label"])  # saved with the copy

        state = self.play(False)  # same song, same key: the ordinary copy's own quality
        q = state["audioQuality"]
        self.assertEqual((q["classification"], q["codec"], q["label"], q.get("sourceCodec")), ("compressed", "aac", "AAC", None))

        status, body = self.call("/resolve", {"url": "https://youtu.be/dQw4w9WgXcQ", "lossless": True})
        self.assertEqual(body["audioQuality"]["classification"], "hires")  # /resolve answers with it when ready
        self.assertIn("audioQuality", self.call("/health")[1]["features"])

    def test_2_copies_prepared_earlier_are_measured_once(self):
        key = "yt-ccccccccccc"
        self.store.put(key, self.ordinary, {"filename": "Old.m4a", "contentType": "audio/mp4", "sourceURL": "x",
                                            "track": {"title": "Old"}, "lyrics": None, "artwork": None})
        self.assertNotIn("audioQuality", self.store.get(key))
        calls, real_inspect = [], quality.inspect

        def counted(path, *args, **kwargs):
            calls.append(path)
            time.sleep(0.2)  # long enough for every request below to arrive while it runs
            return real_inspect(path, *args, **kwargs)

        with mock.patch.object(quality, "inspect", counted):
            answers = []
            threads = [threading.Thread(target=lambda: answers.append(server.stored_status(key))) for _ in range(5)]
            for t in threads:
                t.start()
            for t in threads:
                t.join()
            self.assertEqual(len(calls), 1)
            self.assertEqual({a["audioQuality"]["label"] for a in answers}, {"AAC"})
            self.assertEqual(self.store.get(key)["audioQuality"]["classification"], "compressed")  # saved
            server.stored_status(key)
            self.assertEqual(len(calls), 1)

    def test_3_measuring_never_blocks_playback(self):
        key = "yt-ddddddddddd"
        old = "yt-eeeeeeeeeee"
        self.store.put(old, self.ordinary, {"filename": "Old.m4a", "contentType": "audio/mp4", "sourceURL": "x",
                                            "track": {"title": "Old"}, "lyrics": None, "artwork": None})
        with mock.patch.object(quality, "inspect", side_effect=RuntimeError("reading broke")), \
                self.assertLogs(server.log, "ERROR") as logged:
            server.remember_seed(key, {"title": "Other", "artists": ["Artist"], "duration": 2})
            state = self.play(False, "https://youtu.be/ddddddddddd", key)
            self.assertEqual(state["stage"], "ready")
            self.assertIsNone(state["audioQuality"])
            self.assertNotIn("audioQuality", self.store.get(key))  # measured again later
            self.assertIsNone(server.stored_status(old)["audioQuality"])
        self.assertTrue(all("measuring the audio quality failed" in line for line in logged.output), logged.output)
        with mock.patch.object(quality, "inspect", return_value=None):  # can't be known now: nothing saved
            self.assertEqual(server.stored_status("yt-ddddddddddd")["stage"], "ready")


    def test_4_a_source_copy_keeps_its_source_codec(self):
        """An added source's copy, through the real source_audio and preparation. The source is a stand-in that
        hands over a 24-bit/96 kHz FLAC file: no network."""
        key = "yt-hhhhhhhhhhh"
        self.store.put(key, self.ordinary, {"filename": "Song.m4a", "contentType": "audio/mp4", "sourceURL": "x",
                                            "track": {"title": "Song", "artists": ["Artist"], "duration": 2},
                                            "lyrics": None, "artwork": None})
        flac = make(Path(self.tmp.name) / "source.flac", 96000, *FLAC24, seconds=2)

        class StandIn:
            def fetch(self, video, folder, expected=None, stopping=lambda: False):
                target = Path(folder) / "download.flac"
                shutil.copy(flac, target)
                return http_source.Audio(target, "flac", "flac", 2.0), "stand-in"

            def is_on(self, source_id):
                return True

        with mock.patch.object(server, "SOURCES", StandIn()):
            server.prepare_worker("hs-" + key, "source", "https://youtu.be/hhhhhhhhhhh")
            state = server.stored_status("hs-" + key)
        self.assertEqual(state["stage"], "ready", state)
        q = state["audioQuality"]
        self.assertEqual((q["classification"], q["codec"], q["container"], q["sourceCodec"], q["bitDepth"],
                          q["sourceBitDepth"], q["sampleRate"], q["sourceSampleRate"], q["label"]),
                         ("hires", "alac", "m4a", "flac", 24, 24, 96000, 96000, "Hi-Res Lossless · 24-bit/96 kHz"))


class CacheUpdate(unittest.TestCase):
    def test_update_only_rewrites_the_same_copy(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = cache.Cache(Path(tmp) / "c", 10**9)
            audio = Path(tmp) / "a.m4a"
            audio.write_bytes(b"\0" * 100)
            meta = store.put("yt-fffffffffff", audio, {"filename": "a.m4a"})
            before = store.audio_path(meta).read_bytes()
            self.assertIsNone(store.update("yt-fffffffffff", {"audioQuality": {}}, '"other"'))
            self.assertIsNone(store.update("yt-ggggggggggg", {"audioQuality": {}}, meta["etag"]))
            updated = store.update("yt-fffffffffff", {"audioQuality": {"label": "AAC"}}, meta["etag"])
            self.assertEqual(store.get("yt-fffffffffff")["audioQuality"], {"label": "AAC"})
            self.assertEqual(updated["etag"], meta["etag"])
            self.assertEqual(store.audio_path(meta).read_bytes(), before)
            self.assertEqual(list(Path(tmp, "c").glob("*.tmp")), [])


if __name__ == "__main__":
    unittest.main()
