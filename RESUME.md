# RESUME: hark/mv2-support (local branch, never pushed)

Work done for Josh by Hark, 2026-11-26/27. Repo: `~/Developer/Search` (clone of
github.com/driceroland/Search at c92ea7c). Nothing pushed, no PRs, no spending.

## Mac reboot schedule (updated 2026-11-27 18:41 ET)

The Mac now restarts automatically at 23:00 ET every other night (launchd
`com.hark.reboot48h`; next Sat 2026-11-28 23:00, then 11-30, 12-02, ...), not
at 01:00 nightly. On those nights commit/checkpoint before 22:45 and start no
builds or test runs 22:50 to 23:15. Mentions of "the 1 AM reboot" below are
history from the old schedule.

## Build

    cd ~/Developer/Search && SEARCH_DEV=1 ./build.sh

Makes `build/Search.app` (named "Search-mv2-support", yellow dev icon, ad-hoc
signed). Release build takes about 2.5 to 3 minutes. Xcode 27.2 / Swift 6.4.2 on
macOS 26.6.2. The dev build shares the installed app's bundle id and settings.

## Phase 1: Manifest V2 (commit d4dd106) DONE, tests 9/9

Finding: WebKit's WKWebExtension already runs Manifest V2 extensions on macOS,
persistent background pages included, and Search's code already handles MV2
manifests. Nothing in Search rejects MV2. The block is distribution: the Chrome
Web Store answers HTTP 204 (nothing) for MV2 listings such as uBlock Origin
(cjpalhdlnbpafiamejdnhcphjbkeiagm) at any prodversion (tested 130, 138, 139, 156).

Change, behind Settings > Extensions > "Manifest V2 extensions" (off by default,
key `extensions.mv2Sources`):
- Microsoft Edge Add-ons as a second store: paste an Edge link, or press Add on
  an Edge Add-ons page. Same CRX3 developer-signature check. Updates are asked of
  Edge's update endpoint (`Installed.store = "edge"`).
- Install a signed .crx file (id read from the CRX header, then verified exactly
  like a store download; tampered files refused). No auto-update for these.
- Clearer error when the Chrome store has dropped an MV2 extension.
- Settings rows say "Edge Add-ons" / "From a .crx file" and "Manifest V2".
- Bench verb `ext-crxfile` for tests. Test: `python3 Tests/hark_mv2.py`.

Files: Sources/Search/Crx.swift, Extensions.swift, ExtensionsUI.swift, Bench.swift,
Tests/hark_mv2.py.

Result of real uBO MV2 (Edge 2026.1126.77.2 and gorhill's 1.77.2 .crx): installs
and starts, but blocks nothing and hid nothing on the probe page within 20 s.
Expected for network (no blocking webRequest in WebKit); cosmetic not working was
not diagnosed yet (next step 1 below).

## Phase 2: uBlock for WebKit (in progress)

Goal (Josh 00:05): full uBlock Origin parity natively. uBOL is reference only.

Done in code (uncommitted until the commit right before the 1 AM reboot):
- `Sources/Search/UBlock.swift`: downloads uBO's default lists (uBO filters,
  badware, privacy, unbreak, quick-fixes, EasyList, EasyPrivacy, Peter Lowe,
  URLhaus) into `<support>/uBlock/`, refreshes when older than 4 days (checked
  every 6 h), and compiles them natively:
  - network filters -> WKContentRuleList JSON (`||`, `|`, `^`, `*`, regex
    subset, $3p/1p, types, ~types, domain=, match-case, popup, document,
    all, important, badfilter, @@ exceptions with ignore-previous-rules, copied
    into every shard), sharded at 60k rules per list;
  - hosts-format lines (Peter Lowe);
  - cosmetic `##` generic (batched 250 selectors/rule) and site-specific,
    `#@#` exceptions, `~site##`, `$generichide/$elemhide` exceptions;
  - procedural and `+js()` filters collected per host for the page engine.
  Unsupported options are skipped and counted (stats), never loosened.
- `Sources/Search/UBlockPage.swift`: a document-start user script (page world,
  all frames): procedural cosmetic engine (:has-text, :upward, :remove, :style,
  :min-text-length, :matches-css*, :xpath, :matches-attr, :matches-path,
  :if/:if-not/:has, :remove-attr, :remove-class) with a MutationObserver, and a
  first set of scriptlets written to uBO's documented behavior (set-constant,
  aopr, aopw, acs, nostif, nosiif, prevent-fetch, prevent-xhr, json-prune, ra,
  rc, aeld, nowebrtc, nowoif, noeval-if, set-local-storage-item, set-cookie,
  rmnt) with uBO's aliases.
- Shield.swift: uBlock's lists ride on Search's ad blocker switch and its
  per-site "off" (that is the per-site disable toggle). `Shield.reapply()`.
