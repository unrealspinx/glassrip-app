"""Offline tests for the GlassRip server. Run from the server folder:  python -m unittest discover tests"""

import json
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import media  # noqa: E402
import server  # noqa: E402
import word_lyrics  # noqa: E402

FAKE_LRC = "[ar:Test]\n[00:01.00]First invented line\n[00:03.50]Second invented line\n[00:06.00]Third invented line"


class Routing(unittest.TestCase):
    def test_supported_links(self):
        cases = {
            "https://www.youtube.com/watch?v=abc123": "yt-dlp",
            "https://music.youtube.com/watch?v=abc&list=RDAMVM": "yt-dlp",
            "https://youtu.be/abc123?t=4": "yt-dlp",
            "https://m.youtube.com/shorts/abc123": "yt-dlp",
            "https://tidal.com/browse/track/12345": "tidal",
            "https://listen.tidal.com/track/12345": "tidal",
        }
        for url, tool in cases.items():
            self.assertEqual(server.classify(url)[0], tool, url)

    def test_spotify_url_is_rebuilt_from_track_id(self):
        tool, url = server.classify("https://open.spotify.com/intl-de/track/4lAQfuREAHG8IC0PiiigBt?si=abc&x=1")
        self.assertEqual((tool, url), ("spotdl", "https://open.spotify.com/track/4lAQfuREAHG8IC0PiiigBt"))

    def test_rejected_links(self):
        for url in ["https://example.com/watch?v=abc", "https://youtube.com.evil.net/watch?v=abc",
                    "https://www.youtube.com/playlist?list=PL1", "https://www.youtube.com/@channel",
                    "https://open.spotify.com/album/4lAQfuREAHG8IC0PiiigBt",
                    "https://open.spotify.com/track/4lAQfuREAHG8IC0PiiigBt|https://youtu.be/x",
                    "https://open.spotify.com/track/short", "https://tidal.com/browse/album/1",
                    "file:///etc/passwd", "--exec=calc", "", None, 42]:
            with self.assertRaises(ValueError, msg=url):
                server.classify(url)


class Filenames(unittest.TestCase):
    def test_path_traversal_and_separators(self):
        for name in ["../../etc/passwd", "..\\..\\boot.ini", "a/b\\c:d*e?f\"g<h>i|j", "\x00\x1fcontrol"]:
            result = media.safe_filename(name)
            self.assertNotRegex(result, r'[/\\:*?"<>|\x00-\x1f]')
            self.assertFalse(result.startswith("."))

    def test_unicode_and_length(self):
        self.assertEqual(media.safe_filename("Café – Ünïcødé 曲"), "Café – Ünïcødé 曲.m4a")
        long = media.safe_filename("曲" * 200)
        self.assertLessEqual(len(long.encode()), 184)
        self.assertTrue(long.endswith("曲.m4a"))

    def test_empty_and_extension(self):
        self.assertEqual(media.safe_filename("  ..  "), "Track.m4a")
        self.assertEqual(media.safe_filename("Song", ".exe"), "Song.m4a")
        self.assertEqual(media.safe_filename("Song", ".MP3"), "Song.mp3")


