"""What a prepared audio file really is: codec, container, sample rate, bit depth and channels, read from the
file itself, plus one classification and the text the app shows for it.

Only the file counts: never its name, a provider's quality label or a URL. `inspect` reads the headers with
mutagen, in this process (about a millisecond: FLAC's STREAMINFO, the ALAC or AAC sample description in M4A),
and asks FFprobe only for files mutagen doesn't know. FFprobe takes about 0.7 s to start from Python on Windows,
too long to add to every song. The tests check that both give the same answer.

Bit depth is only taken where the format states it: FLAC and ALAC headers (FFprobe: `bits_per_raw_sample`).
`sample_fmt` doesn't prove it (24-bit FLAC decodes to s32), and lossy codecs have no bit depth. Nothing here raises.
"""

import json
import shutil
import subprocess
from enum import Enum

import logs


class Quality(str, Enum):
    LOSSLESS = "lossless"
    HIRES = "hires"
    COMPRESSED = "compressed"
    UNKNOWN = "unknown"


LOSSLESS_CODECS = {"flac", "alac"}
COMPRESSED_CODECS = {"aac", "opus", "mp3", "vorbis"}
NAMES = {"flac": "FLAC", "alac": "ALAC", "aac": "AAC", "opus": "Opus", "mp3": "MP3", "vorbis": "Vorbis"}
CONTAINERS = {"flac": "flac", "mov,mp4,m4a,3gp,3g2,mj2": "m4a", "ogg": "ogg", "matroska,webm": "webm", "mp3": "mp3"}
HIRES_RATE = 48000  # Hi-Res Lossless: more than 16 bits, or more than 48 kHz
BADGES = {Quality.LOSSLESS: "Lossless", Quality.HIRES: "Hi-Res Lossless"}


def classify(codec, bit_depth=None, sample_rate=None):
    """The one place that decides. FLAC and ALAC are lossless; Hi-Res when more than 16 bits or more than
    48 kHz is known. AAC, Opus, MP3 and Vorbis are compressed whatever their bitrate. Anything else: unknown."""
    if codec in LOSSLESS_CODECS:
        hires = (bit_depth or 0) > 16 or (sample_rate or 0) > HIRES_RATE
        return Quality.HIRES if hires else Quality.LOSSLESS
    return Quality.COMPRESSED if codec in COMPRESSED_CODECS else Quality.UNKNOWN


def khz(rate):
    """44100 -> "44.1", 48000 -> "48", 192000 -> "192"."""
    return f"{round(rate / 1000, 2):g}"


def describe(kind, codec, bit_depth=None, sample_rate=None):
    """(badge, detail, label, spoken label). "Hi-Res Lossless", "24-bit/96 kHz", "Hi-Res Lossless · 24-bit/96 kHz",
    "Hi-Res Lossless, 24-bit, 96 kilohertz". Compressed audio is just its codec; unknown audio has no text."""
    if kind in BADGES:
        badge = BADGES[kind]
        shown = [f"{bit_depth}-bit" if bit_depth else None, f"{khz(sample_rate)} kHz" if sample_rate else None]
        spoken = [f"{bit_depth}-bit" if bit_depth else None, f"{khz(sample_rate)} kilohertz" if sample_rate else None]
        detail = "/".join(filter(None, shown)) or NAMES.get(codec, (codec or "").upper())
        spoken_detail = ", ".join(filter(None, spoken)) or detail
        return badge, detail, f"{badge} · {detail}", f"{badge}, {spoken_detail}"
    if kind == Quality.COMPRESSED:
        name = NAMES.get(codec, (codec or "").upper())
        return None, name, name, name
    return None, None, None, None


def number(value, low=1, high=10**7):
    """A positive whole number from FFprobe's text, or None for "N/A", 0 and nonsense."""
    try:
        found = int(float(value))
    except (TypeError, ValueError):
        return None
    return found if low <= found <= high else None


def record(codec, container=None, bit_depth=None, sample_rate=None, channels=None, bitrate=None, evidence="ffprobe"):
    """The audioQuality object the server stores and sends: measured values, the classification and its text."""
    kind = classify(codec, bit_depth, sample_rate)
    badge, detail, label, spoken = describe(kind, codec, bit_depth, sample_rate)
    return {"classification": kind.value, "lossless": kind in BADGES, "codec": codec, "container": container,
            "bitDepth": bit_depth, "sampleRate": sample_rate, "channels": channels, "bitrate": bitrate,
            "evidence": evidence, "badge": badge, "detail": detail, "label": label, "spokenLabel": spoken}


UNKNOWN = record(None)


