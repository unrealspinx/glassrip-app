"""Saves your Spotify sign-in (the sp_dc cookie) on this PC so GlassRip can use Spotify canvases
as animated artwork when Apple Music has none. Run it again when the sign-in expires.

The cookie is typed hidden, never printed, and saved only in your GlassRip settings folder
(not in this code folder, so it can't reach GitHub). Delete that file to turn canvases off.
"""
import getpass
import re
import sys
import time

import media


def main():
    link = input("Spotify link to a song that shows a canvas in your Spotify app: ").strip()
    found = re.search(r"track[/:]([A-Za-z0-9]{22})", link)
    if not found:
        sys.exit("That isn't a Spotify song link (open.spotify.com/track/...).")
    cookie = getpass.getpass("Paste your sp_dc cookie (hidden, nothing will show): ").strip()
    if not re.fullmatch(r"[A-Za-z0-9_\-]{20,400}", cookie):
        sys.exit("That doesn't look like an sp_dc cookie value. Copy only its Value.")
    deadline = time.monotonic() + 25
    token = media.spotify_token(cookie, found.group(1), deadline)
    if not token:
        sys.exit("Spotify didn't accept that sign-in, so nothing was saved.")
    reply = media._private_get(media.CANVAS_SERVICE, {"Authorization": f"Bearer {token}",
                                                      "Content-Type": "application/x-protobuf",
                                                      "Accept": "application/protobuf"},
                               deadline, media.canvas_request(found.group(1)))
    print("Canvas found for that song." if media.canvas_video(reply) else
          "Signed in, but that song has no video canvas. Saving anyway.")
    path = media.spotify_cookie_file()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(cookie, encoding="utf-8")
    print(f"Saved. GlassRip will use it from the next song; no restart needed. File: {path}")


if __name__ == "__main__":
    main()