class Lyrics(unittest.TestCase):
    def setUp(self):  # word times have their own tests, in test_word_lyrics.py
        patcher = mock.patch.object(word_lyrics, "SOURCES", ())
        patcher.start()
        self.addCleanup(patcher.stop)

    track = {"title": "Glass Harbor (feat. Someone)", "artists": ["Invented Artist", "Someone"],
             "album": "Made Up Album"}

    def candidate(self, **overrides):
        base = {"trackName": "Glass Harbor", "artistName": "Invented Artist", "albumName": "Made Up Album",
                "duration": 200, "instrumental": False, "plainLyrics": "plain text", "syncedLyrics": FAKE_LRC}
        base.update(overrides)
        return base

    def test_does_not_take_first_result_blindly(self):
        wrong_artist = self.candidate(artistName="Somebody Else")
        remix = self.candidate(trackName="Glass Harbor (Club Remix)")
        sped = self.candidate(trackName="Glass Harbor - Sped Up")
        far = self.candidate(duration=260)
        right = self.candidate(duration=201, plainLyrics="the right one")
        picked = media.pick_lyrics([wrong_artist, remix, sped, far, right], self.track, 200)
        self.assertEqual(picked["plainLyrics"], "the right one")

    def test_titles_in_other_scripts_match(self):
        track = {"title": "夜のガラス", "artists": ["架空の歌手"]}
        right = self.candidate(trackName="夜のガラス", artistName="架空の歌手")
        self.assertIsNotNone(media.score_candidate(right, track, 200))
        self.assertIsNone(media.score_candidate({**right, "trackName": "朝の港"}, track, 200))
        self.assertEqual(media.normalize("  Beyonc\u00e9 & JAY-Z! "), "beyonce and jay z")

    def test_no_acceptable_match(self):
        self.assertIsNone(media.pick_lyrics([self.candidate(trackName="Another Song")], self.track, 200))
        self.assertIsNone(media.pick_lyrics(["junk", None, {}], self.track, 200))

    def test_synced_dropped_when_duration_differs(self):
        match = self.candidate(duration=205)
        with mock.patch.object(media, "lrclib", return_value=match), \
                mock.patch.object(media, "netease", return_value=None), mock.patch.object(media, "lyrics_ovh") as ovh:
            result = media.find_lyrics(self.track, 200, time.monotonic() + 5)
        self.assertIsNone(result["synced"])
        self.assertEqual((result["plain"], result["source"]), ("plain text", "LRCLIB"))
        ovh.assert_not_called()

    def test_next_source_is_used_when_one_fails(self):
        timed = {"duration": 200, "syncedLyrics": FAKE_LRC}
        with mock.patch.object(media, "lrclib", side_effect=OSError("down")), \
                mock.patch.object(media, "netease", return_value=timed), mock.patch.object(media, "lyrics_ovh") as ovh:
            result = media.find_lyrics(self.track, 200, time.monotonic() + 5)
        self.assertEqual((result["syncedSource"], result["source"]), ("NetEase", "NetEase"))
        ovh.assert_not_called()
        with mock.patch.object(media, "lrclib", return_value=None), \
                mock.patch.object(media, "netease", return_value=None), \
                mock.patch.object(media, "lyrics_ovh", return_value="words"):
            result = media.find_lyrics(self.track, 200, time.monotonic() + 5)
        self.assertEqual((result["plain"], result["source"], result["synced"]), ("words", "lyrics.ovh", None))

    def test_netease_checks_the_song_and_drops_credits(self):
        songs = [{"id": 1, "name": "Glass Harbor", "artists": [{"name": "Somebody Else"}], "duration": 200000},
                 {"id": 2, "name": "Glass Harbor", "artists": [{"name": "Invented Artist"}], "duration": 200500}]

        def reply(url, deadline):
            if "search" in url:
                return {"result": {"songs": songs}}
            self.assertIn("id=2", url)
            return {"lrc": {"lyric": "[00:00.00]作词 : X\n" + FAKE_LRC}}

        with mock.patch.object(media, "http_json", side_effect=reply):
            match = media.netease(self.track, 200, time.monotonic() + 5)
        self.assertNotIn("作词", match["syncedLyrics"])
        self.assertIn("First invented line", match["syncedLyrics"].splitlines()[0])

    def test_genius_is_never_used(self):
        cmd = server.build_command("spotdl", "https://open.spotify.com/track/x", "/tmp/w")
        self.assertTrue(cmd[cmd.index("--lyrics") + 1].startswith("--"))  # an empty provider list

    def test_plain_only_is_never_called_synced(self):
        with mock.patch.object(media, "lrclib", return_value=self.candidate(syncedLyrics="", plainLyrics="words")), \
                mock.patch.object(media, "netease", return_value=None):
            result = media.find_lyrics(self.track, 200, time.monotonic() + 5)
        self.assertIsNone(result["synced"])
        self.assertFalse(media.is_synced("just words\nno timestamps"))
        self.assertTrue(media.is_synced(FAKE_LRC))
        self.assertEqual(media.lrc_to_plain(FAKE_LRC).splitlines()[0], "First invented line")

    def test_network_failures_are_nonfatal(self):
        with mock.patch("urllib.request.urlopen", side_effect=urllib.error.URLError("offline")):
            result = media.find_lyrics(self.track, 200, time.monotonic() + 5)
        self.assertIsNone(result["plain"])
        with mock.patch("urllib.request.urlopen", side_effect=urllib.error.HTTPError("u", 429, "slow down", {}, None)):
            self.assertIsNone(media.http_json("https://lrclib.net/api/search?q=x", time.monotonic() + 5))


