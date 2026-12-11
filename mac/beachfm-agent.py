#!/usr/bin/env python3
"""Beach FM agent for macOS: plays Shonan Beach FM in the Music app on chosen
AirPlay speakers (a HomePod stereo pair counts as one speaker).

Runs as a LaunchAgent in your login session, because only a process in the
session can script Music. Homebridge (or anything else) controls it over HTTP
on 127.0.0.1:

    curl -X POST http://127.0.0.1:8789/start
    curl -X POST http://127.0.0.1:8789/stop
    curl http://127.0.0.1:8789/status       -> true / false
    curl http://127.0.0.1:8789/devices      -> AirPlay speakers Music can see

Command line (same actions, without HTTP): beachfm-agent.py start|stop|status|devices|serve

Uses only the Python standard library and /usr/bin/osascript.
"""

from __future__ import annotations

import json
import logging
import os
import subprocess
import sys
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HOME = Path(os.environ.get("BEACHFM_HOME", Path.home() / ".beachfm"))
CONFIG = HOME / "config.json"

DEFAULTS = {
    # Speaker names exactly as Music lists them (`devices`). A stereo pair is one name.
    "speakers": ["Living Room"],
    # 0-100 for each speaker, or null to leave it alone.
    "volume": 35,
    "stream_url": "https://shonanbeachfm.out.airtime.pro/shonanbeachfm_c",
    "tunein_id": "s8138",
    "port": 8789,
    # Seconds between checks that the stream is still playing while switched on.
    "watchdog_interval": 20,
}

log = logging.getLogger("beachfm")


def load_config() -> dict:
    cfg = dict(DEFAULTS)
    if CONFIG.exists():
        cfg.update(json.loads(CONFIG.read_text()))
    return cfg


# --------------------------------------------------------------------- AppleScript


def osa(script: str, timeout: float = 30) -> str:
    r = subprocess.run(["/usr/bin/osascript", "-e", script],
                       capture_output=True, text=True, timeout=timeout)
    if r.returncode != 0:
        raise RuntimeError(r.stderr.strip() or f"osascript exit {r.returncode}")
    return r.stdout.strip()


def q(s: str) -> str:
    """Quote a string for AppleScript."""
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def music_devices() -> list[dict]:
    out = osa('''
tell application "Music"
  set out to ""
  repeat with d in AirPlay devices
    set out to out & (name of d) & tab & (kind of d as text) & tab & (available of d as text) & tab & (selected of d as text) & linefeed
  end repeat
  return out
end tell''')
    devs = []
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) == 4:
            devs.append({"name": parts[0], "kind": parts[1],
                         "available": parts[2] == "true", "selected": parts[3] == "true"})
    return devs


def stream_urls(cfg: dict) -> list[str]:
    urls = [cfg["stream_url"]] if cfg.get("stream_url") else []
    if cfg.get("tunein_id"):
        try:
            u = f"https://opml.radiotime.com/Tune.ashx?id={cfg['tunein_id']}&render=json&formats=mp3,aac"
            with urllib.request.urlopen(u, timeout=10) as r:
                body = json.load(r).get("body", [])
            for item in sorted(body, key=lambda b: -int(b.get("bitrate") or 0)):
                if item.get("url") and item["url"] not in urls:
                    urls.append(item["url"])
        except Exception as ex:
            log.warning("TuneIn lookup failed: %s", ex)
    return urls


def music_state() -> dict:
    """One look at Music: player state, what kind of item is current, the
    stream URL if any, and which AirPlay devices are selected."""
    out = osa(r"""
if application "Music" is not running then return "not running"
tell application "Music"
  set playerState to player state as text
  set trackClass to ""
  set trackName to ""
  try
    set trackClass to (class of current track) as text
    set trackName to name of current track
  end try
  set streamURL to ""
  try
    set streamURL to current stream URL
    if streamURL is missing value then set streamURL to ""
  end try
  set selectedNames to ""
  repeat with d in (every AirPlay device whose selected is true)
    set selectedNames to selectedNames & (name of d) & ","
  end repeat
  return playerState & tab & trackClass & tab & trackName & tab & streamURL & tab & selectedNames
end tell""", timeout=15)
    if out == "not running":
        return {"state": "not running", "kind": "", "name": "", "stream": "", "speakers": []}
    parts = (out.split("\t") + [""] * 5)[:5]
    return {"state": parts[0], "kind": parts[1], "name": parts[2], "stream": parts[3],
            "speakers": [x for x in parts[4].split(",") if x]}


def is_stream(st: dict) -> bool:
    return st["state"] == "playing" and (st["kind"] == "URL track" or bool(st["stream"]))


def music_select_speakers(cfg: dict) -> None:
    speakers = "{" + ", ".join(f"AirPlay device {q(n)}" for n in cfg["speakers"]) + "}"
    vol = ""
    if cfg.get("volume") is not None:
        v = int(cfg["volume"])
        vol = "\n".join(f"  set sound volume of AirPlay device {q(n)} to {v}" for n in cfg["speakers"])
    osa(f"""
tell application "Music"
  set current AirPlay devices to {speakers}
{vol}
end tell""", timeout=30)


def music_open(url: str) -> None:
    osa(f'tell application "Music" to open location {q(url)}', timeout=60)


