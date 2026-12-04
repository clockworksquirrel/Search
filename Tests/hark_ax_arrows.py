#!/usr/bin/env python3
"""The arrow keys still scroll a page after another app turns on Search's
"enhanced user interface" (hark/ax-arrow-scroll).

Build first (`SEARCH_DEV=1 ./build.sh`), then `python3 Tests/hark_ax_arrows.py`
from a worktree. Josh's report (2026-12-03, again 2026-12-04): ↓ did nothing
on any page while Page Down scrolled. The cause was AXEnhancedUserInterface,
the switch VoiceOver throws, turned on by a computer-use tool's snapshot of
the window (cua-driver) and left on: WebKit then gives the arrows to the
screen reader's caret. Here the switch is thrown on the probe the same way,
through the accessibility API (System Events), and ↓ must still scroll; with
keepsEnhancedAccessibility set the switch stays and ↓ is dead, which shows
the test can see the fault. Nothing is shown.
"""
import subprocess
import sys
import threading
import time
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import split_view as sv  # noqa: E402

sv.use("hark-ax-arrows")

PAGE = b"""<!doctype html><title>Long</title><body style="margin:0">
<div style="height:20000px;background:linear-gradient(#fff,#888)">long</div></body>"""


class H(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(PAGE))); self.end_headers(); self.wfile.write(PAGE)

    def log_message(self, *a): pass


def y(tab): return sv.ev(tab, "scrollY")
def top(tab): sv.ev(tab, "scrollTo(0, 0); 1"); time.sleep(0.4)


def down(times=4, code=125, chars="\uf701"):
    for _ in range(times):
        sv.cmd({"do": "press", "code": code, "chars": chars, "mods": ["arrow"] if code == 125 else []})
        time.sleep(0.25)
    time.sleep(0.8)


def ax(pid, value=None):
    """The probe's AXEnhancedUserInterface, read, or set as another app sets it."""
    target = f'(first process whose unix id is {pid})'
    if value is None:
        script = f'tell application "System Events" to get value of attribute "AXEnhancedUserInterface" of {target}'
    else:
        script = f'tell application "System Events" to set value of attribute "AXEnhancedUserInterface" of {target} to {"true" if value else "false"}'
    r = subprocess.run(["osascript", "-e", script], capture_output=True, text=True)
    return r.stdout.strip() or r.stderr.strip()


def main():
    t = sv.T()
    srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{srv.server_port}"
    try:
        sv.setup(); sv.launch()
        pid = sv.pids()[0]
        tab = sv.sp("open", url=f"{base}/")["resultID"]
        sv.sp("select", id=tab); time.sleep(1.5)
        sv.cmd({"do": "key", "id": tab, "code": 123, "text": "\uf702"})
        top(tab)

        # 1. As launched: ↓ scrolls.
        t.ok("switch off at launch", ax(pid) == "false", ax(pid))
        down()
        t.ok("switch off: ↓ scrolls the page", y(tab) > 0, y(tab))
        top(tab)

        # 2. Another app turns the switch on, as a computer-use snapshot does.
        print("  info: set on ->", ax(pid, True) or "ok")
        time.sleep(1.5)
        t.ok("switch turned on from outside: Search puts it back off", ax(pid) == "false", ax(pid))
        down()
        t.ok("after the switch: ↓ still scrolls the page", y(tab) > 0, y(tab))
        top(tab)
        down(2, code=121, chars="\uf72d")
        t.ok("after the switch: Page Down still scrolls the page", y(tab) > 0, y(tab))
        top(tab)

        # 3. Told to leave it: the switch stays, and ↓ is dead, as before the
        # fix. Shows this test sees the fault it guards.
        subprocess.run(["defaults", "write", sv.SUITE, "keepsEnhancedAccessibility", "-bool", "true"])
        time.sleep(1.0)
        ax(pid, True); time.sleep(1.5)
        kept = ax(pid)
        t.ok("keepsEnhancedAccessibility: the switch stays on", kept == "true", kept)
        down()
        t.ok("switch left on: ↓ doesn't scroll (WebKit's caret has it)", y(tab) == 0, y(tab))
        top(tab)
        down(2, code=121, chars="\uf72d")
        t.ok("switch left on: Page Down still scrolls", y(tab) > 0, y(tab))
        ax(pid, False)
        subprocess.run(["defaults", "delete", sv.SUITE, "keepsEnhancedAccessibility"], capture_output=True)
        sv.sp("close", id=tab)
    finally:
        srv.shutdown(); srv.server_close()
        t.done(); sv.finish()
    sys.exit(1 if t.failed else 0)


if __name__ == "__main__":
    main()