class SpotifyTitles(unittest.TestCase):
    items = [{"name": "Glass Harbor", "artists": [{"name": "Somebody Else"}], "duration_ms": 200000},
             {"name": "GLASS HARBOR", "artists": [{"name": "Invented Artist"}, {"name": "Guest"}],
              "duration_ms": 201000, "explicit": True,
              "album": {"name": "MADE UP", "images": [{"url": "https://i.scdn.co/x", "width": 640}]}}]

    def match(self, track, duration, items=None):
        reply = mock.Mock(stdout=json.dumps(self.items if items is None else items).encode())
        with mock.patch("subprocess.run", return_value=reply):
            return media.match_spotify(track, duration)

    def test_youtube_music_explicit_flag_when_spotify_has_no_match(self):
        songs = [{"title": "XO Tour Llif3 (Remix)", "artists": [{"name": "Lil Uzi Vert"}], "isExplicit": False},
                 {"title": "XO Tour Llif3", "artists": [{"name": "Someone Else"}], "isExplicit": False},
                 {"title": "XO Tour Llif3", "artists": [{"name": "Lil Uzi Vert"}], "isExplicit": True,
                  "duration_seconds": 182}]
        track = {"title": "XO TOUR Llif3", "artists": ["Lil Uzi Vert"]}
        self.assertIs(media.ytmusic_explicit(track, 183, search=lambda q: songs), True)
        self.assertIsNone(media.ytmusic_explicit(track, 240, search=lambda q: songs))  # a different length
        self.assertIsNone(media.ytmusic_explicit(track, 183, search=lambda q: 1 / 0))  # failures are nonfatal

    def test_explicit_and_clean_versions_of_one_song(self):
        album = {"name": "Made Up", "artists": [{"name": "Invented Artist"}]}
        song = {"name": "Glass Harbor", "artists": [{"name": "Invented Artist"}], "duration_ms": 201000, "album": album}
        clean, explicit = {**song, "explicit": False}, {**song, "explicit": True}
        for items in ([clean, explicit], [explicit, clean]):
            for known, expected in ((None, True), (True, True), (False, False)):
                track = {"title": "Glass Harbor", "artists": ["Invented Artist"], "explicit": known}
                self.assertIs(self.match(track, 201, items)["explicit"], expected, (items[0]["explicit"], known))

    def test_spotify_spelling_wins_for_a_clear_match(self):
        for title, artist in (("Glass Harbor", "Invented Artist"),
                              ("Invented Artist - Glass Harbor (Official Audio)", "SomeChannel")):
            track = self.match({"title": title, "artists": [artist], "provider": "youtube"}, 203)
            self.assertEqual((track["title"], track["artists"], track["album"], track["provider"]),
                             ("GLASS HARBOR", ["Invented Artist", "Guest"], "MADE UP", "youtube"))

    def test_music_video_matches_the_album_version(self):
        song = {"name": "GLASS HARBOR", "artists": [{"name": "Invented Artist"}], "duration_ms": 200000}
        single = {**song, "album": {"name": "GLASS HARBOR", "artists": song["artists"], "release_date": "0000-00-00"}}
        album = {**song, "album": {"name": "MADE UP", "artists": song["artists"], "release_date": "0000-00-00"}}
        video = {"title": "Invented Artist - Glass Harbor (Official Video)", "artists": ["Invented Artist"]}
        track = self.match(video, 262, items=[single, album])
        self.assertEqual((track["title"], track["album"]), ("GLASS HARBOR", "MADE UP"))
        self.assertNotIn("releaseDate", track)

    def test_unclear_match_or_failure_keeps_the_title(self):
        live = {"title": "Glass Harbor (Live)", "artists": ["Invented Artist"]}
        self.assertEqual(self.match(live, 200), live)
        song = {"title": "Glass Harbor", "artists": ["Invented Artist"]}
        self.assertEqual(self.match(song, 400), song)  # far too long to be the same recording
        self.assertEqual(self.match(song, 200, items=[]), song)
        with mock.patch("subprocess.run", side_effect=OSError("no python")):
            self.assertEqual(media.match_spotify(song, 200), song)