- Settings > Extensions > "uBlock for WebKit" switch (key `ublock.on`, off by
  default) with status, rule counts, and Update now. Bench verb `ublock`.
- Test: `python3 Tests/hark_ublock.py` (none vs Search's list vs + uBlock):
  d3ward's 131-host test rebuilt locally (the hosted d3ward page is archived and
  no longer runs), a cosmetic page, and ad-request counts on cnn/forbes/speedtest.

## First test run (00:33 to 00:44 ET, 2026-11-27, interrupted by the reboot window)

Build with uBlock compiles clean (no new warnings in the new files).
`Tests/hark_ublock.py`, d3ward's 131 hosts rebuilt locally (blocked/total; the
9 at baseline are hosts that no longer resolve, so they count as "blocked"
the same way they did on d3ward's page):
- none (ad blocker off): 9/131; cosmetic page: nothing hidden; ad requests
  cnn 8, forbes 0, speedtest 13.
- shield (Search's own list): 32/131; cosmetic: adsbygoogle hidden only; ad
  requests cnn 0, forbes 0, speedtest 0.
- shield + uBlock: lists compiled 5 of 6. Stats: 235,187 network rules,
  3,549 network exceptions, 3,675 network filters skipped (unsupported options),
  13,963 generic + 16,385 site-specific hiding rules, 1,674 procedural, 10,436
  scriptlet filters, 411 HTML filters skipped, 77 selectors skipped.
  **Shard 0 failed to compile: WKErrorDomain error 6** (one rule WebKit rejects
  fails the whole list). Even with that shard missing: d3ward 91/131;
  cosmetic: adsbygoogle and #ad_300x250 hidden, .ad-banner shown; cnn 250 -> 94
  requests, forbes 111 -> 96, speedtest 34 -> 24, 0 ad requests on all three.

## Update 2026-11-27 11:50 ET

Step 1 DONE: install() now bisects a rejected shard and drops only the bad rule. Only 1 rule was bad (a $header=server:/regex/ filter whose option leaked into the url-filter; parser should skip $header). All 21 lists compile. d3ward 95/131 (was 91), shield alone 32, none 10. Cosmetic: #ad_300x250 hidden, .ad-banner still shown.

## Next steps (in order; step 1 done)

1. (done) Fix shard 0: find the rule(s) WebKit rejects. Fastest: write each shard's JSON
   to `<support>/uBlock/shard-N.json` (debug), then bisect-compile with a tiny
   Swift/JS harness, or compile per rule in batches of 1000. Likely suspects:
   regex filters with characters WebKit's subset rejects (e.g. `\/`, `^` inside,
   non-greedy `*?`, `\.` in classes), or empty `if-domain`. Make `urlFilter`
   reject those, and make `install` retry a failed shard split in halves so one
   bad rule can never drop a whole shard. Then rerun `python3 Tests/hark_ublock.py`
   and record before/after.
2. Diagnose why real uBO MV2 does no cosmetic filtering in Search (open its
   logger/dashboard via `ext-page`, check content script messaging).
3. Replace the hand-written scriptlets with uBO's own `src/js/resources/*.js`
   (GPLv3; fine for this local build, keep notices): load the files in
   JavaScriptCore, collect `registerScriptlet(fn, {name, aliases,
   dependencies})`, and build injection code the way uBO does.
4. Redirect resources: `$redirect=` currently blocks; serve uBO's
   web_accessible_resources (noop.js, googletagservices_gpt.js, 1x1.gif...)
   through a WKURLSchemeHandler and rewrite with content blocker redirects.
5. Dynamic filtering basics: per-site "block 3p scripts / 3p frames" rules as a
   small extra rule list per site, plus a popover in the site card.
6. Logger/counter: WebKit gives no per-request callback for content blockers;
   count via a `WKContentRuleListAction` observer (navigationDelegate
   `contentRuleListPerformedAction`, macOS 11+) per tab, show in site card.
7. Page engine per host instead of one big script (inject only the host's
   filters, via a navigation-time user script or a message from native).
8. Remaining uBO syntax: $removeparam (WebKit can't strip params), $csp,
   $header, $permissions, $replace, $urlskip, $denyallow, $to, $method,
   entity domains (`example.*`), `##^` HTML filtering.

## Known gaps vs real uBlock Origin

- No blocking webRequest in WebKit: no CNAME uncloaking, no $removeparam,
  $csp, $header, $replace, $urlskip, no per-request logger with full detail.
- Content blocker regex subset: no alternation, no counted repeats, so some
  regex filters are skipped; trailing `^` is approximated.
- HTML filtering (`##^`) not possible before parse in WebKit.
- Open tabs keep the page-engine script they were made with until reopened.
