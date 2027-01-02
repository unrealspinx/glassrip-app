"""Invented songs with drawn covers for the simulator screenshots (macOS: uses afconvert and sips).

Usage: python3 ci/fixtures.py path/to/Documents
"""
import json, math, struct, subprocess, sys, tempfile, time, uuid, wave, zlib
from pathlib import Path

SIZE = 600


def png(path, color):
    rows = bytearray()
    for y in range(SIZE):
        rows.append(0)
        for x in range(SIZE):
            rows += bytes(color(x / SIZE, y / SIZE))
    chunk = lambda kind, data: struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", SIZE, SIZE, 8, 2, 0, 0, 0))
                     + chunk(b"IDAT", zlib.compress(bytes(rows), 6)) + chunk(b"IEND", b""))


def stripes(x, y):
    """Colours along the bottom, with a sun above."""
    if (x - .5) ** 2 + (y - .4) ** 2 < .05:
        return 250, 210, 70
    bands = [(214, 73, 51), (240, 160, 60), (60, 140, 90), (40, 90, 170), (230, 120, 160)]
    return bands[int(x * 9 + math.sin(y * 9)) % 5] if y > .55 else (110, 170, 220)


def white(x, y):
    """Black lettering on white, and a dark label in the corner."""
    if x > .84 and .9 < y < .975:
        return 20, 20, 20
    return (0, 0, 0) if .4 < y < .55 and int(x * 14) % 2 and .1 < x < .9 else (255, 255, 255)


def dark(x, y):
    """Nearly black, not quite."""
    return (170, 175, 180) if (x - .45) ** 2 + (y - .4) ** 2 < .04 else (12, 11, 13)


def photo(x, y):
    """Like a photograph: an evening sky over water, uneven and grainy down to the edge, with small lettering at the top."""
    if .05 < y < .09 and .3 < x < .7 and int(x * 50) % 2:
        return 245, 240, 230
    grain = (math.sin(x * 9187.1 + y * 5273.7) * 43758.5) % 1 * 22 - 11
    wave = 14 * math.sin(x * 11 + y * 37) * (y > .6)
    red, green, blue = (225 - 120 * y, 140 - 70 * y, 120 - 10 * y) if y < .6 else (70 - 40 * (y - .6) + 90 * (abs(x - .3) < .09), 80, 105)
    return tuple(max(0, min(255, int(c + grain + wave))) for c in (red, green, blue))


def pale(x, y):
    """Pink at the sides and nearly white in the middle, down to the edge."""
    if (x - .5) ** 2 + (y - .3) ** 2 < .03:
        return 255, 252, 252
    mix = max(0.0, 1 - abs(x - .55) * 2.6) if y > .42 else 0.0
    mix = min(1.0, mix * 1.5)
    return tuple(int(a + (b - a) * mix) for a, b in zip((226, 48, 140 - 60 * x), (252, 246, 248)))


def poster(ground, shape, low):
    """A flat drawn cover: a disc over two bands of colour."""
    def color(x, y):
        if (x - .5) ** 2 + (y - .45) ** 2 < .06:
            return shape
        return low if y > .62 + .05 * math.sin(x * 7) else ground
    return color


def rimmed(x, y):
    """A gold box with a bright highlight along its top and bottom edges."""
    if y < .018 or y > .985:
        return (255, 232, 150)
    if (x - .5) ** 2 + (y - .5) ** 2 < .12:
        return (60, 40, 24)
    return (int(190 - 50 * abs(x - .5)), int(140 - 40 * abs(x - .5)), 52)


def split(x, y):
    """White down the left, nearly black down the right, blue between: neither white nor black text reads over all of it."""
    way = min(1.0, max(0.0, (x - .22) / .6 + .03 * math.sin(y * 11)))
    stops = [(255, 255, 255), (96, 146, 166), (8, 12, 16)]
    part, low = min(1, int(way * 2)), way * 2 - min(1, int(way * 2))
    return tuple(int(a + (b - a) * low) for a, b in zip(stops[part], stops[part + 1]))