class Motion(unittest.TestCase):
    page = ('<meta property="og:title" content="Made Up Album by Invented Artist on Apple Music">'
            '"tallVideoArtwork":{"dictionary":{"motionDetailTall":{"video":"https://mvod.itunes.apple.com/a/P1.m3u8"}}}')

    def test_only_the_right_album_is_used(self):
        self.assertEqual(media.motion_playlist(self.page, "Made Up Album", ["Invented Artist"]),
                         "https://mvod.itunes.apple.com/a/P1.m3u8")
        self.assertIsNone(media.motion_playlist(self.page, "Other Record", ["Invented Artist"]))
        self.assertIsNone(media.motion_playlist(self.page, "Made Up Album", ["Somebody"]))
        elsewhere = self.page.replace("mvod.itunes.apple.com", "evil.example")
        self.assertIsNone(media.motion_playlist(elsewhere, "Made Up Album", ["Invented Artist"]))

    def test_variant(self):
        playlist = ('#EXT-X-STREAM-INF:BANDWIDTH=9,CODECS="avc1.6",RESOLUTION=830x1106\nbig.m3u8\n'
                    '#EXT-X-STREAM-INF:BANDWIDTH=5,CODECS="avc1.6",RESOLUTION=830x1106\nsmall.m3u8\n'
                    '#EXT-X-STREAM-INF:BANDWIDTH=1,CODECS="avc1.6",RESOLUTION=310x414\ntiny.m3u8')
        self.assertEqual(media.pick_variant(playlist, "https://mvod.itunes.apple.com/a/P1.m3u8"),
                         "https://mvod.itunes.apple.com/a/small.m3u8")


class Extras(unittest.TestCase):
    def test_enrich_never_raises(self):
        with tempfile.TemporaryDirectory() as tmp:
            audio = Path(tmp) / "broken.m4a"
            audio.write_bytes(b"not really audio")
            track = {"title": "T", "artists": ["A"], "provider": "youtube", "coverURL": "https://example.invalid/x.jpg"}
            with mock.patch("urllib.request.urlopen", side_effect=OSError("offline")):
                track, lyrics, artwork = media.enrich(track, audio, budget=3)
            self.assertIsNone(artwork)
            self.assertIsNone(lyrics["plain"])
            self.assertEqual(audio.read_bytes(), b"not really audio")  # failed tagging left it untouched
            self.assertNotIn("coverURL", track)