def from_ffprobe(found):
    """The record for FFprobe's JSON (-show_streams -show_format). Unknown when there is no audio stream."""
    try:
        stream = next(s for s in found.get("streams") or [] if s.get("codec_type") == "audio")
    except (AttributeError, StopIteration):
        return dict(UNKNOWN)
    codec = str(stream.get("codec_name") or "").lower() or None
    form = (found.get("format") or {}).get("format_name")
    lossless = codec in LOSSLESS_CODECS
    return record(codec, CONTAINERS.get(form, form),
                  bit_depth=number(stream.get("bits_per_raw_sample"), 8, 32) if lossless else None,
                  sample_rate=number(stream.get("sample_rate")), channels=number(stream.get("channels"), 1, 64),
                  bitrate=number(stream.get("bit_rate")))


def read_headers(path):
    """The record from the file's own headers, read with mutagen, or None if mutagen doesn't know the file."""
    try:
        from mutagen import File
        found = File(path)
        info = found.info if found is not None else None
    except Exception:
        return None
    if info is None:
        return None
    kind = type(found).__name__
    if kind == "FLAC":
        codec, container = "flac", "flac"
    elif kind == "MP4":
        name = str(getattr(info, "codec", "") or "").lower()
        # FLAC in MP4 is left to FFprobe: mutagen gives it no sample rate
        codec, container = ("aac" if name.startswith("mp4a") else name if name in ("alac", "opus") else None), "m4a"
    else:
        codec, container = {"OggOpus": ("opus", "ogg"), "OggVorbis": ("vorbis", "ogg"), "MP3": ("mp3", "mp3")}.get(kind, (None, None))
    if not codec:
        return None
    lossless = codec in LOSSLESS_CODECS
    rate = 48000 if codec == "opus" else number(getattr(info, "sample_rate", None))  # Opus always decodes at 48 kHz
    return record(codec, container, bit_depth=number(getattr(info, "bits_per_sample", None), 8, 32) if lossless else None,
                  sample_rate=rate, channels=number(getattr(info, "channels", None), 1, 64),
                  bitrate=None if lossless else number(getattr(info, "bitrate", None)),  # for ALAC it is only nominal
                  evidence="mutagen")


def inspect(path, form=None):
    """The record for an audio file: its headers, or FFprobe for files mutagen doesn't know. None only when it
    can't be known now (FFprobe needed but not installed or timed out), so it can be tried again later."""
    return read_headers(path) or probe(path, form)


def probe(path, form=None, timeout=10):
    """The record for an audio file, or None when FFprobe couldn't run (not installed, timed out), so it can be
    tried again later. A file FFprobe reads but finds no audio in is unknown. `form` forces the demuxer, for
    files from elsewhere."""
    if not shutil.which("ffprobe"):
        return None
    cmd = ["ffprobe", "-hide_banner", "-v", "error", "-protocol_whitelist", "file", *(["-f", form] if form else []),
           "-select_streams", "a:0", "-show_entries",
           "stream=codec_type,codec_name,sample_rate,channels,bits_per_raw_sample,bit_rate:format=format_name",
           "-of", "json", str(path)]
    try:
        done = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=timeout,
                              stdin=subprocess.DEVNULL, **({"creationflags": logs.PRIORITY_FLAG} if logs.PRIORITY_FLAG else {}))
    except (OSError, subprocess.SubprocessError):
        return None
    try:
        found = json.loads(done.stdout or "{}")
    except ValueError:
        found = {}
    return from_ffprobe(found) if done.returncode == 0 else dict(UNKNOWN)


def combine(output, source):
    """The record of a converted copy (FLAC made into ALAC for the iPhone) with what it was made from. The copy's
    own measurements decide; a copy made from compressed audio is never called lossless."""
    if not output or not source or not source.get("codec"):
        return output
    combined = dict(output, sourceCodec=source["codec"], sourceBitDepth=source.get("bitDepth"),
                    sourceSampleRate=source.get("sampleRate"))
    if output.get("lossless") and not source.get("lossless"):
        return dict(combined, **{k: v for k, v in record(source["codec"], output.get("container"),
                                                          sample_rate=output.get("sampleRate"),
                                                          channels=output.get("channels"),
                                                          bitrate=output.get("bitrate")).items()
                                 if k in ("classification", "lossless", "badge", "detail", "label", "spokenLabel")})
    return combined


def changed_depth(output, source):
    """A log line when converting changed the bit depth or sample rate, else None."""
    if not output or not source or not (output.get("lossless") and source.get("lossless")):
        return None
    changes = [f"{name} {source.get(field)} -> {output.get(field)}" for name, field in (("bit depth", "bitDepth"), ("sample rate", "sampleRate"))
               if source.get(field) and output.get(field) and source.get(field) != output.get(field)]
    return ", ".join(changes) or None
