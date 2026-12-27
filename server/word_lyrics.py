"""Lyrics with a time for every word, written as enhanced LRC:

    [00:12.340]<00:12.340>Hello <00:12.800>world<00:13.200>

A stamp starts the text after it; the last one ends the line. Players that only know line
times skip the <...> stamps. Nothing here is estimated: a song without real word times gets none.
"""

import base64
import difflib
import re
import statistics
import threading
import time
import urllib.parse
import xml.etree.ElementTree as ElementTree
import zlib

import media

WORD_BUDGET = 6  # seconds; the sources run beside the line lyrics, so this rarely adds time
_LINE = re.compile(r"^\[(\d{1,3}):(\d{2}(?:\.\d{1,3})?)\](.*)$")
_CREDIT = re.compile(r"^\s*(lyrics|lyricist|written|composed|composer|produced|producer|arranged|mixed|mastered|作?词|作?詞|作?曲|编曲|編曲|"
                     r"制作人?|製作人?|混音|母带|录音|监制|出品|发行|和声|吉他|贝斯|鼓)\s*(by)?\s*[:：]", re.I)
_KRC_KEY = bytes((64, 71, 97, 119, 94, 50, 116, 71, 81, 54, 49, 45, 206, 210, 110, 105))


# ---------------------------------------------------------------- the common shape
# A line is a list of (start, end, text) in seconds; the text keeps the spaces around it.

def stamp(seconds):
    ms = max(0, round(seconds * 1000))
    return f"{ms // 60000:02d}:{ms % 60000 / 1000:06.3f}"


def line_text(line):
    return re.sub(r"\s+", " ", "".join(text for _, _, text in line)).strip()


def to_lrc(lines):
    """Each word keeps its own times, also when an adlib is sung over the words before it."""
    out = []
    for line in lines:
        parts, end = [f"[{stamp(line[0][0])}]"], None
        for start, stop, text in line:
            if end is not None and abs(start - end) > 0.02:
                parts.append(f"<{stamp(end)}>")  # a pause or an overlap: the word before it ends here
            parts.append(f"<{stamp(start)}>{text}")
            end = max(stop, start)
        out.append("".join(parts) + f"<{stamp(end)}>")
    return "\n".join(out)


def tidy(lines):
    """Drops empty lines and credits, puts the lines in order and joins loose spaces to the word before them."""
    clean = []
    for line in lines:
        words = []
        for start, stop, text in line:
            if not text.strip():
                if words:
                    words[-1] = (*words[-1][:2], words[-1][2].rstrip() + " ")
                continue
            words.append((start, stop, re.sub(r"\s+", " ", text)))
        if words and not _CREDIT.match(line_text(words)):
            words[0] = (*words[0][:2], words[0][2].lstrip())
            words[-1] = (*words[-1][:2], words[-1][2].rstrip())
            clean.append(words)
    return sorted(clean, key=lambda line: line[0][0])


# ---------------------------------------------------------------- formats

def seconds(value):
    """"1:02.345", "00:01:22.660", "12.3" or "12.3s" in seconds."""
    total = 0.0
    for part in value.removesuffix("s").split(":"):
        total = total * 60 + float(part)
    return total


def bracketed(words):
    """Background vocals in brackets, which is how the app tells them from the main words."""
    if not line_text(words) or line_text(words).startswith("("):
        return words
    words = list(words)
    words[0] = (*words[0][:2], "(" + words[0][2].lstrip())
    words[-1] = (*words[-1][:2], words[-1][2].rstrip() + ")")
    return words


