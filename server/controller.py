"""Starts, stops and watches server.py for the tray utility. No GUI code, so it can be tested alone."""

import ipaddress
import json
import logging
import logging.handlers
import os
import platform
import re
import secrets
import shutil
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path

import cache
import jiosaavn
from logs import ANSI, LINE, PRIORITIES, PRIORITY_NAMES, redact, severity

SERVER_DIR = Path(__file__).resolve().parent
STOPPED, STARTING, RUNNING, STOPPING, ERROR = "Stopped", "Starting", "Running", "Stopping", "Error"
BROWSERS = ["", "brave", "chrome", "chromium", "edge", "firefox", "opera", "safari", "vivaldi", "whale"]
DEFAULTS = {"token": "", "browser": "", "port": 8000, "autostart": False, "online": False, "remote_key": "",
            "jiosaavn": True, "jiosaavn_api": jiosaavn.DEFAULT_API, "jiosaavn_quality": "auto",
            "priority": "abovenormal", "music_folder": ""}
LOG_BYTES, LOG_BACKUPS = 1_000_000, 5  # about 6 MB in total
START_TIMEOUT, STOP_TIMEOUT = 30, 12
NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)


def data_dir():
    """Per-user folder for settings and logs, outside the repository."""
    if os.environ.get("GLASSRIP_HOME"):
        return Path(os.environ["GLASSRIP_HOME"])
    if os.name == "nt":
        return Path(os.environ.get("LOCALAPPDATA") or Path.home() / "AppData/Local") / "GlassRip"
    return Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "glassrip"


def validate(settings):
    """Returns clean settings, or raises ValueError with a message for the user."""
    clean = dict(DEFAULTS)
    try:
        clean["port"] = int(str(settings.get("port", 8000)).strip())
    except ValueError:
        raise ValueError("The port must be a number.")
    if not 1024 <= clean["port"] <= 65535:
        raise ValueError("The port must be between 1024 and 65535.")
    clean["token"] = str(settings.get("token") or "").strip()
    if clean["token"] and not (clean["token"].isascii() and clean["token"].isprintable() and len(clean["token"]) >= 6):
        raise ValueError("The token needs at least 6 plain letters, digits or symbols.")
    clean["browser"] = str(settings.get("browser") or "").strip().lower()
    if clean["browser"] not in BROWSERS:
        raise ValueError(f"yt-dlp does not support cookies from '{clean['browser']}'.")
    clean["autostart"] = bool(settings.get("autostart"))
    clean["online"] = bool(settings.get("online"))
    key = str(settings.get("remote_key") or "")
    if not re.fullmatch(r"[A-Za-z0-9_-]{24,200}", key):
        key = secrets.token_urlsafe(24) if clean["online"] else ""  # always random, never chosen by hand
    clean["remote_key"] = key
    clean["jiosaavn"] = bool(settings.get("jiosaavn", True))
    clean["jiosaavn_api"] = jiosaavn.clean_base(settings.get("jiosaavn_api"))
    clean["jiosaavn_quality"] = jiosaavn.clean_quality(settings.get("jiosaavn_quality"))
    priority = str(settings.get("priority") or "abovenormal").lower()
    if priority not in PRIORITIES:
        raise ValueError("The priority must be normal, abovenormal or high.")
    clean["priority"] = priority
    folder = str(settings.get("music_folder") or "").strip()
    if folder and not Path(folder).expanduser().is_dir():
        raise ValueError(f"The music folder {folder} doesn't exist.")
    clean["music_folder"] = folder
    return clean