class AppleCovers(unittest.TestCase):
    ART = "https://is1-ssl.mzstatic.com/image/thumb/Music/v4/aa/bb/cc/source/100x100bb.jpg"
    TRACK = {"title": "Stronger", "artists": ["Kanye West"], "album": "Graduation", "duration": 312}

    def answer(self, **changes):
        item = {"trackName": "Stronger", "artistName": "Kanye West", "collectionName": "Graduation",
                "trackTimeMillis": 311867, "artworkUrl100": self.ART}
        return {"results": [{**item, **changes}]}

    def cover(self, answer, track=None):
        with mock.patch.object(media, "http_json", return_value=answer):
            return media.apple_cover(track or self.TRACK, time.monotonic() + 5)

    def test_a_clear_match_gives_a_large_cover(self):
        self.assertEqual(self.cover(self.answer()), self.ART.replace("100x100bb.jpg", "1200x1200bb.jpg"))
        self.assertIsNotNone(self.cover(self.answer(collectionName="Graduation - Single")))

    def test_anything_less_than_clear_gives_none(self):
        self.assertIsNone(self.cover(self.answer(collectionName="Stronger - Single")))  # another album's cover
        self.assertIsNone(self.cover(self.answer(trackName="Stronger (Live)")))
        self.assertIsNone(self.cover(self.answer(artistName="A Tribute Band")))
        self.assertIsNone(self.cover(self.answer(trackTimeMillis=200000)))
        self.assertIsNone(self.cover(self.answer(artworkUrl100="https://example.com/a.jpg")))
        self.assertIsNone(self.cover(self.answer(), {**self.TRACK, "album": None, "duration": None}))
        self.assertIsNotNone(self.cover(self.answer(), {**self.TRACK, "album": None}))  # the length decides
        self.assertIsNone(self.cover(None))

    def test_apple_first_then_the_usual_cover(self):
        jpeg = b"\xff\xd8\xff" + b"apple"
        track = {**self.TRACK, "provider": "spotify", "coverURL": "https://i.scdn.co/image/ab67616d0000b273aa"}
        fetched = []

        def get(url, deadline, limit=0):
            fetched.append(url)
            return jpeg if "mzstatic" in url else b"\xff\xd8\xff" + b"spotify"

        with mock.patch.object(media, "http_json", return_value=self.answer()), mock.patch.object(media, "http_get", side_effect=get):
            self.assertEqual(media.find_artwork(track, None, time.monotonic() + 5), (jpeg, "image/jpeg"))
        with mock.patch.object(media, "http_json", return_value={"results": []}), mock.patch.object(media, "http_get", side_effect=get):
            self.assertEqual(media.find_artwork(track, None, time.monotonic() + 5)[0], b"\xff\xd8\xff" + b"spotify")
        self.assertIn("mzstatic", fetched[0])


class Diagnosis(unittest.TestCase):
    def test_codes(self):
        cases = {
            "ERROR: unable to download video data: HTTP Error 403: Forbidden": "upstream_forbidden",
            "AudioProviderError: YT-DLP download error - https://music.youtube.com/watch?v=x": "provider_failed",
            "LookupError: No results found for song: X": "no_match",
            "ERROR: Postprocessing: audio conversion failed": "conversion_failed",
            "ERROR: Unsupported URL: https://tidal.com/x": "unsupported_url",
            "ERROR: [youtube] x: Sign in to confirm you're not a bot": "sign_in_required",
            "something odd happened": "tool_failed",
        }
        for output, code in cases.items():
            self.assertEqual(server.diagnose("spotdl", output).code, code, output)

    def test_ytdlp_args_are_quoted_for_spotdl(self):
        with mock.patch.object(server, "BROWSER", "firefox:My Profile"), \
                mock.patch.object(server, "js_runtimes", return_value=["node"]):
            cmd = server.build_command("spotdl", "https://open.spotify.com/track/x", "/tmp/w")
        self.assertIn("--yt-dlp-args", cmd)
        self.assertEqual(cmd[cmd.index("--yt-dlp-args") + 1], "--js-runtimes node --cookies-from-browser 'firefox:My Profile'")
        self.assertEqual(cmd[1:4], ["-m", "spotdl", "download"])


def fake_tool(tool, cmd, workdir, on_start=None):
    """Stands in for yt-dlp's two steps and FFmpeg: writes what each would write."""
    workdir = Path(workdir)
    if "--skip-download" in cmd:
        (workdir / "track.info.json").write_text(json.dumps({"id": "abc", "title": "Song", "artist": "Artist"}))
    elif "--load-info-json" in cmd:
        (workdir / "audio").mkdir(exist_ok=True)
        (workdir / "audio" / "source.m4a").write_bytes(b"x" * 5000)
    elif cmd[0] == "ffmpeg":
        Path(cmd[-1]).write_bytes(Path(cmd[cmd.index("-i") + 1]).read_bytes())
    return 0, ""


