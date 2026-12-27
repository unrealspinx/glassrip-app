"""Artist and album pages: YouTube Music data, the bio without its citation, signatures named for the artist,
album audio versions, finding pages by name, and extras that fail without failing the page."""
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pages  # noqa: E402

SZA = "UCeKDV9JgivrXehVluw5bKFA"
ALBUM = "MPREb_3JyixegyWqm"
COVER = "https://lh3.googleusercontent.com/abc=w2880-h1200-p-l90-rj"
ART = "https://yt3.googleusercontent.com/def=w544-h544-l90-rj"
DESCRIPTION = ("Solána Imani Rowe, known professionally as SZA, is an American singer-songwriter.\n\n"
               "From Wikipedia (https://en.wikipedia.org/wiki/SZA) under Creative Commons Attribution CC-BY-SA 3.0 "
               "(http://creativecommons.org/licenses/b...)")


def wikimedia(file):
    return f"https://upload.wikimedia.org/wikipedia/commons/a/a3/{file}?utm_source=commons.wikimedia.org"


def signature(file, fmt, width=400, height=200, license_name="PD-signature"):
    return {"asset": {"url": wikimedia(file), "format": fmt, "width": width, "height": height},
            "license": {"name": license_name, "status": "known"}}


class FakeYT:
    def __init__(self):
        self.calls = []
        self.searches = {}
        self.artist = {
            "name": "SZA", "description": DESCRIPTION, "thumbnails": [{"url": COVER}],
            "songs": {"results": [{"videoId": "aaaaaaaaaaa", "title": "Snooze", "isExplicit": True,
                                   "artists": [{"name": "SZA", "id": SZA}], "album": {"name": "SOS", "id": "MPREb_5ruOkUYLVZL"},
                                   "thumbnails": [{"url": ART}]},
                                  {"videoId": None, "title": "No ID"}]},
            "albums": {"results": [{"title": "SOS", "browseId": "MPREb_5ruOkUYLVZL", "year": "2022", "thumbnails": [{"url": ART}]}]},
            "singles": {"results": [{"title": "Saturn", "browseId": "MPREb_saturnSingle1", "type": "Single", "year": "2024"}]},
        }
        self.album = {
            "title": "Terrified .", "type": "Album", "year": "2026", "duration_seconds": 3300, "isExplicit": True,
            "artists": [{"name": "fakemink", "id": "UCh3InrfxPGYYE5zPwclqpfA"}], "thumbnails": [{"url": ART}],
            "audioPlaylistId": "OLAK5uy_terrified",
            "tracks": [
                {"videoId": "omv00000001", "title": "Terrified .", "artists": [{"name": "fakemink"}], "duration_seconds": 91, "trackNumber": 1},
                {"videoId": "omv00000002", "title": "All Eyes On Me", "artists": [{"name": "fakemink"}], "duration_seconds": 198, "trackNumber": 2},
                {"videoId": "omv00000003", "title": "Gone", "isAvailable": False, "trackNumber": 3},
                {"videoId": "omv00000004", "title": "Creep", "artists": [{"name": "fakemink"}], "trackNumber": 4},
            ]}
        self.playlist = {"tracks": [{"videoId": "atv00000001", "title": "Terrified ."},
                                    {"videoId": "atv00000002", "title": "All Eyes On Me"},
                                    {"videoId": "atv00000003", "title": "Gone"},
                                    {"videoId": "atv00000004", "title": "Something Else"}]}

    def get_artist(self, channel):
        self.calls.append(("artist", channel))
        return self.artist

    def get_album(self, browse):
        self.calls.append(("album", browse))
        return self.album

    def get_playlist(self, playlist, limit=None):
        self.calls.append(("playlist", playlist))
        return self.playlist

    def search(self, query, filter=None, limit=None):
        self.calls.append(("search", filter, query))
        return self.searches.get((filter, query), [])


