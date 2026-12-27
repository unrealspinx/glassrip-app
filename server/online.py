"""Use away from home: runs `tailscale funnel` in front of server.py's key-only listener.

The command runs in the foreground, as a child of the server. The public address therefore works only
while the server runs, and nothing stays configured in Tailscale afterwards.
"""

import json
import os
import re
import shutil
import subprocess
import threading
from pathlib import Path
from urllib.parse import urlencode

from logs import log

NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)
HTTPS_PORTS = (443, 8443, 10000)  # the only ones Funnel allows
LINK = re.compile(r"https://login\.tailscale\.com/\S+")
ADDRESS = re.compile(r"https://[a-z0-9.-]+\.ts\.net(?::\d+)?", re.I)


def find():
    """The tailscale command as a list, or None if it isn't installed."""
    installed = Path(os.environ.get("ProgramFiles", "C:/Program Files")) / "Tailscale" / "tailscale.exe"
    found = shutil.which("tailscale") or (str(installed) if installed.is_file() else None)
    return [found] if found else None


def pairing_link(address, key):
    """What the QR code in the tray holds. The iPhone app opens it; it is never sent anywhere."""
    return "glassrip://pair?" + urlencode({"address": address, "key": key})


class Funnel:
    """Keeps the public address up, and says what is missing while it isn't.

    States: starting, no_tailscale, signed_out, approval (open `link` once), on (at `address`), error, off.
    """

    RETRY = 5  # seconds

    def __init__(self, port):
        self.port = port
        self._status = {"state": "starting", "address": None, "link": None, "message": "Connecting to Tailscale…"}
        self._stopping = threading.Event()
        self._lock = threading.Lock()
        self._process = None

    def start(self):
        threading.Thread(target=self._run, name="funnel", daemon=True).start()

    def stop(self):
        self._stopping.set()
        with self._lock:
            if self._process and self._process.poll() is None:
                self._process.terminate()  # Tailscale removes the address when its command ends
        self._set("off")

    def status(self):
        return dict(self._status)

    def _set(self, state, message="", address=None, link=None):
        new = {"state": state, "address": address, "link": link, "message": message}
        if new != self._status:
            self._status = new
            if message or address:
                log.log(40 if state == "error" else 20, "online access: %s", address or message)

    def _options(self):
        env = {k: v for k, v in os.environ.items() if not k.startswith("RIP_")}
        return dict(stdin=subprocess.DEVNULL, text=True, encoding="utf-8", errors="replace", env=env,
                    creationflags=NO_WINDOW)

    def _json(self, tailscale, *args):
        result = subprocess.run([*tailscale, *args, "--json"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                timeout=15, **self._options())
        try:
            return json.loads(result.stdout or "{}") or {}
        except ValueError:
            raise RuntimeError(result.stdout.strip()[:300])

    def _run(self):
        while not self._stopping.is_set():
            try:
                self._once()
            except Exception as exc:
                self._set("error", f"Tailscale: {exc}")
            self._stopping.wait(self.RETRY)

    def _once(self):
        tailscale = find()
        if not tailscale:
            return self._set("no_tailscale", "Tailscale isn't installed on this computer.")
        state = self._json(tailscale, "status").get("BackendState")
        if state != "Running":
            return self._set("signed_out", "Open Tailscale on this computer and sign in. GlassRip then continues by itself.")
        taken = self._json(tailscale, "serve", "status").get("TCP") or {}
        port = next((p for p in HTTPS_PORTS if str(p) not in taken), None)
        if port is None:
            return self._set("error", "Tailscale already shares other programs on every port Funnel can use.")
        self._serve([*tailscale, "funnel", "--yes", f"--https={port}", f"http://127.0.0.1:{self.port}"])

    def _serve(self, command):
        """Runs until the command ends: the server stops, Tailscale disconnects, or something is wrong."""
        with self._lock:
            if self._stopping.is_set():
                return
            self._process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, bufsize=1,
                                             **self._options())
        last = ""
        with self._process.stdout as output:
            for line in output:
                last = line.strip() or last
                link, address = LINK.search(line), ADDRESS.search(line)
                if link:
                    self._set("approval", "Tailscale asks you to allow Funnel once.", link=link[0])
                elif address:
                    self._set("on", address=address[0])
        self._process.wait()
        if not self._stopping.is_set():
            self._set("error", f"Tailscale ended the connection: {last[:200] or 'no reason given'}")