COVERS = {"split": split, "rim": rimmed, "stripes": stripes, "pale": pale, "white": white, "dark": dark, "photo": photo,
          "p0": poster((32, 54, 92), (236, 120, 84), (18, 30, 58)), "p1": poster((206, 88, 70), (250, 224, 170), (132, 42, 48)),
          "p2": poster((38, 104, 96), (238, 190, 90), (16, 58, 60)), "p3": poster((118, 84, 150), (244, 176, 190), (62, 40, 98)),
          "p4": poster((222, 168, 72), (70, 48, 60), (164, 92, 44)), "p5": poster((84, 130, 176), (244, 240, 226), (40, 70, 116))}

PLAYLISTS = {  # name: songs as (artist, title, album), none of them real
    "Paper Mornings": [("Paper Cranes", "First Light on the Kettle", "Small Rooms"), ("Tin Harbor", "Ferry Song", "Low Water"),
                       ("Mira Vale", "Half a Map", "Half a Map"), ("The Sample Band", "Copper Sky", "Weather Permitting"),
                       ("Paper Cranes", "Window Seat", "Small Rooms"), ("Night Bus Choir", "Terminal Nine", "Timetables"),
                       ("Mira Vale", "Salt and Static", "Half a Map"), ("Tin Harbor", "Not in the Catalogue", "Low Water"),
                       ("Odd Lanterns", "Slow Applause", "Odd Lanterns"), ("The Sample Band", "Every Other Tuesday", "Weather Permitting"),
                       ("Night Bus Choir", "Window Down", "Timetables"), ("Odd Lanterns", "Good Evening, Moth", "Odd Lanterns")],
    "Late Train Home": [("Night Bus Choir", "Terminal Nine", "Timetables"), ("Odd Lanterns", "Slow Applause", "Odd Lanterns"),
                        ("Mira Vale", "Salt and Static", "Half a Map")]}


def playlists(folder):
    """Playlists as the app keeps them, just imported: it still has to find, draw and download everything."""
    folder.mkdir(parents=True, exist_ok=True)
    now = time.time() - 978307200  # Swift counts from 2001
    for number, (name, songs) in enumerate(PLAYLISTS.items()):
        made = {"id": str(uuid.uuid4()).upper(), "name": name, "created": now - number * 60, "songs": [
            {"id": str(uuid.uuid4()).upper(), "listed": {"title": t, "artists": [a]}, "added": now - number * 60} for a, t, _ in songs]}
        if number:
            made.update(owner="Sample Listener", coverPath="art/photo", link="https://open.spotify.com/playlist/0000000000000000000000")
        (folder / f"{made['id']}.json").write_text(json.dumps(made), encoding="utf-8")


def logo(path):
    """Block letters on nothing, with a wide empty margin around them, as some artists' logos have."""
    width, height = 640, 240
    rows = bytearray()
    for y in range(height):
        rows.append(0)
        for x in range(width):
            ink = 190 <= x < 450 and 60 <= y < 180 and ((x - 190) // 52) % 2 == 0
            rows += bytes((255, 255, 255, 255 if ink else 0))
    chunk = lambda kind, data: struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
                     + chunk(b"IDAT", zlib.compress(bytes(rows), 6)) + chunk(b"IEND", b""))


def covers(folder):
    logo(folder / "logo.png")
    made = {}
    for name, color in COVERS.items():
        source = folder / f"{name}.png"
        png(source, color)
        made[name] = folder / f"{name}.jpg"
        subprocess.run(["sips", "-s", "format", "jpeg", str(source), "--out", str(made[name])], check=True, stdout=subprocess.DEVNULL)
    return made


LINES = [("Invented words drift over", "the harbor", True), ("Every window holds a light", "", False),
         ("Glass and water once again", "glass and water", False), ("Counting seconds with the tide", "", False),
         ("Last line of a made-up verse", "made up", True), ("Around and round it goes", "", False)]


