"""The buffering speed-ups: quick Spotify matching, remembered matches, long polling, slots and early lookups."""
import json
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import cache  # noqa: E402
import media  # noqa: E402
import server  # noqa: E402

ITEM = {"name": "Glass Harbor", "artists": [{"name": "Invented Artist"}], "duration_ms": 200000, "explicit": False,
        "album": {"name": "Made Up", "artists": [{"name": "Invented Artist"}], "images": [], "release_date": "2020-01-02"}}


def candidate(**fields):
    return {"key": "yt-AAAAAAAAAAA", "title": "Glass Harbor", "artists": ["Invented Artist"], "duration": 201,
            "explicit": False, **fields}


class QuickMatch(unittest.TestCase):
    def test_only_the_same_recording_is_picked(self):
        self.assertEqual(media.pick_youtube(ITEM, [candidate()])["key"], "yt-AAAAAAAAAAA")
        for wrong in (candidate(title="Glass Harbor (Live)"), candidate(title="Glass Harbor - Remix"),
                      candidate(artists=["Someone Else"]), candidate(duration=240), candidate(duration=None),
                      candidate(explicit=True), candidate(title="Another Song")):
            self.assertIsNone(media.pick_youtube(ITEM, [wrong]), wrong)

    def test_first_confident_result_wins_and_extras_are_ignored(self):
        found = media.pick_youtube(ITEM, [candidate(artists=["Nobody"]), candidate(key="yt-BBBBBBBBBBB",
                                                                                 title="Glass Harbor (feat. Guest)")])
        self.assertEqual(found["key"], "yt-BBBBBBBBBBB")

    def test_titles_in_other_scripts(self):
        item = {**ITEM, "name": "夜に駆ける", "artists": [{"name": "YOASOBI"}]}
        self.assertIsNotNone(media.pick_youtube(item, [candidate(title="夜に駆ける", artists=["YOASOBI"])]))
        self.assertIsNone(media.pick_youtube(item, [candidate(title="群青", artists=["YOASOBI"])]))
        self.assertIsNone(media.pick_youtube({**item, "name": "!!!"}, [candidate(title="???", artists=["YOASOBI"])]))

    def test_spotify_fields(self):
        fields = media.spotify_fields(ITEM, ["pop"])
        self.assertEqual((fields["title"], fields["artists"], fields["album"], fields["releaseDate"], fields["genres"]),
                         ("Glass Harbor", ["Invented Artist"], "Made Up", "2020-01-02", ["pop"]))