def fake_result(video, title, artists, duration, source, url, thumbnail=None, album=None, explicit=None):
    return {k: v for k, v in {"key": "yt-" + video, "url": url, "title": title, "artists": artists or None,
                              "album": album, "duration": duration, "explicit": explicit, "source": source,
                              "artwork": f"art/yt-{video}", "thumbnail": thumbnail}.items() if v is not None}


class PageTests(unittest.TestCase):
    def setUp(self):
        self.yt = FakeYT()
        self.art = {}
        pages.setup(client=lambda: self.yt, result=fake_result, remember_art=self.art.__setitem__)
        pages._cache.clear()
        patcher = mock.patch.object(pages.media, "http_json", return_value=None)
        self.http = patcher.start()
        self.addCleanup(patcher.stop)
        warn = mock.patch.object(pages.media, "warn")
        warn.start()
        self.addCleanup(warn.stop)

    # names

    def test_names_compare_without_accents_brackets_or_featured_artists(self):
        self.assertEqual(pages.normalize("Solána"), "solana")
        self.assertEqual(pages.normalize("¥$"), "¥$")
        self.assertTrue(pages.same_title("luther (with SZA)", "luther"))
        self.assertTrue(pages.same_title("DO IT feat. Ty Dolla $ign", "DO IT"))
        self.assertFalse(pages.same_title("Dance With Me", "Dance"))
        self.assertTrue(pages.has_artist(["Kendrick Lamar", "SZA"], "Kendrick Lamar, SZA"))
        self.assertFalse(pages.has_artist(["Nick Drake"], "Drake"))

    def test_citation_is_cut_and_its_article_kept(self):
        bio, url = pages.strip_citation(DESCRIPTION)
        self.assertTrue(bio.endswith("singer-songwriter."))
        self.assertNotIn("Wikipedia", bio)
        self.assertEqual(url, "https://en.wikipedia.org/wiki/SZA")
        self.assertEqual(pages.strip_citation("An artist's own words."), ("An artist's own words.", None))
        self.assertEqual(pages.strip_citation(None), (None, None))

    # signatures

    def test_only_files_named_for_the_artist(self):
        self.assertTrue(pages.named_for(wikimedia("Drake_sig.svg"), "Drake"))
        self.assertFalse(pages.named_for(wikimedia("Francis_Drake_Signature.svg"), "Drake"))
        self.assertFalse(pages.named_for(wikimedia("Drake_Bell_signature.png"), "Drake"))
        self.assertFalse(pages.named_for(wikimedia("Dawsonne_Drake%27s_signature.svg"), "Drake"))
        self.assertTrue(pages.named_for(wikimedia("Taylor_Swift_signature.svg"), "Taylor Swift"))
        self.assertTrue(pages.named_for(wikimedia("Kanyewestsignature.svg"), "Kanye West"))
        self.assertTrue(pages.named_for(wikimedia("SZA_sig.png"), "SZA"))

    def test_signature_prefers_an_svg_rendered_by_wikimedia(self):
        self.http.return_value = {"signatures": [
            signature("Francis_Drake_Signature.svg", "svg"),
            signature("Drake_sig.jpg", "jpeg"),
            signature("Drake_sig.png", "png", 300, 100),
            signature("Drake_sig.svg", "svg", 2665, 741),
            {"asset": {"url": "https://example.com/Drake_sig.svg", "format": "svg"}},
        ]}
        found = pages.signature_for("Drake")
        self.assertEqual(found["url"], "https://upload.wikimedia.org/wikipedia/commons/thumb/a/a3/Drake_sig.svg/960px-Drake_sig.svg.png")
        self.assertAlmostEqual(found["aspect"], 3.596, places=2)
        self.assertIn("artist=Drake", self.http.call_args[0][0])

    def test_no_signature_when_the_service_has_none(self):
        self.assertIsNone(pages.signature_for("Nobody"))
        self.http.return_value = {"signatures": [signature("Someone_Else_sig.svg", "svg")]}
        self.assertIsNone(pages.signature_for("Nobody"))

    # Wikipedia

    def test_wikipedia_skips_disambiguation_and_non_musicians(self):
        self.http.return_value = {"query": {
            "redirects": [{"from": "Future (rapper)", "to": "Future (rapper)"}],
            "pages": [
                {"title": "Future", "pageprops": {"disambiguation": ""}, "extract": "Future may refer to:"},
                {"title": "Future (musician)", "missing": True},
                {"title": "Future (rapper)", "description": "American rapper (born 1983)", "extract": "Nayvadius Wilburn..."},
            ]}}
        self.assertEqual(pages.wikipedia_bio("Future"), "Nayvadius Wilburn...")
        self.http.return_value = {"query": {"pages": [{"title": "Sia", "description": "Ancient city", "extract": "A city."}]}}
        self.assertIsNone(pages.wikipedia_bio("Sia"))

    def test_album_description_is_short_and_needs_the_artist(self):
        text = ("Graduation is the third studio album by Kanye West.[1] It was released on September 11, 2007. "
                "Recording took place over two years. It sold 957,000 copies in its first week.\n\nMore later.")
        self.assertEqual(pages.shortened(text), "Graduation is the third studio album by Kanye West. It was released "
                                                "on September 11, 2007. Recording took place over two years.")
        self.assertIsNone(pages.shortened(""))
        self.http.return_value = {"query": {"pages": [
            {"title": "Graduation (Kanye West album)", "missing": True},
            {"title": "Graduation (album)", "description": "2007 studio album by Kanye West", "extract": text},
            {"title": "Graduation", "description": "Awarding of a degree", "extract": "Graduation is..."}]}}
        self.assertTrue(pages.wikipedia_album("Graduation", "Kanye West").startswith("Graduation is the third"))
        self.assertIsNone(pages.wikipedia_album("Graduation", "Someone Else"))
        self.assertIn("titles=Graduation+%28Kanye+West+album%29", self.http.call_args_list[0][0][0])

    def test_album_description_prefers_youtube_musics_text(self):
        data = {"title": "SOS", "description": DESCRIPTION}
        self.assertTrue(pages.album_about(data, "SZA").endswith("singer-songwriter."))
        self.http.assert_not_called()

    # artist pages

    def test_artist_page_uses_youtube_musics_wikipedia_text(self):
        asked = []

        def http(url, deadline, **_):
            asked.append(url)
            return {"signatures": [signature("SZA_sig.svg", "svg", 400, 347)]} if "signatures" in url else None
        self.http.side_effect = http
        page = pages.artist_page(SZA)
        self.assertFalse(any("wikipedia.org" in url for url in asked))  # YouTube Music's text is already Wikipedia's
        self.assertEqual(page["name"], "SZA")
        self.assertTrue(page["bio"].startswith("Solána Imani Rowe"))
        self.assertNotIn("Creative Commons", page["bio"])
        self.assertIn("960px-SZA_sig.svg.png", page["signature"]["url"])
        self.assertTrue(page["cover"].startswith("art/pg-"))
        self.assertIn("=w1200-h1200-p-l90-rj", self.art[page["cover"][4:]])
        self.assertEqual([s["title"] for s in page["songs"]], ["Snooze"])
        self.assertEqual(page["songs"][0]["albumId"], "MPREb_5ruOkUYLVZL")
        self.assertEqual(page["songs"][0]["artistRefs"], [{"name": "SZA", "id": SZA}])
        self.assertEqual(page["albums"][0]["kind"], "Album")
        self.assertEqual(page["singles"][0]["kind"], "Single")
        self.assertEqual(page["share"], f"https://music.youtube.com/channel/{SZA}")

    def test_artist_page_survives_failing_extras_and_asks_wikipedia_without_a_citation(self):
        self.yt.artist = dict(self.yt.artist, description="Promo text.", songs={}, albums={}, singles={})
        asked = []

        def http(url, deadline, **_):
            asked.append(url)
            raise OSError("network down")
        self.http.side_effect = http
        page = pages.artist_page(SZA)
        self.assertEqual(page["bio"], "Promo text.")
        self.assertNotIn("signature", page)
        self.assertEqual((page["songs"], page["albums"], page["singles"]), ([], [], []))
        self.assertTrue(any("wikipedia.org" in url for url in asked))

    def test_artist_found_by_name_through_a_song_then_cached(self):
        self.yt.searches[("songs", "Snooze SZA")] = [
            {"title": "Snooze (Acoustic)", "artists": [{"name": "SZA", "id": SZA}]}]
        page = pages.artist_page(name="SZA", song_title="Snooze")
        self.assertEqual(page["id"], SZA)
        calls = len(self.yt.calls)
        pages.artist_page(SZA)
        self.assertEqual(len(self.yt.calls), calls)  # the second visit comes from the cache

    def test_artist_search_takes_only_an_exact_name(self):
        self.yt.searches[("artists", "Drake")] = [{"artist": "Nick Drake", "browseId": "UC" + "n" * 22}]
        with self.assertRaises(pages.NotFound):
            pages.artist_page(name="Drake")
        self.yt.searches[("artists", "Drake")].append({"artist": "Drake", "browseId": "UC" + "d" * 22})
        self.assertEqual(pages.find_artist("Drake"), "UC" + "d" * 22)

    # the artist above the search results

    def artist_search(self):
        self.yt.searches[("artists", "sza")] = [
            {"artist": "SZA Fan Club", "browseId": "UC" + "f" * 22},
            {"artist": "SZA", "browseId": SZA, "thumbnails": [{"url": ART}]}]

    def test_artist_hit_takes_spotifys_name_and_picture(self):
        self.artist_search()
        spotify = mock.Mock(return_value={"name": "SZA", "id": "7tYKF4w9nC0nq9CsPZTHyP",
                                          "image": "https://i.scdn.co/image/ab6761610000e5ebfd0a9fb6c252a3ba44079acf"})
        hit = pages.artist_hit("sza", spotify)
        self.assertEqual((hit["name"], hit["id"], hit["imageSource"]), ("SZA", SZA, "spotify"))
        self.assertEqual(self.art[hit["image"][len("art/"):]], "https://i.scdn.co/image/ab6761610000e5ebfd0a9fb6c252a3ba44079acf")
        self.assertIs(pages.artist_hit("SZA ", spotify), hit)  # cached by the name as compared
        spotify.assert_called_once_with("SZA")

    def test_artist_hit_falls_back_to_apple_then_youtube_music(self):
        self.artist_search()
        self.http.return_value = {"results": [{"artistName": "SZA", "artistLinkUrl": "https://music.apple.com/us/artist/sza/605800394?uo=4"}]}
        apple = "https://is1-ssl.mzstatic.com/image/thumb/AMCArtistImages221/v4/6e/00/30/x_cropped.png/1200x630cw.png"
        with mock.patch.object(pages.media, "web_page", return_value=f'<meta property="og:image" content="{apple}">'):
            hit = pages.artist_hit("sza", spotify=mock.Mock(side_effect=RuntimeError("no sign-in")))
        self.assertEqual(hit["imageSource"], "apple-music")
        self.assertTrue(self.art[hit["image"][len("art/"):]].endswith("/x_cropped.png/600x600cc.jpg"))

        pages._cache.clear()
        with mock.patch.object(pages.media, "web_page", return_value='<meta property="og:image" content="https://music.apple.com/assets/meta/apple-music.png">'):
            hit = pages.artist_hit("sza", spotify=lambda name: {"name": "Someone Else", "image": "https://i.scdn.co/image/" + "a" * 40})
        self.assertEqual(hit["imageSource"], "youtube-music")
        self.assertEqual(hit["name"], "SZA")

    def test_no_artist_hit_without_an_exact_name(self):
        self.yt.searches[("artists", "snooze")] = [{"artist": "SZA", "browseId": SZA}]
        spotify = mock.Mock()
        self.assertIsNone(pages.artist_hit("snooze", spotify))
        self.assertIsNone(pages.artist_hit("snooze", spotify))
        self.assertEqual(len([c for c in self.yt.calls if c[0] == "search"]), 1)  # the miss is remembered too
        spotify.assert_not_called()
        self.assertIsNone(pages.artist_hit("  ", spotify))

    def test_unknown_ids_are_not_found_not_a_failure(self):
        def missing(_):
            raise KeyError("Unable to find 'contents'")
        self.yt.get_album = self.yt.get_artist = missing
        with self.assertRaises(pages.NotFound):
            pages.album_page(ALBUM)
        with self.assertRaises(pages.NotFound):
            pages.artist_page(SZA)

    def test_bad_ids_are_refused(self):
        with self.assertRaises(pages.BadRequest):
            pages.artist_page("not-a-channel")
        with self.assertRaises(pages.BadRequest):
            pages.album_page("watch?v=x")
        with self.assertRaises(pages.BadRequest):
            pages.album_page()

    # album pages

    def test_album_page_plays_the_album_audio_versions(self):
        page = pages.album_page(ALBUM)
        keys = [t["key"] for t in page["tracks"]]
        self.assertEqual(keys, ["yt-atv00000001", "yt-atv00000002", "yt-omv00000004"])  # "Gone" unavailable, "Creep" misaligned
        self.assertEqual([t["trackNumber"] for t in page["tracks"]], [1, 2, 4])
        self.assertTrue(all(t["album"] == "Terrified ." and t["albumId"] == ALBUM for t in page["tracks"]))
        self.assertTrue(all("=w400-h400" in t["thumbnail"] for t in page["tracks"]))  # the album's art, not a video still
        self.assertEqual(page["artists"], [{"name": "fakemink", "id": "UCh3InrfxPGYYE5zPwclqpfA"}])
        self.assertEqual((page["kind"], page["year"], page["duration"]), ("Album", "2026", 3300))
        self.assertEqual(page["share"], f"https://music.youtube.com/browse/{ALBUM}")

    def test_album_page_without_audio_versions_keeps_video_ids(self):
        self.yt.playlist = None  # get_playlist fails
        page = pages.album_page(ALBUM)
        self.assertEqual(page["tracks"][0]["key"], "yt-omv00000001")

    def test_album_found_through_a_song_with_matching_length(self):
        self.yt.searches[("songs", "All Eyes On Me fakemink")] = [
            {"title": "All Eyes On Me", "artists": [{"name": "fakemink"}], "duration_seconds": 260,
             "album": {"name": "Terrified .", "id": "MPREb_wrongLength"}},
            {"title": "All Eyes On Me", "artists": [{"name": "fakemink"}], "duration_seconds": 198,
             "album": {"name": "Terrified .", "id": ALBUM}}]
        self.assertEqual(pages.find_album("Terrified .", "fakemink", "All Eyes On Me", 197), ALBUM)

    def test_album_search_when_no_song_matches(self):
        self.yt.searches[("albums", "SOS SZA")] = [
            {"title": "SOS", "artists": [{"name": "Someone"}], "browseId": "MPREb_otherArtist1"},
            {"title": "SOS (Deluxe)", "artists": [{"name": "SZA"}], "browseId": "MPREb_5ruOkUYLVZL"}]
        self.assertEqual(pages.find_album("SOS", "SZA", "Not On YouTube"), "MPREb_5ruOkUYLVZL")
        with self.assertRaises(pages.NotFound):
            pages.album_page(title="Missing", artist="SZA")


if __name__ == "__main__":
    unittest.main()
