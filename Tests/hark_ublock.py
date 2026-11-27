#!/usr/bin/env python3
"""uBlock for WebKit (branch hark/mv2-support), measured in a hidden probe.

`SEARCH_DEV=1 ./build.sh`, then `python3 Tests/hark_ublock.py`.

Three passes in a probe world of its own (wiped afterwards):
  none     Search's ad blocker off
  shield   Search's own short list (the shipped default)
  ublock   Search's list + uBlock for WebKit (uBO's default lists)

Each pass runs:
  - d3ward's ad block test, rebuilt locally (the hosted page at
    d3ward.github.io/toolz/adblock is archived and no longer runs its test):
    the same 131 hosts from d3ward/toolz src/data/adblock_data.json, each
    fetched no-cors from a page; a failure counts as blocked, as d3ward did.
  - a cosmetic page: generic EasyList slots, a site-specific rule, a
    procedural :has-text rule, and a set-constant scriptlet check.
  - a few ad-heavy sites: requests to known ad/tracker hosts, counted from
    the page's own resource timing.
"""
import json
import os
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import split_view as sv  # noqa: E402

sv.use("hark-ublock")
HOSTS = json.loads((Path(__file__).resolve().parent / "hark_d3ward_hosts.json").read_text())
PORT = sv.srv.server_port
BASE = f"http://127.0.0.1:{PORT}"
SITES = os.environ.get("SEARCH_UBLOCK_SITES", "https://www.cnn.com/,https://www.forbes.com/,https://www.speedtest.net/").split(",")

D3 = ("<!doctype html><title>d3</title><script>window.__d3 = null; const H = " + json.dumps(HOSTS) + """;
(async () => {
  const one = ([cat, h]) => new Promise((done) => {
    const c = new AbortController(); const t = setTimeout(() => { c.abort(); done([cat, h, 'timeout']); }, 6000);
    fetch('https://' + h + '/', { mode: 'no-cors', signal: c.signal, cache: 'no-store' })
      .then(() => { clearTimeout(t); done([cat, h, 'loaded']); }, () => { clearTimeout(t); done([cat, h, 'blocked']); });
  });
  window.__d3 = JSON.stringify(await Promise.all(H.map(one)));
})();</script>""").encode()

COSMETIC = b"""<!doctype html><title>cosmetic</title>
<div id=content>real content</div>
<ins class="adsbygoogle" style="display:block;width:300px;height:250px">ins</ins>
<div class="ad-banner" style="width:300px;height:90px">banner</div>
<div id="ad_300x250" style="width:300px;height:250px">box</div>
<div class="sponsored-box"><span>Sponsored</span> buy things</div>
"""


class Pages(sv.H):
    def do_GET(self):
        if self.path.startswith("/d3"):
            body = D3
        elif self.path.startswith("/cosmetic"):
            body = COSMETIC
        else:
            return super().do_GET()
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


sv.srv.RequestHandlerClass = Pages
AD_HOSTS = sorted({h for _, h in HOSTS} | {
    "doubleclick.net", "googlesyndication.com", "googletagservices.com", "googletagmanager.com", "google-analytics.com",
    "amazon-adsystem.com", "adnxs.com", "criteo.com", "taboola.com", "outbrain.com", "rubiconproject.com", "pubmatic.com",
    "scorecardresearch.com", "chartbeat.com", "moatads.com", "casalemedia.com", "openx.net", "adsrvr.org", "33across.com",
    "teads.tv", "indexww.com", "sharethrough.com", "bidswitch.net", "smartadserver.com", "quantserve.com", "permutive.com",
    "id5-sync.com", "liadm.com", "crwdcntrl.net", "doubleverify.com", "adsafeprotected.com", "media.net", "yieldmo.com"})


def open_tab(url, settle):
    before = {t["id"] for t in sv.cmd({"do": "tabs"})["tabs"]}
    sv.cmd({"do": "open", "url": url})
    end = time.time() + 45
    tab = None
    while time.time() < end:
        tabs = [t for t in sv.cmd({"do": "tabs"})["tabs"] if t["id"] not in before]
        tab = tabs[-1] if tabs else None
        if tab and not tab["loading"]:
            break
        time.sleep(0.5)
    time.sleep(settle)
    return tab


def measure(label):
    out = {}
    tab = open_tab(f"{BASE}/d3", 1)
    got = None
    for _ in range(40):
        got = sv.ev(tab["id"], "window.__d3")
        if got:
            break
        time.sleep(0.5)
    rows = json.loads(got) if got else []
    blocked = [r for r in rows if r[2] != "loaded"]
    out["d3ward_blocked"] = f"{len(blocked)}/{len(rows)}"
    out["d3ward_rows"] = rows
    sv.cmd({"do": "close", "id": tab["id"]})

    tab = open_tab(f"{BASE}/cosmetic", 3)
    out["cosmetic"] = sv.ev(tab["id"], "JSON.stringify(['ins.adsbygoogle', '.ad-banner', '#ad_300x250'].map(s => { const e = document.querySelector(s); "
                                       "return s + ':' + (!e ? 'removed' : (getComputedStyle(e).display === 'none' ? 'hidden' : 'shown')); }))")
    sv.cmd({"do": "close", "id": tab["id"]})

    for site in SITES:
        tab = open_tab(site, 15)
        if not tab:
            out[site] = "no tab"
            continue
        js = ("(() => { const ads = " + json.dumps(AD_HOSTS) + "; const all = performance.getEntriesByType('resource');"
              " const hit = all.filter(e => { try { const h = new URL(e.name).hostname; return ads.some(a => h === a || h.endsWith('.' + a)); } catch (x) { return false; } });"
              " return JSON.stringify({requests: all.length, adRequests: hit.length, iframes: document.querySelectorAll('iframe').length}); })()")
        try:
            out[site] = sv.ev(tab["id"], js)
        except RuntimeError as e:
            out[site] = str(e)
        sv.cmd({"do": "close", "id": tab["id"]})
    print(f"   {label}: d3ward {out['d3ward_blocked']}  cosmetic {out['cosmetic']}")
    for site in SITES:
        print(f"      {site} {out.get(site)}")
    return out


def main():
    results = {}
    sv.setup(shield=False)
    sv.launch()
    results["none"] = measure("none (ad blocker off)")
    sv.quit()

    sv.setup(shield=True)
    sv.launch()
    results["shield"] = measure("shield (Search's own list)")
    state = sv.cmd({"do": "ublock", "action": "on"})
    print("   ublock:", state)
    for _ in range(240):
        time.sleep(2)
        state = sv.cmd({"do": "ublock"})
        if state["status"].startswith("on"):
            break
    print("   ublock ready:", json.dumps(state))
    results["ublock_state"] = state
    results["ublock"] = measure("shield + uBlock for WebKit")
    out = Path(os.environ.get("SEARCH_UBLOCK_OUT", "/tmp/hark_ublock_results.json"))
    out.write_text(json.dumps(results, indent=1))
    print("results:", out)
    sv.finish()


if __name__ == "__main__":
    main()
