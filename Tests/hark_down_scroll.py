#!/usr/bin/env python3
"""↓ scrolls a page, as Page Down does, in a hidden probe (hark/mv2-support).

Build first (`SEARCH_DEV=1 ./build.sh`), then `python3 Tests/hark_down_scroll.py`.
Josh's report (2026-12-03): on YouTube and other pages the Down arrow did
nothing while Page Down scrolled. The arrow went through the app's key
monitor (App.swift take), whose branch for the accounts list under a sign-in
box took ↓ whenever a list was up for the tab in front, wherever the caret
was. Here a long page with a sign-in box: the list hangs from the box, the
box then leaves the page the way a single-page site's navigation drops it
(no blur), and ↓ pressed through the app must still scroll the page.
Nothing is shown; what this world kept is forgotten at the end.
"""
import json
import sys
import threading
import time
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import split_view as sv  # noqa: E402

sv.use("hark-down-scroll")

USER = "someone"
PAGE = """<!doctype html><title>Long</title>
<body style="margin:0">
<form method="post" action="/" id="f" style="margin:40px">
<input name="_user" id="u" type="text" style="width:270px;height:40px">
<input name="_pass" id="p" type="password" style="width:270px;height:40px">
<button type="submit">Login</button></form>
<div style="height:20000px;background:linear-gradient(#fff,#888)">long</div></body>"""


class H(BaseHTTPRequestHandler):
    def do_GET(self):
        body = (PAGE if self.path == "/" else "<!doctype html><title>Inbox</title><h1>Inbox</h1>").encode()
        self.send_response(200); self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        self.send_response(302); self.send_header("Location", "/done"); self.send_header("Content-Length", "0"); self.end_headers()

    def log_message(self, *a): pass


def acc(**f): return sv.cmd({"do": "accounts", **f})
def y(tab): return sv.ev(tab, "scrollY")
def top(tab): sv.ev(tab, "scrollTo(0, 0); 1"); time.sleep(0.4)


def down(times=4, code=125, chars="\uf701"):
    for _ in range(times):
        sv.cmd({"do": "press", "code": code, "chars": chars, "mods": ["arrow"] if code == 125 else []})
        time.sleep(0.25)
    time.sleep(0.8)


def main():
    t = sv.T()
    srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{srv.server_port}"
    try:
        sv.setup(); sv.launch()
        acc(forget=True)

        # One account kept for the site, so a list hangs from its boxes.
        a = sv.sp("open", url=f"{base}/")["resultID"]
        sv.sp("select", id=a); time.sleep(1.5)
        sv.ev(a, """var set = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
          var u = document.getElementById('u'), p = document.getElementById('p');
          set.call(u, %r); u.dispatchEvent(new Event('input', {bubbles: true}));
          p.focus(); set.call(p, 'pw-42'); p.dispatchEvent(new Event('input', {bubbles: true}));
          document.forms[0].requestSubmit(); true""" % USER)
        time.sleep(2)
        r = acc(keep=True)
        t.ok("kept in this world's keychain", r.get("kept") == 1, r)
        sv.sp("close", id=a)

        tab = sv.sp("open", url=f"{base}/")["resultID"]
        sv.sp("select", id=tab); time.sleep(1.5)
        # The page has the keys, as after a click on it ("key" makes the
        # page view first responder; Left on a page that can't move sideways).
        sv.cmd({"do": "key", "id": tab, "code": 123, "text": "\uf702"})
        top(tab)

        # 1. Nothing up: ↓ and Page Down both scroll.
        t.ok("no list: nothing hangs from a box", acc().get("shown") is False, acc())
        down()
        t.ok("no list: ↓ scrolls the page", y(tab) > 0, y(tab))
        top(tab)
        down(2, code=121, chars="\uf72d")
        t.ok("no list: Page Down scrolls the page", y(tab) > 0, y(tab))
        top(tab)

        # 2. Caret in the sign-in box with the list up: ↓ is the list's.
        sv.ev(tab, "document.getElementById('u').focus(); true"); time.sleep(1.2)
        r = acc()
        t.ok("caret in the box: the list is up", r.get("shown") is True, r)
        sv.cmd({"do": "press", "code": 125, "chars": "\uf701", "mods": ["arrow"]}); time.sleep(0.5)
        r = acc()
        t.ok("caret in the name box: ↓ is the list's (list stays, page stays)",
             r.get("shown") is True and y(tab) == 0, {"scrollY": y(tab), "shown": r.get("shown")})
        # The password box too: WebKit gives it an input context as well.
        sv.ev(tab, "document.getElementById('p').focus(); true"); time.sleep(1.2)
        sv.cmd({"do": "press", "code": 125, "chars": "\uf701", "mods": ["arrow"]}); time.sleep(0.5)
        r = acc()
        t.ok("caret in the password box: ↓ is the list's (list stays, page stays)",
             r.get("shown") is True and y(tab) == 0, {"scrollY": y(tab), "shown": r.get("shown")})

        # 3. The box goes the way a single-page site's navigation takes it:
        # out of the document, no blur sent. The keys go back to the page.
        sv.ev(tab, "document.getElementById('f').remove(); true"); time.sleep(1.2)
        r = acc()
        print("  info: after the box went, list shown =", r.get("shown"), "responder =", r.get("responder"))
        top(tab)
        down()
        t.ok("box gone: ↓ scrolls the page, not a list", y(tab) > 0, {"scrollY": y(tab), "accounts": acc()})
        t.ok("box gone: the list hanging from nothing is down", acc().get("shown") is False, acc().get("shown"))
        top(tab)

        # 4. A list up while the caret is not in any box (stale or not): ↓
        # with no editable focus in the page is the page's.
        sv.ev(tab, "document.activeElement && document.activeElement.blur(); true"); time.sleep(0.6)
        down()
        t.ok("no caret: ↓ scrolls the page", y(tab) > 0, y(tab))
        sv.sp("close", id=tab)
    finally:
        try:
            r = acc(forget=True)
            t.ok("this world's logins forgotten", r.get("kept") == 0, r)
        except Exception as e:
            t.ok("this world's logins forgotten", False, e)
        srv.shutdown(); srv.server_close()
        t.done(); sv.finish()
    sys.exit(1 if t.failed else 0)


if __name__ == "__main__":
    main()
