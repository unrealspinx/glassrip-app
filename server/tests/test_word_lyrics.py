"""Word-timed lyrics: formats, checks against the line lyrics, and failures. Invented words only; no internet."""

import base64
import sys
import time
import unittest
import zlib
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import media
import word_lyrics as wl

LINES = ["Paper lanterns over water", "Slowly turning into rain", "Every window keeps a secret", "Every lantern knows my name"]
LRC = "\n".join(f"[00:{10 + 5 * i}.00]{text}" for i, text in enumerate(LINES))
TRACK = {"title": "Paper Lanterns", "artists": ["Invented Artist"], "album": "Made Up"}


def timed(texts, start=10.0, step=5.0):
    """Word-timed lines, half a second per word."""
    return [[(start + step * i + 0.5 * k, start + step * i + 0.5 * k + 0.5, word + " ") for k, word in enumerate(text.split())]
            for i, text in enumerate(texts)]


def krc(lines, head=("[ti:x]", "[0,900]<0,400,0>Paper Lanterns<400,500,0> - Invented Artist", "[950,900]<0,900,0>Lyrics by：Nobody")):
    text = "\r\n".join([*head, *(
        f"[{round(line[0][0] * 1000)},2000]" + "".join(f"<{round((a - line[0][0]) * 1000)},{round((b - a) * 1000)},0>{w}" for a, b, w in line)
        for line in lines)])
    packed = zlib.compress(text.encode("utf-8"))
    return b"krc1" + bytes(b ^ wl._KRC_KEY[i % 16] for i, b in enumerate(packed))


class Formats(unittest.TestCase):
    def test_enhanced_lrc_reads_as_ordinary_lrc(self):
        lrc = wl.to_lrc(wl.tidy(timed(LINES)))
        self.assertEqual(lrc.splitlines()[0], "[00:10.000]<00:10.000>Paper <00:10.500>lanterns <00:11.000>over <00:11.500>water<00:12.000>")
        self.assertTrue(media.is_synced(lrc))
        self.assertEqual(media.lrc_to_plain(lrc).splitlines(), LINES)

    def test_pauses_and_overlaps(self):
        self.assertEqual(wl.to_lrc([[(1, 1.5, "one "), (2, 2.5, "two "), (2.2, 3, "three")]]),
                         "[00:01.000]<00:01.000>one <00:01.500><00:02.000>two <00:02.500><00:02.200>three<00:03.000>")
        self.assertEqual(wl.stamp(59.9996), "01:00.000")

    def test_ttml_syllables_background_and_translations(self):
        text = ('<tt xmlns="http://www.w3.org/ns/ttml" xmlns:itunes="i" xmlns:ttm="m" itunes:timing="Word"><body dur="1:05.500"><div>'
                '<p begin="1:02.000" end="1:05.000"><span begin="1:02.000" end="1:02.300">lan</span><span begin="1:02.300" end="1:03.000">tern</span> '
                '<span begin="1:03.000" end="1:04.000">light</span> <span ttm:role="x-bg"><span begin="1:04.000" end="1:05.000">(oh)</span></span>'
                '<span ttm:role="x-translation">not sung</span></p></div></body></tt>')
        lines = wl.parse_ttml(text)
        self.assertEqual([t for _, _, t in lines[0]], ["lan", "tern ", "light ", "(oh)"])
        self.assertAlmostEqual(lines[0][0][0], 62)
        self.assertEqual(wl.parse_ttml(text.replace('"Word"', '"Line"')), [])  # line times are not word times
        self.assertEqual(wl.parse_ttml("<!DOCTYPE x [<!ENTITY a 'b'>]>" + text), [])

    def test_background_vocals_get_brackets_and_keep_their_times(self):
        text = ('<tt xmlns="http://www.w3.org/ns/ttml" xmlns:itunes="i" xmlns:ttm="m" itunes:timing="Word"><body><div><p begin="1.000" end="3.000">'
                '<span begin="1.000" end="2.500">Kodak</span><span ttm:role="x-bg"><span begin="2.000" end="2.200">Uh</span>'
                '<span begin="2.200" end="2.400">-uh</span></span></p></div></body></tt>')
        self.assertEqual(wl.to_lrc(wl.parse_ttml(text)),
                         "[00:01.000]<00:01.000>Kodak <00:02.500><00:02.000>(Uh<00:02.200>-uh)<00:02.400>")

    def test_pieces_of_a_line_are_joined_again(self):
        pieces = timed(["Paper lanterns", "over water", "Glass on", "the harbor", "Something else"], step=2)
        joined = wl.rejoin(pieces, [(10, "Paper lanterns, over water (whoa)"), (14, "Glass on the harbor"), (18, "Something else")])
        self.assertEqual([wl.line_text(l) for l in joined], ["Paper lanterns over water", "Glass on the harbor", "Something else"])
        self.assertEqual(joined[0][2][0], 12)  # the words keep their times
        apart = timed(["One line here", "Another line there"], step=2)
        self.assertEqual(len(wl.rejoin(apart, [(10, "One line here"), (12, "Another line there")])), 2)

    def test_adlibs_missing_from_the_word_times(self):
        reference = [(10, "Paper lanterns (whoa), over water (let's go)"), (14, "Glass on the harbor (yeah)"), (18, "(Hey)")]
        lines = timed(["Paper lanterns", "over water"], start=10, step=2) + timed(["Glass on the harbor yeah"], start=14)
        self.assertEqual([wl.line_text(l) for l in wl.add_adlibs(lines, reference)],
                         ["Paper lanterns (whoa)", "over water (let's go)", "Glass on the harbor yeah"])
        self.assertEqual(lines[0][-1][0], lines[0][-2][1])  # no invented time
        own_line = timed(["Paper lanterns", "whoa"], start=10, step=2)
        self.assertEqual(len(wl.add_adlibs(own_line, reference[:1])[0]), 2)

    def test_krc_drops_credits(self):
        lines = wl.parse_krc(krc(timed(LINES)))
        self.assertEqual([wl.line_text(line) for line in lines][1:], LINES)
        self.assertAlmostEqual(lines[1][1][0], 10.5)
        self.assertEqual(wl.parse_krc(b"not krc"), [])


