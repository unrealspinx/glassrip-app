"""Spotify canvas fallback: Apple first, canvas only with a saved sign-in, safe hosts, nothing fatal."""
import os
import sys
import tempfile
import unittest
import urllib.error
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import media  # noqa: E402

ID = "6RM6SBmaiv1ouUxh9nmQLj"
TRACK = {"title": "Easter Pink", "artists": ["fakemink"], "album": "Easter Pink", "spotifyId": ID}
COOKIE = "A" * 60


class CanvasTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.cookie_file = Path(self.folder.name) / "spotify_sp_dc.txt"
        patcher = mock.patch.dict(os.environ, {"RIP_SPOTIFY_COOKIE_FILE": str(self.cookie_file)})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.addCleanup(self.folder.cleanup)
        media.SPOTIFY_TOKEN.update(value=None, expires=0.0, warned=False)

    def save_cookie(self):
        self.cookie_file.write_text(COOKIE, encoding="utf-8")

    def test_spotify_id_from_details_or_link(self):
        self.assertEqual(media.spotify_id(TRACK), ID)
        self.assertEqual(media.spotify_id({"sourceURL": f"https://open.spotify.com/track/{ID}?si=x"}), ID)
        self.assertIsNone(media.spotify_id({"sourceURL": "https://music.youtube.com/watch?v=abc"}))

    def test_spotify_fields_keep_the_id(self):
        self.assertEqual(media.spotify_fields({"id": ID, "name": "Easter Pink"})["spotifyId"], ID)

    def test_apple_wins_when_present(self):
        with mock.patch.object(media.shutil, "which", return_value="ffmpeg"), \
             mock.patch.object(media, "apple_motion", return_value=b"apple"), \
             mock.patch.object(media, "spotify_canvas") as canvas:
            self.assertEqual(media.find_motion(TRACK), b"apple")
            canvas.assert_not_called()

    def test_canvas_used_when_apple_has_none(self):
        with mock.patch.object(media.shutil, "which", return_value="ffmpeg"), \
             mock.patch.object(media, "apple_motion", return_value=None), \
             mock.patch.object(media, "spotify_canvas", return_value=b"canvas"):
            self.assertEqual(media.find_motion(TRACK), b"canvas")

    def test_no_cookie_means_no_requests(self):
        with mock.patch.object(media, "_private_get") as get:
            self.assertIsNone(media.spotify_canvas(TRACK))
            get.assert_not_called()

    def test_expired_sign_in_warns_once_and_falls_back(self):
        self.save_cookie()
        page = b'<script id="__NEXT_DATA__" type="application/json">{"accessToken":"t","isAnonymous":true}</script>'
        with mock.patch.object(media, "_private_get", return_value=page), \
             mock.patch.object(media, "warn") as warn:
            self.assertIsNone(media.spotify_canvas(TRACK))
            self.assertIsNone(media.spotify_canvas(TRACK))
        self.assertEqual(warn.call_count, 1)

    def test_canvas_found_and_converted(self):
        self.save_cookie()
        page = (b'<script id="__NEXT_DATA__" type="application/json">{"accessToken":"tok","isAnonymous":false,'
                b'"accessTokenExpirationTimestampMs":99999999999999}</script>')
        reply = b"\x0a\x40\x12\x30https://canvaz.scdn.co/upload/artist/x/video/abc.cnvs.mp4\x10\x90\x1c"
        calls = []

        def fake_get(url, headers, deadline, data=None):
            calls.append((url, headers))
            return page if "embed" in url else reply

        with mock.patch.object(media, "_private_get", side_effect=fake_get), \
             mock.patch.object(media, "to_motion_clip", return_value=b"mp4") as convert:
            self.assertEqual(media.spotify_canvas(TRACK), b"mp4")
        self.assertEqual(convert.call_args[0][0], "https://canvaz.scdn.co/upload/artist/x/video/abc.cnvs.mp4")
        embed, canvas = calls
        self.assertIn("Cookie", embed[1])
        self.assertNotIn("Authorization", embed[1])
        self.assertEqual(canvas[0], media.CANVAS_SERVICE)
        self.assertNotIn("Cookie", canvas[1])

    def test_wrong_host_and_images_are_ignored(self):
        self.assertIsNone(media.canvas_video(b"https://evil.example.com/a.mp4 https://canvaz.scdn.co/a.jpg"))
        self.assertIsNone(media.canvas_video(b"http://canvaz.scdn.co/a.mp4"))
        self.assertEqual(media.canvas_video(b"\x12https://canvaz.scdn.co/v/a.mp4\x1a"), "https://canvaz.scdn.co/v/a.mp4")

    def test_refused_token_is_dropped_and_not_fatal(self):
        self.save_cookie()
        media.SPOTIFY_TOKEN.update(value="old", expires=10 ** 12)
        error = urllib.error.HTTPError(media.CANVAS_SERVICE, 401, "no", {}, None)
        with mock.patch.object(media, "_private_get", side_effect=error), mock.patch.object(media, "warn") as warn:
            self.assertIsNone(media.spotify_canvas(TRACK))
        self.assertIsNone(media.SPOTIFY_TOKEN["value"])
        self.assertNotIn(COOKIE, str(warn.call_args))
        self.assertNotIn("old", str(warn.call_args))

    def test_bad_cookie_file_is_ignored(self):
        self.cookie_file.write_text("not a cookie; Path=/", encoding="utf-8")
        self.assertEqual(media.spotify_cookie(), "")


if __name__ == "__main__":
    unittest.main()