class HTTP(unittest.TestCase):
    """Runs the real handler with a fake download tool."""

    @classmethod
    def setUpClass(cls):
        cls.patches = [
            mock.patch.object(server, "run_tool", fake_tool),
            mock.patch("urllib.request.urlopen", side_effect=OSError("offline")),  # no artwork, no lyrics
            mock.patch.object(media, "match_spotify", lambda track, *_, **__: track),
        ]
        for p in cls.patches:
            p.start()
        cls.httpd = server.Server(("127.0.0.1", 0), server.Handler)
        threading.Thread(target=cls.httpd.serve_forever, daemon=True).start()
        cls.base = f"http://127.0.0.1:{cls.httpd.server_address[1]}"

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        for p in cls.patches:
            p.stop()

    def call(self, path, body=None, token=None):
        headers = {"Content-Type": "application/json"}
        if token:
            headers["X-GlassRip-Token"] = token
        data = json.dumps(body).encode() if body is not None else None
        request = urllib.request.Request(self.base + path, data=data, headers=headers)
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        try:
            with opener.open(request, timeout=30) as r:
                return r.status, dict(r.headers), r.read()
        except urllib.error.HTTPError as e:
            return e.code, dict(e.headers), e.read()

    def test_download_without_artwork_or_lyrics_still_succeeds(self):
        status, headers, body = self.call("/download", {"url": "https://youtu.be/abc", "job": "job-12345678"})
        self.assertEqual(status, 200)
        self.assertEqual(len(body), 5000)
        self.assertEqual(urllib.parse.unquote(headers["X-Filename"]), "Artist - Song.m4a")
        status, _, job = self.call("/jobs/job-12345678")
        job = json.loads(job)
        self.assertEqual((status, job["stage"], job["track"]["title"], job["artwork"]), (200, "done", "Song", None))
        self.assertIsNone(job["lyrics"]["plain"])

    def test_refresh_and_motion(self):
        with mock.patch.object(media, "find_motion", return_value=b"clip"):
            status, _, body = self.call("/refresh", {"title": "Song", "artists": ["Artist"], "job": "job-refresh1"})
            self.assertEqual((status, json.loads(body)["track"]["title"]), (200, "Song"))
            for _ in range(50):
                status, headers, body = self.call("/jobs/job-refresh1/motion")
                if status != 202:
                    break
                time.sleep(0.05)
        self.assertEqual((status, headers["Content-Type"], body), (200, "video/mp4", b"clip"))
        self.assertNotIn("motion_clip", json.loads(self.call("/jobs/job-refresh1")[2]))
        self.assertEqual(self.call("/refresh", {"artists": []})[0], 400)

    def test_tidal_message(self):
        status, _, body = self.call("/download", {"url": "https://tidal.com/browse/track/1"})
        self.assertEqual((status, json.loads(body)["error"]), (501, server.TIDAL_MESSAGE))

    def test_unknown_host(self):
        status, _, body = self.call("/download", {"url": "https://example.com/song"})
        self.assertEqual((status, json.loads(body)["code"]), (400, "unsupported_link"))

    def test_token(self):
        with mock.patch.object(server, "TOKEN", "s3cret"):
            self.assertEqual(self.call("/health")[0], 401)
            self.assertEqual(self.call("/health", token="wrong")[0], 401)
            self.assertEqual(self.call("/jobs/whatever1", token="wrong")[0], 401)
            self.assertEqual(self.call("/download", {"url": "https://youtu.be/abc"}, token="nope")[0], 401)
            status, _, body = self.call("/health", token="s3cret")
            self.assertEqual((status, json.loads(body)["token_required"]), (200, True))
            self.assertNotIn(b"s3cret", body)

    def test_health_diagnostics(self):
        info = json.loads(self.call("/health")[2])
        for key in ("server", "yt_dlp", "spotdl", "ffmpeg", "js_runtimes", "token_required"):
            self.assertIn(key, info)


if __name__ == "__main__":
    unittest.main()