def lan_addresses():
    """Likely addresses for the iPhone, best first. Skips loopback, link-local, VPN-style and host-only ones."""
    primary = None
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        try:
            s.connect(("10.255.255.255", 1))  # sends nothing; asks which interface would be used
            primary = s.getsockname()[0]
        except OSError:
            pass
    try:
        found = {info[4][0] for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET)}
    except OSError:
        found = set()
    private = [ipaddress.ip_network(n) for n in ("192.168.0.0/16", "10.0.0.0/8", "172.16.0.0/12")]

    def plausible(address):
        ip = ipaddress.ip_address(address)
        # A PC whose own address ends in .1 is normally a virtual switch (Hyper-V, WSL, VirtualBox).
        return any(ip in network for network in private) and not address.endswith(".1")

    result = sorted((a for a in found if plausible(a)), key=lambda a: (not a.startswith("192.168."), a != primary, a))  # a VPN can own the default route
    if primary and primary not in result and not primary.startswith("127."):
        result.append(primary)
    return result or ["127.0.0.1"]


def port_free(port):
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
            s.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        else:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            s.bind(("0.0.0.0", port))
            return True
        except OSError:
            return False


def health(port, token="", timeout=3):
    """(status, JSON, Server header) from the local health endpoint, or None if nothing answers."""
    request = urllib.request.Request(f"http://127.0.0.1:{port}/health", headers={"X-GlassRip-Token": token} if token else {})
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(request, timeout=timeout) as r:
            status, headers, body = r.status, r.headers, r.read(65536)
    except urllib.error.HTTPError as exc:
        status, headers, body = exc.code, exc.headers, b""
        exc.close()
    except Exception:
        return None
    try:
        data = json.loads(body)
    except ValueError:
        data = {}
    return status, data if isinstance(data, dict) else {}, headers.get("Server", "")


def brief(text, limit=300):
    """A message short enough for the window. The log always has the whole of it."""
    text = " ".join(str(text).split())
    if len(text) <= limit:
        return text
    return text[:limit].rsplit(" ", 1)[0].rstrip(" .,;:") + "… (the full message is in the log)"


def describe_activity(data):
    """One or two short lines for the tray window from the health JSON's cache and activity fields."""
    activity, store = data.get("activity") or {}, data.get("cache") or {}
    parts = []
    preparing = len(activity.get("preparing") or [])
    if preparing:
        parts.append(f"Preparing {preparing} track{'s' if preparing != 1 else ''}")
    streams = activity.get("streams") or 0
    parts.append(f"{streams} stream{'s' if streams != 1 else ''} active" if streams else "Not streaming")
    if store:
        parts.append(f"Prepared audio: {store.get('tracks', 0)} tracks, "
                     f"{store.get('bytes', 0) / 2**20:.0f} of {store.get('limitBytes', 0) / 2**20:.0f} MB")
    text = " · ".join(parts)
    if activity.get("lastError"):
        text += f"\nLast error: {brief(activity['lastError'])}"
    return text


