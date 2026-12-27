"""GlassRip tray utility for Windows: starts and stops server.py and shows its live log.

    python tray_app.py

Closing the window hides it in the notification area; Exit in the tray menu stops the server and
quits. Elsewhere, or without pystray, only the window is used and closing it quits.
"""

import base64
import io
import logging
import os
import queue
import secrets
import subprocess
import sys
import threading
import time
import webbrowser
from collections import deque
from pathlib import Path

try:
    import tkinter as tk
    from tkinter import filedialog, messagebox, ttk
except ImportError:
    sys.exit("The tray utility needs Tkinter, which this Python does not include. Install Python from python.org, "
             "or run the server without it: python server.py")

import controller as ctl
import jiosaavn
import online
from logs import raise_priority

try:
    import segno  # draws the QR code; without it the address and key can still be copied
except ImportError:
    segno = None
try:
    if os.name != "nt":
        raise ImportError  # macOS needs the main thread for its menu bar, which Tkinter already uses
    import pystray
    from PIL import Image, ImageDraw
except ImportError:
    pystray = None

MAX_LINES = 5000
STATES = {  # colour and shape; the state's name is always shown as text too
    ctl.STOPPED: ("#6b7280", "■"), ctl.STARTING: ("#9a6700", "◔"), ctl.RUNNING: ("#1a7f37", "▶"),
    ctl.STOPPING: ("#9a6700", "◔"), ctl.ERROR: ("#c62828", "▲"),
}
LEVELS = {"All": None, "Info": logging.INFO, "Warning": logging.WARNING, "Error": logging.ERROR}


def tray_image(state):
    image = Image.new("RGBA", (64, 64))
    draw = ImageDraw.Draw(image)
    draw.rounded_rectangle((2, 2, 62, 62), 16, fill=STATES[state][0])
    if state == ctl.RUNNING:
        draw.polygon([(24, 17), (24, 47), (48, 32)], fill="white")
    elif state == ctl.STOPPED:
        draw.rectangle((21, 21, 43, 43), fill="white")
    elif state == ctl.ERROR:
        draw.rectangle((28, 14, 36, 38), fill="white")
        draw.rectangle((28, 43, 36, 51), fill="white")
    else:
        for x in (14, 28, 42):
            draw.ellipse((x, 28, x + 8, 36), fill="white")
    return image


def open_path(path):
    if os.name == "nt":
        os.startfile(path)
    else:
        subprocess.Popen(["open" if sys.platform == "darwin" else "xdg-open", str(path)])


def version_text():
    """The server's version, with the git branch when this copy runs one, like "speed-1.5.2"."""
    here = Path(__file__).resolve().parent
    version = "?"
    try:
        for line in (here / "server.py").read_text(encoding="utf-8").splitlines():
            if line.startswith("SERVER_VERSION"):
                version = line.split("=", 1)[1].strip().strip('"')
                break
        head = (here.parent / ".git" / "HEAD").read_text(encoding="utf-8").strip()
    except OSError:
        return version
    branch = head.removeprefix("ref: refs/heads/") if head.startswith("ref: ") else ""
    if not branch or branch in ("main", "master"):
        return version
    return branch if version in branch else f"{version} · {branch}"