def parse_ttml(text):
    """TTML with word times. Spans without a space between them are syllables of one word."""
    if "<!DOCTYPE" in text or "<!ENTITY" in text or 'timing="Word"' not in text:
        return []
    lines = []

    def walk(node, words):
        for child in node:
            name = child.tag.rpartition("}")[2]
            if name == "span" and child.get("begin") and child.get("end") and not len(child):
                words.append((seconds(child.get("begin")), seconds(child.get("end")), child.text or ""))
            elif name == "span" and not any(k.endswith("role") and v in ("x-translation", "x-roman") for k, v in child.attrib.items()):
                inner = []
                walk(child, inner)  # background vocals: sung after, or over, the main words
                if inner and any(k.endswith("role") and v == "x-bg" for k, v in child.attrib.items()):
                    inner = bracketed(inner)
                    if words and not words[-1][2].endswith(" "):
                        words.append((words[-1][1], words[-1][1], " "))
                words.extend(inner)
            if child.tail and child.tail.isspace() and words:
                words.append((words[-1][1], words[-1][1], " "))

    for node in ElementTree.fromstring(text).iter():
        if node.tag.rpartition("}")[2] == "p":
            words = []
            walk(node, words)
            if words:
                lines.append(words)
    return tidy(lines)


def parse_krc(data):
    """Kugou's word-timed format: compressed, with word times counted from the start of the line."""
    if data[:4] != b"krc1":
        return []
    inflate = zlib.decompressobj()
    text = inflate.decompress(bytes(b ^ _KRC_KEY[i % 16] for i, b in enumerate(data[4:])), 2 * 1024 * 1024).decode("utf-8", "replace")
    lines = []
    for raw in text.splitlines():
        head = re.match(r"^\[(\d+),\d+\]", raw)
        if head:
            begin = int(head[1])
            lines.append([((begin + int(at)) / 1000, (begin + int(at) + int(length)) / 1000, word)
                          for at, length, word in re.findall(r"<(\d+),(\d+),\d+>([^<]*)", raw)])
    return tidy([line for line in lines if line])


# ---------------------------------------------------------------- sources: each returns lines, best first

def better_lyrics(track, duration, deadline):
    params = {"s": track["title"], "a": track["artists"][0]}
    if track.get("album"):
        params["al"] = track["album"]
    if duration:
        params["d"] = round(duration)
    found = media.http_json("https://lyrics-api.boidu.dev/getLyrics?" + urllib.parse.urlencode(params), deadline,
                            quiet=(401, 404))  # 401: a song it hasn't looked up before
    ttml = found.get("ttml") if isinstance(found, dict) else None
    if not isinstance(ttml, str):
        return
    length = re.search(r'<body[^>]*\bdur="([\d:.]+)"', ttml)
    if duration and length and seconds(length[1]) > duration + 3:
        return media.log("Better Lyrics: timed for a longer recording, skipped")
    yield parse_ttml(ttml)


def kugou(track, duration, deadline):
    if not duration:
        return  # its search needs the length, and so does telling recordings apart
    found = media.http_json("https://krcs.kugou.com/search?" + urllib.parse.urlencode(
        {"ver": 1, "man": "yes", "client": "mobi", "hash": "", "duration": round(duration * 1000),
         "keyword": f"{track['artists'][0]} - {media.base_title(track['title'])}"}), deadline)
    tried = 0
    for item in (found.get("candidates") if isinstance(found, dict) else None) or []:
        length = (item.get("duration") or 0) / 1000
        candidate = {"trackName": re.sub(r"\s*\(explicit\)", "", str(item.get("song") or ""), flags=re.I),
                     "artistName": item.get("singer"), "duration": length}
        if abs(length - duration) > 2 or media.score_candidate(candidate, track, duration) is None:
            continue
        reply = media.http_json("https://lyrics.kugou.com/download?" + urllib.parse.urlencode(
            {"ver": 1, "client": "pc", "fmt": "krc", "charset": "utf8", "id": item.get("id"),
             "accesskey": item.get("accesskey")}), deadline)
        if isinstance(reply, dict) and reply.get("content"):
            lines = parse_krc(base64.b64decode(reply["content"]))
            heading = media.normalize(line_text(lines[0])) if lines else ""  # often "Title - Artist"
            title, artist = media.normalize(candidate["trackName"]), media.normalize(candidate["artistName"])
            yield lines[1:] if title in heading and artist in heading else lines
        tried += 1
        if tried == 2:
            return