class Controller:
    """on_log(time, level, message) and on_state(state, detail) are called from worker threads."""

    def __init__(self, on_log=None, on_state=None, home=None):
        self.home = Path(home) if home else data_dir()
        self.log_dir = self.home / "logs"
        self.log_dir.mkdir(parents=True, exist_ok=True)
        self.log_file = self.log_dir / "glassrip.log"
        self.on_log = on_log or (lambda *_: None)
        self.on_state = on_state or (lambda *_: None)
        self.state, self.detail = STOPPED, ""
        self.process = None
        self.instance = ""
        self.running_settings = None
        self._state_lock = threading.RLock()
        self._operation = threading.Lock()   # one start, stop, restart or update at a time
        self._cancel = threading.Event()
        self._log_lock = threading.Lock()
        self._sources_read = None            # when sources.json last changed, as far as its keys are hidden
        self._file = logging.handlers.RotatingFileHandler(
            self.log_file, maxBytes=LOG_BYTES, backupCount=LOG_BACKUPS, encoding="utf-8")
        self._file.setFormatter(logging.Formatter("%(message)s"))
        self.settings, problem = self._load_settings()
        if problem:
            self.write(logging.WARNING, problem)

    # ---- settings

    @property
    def settings_file(self):
        return self.home / "settings.json"

    def _load_settings(self):
        try:
            return validate(json.loads(self.settings_file.read_text(encoding="utf-8"))), None
        except FileNotFoundError:
            return dict(DEFAULTS), None
        except (OSError, ValueError, AttributeError) as exc:
            return dict(DEFAULTS), f"Settings could not be read, so defaults are in use: {exc}"

    def save_settings(self, settings):
        clean = validate(settings)
        temp = self.settings_file.with_suffix(".tmp")
        temp.write_text(json.dumps(clean, indent=2), encoding="utf-8")
        os.replace(temp, self.settings_file)
        self.settings = clean
        self.write(logging.INFO, "settings saved" + (
            "; restart the server to apply them" if self.running_settings and self.needs_restart() else ""))

    def needs_restart(self):
        keys = ("token", "browser", "port", "online", "jiosaavn", "jiosaavn_api", "jiosaavn_quality", "priority", "music_folder") + (("remote_key",) if self.settings["online"] else ())
        return bool(self.running_settings) and any(self.running_settings[k] != self.settings[k] for k in keys)

    # ---- log

    def _hide_source_keys(self):
        """The server hides the keys in its own lines. This covers what it can't: a crash's raw output,
        diagnostics, and older log files in an export."""
        file = self.home / "sources.json"
        try:
            changed = file.stat().st_mtime_ns
            if changed == self._sources_read:
                return
            urls = [s["url"] for s in json.loads(file.read_text(encoding="utf-8"))["sources"]]
            import http_source  # only when there are sources
            for url in urls:
                http_source.hide(url)
            self._sources_read = changed
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            pass  # no sources, or a file the server reports itself

    def redact(self, text):
        self._hide_source_keys()
        for settings in (getattr(self, "settings", None), self.running_settings):
            if settings:
                text = redact(text, settings["token"], settings["remote_key"])
        return text

    def write(self, level, message, stamp=None):
        """The single path to the log file and the window. Always one line per call."""
        with self._log_lock:
            for line in self.redact(message).splitlines() or [""]:
                when = stamp or time.strftime("%Y-%m-%d %H:%M:%S")
                self._file.emit(logging.LogRecord("tray", level, "", 0,
                                                  f"{when} {logging.getLevelName(level):<7} {line}", None, None))
                self.on_log(when, level, line)

    def _write_raw(self, line, prefix=""):
        line = ANSI.sub("", line).rstrip()
        match = LINE.match(line)
        if match:
            self.write(getattr(logging, match[2]), match[3], match[1])
        elif line.strip():
            self.write(severity(line), prefix + line)

    # ---- state

    def _set(self, state, detail=""):
        with self._state_lock:
            self.state, self.detail = state, detail
        self.on_state(state, detail)

    def alive(self):
        process = self.process
        return process is not None and process.poll() is None

    # ---- public actions; each returns at once and works in the background

    def start(self):
        with self._state_lock:
            if self.state not in (STOPPED, ERROR):
                return None
            self._cancel.clear()
            self._set(STARTING)
        return self._background(self._start)

    def stop(self):
        with self._state_lock:
            if self.state not in (STARTING, RUNNING):
                return None
            self._cancel.set()
            self._set(STOPPING)
        return self._background(self._stop)

    def restart(self):
        with self._state_lock:
            if self.state != RUNNING:
                return self.start()
            self._set(STOPPING, "restarting")

        def work():
            self._stop()
            with self._state_lock:
                if self._cancel.is_set():
                    return
                self._set(STARTING)
            self._start()
        self._cancel.clear()
        return self._background(work)

    def set_online(self, on, new_key=False):
        """Turns use away from home on or off. A new key shuts out every iPhone that has the old one."""
        settings = {**self.settings, "online": on}
        if new_key:
            settings["remote_key"] = ""  # validate() makes a new one
        self.save_settings(settings)
        if self.state == RUNNING:
            return self.restart() if self.needs_restart() else None
        return self.start() if on else None

    def update_tools(self):
        """pip install -U for the Python running this utility; restarts the server if it was running."""
        with self._state_lock:
            if self.state in (STARTING, STOPPING):
                return None
            was_running = self.state == RUNNING
            self._cancel.clear()
            self._set(STOPPING, "updating yt-dlp and SpotDL")

        def work():
            self._stop(final=False)
            self.write(logging.INFO, "updating yt-dlp and SpotDL")
            try:
                pip = subprocess.Popen(
                    [sys.executable, "-m", "pip", "install", "-U", "--disable-pip-version-check",
                     "-r", str(SERVER_DIR / "requirements.txt")],
                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                    text=True, encoding="utf-8", errors="replace", creationflags=NO_WINDOW)
                for line in pip.stdout:
                    self._write_raw(line, "[pip] ")
                code = pip.wait()
            except OSError as exc:
                code = exc
            self.write(logging.INFO if code == 0 else logging.ERROR, f"update finished (pip exit code {code})")
            if was_running and not self._cancel.is_set():
                self._set(STARTING)
                self._start()
            else:
                self._set(STOPPED)
        return self._background(work)

    def shutdown(self):
        """Stops the server this utility started, if any. Blocks until it has gone."""
        self._cancel.set()
        with self._operation:
            self._stop_process()
        self._set(STOPPED)
        self.write(logging.INFO, "tray utility closed")
        self._file.close()

    # ---- workers

    def _background(self, work):
        def run():
            with self._operation:
                try:
                    work()
                except Exception as exc:
                    logging.getLogger("glassrip").debug("worker failed", exc_info=True)
                    self.write(logging.ERROR, f"unexpected error: {type(exc).__name__}: {exc}")
                    self._stop_process()
                    self._set(ERROR, str(exc))
        thread = threading.Thread(target=run, daemon=True)
        thread.start()
        return thread

    def _fail(self, message):
        self.write(logging.ERROR, message)
        self._set(ERROR, message)

    def _start(self):
        if self._cancel.is_set():
            return
        settings = dict(self.settings)
        port = settings["port"]
        if not port_free(port):
            answer = health(port)
            if answer and answer[2].startswith("GlassRip"):
                return self._fail(f"Port {port} is already used by another GlassRip server, probably one started in a "
                                  "terminal. Stop it there with Ctrl+C, then start again.")
            return self._fail(f"Port {port} is used by another program. Close it, or choose another port in Settings.")

        env = {k: v for k, v in os.environ.items() if k not in (
            "RIP_TOKEN", "YTDLP_BROWSER", "RIP_REMOTE_KEY", "RIP_REMOTE_PORT", "RIP_FUNNEL",
            "RIP_JIOSAAVN", "JIOSAAVN_API_BASE_URL", "RIP_JIOSAAVN_QUALITY", "RIP_PRIORITY", "RIP_MUSIC_FOLDER")}
        self.instance = uuid.uuid4().hex
        env.update(RIP_PORT=str(port), RIP_MANAGED="1", RIP_INSTANCE=self.instance,
                   PYTHONUTF8="1", PYTHONIOENCODING="utf-8", PYTHONUNBUFFERED="1",
                   RIP_JIOSAAVN="1" if settings["jiosaavn"] else "0", JIOSAAVN_API_BASE_URL=settings["jiosaavn_api"],
                   RIP_JIOSAAVN_QUALITY=settings["jiosaavn_quality"], RIP_PRIORITY=settings["priority"])
        if settings["token"]:
            env["RIP_TOKEN"] = settings["token"]
        if settings["browser"]:
            env["YTDLP_BROWSER"] = settings["browser"]
        if settings["music_folder"]:
            env["RIP_MUSIC_FOLDER"] = settings["music_folder"]
        if settings["online"]:
            env.update(RIP_REMOTE_KEY=settings["remote_key"], RIP_FUNNEL="1")
        self.write(logging.INFO, f"starting the server on port {port}")
        self.running_settings = settings
        process = subprocess.Popen(
            [sys.executable, "-u", str(SERVER_DIR / "server.py")], cwd=SERVER_DIR, env=env,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, encoding="utf-8", errors="replace", creationflags=NO_WINDOW,
            start_new_session=os.name != "nt")
        self.process = process
        threading.Thread(target=self._read_output, args=(process,), daemon=True).start()

        deadline = time.monotonic() + START_TIMEOUT
        while time.monotonic() < deadline:
            if self._cancel.is_set():
                return  # Stop was clicked; its worker runs next and ends the process
            if process.poll() is not None:
                self.running_settings = None
                return self._fail(f"The server exited while starting (exit code {process.returncode}). See the log.")
            answer = health(port, settings["token"], timeout=2)
            if answer and answer[0] == 200 and answer[1].get("instance") == self.instance:
                with self._state_lock:
                    if self._cancel.is_set():
                        return
                    self._set(RUNNING, f"port {port}")
                threading.Thread(target=self._watch, args=(process,), daemon=True).start()
                return
            time.sleep(0.25)
        self._stop_process()
        self._fail(f"The server did not answer its health check within {START_TIMEOUT} seconds.")

    def _read_output(self, process):
        with process.stdout:
            for line in process.stdout:
                self._write_raw(line)

    def _watch(self, process):
        """Notices a crash. A requested stop has already left the Running state."""
        code = process.wait()
        with self._state_lock:
            if self.process is not process or self.state != RUNNING:
                return
            self.running_settings = None
            self._fail(f"The server stopped unexpectedly (exit code {code}).")

    def _stop(self, final=True):
        self._stop_process()
        if final:
            self._set(STOPPED)

    def _stop_process(self):
        process = self.process
        if process is None:
            return
        if process.poll() is None:
            self.write(logging.INFO, "stopping the server")
            try:
                process.stdin.close()  # the server treats this as a request to stop
            except OSError:
                pass
            try:
                process.wait(STOP_TIMEOUT)
            except subprocess.TimeoutExpired:
                self.write(logging.WARNING, f"the server did not stop within {STOP_TIMEOUT} seconds; ending it")
                self._kill(process)
                process.wait(10)
        self.write(logging.INFO, f"server process ended (exit code {process.returncode})")
        self.process = None
        self.running_settings = None

    @staticmethod
    def _kill(process):
        """Ends only the process this utility started, and its children."""
        if os.name == "nt":
            subprocess.run(["taskkill", "/PID", str(process.pid), "/T", "/F"], creationflags=NO_WINDOW,
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        else:
            os.killpg(process.pid, 9)

    def check_jiosaavn(self, address):
        """One small search at a JioSaavn API address, as a message for the user. Raises ValueError for a bad address."""
        try:
            message, level = jiosaavn.Client(address).check(), logging.INFO
        except jiosaavn.Problem as problem:
            message, level = f"{problem.message} ({problem.detail})", logging.WARNING
        self.write(level, f"JioSaavn check: {message}")
        return message

    # ---- diagnostics

    # ---- prepared-audio cache

    def _active(self):
        return self.running_settings or self.settings

    def activity(self):
        """The running server's health JSON, or None."""
        if not self.alive():
            return None
        answer = health(self._active()["port"], self._active()["token"], timeout=2)
        return answer[1] if answer and answer[0] == 200 else None

    def cache_dir(self):
        data = self.activity()
        return Path(data["cache"]["dir"]) if data and data.get("cache") else cache.default_dir()

    def clear_cache(self):
        """Removes prepared audio on this computer. Tracks streaming right now are kept."""
        if self.alive():
            active = self._active()
            request = urllib.request.Request(
                f"http://127.0.0.1:{active['port']}/cache/clear", data=b"{}", method="POST",
                headers={"Content-Type": "application/json", "X-GlassRip-Token": active["token"] or ""})
            opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
            with opener.open(request, timeout=10) as r:
                result = json.loads(r.read())
            removed, skipped = result["removed"], result["skipped"]
        else:
            removed, skipped = cache.Cache(cache.default_dir(), cache.default_limit()).clear()
        message = f"Cleared the prepared-audio cache: {removed} track(s) removed"
        if skipped:
            message += f", {skipped} kept because they are streaming"
        self.write(logging.INFO, message + ".")
        return message

    def rescan_music(self):
        """Asks the running server to read the music folder again. Returns a message for the user."""
        if not self.alive():
            return "Start the server first; it reads the music folder when it starts."
        active = self._active()
        request = urllib.request.Request(
            f"http://127.0.0.1:{active['port']}/music/rescan", data=b"{}", method="POST",
            headers={"Content-Type": "application/json", "X-GlassRip-Token": active["token"] or ""})
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        with opener.open(request, timeout=10) as r:
            result = json.loads(r.read())
        if not result.get("enabled"):
            return "No music folder is in use yet. Save one in Settings, then restart the server."
        message = f"Rescanning {result['folder']}; {result['tracks']} lossless file(s) known so far."
        self.write(logging.INFO, message)
        return message

    def diagnostics(self):
        """A read-only report. Never contains the token or the online key."""
        def run(command, timeout=40):
            try:
                result = subprocess.run(command, capture_output=True, text=True, encoding="utf-8", errors="replace",
                                        timeout=timeout, stdin=subprocess.DEVNULL, creationflags=NO_WINDOW)
                return result.returncode, (result.stdout + result.stderr).strip()
            except (OSError, subprocess.TimeoutExpired) as exc:
                return -1, str(exc)

        def module(name, package):
            code, text = run([sys.executable, "-c", f"import {name}; from importlib.metadata import version; print(version('{package}'))"])
            last = text.splitlines()[-1] if text else "unknown"
            return last if code == 0 else f"NOT WORKING ({last[:150]})"

        def program(name, flag):
            if not shutil.which(name):
                return "not found"
            code, text = run([name, flag], 10)
            return text.splitlines()[0][:80] if code == 0 and text else "found, but it does not run"

        settings = self.settings
        active = self.running_settings or settings
        answer = health(active["port"], active["token"]) if self.alive() else None
        source = (answer or (0, {}))[1].get("jiosaavn") or {}
        return self.redact("\n".join([
            "GlassRip diagnostics",
            f"System:          {platform.platform()}",
            f"Python:          {platform.python_version()} ({sys.executable})",
            f"yt-dlp:          {module('yt_dlp', 'yt-dlp')}",
            f"SpotDL:          {module('spotdl', 'spotdl')}",
            f"FFmpeg:          {program('ffmpeg', '-version')}",
            f"Deno:            {program('deno', '--version')}",
            f"Node.js:         {program('node', '--version')}",
            f"Port:            {settings['port']}",
            f"Token:           {'enabled' if settings['token'] else 'disabled'}",
            f"Browser cookies: {settings['browser'] or 'disabled'}",
            f"JioSaavn:        {settings['jiosaavn_api'] + ', quality ' + settings['jiosaavn_quality'] if settings['jiosaavn'] else 'off'}",
            f"Priority:        {PRIORITY_NAMES[settings['priority']]}",
            f"JioSaavn error:  {source.get('lastError') or 'none since the server started'}",
            f"Away from home:  {((answer or (0, {}))[1].get('online') or {}).get('state', 'on') if settings['online'] else 'off'}",
            f"Server state:    {self.state}{f' ({self.detail})' if self.detail else ''}",
            f"Server process:  {f'running, PID {self.process.pid}' if self.alive() else 'not running'}",
            f"Health check:    {'OK' if answer and answer[0] == 200 else 'no answer' if self.alive() else 'not checked'}",
            f"LAN addresses:   {', '.join(lan_addresses())}",
            f"Log file:        {self.log_file}",
        ]))

    def export(self, target):
        """Diagnostics followed by the retained log files, oldest first."""
        files = [self.log_file.with_name(f"glassrip.log.{n}") for n in range(LOG_BACKUPS, 0, -1)] + [self.log_file]
        report = self.diagnostics()
        with self._log_lock, open(target, "w", encoding="utf-8") as out:
            out.write(report + "\n\n")
            for file in files:
                if file.exists():
                    out.write(self.redact(file.read_text(encoding="utf-8", errors="replace")))