class RememberedMatches(unittest.TestCase):
    def test_kept_between_runs_bounded_and_forgotten(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "state" / "matches.json"
            store = cache.Matches(path, limit=2)
            for n in range(3):
                store.put(f"sp-{n}", {"video": f"v{n}", "track": {"title": str(n)}})
            again = cache.Matches(path, limit=2)
            self.assertIsNone(again.get("sp-0"))  # the oldest went first
            self.assertEqual(again.get("sp-2")["video"], "v2")
            again.forget("sp-2")
            self.assertIsNone(cache.Matches(path).get("sp-2"))
            path.write_text("not json")
            self.assertIsNone(cache.Matches(path).get("sp-1"))  # a damaged file is only a lost memory


class Waiting(unittest.TestCase):
    def tearDown(self):
        server.PREP.pop("yt-WAITWAITWAI", None)

    def test_long_poll_answers_when_the_stage_changes(self):
        key = "yt-WAITWAITWAI"
        server.set_prep(key, stage="downloading")
        threading.Timer(0.3, lambda: server.set_prep(key, stage="metadata")).start()
        started = time.monotonic()
        status = server.wait_status(key, 5)
        self.assertEqual(status["stage"], "metadata")
        self.assertLess(time.monotonic() - started, 2)
        started = time.monotonic()
        self.assertEqual(server.wait_status(key, 0.4)["stage"], "metadata")  # nothing changed: waits it out
        self.assertGreaterEqual(time.monotonic() - started, 0.35)

    def test_prefetch_uses_its_own_slot_and_a_tap_upgrades_it(self):
        key = "yt-WAITWAITWAI"
        with mock.patch.object(server, "CACHE", mock.Mock(get=lambda k: None)), \
                mock.patch.object(threading, "Thread"):  # start the preparation thread by hand below
            self.assertTrue(server.start_prepare(key, "yt-dlp", "https://youtu.be/WAITWAITWAI", prefetch=True))
            self.assertIs(server.acquire_slot(key), server.PREFETCH_SLOT)
            server.PREFETCH_SLOT.release()
            self.assertFalse(server.start_prepare(key, "yt-dlp", "https://youtu.be/WAITWAITWAI"))
            self.assertIs(server.acquire_slot(key), server.PREP_SLOTS)
            server.PREP_SLOTS.release()


def fake_tool(calls):
    def run(tool, cmd, workdir, on_start=None):
        workdir = Path(workdir)
        if "--skip-download" in cmd:
            calls.append("lookup")
            (workdir / "track.info.json").write_text(json.dumps({"id": "LOOKLOOKLOO", "title": "Song", "artist": "Artist",
                                                                  "duration": 200}))
        elif "--load-info-json" in cmd:
            calls.append("download")
            (workdir / "audio").mkdir(exist_ok=True)
            (workdir / "audio" / "source.m4a").write_bytes(b"x" * 4000)
        elif cmd[0] == "ffmpeg":
            calls.append("ffmpeg")
            Path(cmd[-1]).write_bytes(Path(cmd[cmd.index("-i") + 1]).read_bytes())
        return 0, ""
    return run


class EarlyLookup(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.calls = []
        self.patches = [mock.patch.object(server, "CACHE", cache.Cache(Path(self.tmp.name), 50 * 1024 * 1024)),
                        mock.patch.object(server, "run_tool", fake_tool(self.calls)),
                        mock.patch.object(server, "look_up_details",
                                          lambda track: ({**track, "album": "Found Album"}, dict(server.NO_LYRICS), None))]
        for p in self.patches:
            p.start()
        server.LOOKUPS.clear()

    def tearDown(self):
        for p in self.patches:
            p.stop()
        server.LOOKUPS.clear()
        self.tmp.cleanup()

    def test_tap_reuses_the_lookup(self):
        key, url = "yt-LOOKLOOKLOO", "https://music.youtube.com/watch?v=LOOKLOOKLOO"
        self.assertEqual(server.request_lookup(key, "yt-dlp", url), "queued")
        for _ in range(100):
            if key in server.LOOKUPS and server.LOOKUPS[key].done.is_set():
                break
            time.sleep(0.02)
        self.assertEqual(server.request_lookup(key, "yt-dlp", url), "ready")
        with tempfile.TemporaryDirectory() as work:
            audio, track, lyrics, artwork, name = server.fetch_track("yt-dlp", url, work, key=key)
            self.assertEqual(self.calls, ["lookup", "download", "ffmpeg"])  # yt-dlp's first step ran only once
            self.assertEqual(audio.read_bytes(), b"x" * 4000)
            self.assertEqual(track["title"], "Song")
        self.assertNotIn(key, server.LOOKUPS)

    def test_search_results_are_looked_up_before_a_tap(self):
        ids = ["AHEADAHEAD" + c for c in "ABCDE"]
        results = [{"key": "js-1", "url": "https://www.jiosaavn.com/song/x/1"},  # JioSaavn needs no lookup
                   {"key": "yt-" + ids[0], "url": f"https://music.youtube.com/watch?v={ids[0]}", "prepared": True}]
        results += [{"key": "yt-" + i, "url": f"https://music.youtube.com/watch?v={i}"} for i in ids[1:]]
        with mock.patch.object(server, "LOOKAHEAD", 3):
            self.assertEqual(server.look_ahead(results), 3)  # the first three YouTube results not prepared yet
        wanted = ["yt-" + i for i in ids[1:4]]
        for _ in range(200):
            if all(k in server.LOOKUPS and server.LOOKUPS[k].done.is_set() for k in wanted):
                break
            time.sleep(0.02)
        self.assertEqual([k for k in server.LOOKUPS], wanted)
        self.assertEqual(self.calls, ["lookup"] * 3)  # one at a time, nothing downloaded
        self.assertEqual(server.request_lookup(wanted[2], "yt-dlp", results[-2]["url"]), "ready")

    def test_first_result_is_prepared_before_a_tap(self):
        def result(key, **more):
            return dict({"key": key, "url": "https://music.youtube.com/watch?v=" + key[3:]}, **more)
        first, second = result("yt-TOPTOPTOPAA"), result("yt-TOPTOPTOPBB")
        with mock.patch.object(server, "start_prepare") as start, mock.patch.object(server, "PREPARE_TOP_DELAY", 0.2), \
                mock.patch.dict(server.TOP, {"timer": None, "opus": None}):
            self.assertFalse(server.prepare_top([first]))  # the app's codec isn't known yet
            server.TOP["opus"] = True
            self.assertFalse(server.prepare_top([]))
            self.assertFalse(server.prepare_top([result("js-1"), first]))
            self.assertFalse(server.prepare_top([result("yt-TOPTOPTOPAA", prepared=True)]))
            self.assertTrue(server.prepare_top([first, second]))
            self.assertTrue(server.prepare_top([second, first]))  # a newer search replaces the first one
            time.sleep(0.6)
            start.assert_called_once_with(second["key"], "yt-dlp", second["url"], prefetch=True, opus=True)
            with mock.patch.object(server, "PREPARE_TOP", False):
                self.assertFalse(server.prepare_top([first]))

    def test_slow_details_never_hold_the_audio_back(self):
        def slow(track):
            time.sleep(3)
            return track, dict(server.NO_LYRICS), None
        with mock.patch.object(server, "look_up_details", slow), mock.patch.object(server, "DETAILS_GRACE", 0.3), \
                tempfile.TemporaryDirectory() as work:
            started = time.monotonic()
            audio, track, lyrics, artwork, _ = server.fetch_track("yt-dlp", "https://youtu.be/LOOKLOOKLOO", work)
            self.assertLess(time.monotonic() - started, 2)
            self.assertIsNone(artwork)
            self.assertIsNone(lyrics["plain"])


class Sessions(unittest.TestCase):
    """YouTube refuses the audio to some sessions: a good one is kept, a refused one is replaced."""

    def look(self, kept, refused, found=None, browser=""):
        """Runs lookup_audio against a fake YouTube. Returns (sessions used, kept session afterwards)."""
        used = []

        def tool(tool, cmd, workdir, on_start=None):
            jar = Path(cmd[cmd.index("--cookies") + 1]) if "--cookies" in cmd else None
            name = "default" if "youtube:player_client=visionos" not in cmd else "browser"
            if jar:
                name = jar.read_text() if jar.is_file() else f"new{sum(u.startswith('new') for u in used) + 1}"
                jar.write_text(name)
            used.append(name)
            if found is None or name in found:
                (Path(workdir) / "track.info.json").write_text(json.dumps({"session": name}))
            return 0, ""

        with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryDirectory() as work:
            store = cache.YouTubeSession(Path(tmp) / "state" / "session.txt")
            if kept:
                (Path(tmp) / "jar").write_text(kept)
                store.keep(Path(tmp) / "jar")
            with mock.patch.object(server, "YOUTUBE_SESSION", store), mock.patch.object(server, "run_tool", tool), \
                    mock.patch.object(server, "BROWSER", browser), \
                    mock.patch.object(server, "audio_refused",
                                      lambda info: json.loads(info.read_text())["session"] in refused):
                server.lookup_audio("https://youtu.be/LOOKLOOKLOO", work)
            self.assertFalse((Path(work) / "session.txt").exists())
            return used, store.path.read_text() if store.path.is_file() else None

    def test_a_working_session_is_reused(self):
        self.assertEqual(self.look("good", []), (["good"], "good"))

    def test_a_refused_session_is_replaced(self):
        self.assertEqual(self.look("bad", ["bad"]), (["bad", "new1"], "new1"))
        self.assertEqual(self.look(None, ["new1"]), (["new1", "new2"], "new2"))

    def test_default_apps_are_the_last_resort(self):
        self.assertEqual(self.look("bad", ["bad", "new1", "new2"]), (["bad", "new1", "new2", "default"], None))
        self.assertEqual(self.look(None, [], found=["default"]), (["new1", "default"], None))

    def test_browser_cookies_are_never_kept(self):
        self.assertEqual(self.look("good", ["browser"], browser="firefox"), (["browser", "default"], "good"))

    def test_only_the_refused_session_is_dropped(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = cache.YouTubeSession(Path(tmp) / "session.txt")
            store.path.write_text("old")
            lent = store.lend(Path(tmp) / "copy")
            store.path.write_text("newer")  # another job replaced it meanwhile
            store.drop(lent)
            self.assertEqual(store.path.read_text(), "newer")

    def test_refusal_check(self):
        with tempfile.TemporaryDirectory() as tmp:
            info = Path(tmp) / "info.json"
            info.write_text(json.dumps({"url": "https://example.invalid/a", "http_headers": {}}))
            for error, expected in ((server.urllib.error.HTTPError("u", 403, "no", {}, None), True),
                                    (server.urllib.error.HTTPError("u", 500, "no", {}, None), False),
                                    (TimeoutError(), False)):
                with mock.patch.object(server.urllib.request, "urlopen", side_effect=error):
                    self.assertIs(server.audio_refused(info), expected)
            info.write_text("{}")
            self.assertFalse(server.audio_refused(info))


class NextSongDetails(unittest.TestCase):
    def test_the_next_song_waits_longer_until_it_is_tapped(self):
        key, future = "yt-WAITWAITWAI", server.DETAILS.submit(time.sleep, 1.5)
        self.addCleanup(server.PREP.pop, key, None)
        with mock.patch.object(server, "DETAILS_GRACE", 0.2):
            server.set_prep(key, stage="downloading", prefetch=True)
            threading.Timer(0.5, lambda: server.set_prep(key, prefetch=False)).start()
            started = time.monotonic()
            server.wait_for_details(future, lambda stage: None, key)
            self.assertGreater(time.monotonic() - started, 0.45)
            self.assertLess(time.monotonic() - started, 1.3)


class OpusAudio(unittest.TestCase):
    """YouTube's Opus audio only for apps that ask for it; AAC stays the default and the fallback."""

    def tearDown(self):
        server.AUDIO.opus = False

    def run_downloads(self, opus, refusals):
        """download_audio with yt-dlp faked: the first `refusals` downloads get a 403. Returns the formats asked."""
        asked, lookups = [], []

        def fake_run(tool, cmd, workdir):
            asked.append(cmd[cmd.index("--format") + 1])
            if len(asked) <= refusals:
                return 1, "ERROR: unable to download video data: HTTP Error 403: Forbidden"
            folder = Path(workdir) / "audio"
            folder.mkdir(parents=True, exist_ok=True)
            (folder / "source.m4a").write_bytes(b"audio")
            return 0, ""

        server.AUDIO.opus = opus
        with tempfile.TemporaryDirectory() as work, mock.patch.object(server, "run_tool", fake_run), \
                mock.patch.object(server, "make_m4a", lambda source, workdir: source), \
                mock.patch.object(server, "lookup_audio", lambda url, workdir: lookups.append(url) or Path("fresh.json")):
            audio = server.download_audio(Path("track.info.json"), work, "https://youtu.be/x")
            self.assertEqual(audio.name, "source.m4a")
        return asked, lookups

    def test_download_asks_for_opus_only_when_the_app_did(self):
        self.assertEqual(self.run_downloads(False, 0), ([server.AAC_FORMAT], []))
        self.assertEqual(self.run_downloads(True, 0), ([server.OPUS_FORMAT], []))
        self.assertTrue(server.OPUS_FORMAT.endswith(server.AAC_FORMAT))  # no Opus version: AAC as before
        self.assertIn(server.AAC_FORMAT, server.ytdlp_command("lookup", "https://youtu.be/x", "w"))

    def test_a_refused_opus_download_falls_back_to_aac(self):
        # 403 on Opus: AAC from the same lookup; 403 again: a fresh lookup, then AAC once more
        self.assertEqual(self.run_downloads(True, 1), ([server.OPUS_FORMAT, server.AAC_FORMAT], []))
        asked, lookups = self.run_downloads(True, 2)
        self.assertEqual(asked, [server.OPUS_FORMAT, server.AAC_FORMAT, server.AAC_FORMAT])
        self.assertEqual(len(lookups), 1)
        self.assertEqual(self.run_downloads(False, 1), ([server.AAC_FORMAT, server.AAC_FORMAT], ["https://youtu.be/x"]))

    def test_opus_is_copied_into_mp4_and_other_audio_still_becomes_aac(self):
        commands = []

        def fake_run(tool, cmd, workdir):
            commands.append(cmd)
            Path(cmd[-1]).write_bytes(b"audio")
            return 0, ""

        with tempfile.TemporaryDirectory() as work, mock.patch.object(server, "run_tool", fake_run), \
                mock.patch.object(server.shutil, "which", return_value="ffmpeg"):
            for opus in (True, False):
                server.AUDIO.opus = opus
                source = Path(work) / "source.webm"
                source.write_bytes(b"webm")
                self.assertEqual(server.make_m4a(source, work).name, "track.m4a")
        self.assertIn("-f", commands[0])
        self.assertEqual(commands[0][commands[0].index("-c:a") + 1], "copy")
        self.assertEqual(commands[1][commands[1].index("-c:a") + 1], "aac")

    def test_codec_is_read_from_the_file(self):
        probe = Path(__file__).resolve().parents[2] / "GlassRip" / "OpusProbe.m4a"
        self.assertEqual(server.audio_codec(probe), "opus")
        self.assertIsNone(server.audio_codec(Path("missing.m4a")))


if __name__ == "__main__":
    unittest.main()