SOURCES = (("Better Lyrics", better_lyrics), ("Kugou", kugou))


# ---------------------------------------------------------------- checking against the line lyrics

def timed_lines(lrc):
    """[(seconds, text)] of an LRC text."""
    found = []
    for raw in (lrc or "").splitlines():
        match = _LINE.match(raw.strip())
        text = media.WORD_STAMP.sub("", match[3]).strip() if match else ""
        if media.normalize(text):  # not "♪"
            found.append((int(match[1]) * 60 + float(match[2]), text))
    return found


def _alike(a, b):
    """The two lines start with the same words: sources break long lines in different places."""
    size = min(len(a), len(b), 16)
    return size > 1 and difflib.SequenceMatcher(None, a[:size], b[:size], autojunk=False).ratio() >= 0.75


def pair_up(lines, reference):
    """For each word-timed line, the nearest reference line within 6 seconds that starts alike, or None."""
    known = [(at, text, media.normalize(text).replace(" ", "")) for at, text in reference]
    pairs = []
    for line in lines:
        mine = media.normalize(line_text(line)).replace(" ", "")
        near = [(abs(at - line[0][0]), at, text) for at, text, plain in known if abs(at - line[0][0]) <= 6 and _alike(mine, plain)]
        pairs.append(min(near)[1:] if near else None)
    return pairs


def _latin(text):
    letters = [c for c in text if c.isalpha()]
    return sum(c < "\u0250" for c in letters) > len(letters) / 2


def agrees(lines, synced, plain):
    """True if these are the words of the same recording. The line lyrics were already matched to the audio, so they decide."""
    reference = timed_lines(synced)
    if len(reference) >= 3:
        if _latin(" ".join(text for _, text in reference)) and not _latin(" ".join(map(line_text, lines))):
            # LRCLIB often has Japanese or Korean songs in Latin letters only, so just the times can be compared.
            close = sum(any(abs(at - line[0][0]) <= 0.7 for at, _ in reference) for line in lines)
            return close >= 0.6 * len(lines)
        offsets = [line[0][0] - pair[0] for line, pair in zip(lines, pair_up(lines, reference)) if pair]
        return len(offsets) >= 0.5 * min(len(lines), len(reference)) and abs(statistics.median(offsets)) <= 1
    if plain:
        known = media.normalize(plain).replace(" ", "")
        found = sum(media.normalize(line_text(line)).replace(" ", "")[:16] in known for line in lines)
        return found >= 0.5 * len(lines)
    return True


def rejoin(lines, reference):
    """Kugou cuts long lines into pieces of a second or so. Pieces that together are one of the line lyrics
    become one line again, so the screen doesn't move in the middle of a sentence."""
    known = [(at, media.normalize(re.sub(r"\([^()]*\)", " ", text)).replace(" ", "")) for at, text in reference]
    result, i = [], 0
    while i < len(lines):
        best, size = 0.85, 1
        for count in range(2, min(5, len(lines) - i) + 1):
            joined = media.normalize(" ".join(map(line_text, lines[i:i + count]))).replace(" ", "")
            for at, text in known:
                if abs(at - lines[i][0][0]) <= 2:
                    score = difflib.SequenceMatcher(None, joined, text, autojunk=False).ratio()
                    if score > best:
                        best, size = score, count
        line = list(lines[i])
        for piece in lines[i + 1:i + size]:
            line[-1] = (*line[-1][:2], line[-1][2].rstrip() + " ")
            line += piece
        result.append(line)
        i += size
    return result


