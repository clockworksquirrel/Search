#!/usr/bin/env python3
"""Manifest V2 support on branch hark/mv2-support, in a hidden probe world.

Build first (`SEARCH_DEV=1 ./build.sh`), then `python3 Tests/hark_mv2.py`.
Uses the split_view harness: a hidden Search with its own settings, socket
and WebKit stores, wiped afterwards. Never touches a real Search.

1. A hand-written MV2 extension (browser_action, persistent background
   scripts, content script, storage, tabs) loads unpacked and runs.
2. Edge Add-ons off: an Edge link is refused with the setting's name.
3. Edge Add-ons on: uBlock Origin (MV2) installs from its Edge listing.
4. A signed .crx file (gorhill's uBlock0 chromium.crx) installs, its
   developer signature checked.
5. uBlock Origin Lite (MV3, GitHub release) loads unpacked.
For 3-5: a page with ad markup is opened and what got hidden/blocked is
printed. SEARCH_MV2_WEB=1 also opens d3ward's ad block test and prints
its score for each.
"""
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import split_view as sv  # noqa: E402

sv.use("hark-mv2")
TEST = Path(os.path.expanduser("~/Developer/search-mv2-test"))
CRX = TEST / "uBlock0_1.77.2.chromium.crx"
UBOL = TEST / "ubol"
EDGE_UBO = "https://microsoftedge.microsoft.com/addons/detail/ublock-origin/odfafepnkmbhccpbejgmiehpchacaeak"
work = Path(tempfile.mkdtemp(prefix="search-mv2-"))
PORT = sv.srv.server_port
BASE = f"http://127.0.0.1:{PORT}"
WEB = os.environ.get("SEARCH_MV2_WEB") == "1"
RESULTS = {}

AD_PAGE = b"""<!doctype html><title>ad-page</title>
<div id=content>real content</div>
<ins class="adsbygoogle" style="display:block;width:300px;height:250px">ins</ins>
<div class="ad-banner" style="width:300px;height:90px">banner</div>
<div id="ad_300x250" style="width:300px;height:250px">box</div>
<script>window.__gpt = 'pending'</script>
<script src="https://securepubads.g.doubleclick.net/tag/js/gpt.js" onload="window.__gpt='loaded'" onerror="window.__gpt='blocked'"></script>
<script>var i = new Image(); i.onload = () => window.__px = 'loaded'; i.onerror = () => window.__px = 'blocked';
i.src = 'https://www.google-analytics.com/collect?v=1&t=pageview';</script>
"""


class Pages(sv.H):
    def do_GET(self):
        if self.path.startswith("/ad-page"):
            body, kind = AD_PAGE, "text/html"
        else:
            return super().do_GET()
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


sv.srv.RequestHandlerClass = Pages

MV2 = {
    "manifest.json": json.dumps({
        "manifest_version": 2, "name": "HarkMV2Probe", "version": "1.0",
        "permissions": ["storage", "tabs", "<all_urls>"],
        "background": {"scripts": ["bg.js"], "persistent": True},
        "browser_action": {"default_title": "MV2 probe", "default_popup": "popup.html"},
        "content_scripts": [{"matches": ["<all_urls>"], "js": ["cs.js"], "run_at": "document_end"}],
    }),
    "bg.js": """
window.bgAlive = Date.now();
chrome.storage.local.set({ bg: 'ran', mv: chrome.runtime.getManifest().manifest_version });
chrome.runtime.onMessage.addListener((msg, sender, reply) => { reply({ pong: msg.ping, tab: !!sender.tab }); });
""",
    "cs.js": """
document.documentElement.setAttribute('data-mv2', 'yes');
chrome.runtime.sendMessage({ ping: 'hi' }, (r) => document.documentElement.setAttribute('data-mv2-reply', JSON.stringify(r)));
""",
    "popup.html": "<!doctype html><title>popup</title><p>popup",
}


def wait_for(pred, within=60):
    end = time.time() + within
    while time.time() < end:
        ext = next((x for x in sv.cmd({"do": "extensions"})["extensions"] if pred(x)), None)
        if ext and ext.get("loaded"):
            return ext
        time.sleep(0.5)
    return next((x for x in sv.cmd({"do": "extensions"})["extensions"] if pred(x)), None)


def open_tab(url, settle=6):
    before = {t["id"] for t in sv.cmd({"do": "tabs"})["tabs"]}
    sv.cmd({"do": "open", "url": url})
    end = time.time() + 20
    tab = None
    while time.time() < end:
        tabs = [t for t in sv.cmd({"do": "tabs"})["tabs"] if t["id"] not in before]
        tab = tabs[-1] if tabs else None
        if tab and not tab["loading"]:
            break
        time.sleep(0.25)
    time.sleep(settle)
    return tab


def ad_report(label):
    tab = open_tab(f"{BASE}/ad-page")
    if not tab:
        RESULTS[label] = "no tab"
        return
    js = ("JSON.stringify({gpt: window.__gpt, pixel: window.__px || 'pending', "
          "hidden: ['ins.adsbygoogle', '.ad-banner', '#ad_300x250'].map(s => { const e = document.querySelector(s); "
          "return s + ':' + (!e ? 'removed' : (getComputedStyle(e).display === 'none' ? 'hidden' : 'shown')); })})")
    got = sv.ev(tab["id"], js)
    RESULTS[label] = got
    print(f"       {label}: {got}")
    sv.cmd({"do": "close", "id": tab["id"]})
    if WEB:
        tab = open_tab("https://d3ward.github.io/toolz/adblock", settle=25)
        score = sv.ev(tab["id"], "(document.querySelector('#ptotal, .score, #score') || {}).textContent || document.body.innerText.match(/(\\d+)%/)?.[0] || ''") if tab else None
        RESULTS[label + " d3ward"] = score
        print(f"       {label} d3ward: {score}")
        if tab:
            sv.cmd({"do": "close", "id": tab["id"]})