class App:
    def __init__(self, home=None):
        self.events = queue.SimpleQueue()  # the only link between worker or tray threads and Tkinter
        self.lines = deque(maxlen=MAX_LINES)
        self.shown = 0
        self.icon = None
        self.closing = False
        self.hinted = False
        self.settings_window = None
        self.online_window = None
        self.online = {}  # the server's last word on use away from home
        self.controller = ctl.Controller(
            on_log=lambda *entry: self.events.put(("log", entry)),
            on_state=lambda *state: self.events.put(("state", state)), home=home)
        self.root = tk.Tk()
        self.scale = max(1.0, self.root.winfo_fpixels("1i") / 96)  # 1.5 when Windows shows everything at 150%
        self.root.title("GlassRip Server")
        self.root.protocol("WM_DELETE_WINDOW", self.close_window)
        self.build()
        self.size_window()
        self.refresh_addresses()
        self.show_state(ctl.STOPPED, "")
        if pystray:
            self.start_tray()
        self.root.after(50, self.pump)
        self.root.after(1000, self.poll_activity)
        if self.controller.settings["autostart"]:
            self.controller.start()

    # ---- window

    def px(self, size):
        """Text grows with Windows' display scaling, but Tkinter's pixel sizes don't, so they are scaled here."""
        return round(size * self.scale)

    def size_window(self):
        """Never smaller than its rows of buttons, so none is cut off, and never larger than the screen."""
        self.root.update_idletasks()
        room = self.root.winfo_screenwidth(), self.root.winfo_screenheight() - self.px(90)  # title bar and taskbar
        width = min(max(self.px(640), *(row.winfo_reqwidth() + self.px(32) for row in self.rows)), room[0])
        self.root.minsize(width, min(self.px(440), room[1]))
        self.root.geometry(f"{max(width, min(self.px(860), room[0]))}x{min(self.px(560), room[1])}")

    @staticmethod
    def wrap(label):
        """Wraps a label's text at the width it has, whatever the window's size."""
        def fit(event):
            if event.width > 1 and str(label.cget("wraplength")) != str(event.width):
                label.configure(wraplength=event.width)
        label.bind("<Configure>", fit)

    def build(self):
        root = self.root
        outer = ttk.Frame(root, padding=self.px(16))
        outer.pack(fill="both", expand=True)

        top = ttk.Frame(outer)
        top.pack(fill="x")
        self.symbol = ttk.Label(top, font=("Segoe UI Symbol", 16), width=2)
        self.symbol.pack(side="left")
        self.status = ttk.Label(top, font=("Segoe UI Semibold", 14))
        self.status.pack(side="left")
        ttk.Button(top, text="Settings…", command=self.open_settings).pack(side="right")
        self.restart_button = ttk.Button(top, text="Restart", command=self.controller.restart)
        self.restart_button.pack(side="right", padx=8)
        self.main_button = ttk.Button(top, text="Start Server", command=self.toggle, default="active")
        self.main_button.pack(side="right")
        self.detail = ttk.Label(outer, foreground="#5f6368", wraplength=self.px(600), justify="left")
        self.detail.pack(fill="x", pady=(2, 4))
        self.wrap(self.detail)
        self.activity = ttk.Label(outer, wraplength=self.px(600), justify="left")
        self.activity.pack(fill="x", pady=(0, 10))
        self.wrap(self.activity)

        address = ttk.Frame(outer)
        address.pack(fill="x", pady=(0, 12))
        ttk.Label(address, text="iPhone address").pack(side="left")
        self.address = ttk.Combobox(address, state="readonly", width=30)
        self.address.pack(side="left", padx=8)
        ttk.Button(address, text="Copy Address", command=self.copy_address).pack(side="left")
        ttk.Button(address, text="Away from Home…", command=self.open_online).pack(side="left", padx=8)
        self.feedback = ttk.Label(address, foreground="#5f6368", justify="left")
        self.feedback.pack(side="left", padx=8, fill="x", expand=True)
        self.wrap(self.feedback)

        bar = ttk.Frame(outer)
        bar.pack(fill="x", pady=(0, 6))
        ttk.Label(bar, text="Show").pack(side="left")
        self.level = ttk.Combobox(bar, values=list(LEVELS), state="readonly", width=9)
        self.level.set("All")
        self.level.pack(side="left", padx=(6, 12))
        self.level.bind("<<ComboboxSelected>>", lambda _: self.render())
        ttk.Label(bar, text="Search").pack(side="left")
        self.search = tk.StringVar()
        self.search.trace_add("write", lambda *_: self.render())
        self.search_entry = ttk.Entry(bar, textvariable=self.search, width=20)
        self.search_entry.pack(side="left", padx=6)
        self.follow = tk.BooleanVar(value=True)
        ttk.Checkbutton(bar, text="Auto-scroll", variable=self.follow, command=self.scroll_if_following).pack(side="left", padx=8)

        more = ttk.Menubutton(bar, text="More")
        menu = tk.Menu(more, tearoff=False)
        for label, action in (
            ("Check Dependencies", self.check), ("Copy Diagnostics", self.copy_diagnostics), (None, None),
            ("Export Log…", self.export), ("Open Log Folder", lambda: open_path(self.controller.log_dir)),
            ("Copy Health Check Address", self.copy_health), (None, None),
            ("Open Prepared-Audio Folder", self.open_cache), ("Clear Prepared-Audio Cache…", self.clear_cache), (None, None),
            ("Update yt-dlp and SpotDL…", self.update), ("Setup Help", lambda: open_path(ctl.SERVER_DIR.parent / "README.md")),
        ):
            menu.add_command(label=label, command=action) if label else menu.add_separator()
        more["menu"] = menu
        more.pack(side="right")
        ttk.Button(bar, text="Clear View", command=self.clear).pack(side="right", padx=8)
        ttk.Button(bar, text="Copy Log", command=self.copy_log).pack(side="right")

        frame = ttk.Frame(outer)
        frame.pack(fill="both", expand=True)
        self.text = tk.Text(frame, font=("Consolas", 10), wrap="none", state="disabled", relief="flat",
                            background="#ffffff", foreground="#1f2328", padx=8, pady=6, borderwidth=0)
        vertical = ttk.Scrollbar(frame, command=self.text.yview)
        horizontal = ttk.Scrollbar(frame, orient="horizontal", command=self.text.xview)
        self.text.configure(yscrollcommand=vertical.set, xscrollcommand=horizontal.set)
        vertical.pack(side="right", fill="y")
        horizontal.pack(side="bottom", fill="x")
        self.text.pack(side="left", fill="both", expand=True)
        self.text.tag_configure("WARNING", foreground="#8a5a00")
        self.text.tag_configure("ERROR", foreground="#b3261e")
        self.text.bind("<Button-1>", lambda _: self.text.focus_set())  # lets Ctrl+C copy the selection
        root.bind("<Control-f>", lambda _: self.search_entry.focus_set())
        footer = ttk.Frame(outer)
        footer.pack(side="bottom", fill="x", pady=(8, 0), before=frame)  # placed before the log, so it is never cut off
        ttk.Label(footer, foreground="#5f6368", text=version_text()).pack(side="right", anchor="s", padx=(12, 0))
        closing = ttk.Label(footer, foreground="#5f6368", justify="left", wraplength=self.px(400), text=(
            "Closing this window keeps GlassRip in the notification area. Use Exit there to stop the server and quit."
            if pystray else "Closing this window stops the server and quits."))
        closing.pack(side="left", fill="x", expand=True)
        self.wrap(closing)
        self.rows = (top, address, bar)

    def pump(self):
        """Moves queued events into the window in batches, so heavy output can't freeze it."""
        entries = []
        for _ in range(500):
            try:
                kind, value = self.events.get_nowait()
            except queue.Empty:
                break
            if kind == "log":
                self.lines.append(value)
                if self.matches(value):
                    entries.append(value)
            elif kind == "state":
                self.show_state(*value)
            elif kind == "call":
                value()
        if entries:
            self.append(entries)
        self.root.after(80, self.pump)

    def call(self, action):
        """Runs an action on the Tkinter thread; safe from any thread."""
        self.events.put(("call", action))

    # ---- log view

    def matches(self, entry):
        level, needle = LEVELS[self.level.get()], self.search.get().lower()
        return (level is None or entry[1] == level) and needle in entry[2].lower()

    @staticmethod
    def line(entry):
        return f"{entry[0]}  {logging.getLevelName(entry[1]):<7}  {entry[2]}\n"

    def append(self, entries):
        at_bottom = self.text.yview()[1] > 0.999  # someone reading further up is left alone
        self.text.configure(state="normal")
        for entry in entries:
            self.text.insert("end", self.line(entry), logging.getLevelName(entry[1]))
        self.shown += len(entries)
        if self.shown > MAX_LINES:
            self.text.delete("1.0", f"{self.shown - MAX_LINES + 1}.0")
            self.shown = MAX_LINES
        self.text.configure(state="disabled")
        if at_bottom:
            self.scroll_if_following()

    def render(self):
        self.text.configure(state="normal")
        self.text.delete("1.0", "end")
        self.text.configure(state="disabled")
        self.shown = 0
        self.append([entry for entry in self.lines if self.matches(entry)])
        self.scroll_if_following()

    def scroll_if_following(self):
        if self.follow.get():
            self.text.see("end-1c")
            self.text.xview_moveto(0)

    def clear(self):
        self.lines.clear()
        self.render()
        self.say("View cleared. The log file is unchanged.")

    # ---- actions

    def to_clipboard(self, text):
        self.root.clipboard_clear()
        self.root.clipboard_append(text)

    def say(self, message):
        self.feedback.configure(text=message)
        self.root.after(5000, lambda: self.feedback.cget("text") == message and self.feedback.configure(text=""))

    def toggle(self):
        (self.controller.stop if self.controller.state in (ctl.RUNNING, ctl.STARTING) else self.controller.start)()

    def refresh_addresses(self):
        port = (self.controller.running_settings or self.controller.settings)["port"]
        values = [f"http://{address}:{port}" for address in ctl.lan_addresses()]
        host = self.address.get().rpartition(":")[0]
        self.address.configure(values=values)
        self.address.set(next((v for v in values if host and v.rpartition(":")[0] == host), values[0]))

    def copy_address(self):
        self.to_clipboard(self.address.get())
        self.say("Address copied.")

    def copy_health(self):
        port = (self.controller.running_settings or self.controller.settings)["port"]
        self.to_clipboard(f"http://127.0.0.1:{port}/health")
        self.say("Health check address copied.")

    def copy_log(self):
        try:
            text = self.text.get("sel.first", "sel.last")
            self.say("Selection copied.")
        except tk.TclError:
            text = self.text.get("1.0", "end-1c")
            self.say("Visible log copied.")
        self.to_clipboard(text)

    def in_background(self, work):
        def run():
            try:
                work()
            except Exception as exc:
                self.controller.write(logging.ERROR, f"{type(exc).__name__}: {exc}")
        threading.Thread(target=run, daemon=True).start()

    def poll_activity(self):
        """Every 3 seconds while running: what is preparing or streaming, and the cache size."""
        if self.controller.state == ctl.RUNNING:
            def work():
                data = self.controller.activity()
                text = ctl.describe_activity(data) if data else ""
                online_now = (data or {}).get("online") or {}
                self.call(lambda: (self.activity.configure(text=text), self.show_online(online_now)))
            self.in_background(work)
        else:
            self.activity.configure(text="")
            self.show_online({})
        self.root.after(3000, self.poll_activity)

    def open_cache(self):
        def work():
            folder = self.controller.cache_dir()
            folder.mkdir(parents=True, exist_ok=True)
            open_path(folder)
        self.in_background(work)

    def clear_cache(self):
        if not messagebox.askyesno("Clear Prepared-Audio Cache", (
                "Delete the audio this computer has prepared for your iPhone?\n\n"
                "Tracks saved on your iPhone are not affected. Tracks streaming right now are kept. "
                "Cleared tracks are downloaded again the next time you play one that isn't saved."),
                parent=self.root, icon="warning"):
            return
        self.say("Clearing…")
        self.in_background(lambda: (lambda message: self.call(lambda: self.say(message)))(self.controller.clear_cache()))

    def check(self):
        self.say("Checking…")
        self.in_background(lambda: self.controller.write(logging.INFO, self.controller.diagnostics()))

    def copy_diagnostics(self):
        self.say("Checking…")

        def work():
            report = self.controller.diagnostics()
            self.call(lambda: (self.to_clipboard(report), self.say("Diagnostics copied.")))
        self.in_background(work)

    def export(self, target=None):
        target = target or filedialog.asksaveasfilename(
            parent=self.root, title="Export Log", defaultextension=".txt",
            initialfile=f"GlassRip-log-{time.strftime('%Y%m%d-%H%M')}.txt", filetypes=[("Text", "*.txt")])
        if target:
            def work():
                self.controller.export(target)
                self.call(lambda: self.say("Log exported."))
            self.say("Exporting…")
            self.in_background(work)

    def update(self):
        if self.controller.state in (ctl.STARTING, ctl.STOPPING):
            return self.say("Wait for the server to finish starting or stopping.")
        running = self.controller.state == ctl.RUNNING
        if messagebox.askokcancel("Update yt-dlp and SpotDL?", (
                "The server will stop, which cancels any download, and start again afterwards. " if running else "")
                + "pip's output appears in the log.", parent=self.root):
            self.controller.update_tools()

    def show_state(self, state, detail):
        colour, symbol = STATES[state]
        self.symbol.configure(text=symbol, foreground=colour)
        self.status.configure(text=state)
        self.detail.configure(foreground="#b3261e" if state == ctl.ERROR else "#5f6368", text=ctl.brief(detail) or {
            ctl.STOPPED: "Start the server to download from your iPhone.",
            ctl.STARTING: "Waiting for the health check."}.get(state, ""))
        if state == ctl.RUNNING:
            self.detail.configure(text="If your iPhone can't connect, allow Python on private networks in Windows Firewall."
                                  if os.name == "nt" else f"Running on {detail}.")
        moving = state == ctl.STOPPING
        self.main_button.configure(text="Stop Server" if state in (ctl.RUNNING, ctl.STARTING, ctl.STOPPING) else "Start Server",
                                   state="disabled" if moving else "normal")
        self.restart_button.configure(state="normal" if state == ctl.RUNNING else "disabled")
        self.refresh_addresses()
        if self.icon:
            self.icon.icon = tray_image(state)
            self.icon.title = f"GlassRip: {state}"
            self.icon.update_menu()

    # ---- settings

    def open_settings(self):
        self.show_window()
        if self.settings_window and self.settings_window.winfo_exists():
            return self.settings_window.lift()
        current = self.controller.settings
        window = self.settings_window = tk.Toplevel(self.root)
        window.withdraw()  # shown by center() once it has its size, so it never flashes in the corner
        window.title("GlassRip Settings")
        window.transient(self.root)
        window.resizable(False, False)
        form = ttk.Frame(window, padding=16)
        form.pack()
        token, browser = tk.StringVar(value=current["token"]), tk.StringVar(value=current["browser"] or "Disabled")
        port, autostart = tk.StringVar(value=str(current["port"])), tk.BooleanVar(value=current["autostart"])

        ttk.Label(form, text="Port").grid(row=0, column=0, sticky="w", pady=6)
        ttk.Entry(form, textvariable=port, width=8).grid(row=0, column=1, sticky="w", padx=8)
        ttk.Label(form, text="Token (optional)").grid(row=1, column=0, sticky="w", pady=6)
        entry = ttk.Entry(form, textvariable=token, width=34, show="•")
        entry.grid(row=1, column=1, sticky="w", padx=8)
        buttons = ttk.Frame(form)
        buttons.grid(row=2, column=1, sticky="w", padx=8)

        def reveal():
            hidden = bool(entry.cget("show"))
            entry.configure(show="" if hidden else "•")
            show.configure(text="Hide" if hidden else "Show")
        ttk.Button(buttons, text="Generate", command=lambda: token.set(secrets.token_urlsafe(12))).pack(side="left")
        show = ttk.Button(buttons, text="Show", command=reveal)
        show.pack(side="left", padx=6)
        ttk.Button(buttons, text="Copy", command=lambda: self.to_clipboard(token.get())).pack(side="left")
        ttk.Label(form, foreground="#5f6368", text="Enter the same token in the iPhone app.").grid(
            row=3, column=1, sticky="w", padx=8, pady=(2, 6))
        ttk.Label(form, text="Browser cookies").grid(row=4, column=0, sticky="w", pady=6)
        ttk.Combobox(form, textvariable=browser, values=["Disabled"] + ctl.BROWSERS[1:], state="readonly",
                     width=14).grid(row=4, column=1, sticky="w", padx=8)
        ttk.Label(form, foreground="#5f6368", text="Only needed if YouTube asks for a sign-in.").grid(
            row=5, column=1, sticky="w", padx=8, pady=(2, 6))
        ttk.Checkbutton(form, text="Start server when this utility opens", variable=autostart).grid(
            row=6, column=0, columnspan=2, sticky="w", pady=6)

        use_jiosaavn, api = tk.BooleanVar(value=current["jiosaavn"]), tk.StringVar(value=current["jiosaavn_api"])
        qualities = {"Best available": "auto", "320 kbps": "320", "160 kbps": "160", "96 kbps": "96"}
        quality = tk.StringVar(value=next(k for k, v in qualities.items() if v == current["jiosaavn_quality"]))
        ttk.Checkbutton(form, text="Use JioSaavn as a source", variable=use_jiosaavn).grid(
            row=7, column=0, columnspan=2, sticky="w", pady=(10, 6))
        ttk.Label(form, text="JioSaavn API").grid(row=8, column=0, sticky="w", pady=6)
        ttk.Entry(form, textvariable=api, width=34).grid(row=8, column=1, sticky="w", padx=8)
        api_row = ttk.Frame(form)
        api_row.grid(row=9, column=1, sticky="w", padx=8)
        result = ttk.Label(form, foreground="#5f6368", wraplength=self.px(300), justify="left")
        result.grid(row=10, column=1, sticky="w", padx=8, pady=(2, 6))

        def check_api():
            address = api.get()
            result.configure(text="Checking…")

            def work():
                try:
                    message = self.controller.check_jiosaavn(address)
                except ValueError as exc:
                    message = str(exc)
                self.call(lambda: result.winfo_exists() and result.configure(text=message))
            self.in_background(work)
        ttk.Button(api_row, text="Check Connection", command=check_api).pack(side="left")
        ttk.Button(api_row, text="Reset to Default", command=lambda: api.set(jiosaavn.DEFAULT_API)).pack(side="left", padx=6)
        ttk.Label(form, text="JioSaavn quality").grid(row=11, column=0, sticky="w", pady=6)
        ttk.Combobox(form, textvariable=quality, values=list(qualities), state="readonly", width=14).grid(
            row=11, column=1, sticky="w", padx=8)
        priorities = {"Normal": "normal", "Above normal": "abovenormal", "High": "high"}
        priority = tk.StringVar(value=next(k for k, v in priorities.items() if v == current["priority"]))
        ttk.Label(form, text="Server priority").grid(row=12, column=0, sticky="w", pady=6)
        ttk.Combobox(form, textvariable=priority, values=list(priorities), state="readonly", width=14).grid(
            row=12, column=1, sticky="w", padx=8)
        music = tk.StringVar(value=current["music_folder"])
        ttk.Label(form, text="Music folder").grid(row=13, column=0, sticky="w", pady=(10, 6))
        ttk.Entry(form, textvariable=music, width=34).grid(row=13, column=1, sticky="w", padx=8, pady=(10, 6))
        music_row = ttk.Frame(form)
        music_row.grid(row=14, column=1, sticky="w", padx=8)
        music_result = ttk.Label(form, foreground="#5f6368", wraplength=self.px(300), justify="left", text=(
            "Optional. Your own FLAC or ALAC files, only read, never changed. Songs that clearly match "
            "play lossless when the iPhone's Lossless setting allows it."))
        music_result.grid(row=15, column=1, sticky="w", padx=8, pady=(2, 6))

        def browse_music():
            chosen = filedialog.askdirectory(parent=window, title="Choose your music folder",
                                             initialdir=music.get() or str(Path.home() / "Music"))
            if chosen:
                music.set(str(Path(chosen)))

        def rescan():
            music_result.configure(text="Asking the server…")

            def work():
                try:
                    message = self.controller.rescan_music()
                except (OSError, ValueError) as exc:
                    message = f"The server didn't answer: {exc}"
                self.call(lambda: music_result.winfo_exists() and music_result.configure(text=message))
            self.in_background(work)
        ttk.Button(music_row, text="Choose…", command=browse_music).pack(side="left")
        ttk.Button(music_row, text="Clear", command=lambda: music.set("")).pack(side="left", padx=6)
        ttk.Button(music_row, text="Rescan", command=rescan).pack(side="left")
        problem = ttk.Label(form, foreground="#b3261e", wraplength=self.px(420), justify="left")
        problem.grid(row=16, column=0, columnspan=2, sticky="w")

        def save(_=None):
            try:
                self.controller.save_settings({
                    **self.controller.settings,
                    "port": port.get(), "token": token.get(), "autostart": autostart.get(),
                    "jiosaavn": use_jiosaavn.get(), "jiosaavn_api": api.get(), "jiosaavn_quality": qualities[quality.get()],
                    "priority": priorities[priority.get()], "music_folder": music.get(),
                    "browser": "" if browser.get() == "Disabled" else browser.get()})
            except (ValueError, OSError) as exc:
                return problem.configure(text=str(exc))
            window.destroy()
            self.refresh_addresses()
            if self.controller.state == ctl.RUNNING and self.controller.needs_restart() and messagebox.askyesno(
                    "Restart the server?", "The new settings apply after a restart, which cancels any download.",
                    parent=self.root):
                self.controller.restart()
        row = ttk.Frame(form)
        row.grid(row=17, column=0, columnspan=2, sticky="e", pady=(10, 0))
        ttk.Button(row, text="Open Settings Folder", command=lambda: open_path(self.controller.home)).pack(side="left", padx=(0, 24))
        ttk.Button(row, text="Cancel", command=window.destroy).pack(side="left", padx=8)
        ttk.Button(row, text="Save", command=save, default="active").pack(side="left")
        window.bind("<Return>", save)
        window.bind("<Escape>", lambda _: window.destroy())
        self.center(window)

    # ---- use away from home

    def open_online(self):
        self.show_window()
        if self.online_window and self.online_window.winfo_exists():
            return self.online_window.lift()
        window = self.online_window = tk.Toplevel(self.root)
        window.withdraw()
        window.title("Away from Home")
        window.transient(self.root)
        window.resizable(False, False)
        form = ttk.Frame(window, padding=16)
        form.pack(fill="both")
        ttk.Label(form, wraplength=self.px(380), justify="left", text=(
            "Lets your iPhone use this computer from anywhere, through a public address from Tailscale. "
            "The iPhone needs no VPN. The address only answers an iPhone that has your key, and only while "
            "this server is running.")).pack(anchor="w")
        self.online_state = ttk.Label(form, font=("Segoe UI Semibold", 11), wraplength=self.px(380), justify="left")
        self.online_state.pack(anchor="w", pady=(14, 0))
        self.online_action = ttk.Button(form)
        self.online_code = ttk.Label(form)
        self.online_hint = ttk.Label(form, foreground="#5f6368", wraplength=self.px(380), justify="left")
        self.online_copy = ttk.Frame(form)
        for label, action in (("Copy Address", lambda: self.to_clipboard(self.online.get("address") or "")),
                              ("Copy Key", lambda: self.to_clipboard(self.controller.settings["remote_key"])),
                              ("New Key…", self.new_online_key)):
            ttk.Button(self.online_copy, text=label, command=action).pack(side="left", padx=(0, 8))
        row = self.online_row = ttk.Frame(form)
        row.pack(side="bottom", fill="x", pady=(16, 0))
        ttk.Button(row, text="Close", command=window.destroy).pack(side="right")
        self.online_switch = ttk.Button(row, command=self.toggle_online)
        self.online_switch.pack(side="right", padx=8)
        window.bind("<Escape>", lambda _: window.destroy())
        self.online_shown = None
        self.show_online(self.online)
        self.center(window)

    def center(self, window):
        """Shows a new window in the middle of the GlassRip window, kept on the screen."""
        window.update_idletasks()
        width, height = window.winfo_reqwidth(), window.winfo_reqheight()
        # geometry() places the outer frame; take off the frame and title bar, measured on the main window
        frame_x, frame_y = self.root.winfo_rootx() - self.root.winfo_x(), self.root.winfo_rooty() - self.root.winfo_y()
        x = self.root.winfo_rootx() + (self.root.winfo_width() - width) // 2 - frame_x
        y = self.root.winfo_rooty() + (self.root.winfo_height() - height) // 2 - frame_y
        left, top = window.winfo_vrootx(), window.winfo_vrooty()  # all monitors together, so a second one works
        x = max(left, min(x, left + window.winfo_vrootwidth() - width))
        y = max(top, min(y, top + window.winfo_vrootheight() - height - 48))  # clear of the taskbar
        window.geometry(f"+{x}+{y}")
        window.deiconify()
        window.lift()
        window.focus_force()

    def toggle_online(self):
        on = not self.controller.settings["online"]
        self.online = {}
        self.controller.set_online(on)
        self.show_online({})

    def new_online_key(self):
        if messagebox.askokcancel("Make a new key?", (
                "Every iPhone that uses the current key loses access away from home until you scan the new code. "
                "The server restarts, which cancels any download."), parent=self.online_window, icon="warning"):
            self.controller.set_online(True, new_key=True)
            self.show_online({})

    def show_online(self, status):
        """Fills the window from the server's status. Only touches it when something changed."""
        self.online = status
        window = self.online_window
        if not (window and window.winfo_exists()):
            return
        enabled, key = self.controller.settings["online"], self.controller.settings["remote_key"]
        idle = self.controller.state in (ctl.STOPPED, ctl.ERROR)
        state = "off" if not enabled else "stopped" if idle else status.get("state") or "starting"
        shown = (enabled, key, state, status.get("address"), status.get("link"), status.get("message"))
        if shown == self.online_shown:
            return
        self.online_shown = shown
        for widget in (self.online_action, self.online_code, self.online_hint, self.online_copy):
            widget.pack_forget()
        self.online_switch.configure(text="Turn Off" if enabled else "Turn On")
        address = status.get("address")
        self.online_state.configure(text={"off": "Off", "on": address or "On", "starting": "Connecting…",
                                             "stopped": "The server is stopped. Start it to connect."}.get(
            state, status.get("message") or "Not connected"))
        action = {"no_tailscale": ("Get Tailscale", lambda: webbrowser.open("https://tailscale.com/download")),
                  "signed_out": ("Open Tailscale", self.open_tailscale),
                  "approval": ("Allow in Browser", lambda: webbrowser.open(status["link"]))}.get(state)
        if action:
            self.online_action.configure(text=action[0], command=action[1])
            self.online_action.pack(anchor="w", pady=(10, 0))
        if state == "on" and address:
            if segno:
                picture = io.BytesIO()
                segno.make(online.pairing_link(address, key), error="m", micro=False).save(
                    picture, kind="png", scale=self.px(5), border=4)
                self.online_picture = tk.PhotoImage(data=base64.b64encode(picture.getvalue()))
                self.online_code.configure(image=self.online_picture)
                self.online_code.pack(pady=(12, 0))
                hint = "Scan this with the iPhone's Camera and open it in GlassRip. Anyone with the code gets in, so keep it private."
            else:
                hint = "In GlassRip on the iPhone, open Settings and enter this address and key under Away from home."
            self.online_hint.configure(text=hint)
            self.online_hint.pack(anchor="w", pady=(8, 0))
            self.online_copy.pack(anchor="w", pady=(12, 0))

    def open_tailscale(self):
        command = online.find()
        program = Path(command[0]).with_name("tailscale-ipn.exe") if command else None
        if program and program.is_file():
            open_path(program)
        else:
            webbrowser.open("https://login.tailscale.com")

    # ---- tray and lifecycle

    def start_tray(self):
        item, separator = pystray.MenuItem, pystray.Menu.SEPARATOR
        state = self.controller

        def on_ui(action):
            return lambda *_: self.call(action)
        self.icon = pystray.Icon("GlassRip", tray_image(ctl.STOPPED), "GlassRip: Stopped", pystray.Menu(
            item(lambda _: f"Server: {state.state}", None, enabled=False),
            item("Show or Hide Window", on_ui(self.toggle_window), default=True),
            separator,
            item("Start Server", on_ui(state.start), enabled=lambda _: state.state in (ctl.STOPPED, ctl.ERROR)),
            item("Stop Server", on_ui(state.stop), enabled=lambda _: state.state in (ctl.RUNNING, ctl.STARTING)),
            item("Restart Server", on_ui(state.restart), enabled=lambda _: state.state == ctl.RUNNING),
            separator,
            item("Copy iPhone Address", on_ui(self.copy_address)),
            item("Away from Home…", on_ui(self.open_online)),
            item("Settings…", on_ui(self.open_settings)),
            item("Open Log Folder", on_ui(lambda: open_path(state.log_dir))),
            separator,
            item("Exit", on_ui(self.exit))))
        self.icon.run_detached()

    def show_window(self):
        self.root.deiconify()
        self.root.lift()
        self.refresh_addresses()

    def toggle_window(self):
        self.root.withdraw() if self.root.state() != "withdrawn" else self.show_window()

    def close_window(self):
        if not self.icon:
            return self.exit()
        self.root.withdraw()
        if not self.hinted:
            self.hinted = True
            self.icon.notify("GlassRip is still in the notification area. Use Exit there to quit.", "GlassRip")

    def exit(self):
        if self.closing:
            return
        self.closing = True
        self.status.configure(text="Closing…")

        def work():
            try:
                self.controller.shutdown()
            finally:
                self.call(self.finish)
        threading.Thread(target=work, daemon=True).start()

    def finish(self):
        if self.icon:
            self.icon.stop()
        self.root.quit()


def lock(home):
    """One tray utility per user: the returned file stays locked until this process ends."""
    home.mkdir(parents=True, exist_ok=True)
    handle = open(home / "tray.lock", "a+")
    try:
        if os.name == "nt":
            import msvcrt
            handle.seek(0)
            msvcrt.locking(handle.fileno(), msvcrt.LK_NBLCK, 1)
        else:
            import fcntl
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        handle.close()
        return None
    return handle


def main():
    raise_priority()
    if os.name == "nt":
        import ctypes
        try:
            ctypes.windll.shcore.SetProcessDpiAwareness(1)  # sharp text on scaled displays
        except (AttributeError, OSError):
            pass
    held = lock(ctl.data_dir())
    if not held:
        root = tk.Tk()
        root.withdraw()
        messagebox.showinfo("GlassRip", "GlassRip is already running. Look for its icon in the notification area.")
        return
    app = App()
    try:
        app.root.mainloop()
    except KeyboardInterrupt:
        app.controller.shutdown()


if __name__ == "__main__":
    main()
