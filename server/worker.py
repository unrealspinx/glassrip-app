"""A Python process that imports a tool ahead of time, then runs one job for server.py.

Usage (started by spares.py): python worker.py [--init module:function] module [module ...]

It imports the named modules, optionally calls a warm-up function (for example to sign in to
Spotify's API), then waits. The job arrives as one JSON line on standard input:

    {"module": "yt_dlp", "args": ["--skip-download", ...], "cwd": "C:/..."}

and runs exactly like `python -m <module> <args>` in that folder, so its output and exit code are
the tool's own. One job per process: when it ends, the process ends. If server.py goes away first,
standard input closes and the waiting process exits without running anything.
"""
import importlib
import json
import os
import runpy
import sys


def main():
    args = sys.argv[1:]
    init = None
    if args[:1] == ["--init"]:
        init, args = args[1], args[2:]
    for name in args:
        try:
            importlib.import_module(name)
        except Exception:  # the job itself will report the real problem
            pass
    if init:
        module, _, function = init.partition(":")
        try:
            getattr(importlib.import_module(module), function)()
        except Exception:
            pass
    line = sys.stdin.readline()
    if not line.strip():
        return
    job = json.loads(line)
    sys.stdin.close()
    sys.stdin = open(os.devnull, encoding="utf-8")
    if job.get("cwd"):
        os.chdir(job["cwd"])
    sys.argv = [job["module"], *job.get("args", [])]
    runpy.run_module(job["module"], run_name="__main__", alter_sys=True)


if __name__ == "__main__":
    main()