def main():
    t = sv.T()
    # Search's own ad blocker off, so each result is the extension's alone.
    sv.setup(shield=os.environ.get("SEARCH_MV2_SHIELD") == "1")
    sv.launch()
    sv.cmd({"do": "ext-answer", "answer": "yes"})

    ad_report("no extension")

    # 1. hand-written MV2
    folder = work / "mv2probe"
    folder.mkdir()
    for name, body in MV2.items():
        (folder / name).write_text(body)
    sv.cmd({"do": "ext-folder", "path": str(folder), "yes": True})
    ext = wait_for(lambda x: x["name"] == "HarkMV2Probe", 30)
    t.ok("an MV2 extension (persistent background, browser_action) loads unpacked", bool(ext and ext.get("loaded")), ext)
    if ext and ext.get("loaded"):
        tab = open_tab(f"{BASE}/mv2-page", settle=3)
        attr = sv.ev(tab["id"], "document.documentElement.getAttribute('data-mv2')")
        reply = sv.ev(tab["id"], "document.documentElement.getAttribute('data-mv2-reply')")
        t.ok("its content script runs", attr == "yes", attr)
        t.ok("its persistent background page answers runtime.sendMessage", bool(reply) and '"pong":"hi"' in reply, reply)
        sv.cmd({"do": "close", "id": tab["id"]})
        page = sv.cmd({"do": "ext-page", "id": ext["id"], "path": "popup.html"})["id"]
        time.sleep(1)
        sv.ev(page, "chrome.storage.local.get(null).then(r => window.__s = JSON.stringify(r)); 1")
        time.sleep(1)
        stored = sv.ev(page, "window.__s")
        bg = sv.ev(page, "(() => { try { const b = chrome.extension.getBackgroundPage(); return b ? String(!!b.bgAlive) : 'null'; } catch (e) { return 'err ' + e.message; } })()")
        t.ok("its background script ran (storage written, manifest_version 2)", bool(stored) and '"mv":2' in stored, stored)
        print(f"       chrome.extension.getBackgroundPage() from its page: {bg}")
        sv.cmd({"do": "close", "id": page})
        sv.cmd({"do": "ext-remove", "id": ext["id"]})
        time.sleep(1)

    # 2. Edge link with the setting off
    sv.cmd({"do": "ext-add", "id": EDGE_UBO, "yes": True})
    time.sleep(4)
    none = [x for x in sv.cmd({"do": "extensions"})["extensions"] if x["name"].startswith("uBlock Origin")]
    t.ok("with Manifest V2 extensions off, an Edge Add-ons link installs nothing", not none, none)

    # 3. setting on, uBO MV2 from Edge Add-ons
    subprocess.run(["defaults", "write", sv.SUITE, "extensions.mv2Sources", "-bool", "true"])
    time.sleep(1)
    sv.cmd({"do": "ext-add", "id": EDGE_UBO, "yes": True})
    ext = wait_for(lambda x: x["name"].startswith("uBlock Origin") and "Lite" not in x["name"], 120)
    t.ok("uBlock Origin (MV2) installs from Microsoft Edge Add-ons and starts", bool(ext and ext.get("loaded")), ext)
    if ext:
        print(f"       {ext.get('version')} {ext['id']}")
        time.sleep(20)  # first filter list compile
        ad_report("uBO MV2 (Edge)")
        sv.cmd({"do": "ext-remove", "id": ext["id"]})
        time.sleep(2)

    # 4. signed .crx file
    sv.cmd({"do": "ext-crxfile", "path": str(CRX), "yes": True})
    ext = wait_for(lambda x: x["name"].startswith("uBlock Origin") and "Lite" not in x["name"], 90)
    t.ok("uBlock Origin 1.77.2 installs from gorhill's signed .crx file and starts", bool(ext and ext.get("loaded")), ext)
    if ext:
        print(f"       {ext.get('version')} {ext['id']}")
        time.sleep(20)
        ad_report("uBO MV2 (.crx)")
        sv.cmd({"do": "ext-remove", "id": ext["id"]})
        time.sleep(2)

    # 4b. a tampered .crx is refused
    bad = work / "bad.crx"
    data = bytearray(CRX.read_bytes())
    data[-100] ^= 0xFF
    bad.write_bytes(bytes(data))
    sv.cmd({"do": "ext-crxfile", "path": str(bad), "yes": True})
    time.sleep(5)
    none = [x for x in sv.cmd({"do": "extensions"})["extensions"] if x["name"].startswith("uBlock Origin")]
    t.ok("a .crx altered after signing is refused", not none, none)

    # 5. uBlock Origin Lite (MV3) from GitHub
    sv.cmd({"do": "ext-folder", "path": str(UBOL), "yes": True})
    ext = wait_for(lambda x: "Lite" in x["name"] or x["name"].startswith("uBO"), 60)
    t.ok("uBlock Origin Lite (MV3, GitHub release) loads unpacked", bool(ext and ext.get("loaded")), ext)
    if ext:
        print(f"       {ext.get('name')} {ext.get('version')}")
        time.sleep(15)
        ad_report("uBOL (MV3)")

    t.done()
    json.dump(RESULTS, open(work / "results.json", "w"), indent=1)
    print("results:", work / "results.json")
    sv.finish()
    return t.failed


if __name__ == "__main__":
    sys.exit(1 if main() else 0)