def lyrics():
    """Word times, with a second voice in brackets whose adlib is in brackets too."""
    out, at = ["[ti:Sample]"], 1.0
    stamp = lambda t: f"{int(t // 60):02d}:{t % 60:06.3f}"
    for number in range(5):
        for text, adlib, other in LINES:
            words = text.split()
            line, t = f"[{stamp(at)}]", at
            for index, word in enumerate(words):
                line += f"<{stamp(t)}>{'(' if other and index == 0 else ''}{word} "
                t += .45
            if adlib:
                line += f"<{stamp(t)}>({adlib}){')' if other else ''}<{stamp(t + .8)}>"
            else:
                line = line.rstrip() + f"{')' if other else ''}<{stamp(t)}>"
            out.append(line)
            at += 4
    return "\n".join(out)


SPANISH = [("Llevo un barco de papel", "I carry a paper boat"), ("por la calle del molino,", "down the street of the mill,"),
           ("y la lluvia va despacio cantando conmigo", "and the rain goes slowly, singing along with me"), ("Azul, azul la ventana (¿me oyes cantar?)", "Blue, blue is the window (can you hear me sing?)")]


def spanish():
    """Invented Spanish lines with word times, and their translation with the lines' times."""
    song, meaning, at = [], [], 1.0
    stamp = lambda t: f"{int(t // 60):02d}:{t % 60:06.3f}"
    for _ in range(6):
        for text, english in SPANISH:
            t, line = at, f"[{stamp(at)}]"
            for word in text.split():
                line += f"<{stamp(t)}>{word} "
                t += .7
            song.append(line.rstrip() + f"<{stamp(t)}>")
            meaning.append(f"[{stamp(at)}]{english}")
            at = t + .3
    return "\n".join(song), "\n".join(meaning)


def main():
    docs = Path(sys.argv[1])
    docs.mkdir(parents=True, exist_ok=True)
    tmp = Path(tempfile.mkdtemp())
    wav = tmp / "tone.wav"
    second = b"".join(struct.pack("<h", int(2500 * math.sin(i / 22050 * 2 * math.pi * 220))) for i in range(22050))
    with wave.open(str(wav), "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(22050)
        w.writeframes(second * 120)
    made = covers(tmp)
    for title, cover, clip in (("Harbor Lights", "photo", False), ("Night Shift", "dark", False), ("White Room", "white", False),
                               ("Moving Tide", "stripes", True), ("Color Field", "stripes", False), ("Pink Crest", "pale", False),
                               ("Barco de Papel", "photo", True),
                               ("Gold Rim", "rim", False), ("Half Light", "split", False)):
        audio = docs / f"Sample Artist - {title}.m4a"
        subprocess.run(["afconvert", "-f", "m4af", "-d", "aac", str(wav), str(audio)], check=True)
        Path(f"{audio}.jpg").write_bytes(made[cover].read_bytes())
        text, meaning = spanish() if title == "Barco de Papel" else (lyrics(), None)
        Path(f"{audio}.lrc").write_text(text, encoding="utf-8")
        if clip:
            Path(f"{audio}.motion.mp4").write_bytes(Path(__file__).with_name("motion.mp4").read_bytes())
        Path(f"{audio}.json").write_text(json.dumps({
            "title": title, "artists": ["Sample Artist"], "album": "Screenshot Sessions", "albumArtist": "Sample Artist",
            "duration": 120, "explicit": cover == "white", "syncedLyricsSource": "lrc.red", "wordSync": True,
            **({"audioQuality": QUALITY[title]} if title in QUALITY else {}),
            **({"translations": {"en": meaning}} if meaning else {})}), encoding="utf-8")
        time.sleep(1.1)  # the newest comes first in the library


# For the badges on an album page.
QUALITY = {
    "Harbor Lights": {"classification": "compressed", "codec": "eac3", "atmos": True, "badge": "Dolby Atmos", "detail": "E-AC-3"},
    "White Room": {"classification": "hires", "codec": "alac", "lossless": True, "bitDepth": 24, "sampleRate": 96000, "badge": "Hi-Res Lossless", "detail": "24-bit/96 kHz"},
}


if __name__ == "__main__":
    playlists(Path(sys.argv[2])) if sys.argv[1] == "playlists" else main()