class Checks(unittest.TestCase):
    def test_same_recording(self):
        self.assertTrue(wl.agrees(timed(LINES, start=10.3), LRC, None))
        self.assertFalse(wl.agrees(timed(LINES, start=13), LRC, None))  # another edit: three seconds late
        self.assertFalse(wl.agrees(timed(["Nothing here", "is the same", "as that song", "at all"]), LRC, None))

    def test_without_line_times(self):
        self.assertTrue(wl.agrees(timed(LINES), None, "\n".join(LINES)))
        self.assertFalse(wl.agrees(timed(LINES), None, "A completely different song\nwith other words"))

    def test_romanized_line_lyrics_are_compared_by_time(self):
        native = timed(["夜の ガラス", "雨の 港", "窓の 秘密", "名前を 知る"])
        self.assertTrue(wl.agrees(native, LRC, None))
        self.assertFalse(wl.agrees(timed(["夜の ガラス", "雨の 港", "窓の 秘密", "名前を 知る"], start=12), LRC, None))

    def test_masked_words_come_from_the_line_lyrics(self):
        lines = timed(["Paper lanterns **** water", "Slowly t****** into rain", "Every ****** keeps a secret", "A **** nobody knows"])
        fixed = [wl.line_text(line) for line in wl.uncensor(lines, wl.timed_lines(LRC))]
        self.assertEqual(fixed[:3], LINES[:3])
        self.assertEqual(fixed[3], "A **** nobody knows")  # unknown words stay masked


class Lookups(unittest.TestCase):
    def find(self, reply, line_lyrics=True):
        match = {"duration": 60, "syncedLyrics": LRC, "plainLyrics": "\n".join(LINES)} if line_lyrics else None
        with mock.patch.object(media, "lrclib", return_value=match), mock.patch.object(media, "netease", return_value=None), \
                mock.patch.object(media, "lyrics_ovh", return_value=None), mock.patch.object(media, "http_json", side_effect=reply):
            return media.find_lyrics(TRACK, 60, time.monotonic() + 5)

    @staticmethod
    def kugou(url, deadline, quiet=()):
        if "krcs.kugou.com" in url:
            wrong = {"id": 1, "accesskey": "a", "song": "Paper Lanterns", "singer": "Somebody Else", "duration": 60000}
            return {"candidates": [wrong, {**wrong, "id": 2, "singer": "Invented Artist", "duration": 90000},
                                   {**wrong, "id": 3, "singer": "Invented Artist", "song": "Paper Lanterns (Explicit)"}]}
        if "lyrics.kugou.com" in url:
            assert "id=3" in url, url
            return {"content": base64.b64encode(krc(timed(LINES))).decode()}
        return None

    def test_word_times_replace_line_times(self):
        result = self.find(self.kugou)
        self.assertEqual((result["syncedSource"], result["source"]), ("Kugou", "LRCLIB"))
        self.assertIn("<00:10.500>lanterns", result["synced"])
        self.assertTrue(result["wordSync"])
        self.assertEqual(media.lrc_to_plain(result["synced"]).splitlines(), LINES)  # without the title and the credits

    def test_word_times_alone_also_give_plain_lyrics(self):
        result = self.find(self.kugou, line_lyrics=False)
        self.assertEqual((result["plain"].splitlines(), result["source"]), (LINES, "Kugou"))

    def test_failures_keep_the_line_lyrics(self):
        for reply in (OSError("down"), lambda *a, **k: None, lambda *a, **k: {"candidates": "junk", "ttml": "<tt timing=\"Word\"><p>"},
                      lambda *a, **k: ["unexpected"]):
            result = self.find(reply)
            self.assertEqual((result["synced"], result["syncedSource"], result["wordSync"]), (LRC, "LRCLIB", False))

    def test_a_slow_source_does_not_hold_up_the_song(self):
        def slow(*args, **kwargs):
            time.sleep(3)
        with mock.patch.object(wl, "WORD_BUDGET", 0.3):
            began = time.monotonic()
            result = self.find(slow)
        self.assertLess(time.monotonic() - began, 1.5)
        self.assertEqual(result["syncedSource"], "LRCLIB")


if __name__ == "__main__":
    unittest.main()
