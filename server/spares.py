"""Python processes for yt-dlp and Spotify lookups, started and imported before they are needed.

Starting Python and importing yt-dlp takes about half a second, and SpotDL's Spotify client more
than a second. For each kind of job one process waits with its modules loaded (worker.py). A job
takes it, and the next one starts in the background. Each process still runs exactly one job and
then ends, so timeouts and stopping work as they do for any other child process.
"""
import json
import subprocess
import sys
import threading
from pathlib import Path

WORKER = str(Path(__file__).with_name("worker.py"))


class Spares:
    def __init__(self, kinds, on_start=lambda process: None):
        """kinds: name -> (worker.py arguments, function returning Popen keyword arguments in text mode).
        on_start is called with every new process, so the server can stop it on shutdown."""
        self.kinds = kinds
        self.on_start = on_start
        self.lock = threading.Lock()
        self.ready = {}
        self.closed = False

    def _spawn(self, kind):
        preload, options = self.kinds[kind]
        process = subprocess.Popen([sys.executable, WORKER, *preload], stdin=subprocess.PIPE, **options())
        self.on_start(process)
        return process

    def _waiting(self, kind):
        process = self.ready.get(kind)
        return process is not None and process.poll() is None

    def warm(self, kind):
        """Starts a waiting process for `kind` in the background, unless one is waiting already."""
        def run():
            with self.lock:
                if self.closed or self._waiting(kind):
                    return
            try:
                process = self._spawn(kind)
            except OSError:
                return
            with self.lock:
                spare = self.closed or self._waiting(kind)
                if not spare:
                    self.ready[kind] = process
            if spare:  # another thread was quicker, or the server is stopping
                _close(process)
        threading.Thread(target=run, daemon=True, name=f"warm {kind}").start()

    def start(self, kind, module, args, cwd=None):
        """A process running `python -m module args` in `cwd`, taken from the waiting spare if there is one."""
        with self.lock:
            process = self.ready.pop(kind, None)
        job = json.dumps({"module": module, "args": [str(a) for a in args], "cwd": str(cwd) if cwd else None}) + "\n"
        for attempt in (1, 2):
            if process is None or process.poll() is not None:
                process = self._spawn(kind)
            try:
                process.stdin.write(job)
                process.stdin.close()
                break
            except OSError:  # it ended while waiting; start a fresh one
                if attempt == 2:
                    raise
                process = None
        self.warm(kind)
        return process

    def close(self):
        """Ends the waiting processes and stops starting new ones."""
        with self.lock:
            self.closed = True
            waiting, self.ready = list(self.ready.values()), {}
        for process in waiting:
            _close(process)


def _close(process):
    try:
        process.stdin.close()  # a waiting worker exits when its input closes
    except OSError:
        pass
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        process.kill()