def music_is_playing_stream() -> bool:
    try:
        return is_stream(music_state())
    except Exception as ex:
        log.warning("Status check failed: %s", ex)
        return False


def music_stop() -> None:
    osa('if application "Music" is running then tell application "Music" to stop')


# --------------------------------------------------------------------- controller


class Controller:
    START_WAIT = 45  # seconds Music may take to buffer and reach the speakers

    def __init__(self) -> None:
        self.want_on = False
        self.lock = threading.Lock()
        self.caffeinate: subprocess.Popen | None = None
        self.misses = 0

    def start(self) -> None:
        with self.lock:
            try:
                self._play()
            except Exception:
                self.want_on = False
                raise
            self.want_on = True
            self.misses = 0
            if self.caffeinate is None or self.caffeinate.poll() is not None:
                self.caffeinate = subprocess.Popen(["/usr/bin/caffeinate", "-i"])

    def _play(self) -> None:
        cfg = load_config()
        st = music_state()
        log.info("Before start: %s", st)
        if is_stream(st) and sorted(st["speakers"]) == sorted(cfg["speakers"]):
            log.info("Already playing on the right speakers")
            return
        # Pick the speakers first and give AirPlay a moment to join both
        # HomePods of the pair, so playback does not begin on one of them.
        if sorted(st["speakers"]) != sorted(cfg["speakers"]):
            music_select_speakers(cfg)
            time.sleep(3)
        last = "no stream URL"
        for url in stream_urls(cfg):
            music_open(url)
            for i in range(self.START_WAIT):
                time.sleep(1)
                st = music_state()
                if is_stream(st):
                    log.info("Playing %s on %s after %ss (%s)", url, st["speakers"], i + 1, st["name"])
                    return
            last = f"{url} did not start within {self.START_WAIT}s; Music reports {st}"
            log.warning(last)
        raise RuntimeError(last)

    def stop(self) -> None:
        with self.lock:
            self.want_on = False
            music_stop()
            if self.caffeinate and self.caffeinate.poll() is None:
                self.caffeinate.terminate()
            self.caffeinate = None
            log.info("Stopped")

    def status(self) -> bool:
        return music_is_playing_stream()

    def watchdog(self) -> None:
        """Restart the stream if it stays down while switched on. Switch off if
        someone else takes over Music (plays a song there)."""
        while True:
            time.sleep(load_config()["watchdog_interval"])
            if not self.want_on or self.lock.locked():
                continue
            try:
                st = music_state()
            except Exception as ex:
                log.warning("Watchdog: %s", ex)
                continue
            if is_stream(st):
                self.misses = 0
                continue
            if st["state"] == "playing":
                log.info("Music is playing something else (%s); Beach FM is now off", st["name"])
                self.want_on = False
                continue
            self.misses += 1
            log.info("Stream not playing (%s), check %s", st, self.misses)
            if self.misses < 2:  # one bad look can be a short buffer stall
                continue
            try:
                with self.lock:
                    self._play()
                self.misses = 0
            except Exception as ex:
                log.error("Restart failed: %s", ex)


def serve() -> None:
    cfg = load_config()
    ctl = Controller()
    threading.Thread(target=ctl.watchdog, daemon=True).start()

    class Handler(BaseHTTPRequestHandler):
        def _send(self, code: int, body: str) -> None:
            data = (body + "\n").encode()
            self.send_response(code)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            if self.path == "/status":
                return self._send(200, "true" if ctl.status() else "false")
            if self.path == "/state":
                try:
                    return self._send(200, json.dumps(music_state(), ensure_ascii=False))
                except Exception as ex:
                    return self._send(500, str(ex))
            if self.path == "/devices":
                try:
                    return self._send(200, json.dumps(music_devices(), ensure_ascii=False, indent=2))
                except Exception as ex:
                    return self._send(500, str(ex))
            self._send(404, "use /start /stop /status /devices")

        def do_POST(self):
            try:
                if self.path == "/start":
                    ctl.start()
                    return self._send(200, "on")
                if self.path == "/stop":
                    ctl.stop()
                    return self._send(200, "off")
            except Exception as ex:
                log.error("%s failed: %s", self.path, ex)
                return self._send(500, str(ex))
            self._send(404, "use /start /stop /status /devices")

        def log_message(self, *a):  # quiet access log
            pass

    srv = ThreadingHTTPServer(("127.0.0.1", int(cfg["port"])), Handler)
    log.info("Listening on http://127.0.0.1:%s", cfg["port"])
    srv.serve_forever()


def main() -> int:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    cmd = sys.argv[1] if len(sys.argv) > 1 else "serve"
    if cmd == "serve":
        serve()
    elif cmd == "devices":
        for d in music_devices():
            flag = "" if d["available"] else "  (not available)"
            print(f'{d["name"]:30} {d["kind"]}{flag}')
        print("\nPut the HomePod pair's name in \"speakers\" in", CONFIG)
    elif cmd == "start":
        c = Controller()
        c.start()
        c.caffeinate and c.caffeinate.terminate()
    elif cmd == "stop":
        music_stop()
    elif cmd == "status":
        print("true" if music_is_playing_stream() else "false")
    elif cmd == "state":
        print(json.dumps(music_state(), ensure_ascii=False))
    else:
        print(__doc__)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
