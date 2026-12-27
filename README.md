# GlassRip

A personal audio streaming and offline-library app: a SwiftUI iPhone app (iOS 26+) and a small Python server that runs on your own computer. Made for one person's own use, for audio they are entitled to access. No accounts, ads or analytics. No warranty, and no support.

## Where audio comes from

- YouTube and YouTube Music (search and links), through yt-dlp
- JioSaavn (search and links), through [jiosaavn-api](https://github.com/sumitkolhe/jiosaavn-api) by Sumit Kolhe (MIT License), an unofficial third-party API not affiliated with JioSaavn. None of its code is included.
- Spotify track links: SpotDL reads the track's details and matches audio on YouTube Music
- Your own FLAC and ALAC files (**Settings > Music folder** in the tray utility)
- Optionally, an HTTPS audio addon that you add yourself. None is included, and no address or key comes with this code.

Artwork, lyrics and track details come from third-party services and may be missing.

## Server (Windows)

```powershell
winget install Python.Python.3.13
winget install Gyan.FFmpeg
winget install OpenJS.NodeJS.LTS
```

In the `server` folder, in a new PowerShell window:

```powershell
py -3.13 -m venv .venv
.\.venv\Scripts\python -m pip install -U -r requirements.txt
.\.venv\Scripts\python tray_app.py
```

Click **Start Server**, then **Copy Address**. If Windows Firewall asks, allow Python on private networks only. `server.py` also runs on its own, without the tray window, and on macOS and Linux. Set `RIP_TOKEN` (or the token in the tray's Settings) to require a token. Keep the port on your home network: the traffic is plain HTTP.

## Build the IPA

**Actions > Build unsigned IPA > Run workflow**, then download the `GlassRip-unsigned-IPA` artifact and unzip it. Sign `GlassRip-unsigned.ipa` with your own certificate and install it. Never commit certificates, profiles or keys.

## Use

Tap the gear in the app, enter the server address (and token, if set) and tap **Test connection**. Search or paste one track link and tap a result. **Download** in the player's menu keeps a copy on the iPhone that plays without the computer.

## Tests

```powershell
cd server
.\.venv\Scripts\python -m unittest discover tests
```
