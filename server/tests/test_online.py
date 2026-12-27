"""Use away from home: the key-only listener and the Tailscale runner, with a stand-in for Tailscale. No internet."""

import http.client
import json
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import controller as ctl
import online
import server

KEY = "k" * 32

FAKE = '''
import json, sys, time
from pathlib import Path
home, args = Path(__file__).parent, sys.argv[1:]
(home / "calls.txt").open("a").write(" ".join(args) + "\\n")
if args[0] == "status":
    print(json.dumps({"BackendState": (home / "state.txt").read_text()}))
elif args[0] == "serve":
    print((home / "serve.txt").read_text())
elif args[0] == "funnel":
    if not (home / "approved.txt").exists():
        print("Funnel is not enabled on your tailnet.\\nTo enable, visit:\\n\\n\\t https://login.tailscale.com/f/funnel?node=abc\\n", flush=True)
        while not (home / "approved.txt").exists():
            time.sleep(0.05)
    print("Available on the internet:\\n\\nhttps://my-pc.example.ts.net/\\n|-- / proxy http://127.0.0.1:8001\\n", flush=True)
    time.sleep(60)
'''


class Listener(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.patches = [mock.patch.object(server, "REMOTE_KEY", KEY), mock.patch.object(server, "TOKEN", "home-token")]
        for patch in cls.patches:
            patch.start()
        cls.httpd = server.Server(("127.0.0.1", 0), server.RemoteHandler)
        threading.Thread(target=cls.httpd.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()
        for patch in cls.patches:
            patch.stop()

    def ask(self, method, path, key=None, body=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.httpd.server_address[1], timeout=10)
        try:
            connection.request(method, path, body=body, headers={"X-GlassRip-Token": key} if key is not None else {})
            answer = connection.getresponse()
            return answer.status, answer.read()
        finally:
            connection.close()

    def test_nothing_answers_without_the_key(self):
        for key in (None, "", "home-token", KEY[:-1], KEY + "k"):
            for method, path in (("GET", "/health"), ("GET", "/nothing"), ("GET", "/stream/yt-abc"), ("HEAD", "/stream/yt-abc"),
                                 ("POST", "/resolve"), ("POST", "/cache/clear"), ("PUT", "/health"), ("OPTIONS", "/")):
                self.assertEqual(self.ask(method, path, key)[0], 401, (method, path, key))

    def test_the_key_opens_it_but_not_the_computer_only_parts(self):
        status, body = self.ask("GET", "/health", KEY)
        self.assertEqual((status, json.loads(body)["ok"]), (200, True))
        self.assertNotIn("online", json.loads(body))
        self.assertEqual(self.ask("GET", "/nothing", KEY)[0], 404)
        self.assertEqual(self.ask("POST", "/cache/clear", KEY, b"{}")[0], 403)

    def test_an_empty_or_short_key_never_matches(self):
        for key in ("", "short"):
            with mock.patch.object(server, "REMOTE_KEY", key):
                self.assertEqual(self.ask("GET", "/health", key)[0], 401)


class Tailscale(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.home = Path(self.temp.name)
        (self.home / "fake.py").write_text(FAKE)
        (self.home / "state.txt").write_text("NoState")
        (self.home / "serve.txt").write_text("{}")
        for patch in (mock.patch.object(online, "find", lambda: [sys.executable, str(self.home / "fake.py")]),
                      mock.patch.object(online.Funnel, "RETRY", 0.05)):
            patch.start()
            self.addCleanup(patch.stop)
        self.funnel = online.Funnel(8001)

    def tearDown(self):
        self.funnel.stop()
        if self.funnel._process:
            self.funnel._process.wait(10)
        for _ in range(50):  # Windows keeps the folder busy for a moment
            try:
                return self.temp.cleanup()
            except OSError:
                time.sleep(0.1)

    def wait(self, state):
        end = time.monotonic() + 15
        while self.funnel.status()["state"] != state and time.monotonic() < end:
            time.sleep(0.02)
        self.assertEqual(self.funnel.status()["state"], state, self.funnel.status())
        return self.funnel.status()

    def test_waits_for_sign_in_then_approval_then_is_on_until_stopped(self):
        (self.home / "serve.txt").write_text(json.dumps({"TCP": {"443": {"HTTPS": True}}}))
        self.funnel.start()
        self.wait("signed_out")
        (self.home / "state.txt").write_text("Running")
        self.assertEqual(self.wait("approval")["link"], "https://login.tailscale.com/f/funnel?node=abc")
        (self.home / "approved.txt").write_text("yes")
        self.assertEqual(self.wait("on")["address"], "https://my-pc.example.ts.net")
        calls = (self.home / "calls.txt").read_text()
        self.assertIn("funnel --yes --https=8443 http://127.0.0.1:8001", calls)  # 443 already shares something else
        self.assertNotIn("--bg", calls)
        self.funnel.stop()
        self.assertIsNotNone(self.funnel._process.wait(10))
        self.assertEqual(self.funnel.status()["state"], "off")

    def test_no_tailscale(self):
        with mock.patch.object(online, "find", lambda: None):
            self.funnel.start()
            self.wait("no_tailscale")
            self.funnel.stop()


class Settings(unittest.TestCase):
    def test_the_key_is_made_kept_replaced_and_hidden(self):
        self.assertEqual(ctl.validate({})["remote_key"], "")
        first = ctl.validate({"online": True})
        self.assertGreaterEqual(len(first["remote_key"]), 32)
        self.assertEqual(ctl.validate(first), first)
        self.assertEqual(ctl.validate({**first, "online": False})["remote_key"], first["remote_key"])
        self.assertNotEqual(ctl.validate({**first, "remote_key": "guessable"})["remote_key"], "guessable")
        with tempfile.TemporaryDirectory() as home:
            lines = []
            c = ctl.Controller(lambda *e: lines.append(e[2]), home=home)
            with mock.patch.object(c, "start") as start:
                c.set_online(True)
                start.assert_called_once()
                key = c.settings["remote_key"]
                c.set_online(True, new_key=True)
                self.assertNotEqual(c.settings["remote_key"], key)
            c.write(20, "key " + c.settings["remote_key"])
            self.assertEqual(lines[-1], "key ***")
            c.shutdown()

    def test_pairing_link(self):
        self.assertEqual(online.pairing_link("https://my-pc.example.ts.net", "a-b_c"),
                         "glassrip://pair?address=https%3A%2F%2Fmy-pc.example.ts.net&key=a-b_c")


if __name__ == "__main__":
    unittest.main()
