"""Lifecycle tests for the tray utility's controller. They start the real server on a free local port; no internet."""

import http.server
import json
import logging
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import cache
import controller as ctl
import logs


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class ControllerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.lines, self.states = [], []
        self.c = ctl.Controller(lambda *e: self.lines.append(e), lambda s, d: self.states.append(s), self.temp.name)
        self.port = free_port()
        self.c.save_settings({"port": self.port, "token": "test-secret-1"})

    def tearDown(self):
        self.c.shutdown()
        self.temp.cleanup()

    def log(self):
        return "\n".join(line[2] for line in self.lines)

    def wait(self, state, seconds=40):
        end = time.monotonic() + seconds
        while self.c.state != state and time.monotonic() < end:
            time.sleep(0.05)
        self.assertEqual(self.c.state, state, self.log())

    def test_start_repeatedly_restart_and_stop(self):
        for _ in range(5):
            self.c.start()
        self.wait(ctl.RUNNING)
        first = self.c.process
        self.assertEqual(self.log().count("starting the server on port"), 1)
        self.c.start()
        self.assertIs(self.c.process, first)
        self.c.restart().join(60)
        self.wait(ctl.RUNNING)
        self.assertIsNotNone(first.poll())
        self.assertNotEqual(first.pid, self.c.process.pid)
        self.c.stop().join(30)
        self.assertEqual((self.c.state, first.returncode), (ctl.STOPPED, 0))
        self.assertTrue(ctl.port_free(self.port))
        self.assertIn("server stopped", self.log())

    def test_activity_and_clearing_the_prepared_audio_cache(self):
        folder = Path(self.temp.name) / "prepared"
        with mock.patch.dict(os.environ, {"RIP_CACHE_DIR": str(folder)}):
            store = cache.Cache(folder, 10**9)
            source = Path(self.temp.name) / "a.m4a"
            source.write_bytes(b"\0" * 1000)
            store.put("yt-dQw4w9WgXcQ", source, {"title": "Song"})
            self.assertIsNone(self.c.activity())
            self.c.start()
            self.wait(ctl.RUNNING)
            data = self.c.activity()
            self.assertEqual((data["cache"]["tracks"], data["activity"]["streams"]), (1, 0))
            self.assertIn("Prepared audio: 1 tracks", ctl.describe_activity(data))
            self.assertEqual(self.c.cache_dir(), folder)
            self.assertIn("1 track(s) removed", self.c.clear_cache())
            self.assertEqual(self.c.activity()["cache"]["tracks"], 0)
            self.c.stop().join(30)
            store.put("yt-dQw4w9WgXcQ", source, {"title": "Song"})
            self.assertIn("1 track(s) removed", self.c.clear_cache())  # with the server stopped
            self.assertNotIn("test-secret-1", self.log())

    def test_stop_while_starting(self):
        self.c.start()
        self.c.stop().join(30)
        self.assertEqual(self.c.state, ctl.STOPPED)
        self.assertFalse(self.c.alive())
        self.assertTrue(ctl.port_free(self.port))

    def test_unexpected_exit(self):
        self.c.start()
        self.wait(ctl.RUNNING)
        self.c.process.kill()
        self.wait(ctl.ERROR, 10)
        self.assertIn("stopped unexpectedly", self.c.detail)
        self.c.start()
        self.wait(ctl.RUNNING)

    def test_port_used_by_another_program(self):
        with socket.socket() as other:
            other.bind(("0.0.0.0", self.port))
            other.listen()
            with mock.patch.object(ctl, "health", return_value=None):
                self.c.start().join(30)
        self.assertEqual(self.c.state, ctl.ERROR)
        self.assertIn("used by another program", self.c.detail)

    def test_port_used_by_another_glassrip_server(self):
        class Fake(http.server.BaseHTTPRequestHandler):
            server_version = "GlassRip/1.1"

            def do_GET(self):
                self.send_error(401)

            def log_message(self, *args):
                pass
        server = http.server.HTTPServer(("0.0.0.0", self.port), Fake)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.c.start().join(30)
        server.shutdown()
        server.server_close()
        self.assertEqual(self.c.state, ctl.ERROR)
        self.assertIn("another GlassRip server", self.c.detail)

    def test_missing_ffmpeg_is_explained(self):
        with mock.patch.dict(os.environ, {"PATH": os.path.dirname(sys.executable)}):
            self.c.start()
            self.wait(ctl.RUNNING)
        self.c.stop().join(30)
        self.assertIn("FFmpeg was not found on PATH", self.log())

    def test_bad_token_is_logged_without_the_token(self):
        self.c.start()
        self.wait(ctl.RUNNING)
        request = urllib.request.Request(f"http://127.0.0.1:{self.port}/download", data=json.dumps({"url": "x"}).encode(),
                                         headers={"X-GlassRip-Token": "wrong-guess-9", "Content-Type": "application/json"})
        with self.assertRaises(urllib.error.HTTPError) as caught:
            urllib.request.urlopen(request, timeout=10)
        self.assertEqual(json.loads(caught.exception.read())["code"], "bad_token")
        caught.exception.close()
        self.c.stop().join(30)
        history = self.c.log_file.read_text(encoding="utf-8")
        self.assertIn("HTTP 401", history)
        for secret in ("test-secret-1", "wrong-guess-9"):
            self.assertNotIn(secret, history)

    @unittest.skipUnless(os.name == "nt", "Windows only")
    def test_priority_is_applied(self):
        code = ("import ctypes, logs; ok = logs.raise_priority(); k = ctypes.windll.kernel32; "
                "k.GetCurrentProcess.restype = ctypes.c_void_p; k.GetPriorityClass.argtypes = (ctypes.c_void_p,); "
                "print(ok, hex(k.GetPriorityClass(k.GetCurrentProcess())))")
        for level, expected in (("abovenormal", "0x8000"), ("high", "0x80")):
            done = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, cwd=str(Path(__file__).resolve().parents[1]),
                                  env={**os.environ, "RIP_PRIORITY": level})
            self.assertEqual(done.stdout.split(), ["True", expected], done.stderr)

    def test_jiosaavn_settings(self):
        clean = ctl.validate({"jiosaavn_api": " http://localhost:3000/ ", "jiosaavn_quality": "160"})
        self.assertEqual((clean["jiosaavn"], clean["jiosaavn_api"], clean["jiosaavn_quality"]), (True, "http://localhost:3000", "160"))
        self.assertEqual(ctl.validate({"jiosaavn_api": ""})["jiosaavn_api"], ctl.DEFAULTS["jiosaavn_api"])
        for bad in ({"jiosaavn_api": "nonsense"}, {"jiosaavn_quality": "9000"}):
            with self.assertRaises(ValueError):
                ctl.validate(bad)
        self.assertEqual(ctl.validate({})["priority"], "abovenormal")
        self.assertEqual(ctl.validate({"priority": "High"})["priority"], "high")
        with self.assertRaises(ValueError):
            ctl.validate({"priority": "realtime"})
        with self.assertRaises(ValueError):
            self.c.check_jiosaavn("nonsense")
        self.assertIn("can't be reached", self.c.check_jiosaavn("http://127.0.0.1:9"))

    def test_settings_validation_and_redaction(self):
        for bad in ({"port": "abc"}, {"port": 80}, {"port": 70000}, {"browser": "netscape"}, {"token": "a b"}):
            with self.assertRaises(ValueError):
                ctl.validate(bad)
        self.c.write(logging.INFO, "header test-secret-1")
        self.assertIn("header ***", self.log())
        with open(self.c.settings_file, "w") as f:
            f.write("[broken")
        self.assertEqual(self.c._load_settings()[0], ctl.DEFAULTS)

    def test_source_keys_are_hidden(self):
        key = "invented-source-key-4711"
        line = f"  File x: https://addon.example.com/u/{key}/stream/abc"
        self.c._write_raw(line)
        self.assertIn(key, self.log(), "no source yet, so nothing to hide")
        Path(self.temp.name, "sources.json").write_text(json.dumps(
            {"mode": "fast", "sources": [{"id": "a", "url": f"https://addon.example.com/u/{key}/manifest.json"}]}), encoding="utf-8")
        self.lines.clear()
        self.c._write_raw(line)  # as a crash prints it, without the server's own log format
        self.assertNotIn(key, self.log())
        self.assertIn("https://", self.log())
        with mock.patch.object(ctl, "health", return_value=(200, {"jiosaavn": {"lastError": f"no answer from /u/{key}/x"}}, "")), \
                mock.patch.object(self.c, "alive", return_value=True), mock.patch.object(self.c, "process", mock.Mock(pid=1)), \
                mock.patch.object(ctl.subprocess, "run", side_effect=OSError("not run here")):
            report = self.c.diagnostics()
            target = Path(self.temp.name, "export.txt")
            self.c.export(target)
        self.assertIn("JioSaavn error:  no answer from", report)
        self.assertNotIn(key, report)
        self.assertNotIn(key, target.read_text(encoding="utf-8"), "older lines are hidden in an export too")
        for broken in ("[", "[]", '{"sources": [1]}'):
            Path(self.temp.name, "sources.json").write_text(broken, encoding="utf-8")
            self.assertEqual(self.c.redact("still works"), "still works")

    def test_long_errors_are_short_in_the_window(self):
        self.assertEqual(ctl.brief("Port 8000\n is in use."), "Port 8000 is in use.")
        short = ctl.brief("YouTube refused the audio. " * 40)
        self.assertLess(len(short), 350)
        self.assertTrue(short.endswith("… (the full message is in the log)"), short)
        self.assertIn(short, ctl.describe_activity({"activity": {"lastError": "YouTube refused the audio. " * 40}}))

    def test_severity_and_line_format(self):
        self.assertEqual(logs.severity("ERROR: [youtube] HTTP Error 403"), logging.ERROR)
        self.assertEqual(logs.severity("WARNING: slow"), logging.WARNING)
        self.assertEqual(logs.severity("[download] 100%"), logging.INFO)
        self.c._write_raw("2026-01-02 03:04:05 WARNING careful")
        self.assertEqual(self.lines[-1], ("2026-01-02 03:04:05", logging.WARNING, "careful"))


if __name__ == "__main__":
    unittest.main()