def add_adlibs(lines, reference):
    """Word-timed lyrics often leave out the adlibs that the line lyrics have in brackets. Each is put after the
    word it follows there, without a time of its own: it lights up when that word ends."""
    for i, (at, text) in enumerate(reference):
        until = reference[i + 1][0] if i + 1 < len(reference) else at + 10
        near = [line for line in lines if at - 1 <= line[0][0] < until]
        for match in re.finditer(r"\(([^()]+)\)", text):
            before = media.normalize(re.sub(r"\([^()]*\)", " ", text[:match.start()])).split()
            adlib = media.normalize(match[1])
            if not before or not adlib or any(media.normalize(line_text(line)).startswith(adlib) for line in near):
                continue  # nothing before it, or it already has a line of its own
            ends = [line for line in near if media.normalize(line_text(line)).split()[-1:] == before[-1:]]
            if len(ends) == 1 and not line_text(ends[0]).endswith(")"):
                start, stop, last = ends[0][-1]
                ends[0][-1] = (start, stop, last.rstrip() + " ")
                ends[0].append((stop, stop, match[0]))
    return lines


def uncensor(lines, reference):
    """Kugou masks some words ("sh*t"). Where the line lyrics have the word itself in that place, use it."""
    for line in lines:
        if "*" not in line_text(line):
            continue
        nearby = " ".join(text for at, text in reference if abs(at - line[0][0]) <= 6)  # lines may break elsewhere
        theirs = re.findall(r"[^\W_]+(?:['’][^\W_]*)*", nearby)
        mine = [media.normalize(text) if "*" not in text else "*" for _, _, text in line]
        matcher = difflib.SequenceMatcher(None, mine, [media.normalize(w) for w in theirs], autojunk=False)
        place = {m.a + k: m.b + k for m in matcher.get_matching_blocks() for k in range(m.size)}
        if len(place) < (len(mine) - mine.count("*")) / 2:
            continue
        for i, (start, stop, text) in enumerate(line):
            masked = re.search(r"[^\W_]*\*[\w*'’]*", text)
            around = [(k, place.get(k)) for k in (i - 1, i + 1) if 0 <= k < len(mine) and mine[k] != "*"]
            spots = {there + i - k for k, there in around if there is not None}
            if len(spots) != 1 or any(there is None for _, there in around):
                continue  # the words beside it must be there too
            at = spots.pop()
            if masked and 0 <= at < len(theirs) and (masked[0][0] == "*" or masked[0][0].lower() == theirs[at][0].lower()):
                line[i] = (start, stop, text.replace(masked[0], theirs[at]))
    return lines


# ---------------------------------------------------------------- lookup

class Lookup:
    """Asks every source at once, in the background. `result` waits only until the deadline."""

    def __init__(self, track, duration, deadline):
        self.found = {}
        self.deadline = min(deadline, time.monotonic() + WORD_BUDGET)
        self.threads = []
        if not track.get("title") or not track.get("artists"):
            return
        for name, source in SOURCES:
            thread = threading.Thread(target=self._ask, args=(name, source, dict(track), duration), daemon=True)
            thread.start()
            self.threads.append((name, thread))

    def _ask(self, name, source, track, duration):
        found = []
        try:
            for lines in source(track, duration, self.deadline):
                if len(lines) >= 3:
                    found.append(lines)
        except Exception as exc:  # a broken reply must not stop the other source
            media.warn(f"{name} word times failed: {type(exc).__name__}: {exc}")
        self.found[name] = found

    def result(self, synced, plain):
        """(enhanced LRC, source name) from the first source that fits the line lyrics, or None."""
        for name, thread in self.threads:
            thread.join(max(0, self.deadline - time.monotonic()))
            for lines in self.found.get(name) or []:
                if agrees(lines, synced, plain):
                    reference = timed_lines(synced)
                    lines = uncensor(lines, reference)
                    if name == "Kugou":  # Better Lyrics already breaks lines where Apple Music does
                        lines = rejoin(lines, reference)
                    return to_lrc(add_adlibs(lines, reference)), name
                media.log(f"{name}: word times don't fit this recording")
        return None
