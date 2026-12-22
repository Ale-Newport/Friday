# Obscura compatibility

What Obscura 0.2.9 (Apache-2.0, `obscura-aarch64-macos`, released 10 December 2026) can and cannot do as Friday's
browser, measured on an M2 Max (64 GB), macOS 27.2.1, on 22 December 2026. The earlier assessment (`docs/PERFORMANCE.md`,
November 2026) rejected Obscura; this file repeats that evaluation with the current release and records what changed.

All numbers come from `Sidecar/scripts/browser_compat.py` (public pages, one load per engine per run, read-only) and
the sidecar's integration suite (`Sidecar/tests/integration`, a local fixture site). Chrome is Google Chrome 159.0.8154.113,
headless (`--headless=new --mute-audio`), with a throwaway profile, driven by the same agent code.

## 1. CDP surface the agent uses

Every method the browser agent sends was exercised against Obscura (`obs-exp/smoke.py`, then the integration suite):

| CDP method / event | Obscura 0.2.9 | Notes |
|---|---|---|
| `Target.createTarget`, `attachToTarget` (flat sessions), `closeTarget`, `getTargets`, `setDiscoverTargets` | ✓ | |
| `Page.enable`, `setLifecycleEventsEnabled`, `lifecycleEvent`, `frameNavigated`, `frameStarted/StoppedLoading` | ✓ | `load`, `DOMContentLoaded` arrive |
| `Page.addScriptToEvaluateOnNewDocument` (`runImmediately`) | ✓ | the agent's `page.js` runtime installs on every document |
| `Page.navigate`, `getNavigationHistory`, `navigateToHistoryEntry`, `getFrameTree` | ✓ | |
| `Page.captureScreenshot` | ✓ | real rendering (PNG/JPEG); 9 ms – 6 s depending on the page |
| `Runtime.evaluate` (`returnByValue`, `awaitPromise`) | ✓ | |
| `Input.dispatchMouseEvent`, `dispatchKeyEvent`, `insertText` | ✓ | see the label and iframe notes below |
| `Emulation.setFocusEmulationEnabled` | ✓ | |
| `Network.setBlockedURLs` | ✓ | used for tracker blocking |
| `LP.getMarkdown` (Obscura's own domain) | ✓ | page → Markdown, 1 ms – 3.3 s |
| `Browser.setDownloadBehavior` | answers ✓ | the agent's downloads go through the sidecar's own HTTP fetch, so this is not on the path |
| `Page.javascriptDialogOpening` / `handleJavaScriptDialog` | ✗ never sent | Obscura answers `alert/confirm/prompt` itself; Friday installs a shim (below) |
| `Page.setWebLifecycleState`, `Emulation.setScriptExecutionDisabled` | ✗ time out | no way to freeze a page; Friday parks it instead (below) |
| `Debugger.pause`, `Emulation.setCPUThrottlingRate` | answer ✓, no effect | |

## 2. Incompatibilities found, and what Friday does about each

| Problem (Obscura 0.2.9) | Effect on the agent | Resolution in Friday |
|---|---|---|
| An inline element that wraps blocks (`<a><h3>title</h3></a>`, the markup of most search results) reports an empty `getBoundingClientRect`; Chrome reports the union of its children | search-result links were invisible to the agent | `page.js` `rectOf()` uses the union of the children's boxes when the element's own box is empty (a no-op in Chrome) |
| A transparent `<input>` laid over its `<label>` is what `elementFromPoint` returns at the label's centre | the label looked "covered" and the click was refused | `locate()` accepts the label's own control as the hit |
| A mouse click on a `<label>` does not activate its checkbox/radio | filter radios ("Nonstop only") did nothing | after the click, if the control did not change, Friday clicks the control itself, once (`completeLabelClick`) |
| `alert/confirm/prompt` never reach CDP | the agent could not report what a page said | `DIALOG_SHIM` records them in the page (alert acknowledged; confirm and prompt declined, as on Chrome) |
| A same-origin child frame gets `SecurityError` on `parent.document` | a button in an iframe that updates its parent does nothing | not fixable from the client; the click itself reaches the frame. `test_same_origin_iframe…` is marked as an expected failure until upstream fixes it |
| `target=_blank` opens in the same tab | no popup tab to adopt | the agent is on the target page either way; the test checks that instead |
| An open page keeps its scripts running (a shop search page: 86–127 % of a core) | CPU in the background between tasks | idle tabs are **parked** on `about:blank` after 30 s (the page is remembered and reopened by the next task); the engine **stops** after 5 idle minutes |
| Memory is not returned after a heavy page closes (917 MB after Amazon, upstream #783) | grows over a long session | the engine is restarted between tasks above 1.5 GB, and stops when idle anyway |
| One hung page can leave the process rendering later pages blank (seen once in run 2: blank title/text, 14 KB empty screenshots) | a task would read nothing | a navigation that renders nothing gets one retry on a fresh engine (≈0.1 s), once per task; a second empty page is reported as it is |
| Heavy JavaScript is slow (Iberia home: 14–16 s and 14 s of CPU; Amazon search: 24 s in run 1) | slower tasks on heavy sites | tracker blocking (−20 % on Iberia); otherwise a documented limitation |

## 3. Public pages (two runs, 22 December 2026)

"Usable" means the page showed its content (more than 1,000 characters of rendered text) and no bot check. Load is
time to the `load` event. Sites change between runs, and several adapt to automated visits, so the same page can differ
between runs and engines; both runs are listed.

| Category | Page | Obscura run 1 | Obscura run 2 | Chrome run 1 | Chrome run 2 |
|---|---|---|---|---|---|
| search | DuckDuckGo (HTML endpoint) | anomaly page (short), 1.8 s | same, 1.5 s | same, 0.8 s | same, 1.0 s |
| search | Bing | consent / short page, 1.1 s | short, 1.0 s | short, 0.6 s | ✓ 0.8 s |
| search | Google | bot check | bot check | bot check | bot check |
| informative | Wikipedia (es) | ✓ 3.2 s | ✓ 4.7 s | ✓ 0.7 s | ✓ 0.8 s |
| informative | MDN | ✓ 1.1 s | ✓ 1.3 s | ✓ 0.4 s | ✓ 0.4 s |
| informative | Apple (es) | ✓ 3.0 s | ✓ 3.2 s | ✓ 0.9 s | ✓ 1.1 s |
| news | BBC News | ✓ 2.8 s | ✓ 1.9 s | ✓ 1.4 s | ✓ 5.4 s |
| news | El País | empty (both engines) | empty | empty | empty |
| news | The Guardian | ✓ 4.2 s | ✗ hung (26 s) | ✓ 0.7 s | ✓ 4.2 s |
| shop | Amazon.es search | ✓ 24.0 s | ✗ hung (28 s) | ✓ 1.7 s | ✓ 2.1 s |
| shop | IKEA (es) | ✓ 6.6 s | ✓ 6.0 s | ✓ 1.4 s | ✓ 4.5 s |
| shop | PcComponentes | bot check (Cloudflare) | blank after the hang | content, 0.7 s | bot check |
| airline | Iberia | ✓ 16.0 s | ✗ hung (26 s) | block page (Akamai) | block page |
| airline | Ryanair | ✓ 1.5 s | ✗ hung (26 s) | ✓ 0.9 s | ✓ 3.6 s |
| airline | Vueling | ✓ 2.5 s | blank after the hang | Access Denied | Access Denied |
| hotel | Booking.com search | ✓ 0.5 s | blank after the hang | ✓ 0.8 s | ✓ 0.9 s |
| hotel | Hotels.com | "Bot or Not?" | "Bot or Not?" | HTTP/2 error | HTTP/2 error |
| react | react.dev | ✓ 2.0 s | ✓ 1.8 s | ✓ 1.2 s | ✓ 6.7 s |
| spa | GitHub repository | ✓ 3.3 s | ✓ 3.2 s | ✓ 1.6 s | ✓ 14.0 s |
| spa | TodoMVC React (type + Enter) | renders (harness bug) | ✓ to-do added | renders (harness bug) | ✓ to-do added |
| dynamic | XE converter (850 CHF → EUR) | ✓ 1.8 s | ✓ 1.0 s | ✓ 2.7 s | ✓ 1.7 s |
| dynamic | timeanddate world clock | ✓ 1.6 s | blank after the hang | ✓ 0.5 s | ✓ 0.5 s |
| dynamic | AEMET Madrid | ✓ 1.6 s | blank after the hang | ✓ 0.9 s | ✓ 1.0 s |

Run 1, Obscura: 16 of 23 usable; Chrome: 16 of 23. Run 2 (after the agent's changes, before the fresh-engine retry
existed): Obscura 8 of 23 — one hang followed by blank pages, the failure mode the retry now handles; Chrome 15 of 23.

Bot checks hit both engines; which sites block which engine differs (Obscura passed Iberia and Vueling, headless Chrome
did not; Chrome passed PcComponentes in run 1, Obscura did not). Friday never tries to get past a check: the task
stops there and offers to open the page in the user's browser. Obscura's stealth mode (`--stealth`, `--identity`,
`--platform`), which forges a browser fingerprint, is never enabled; Friday's user agent ends in `Friday/1.0`.

## 4. Cost

| | Obscura | headless Chrome |
|---|---|---|
| Start-up, process to first CDP answer | **0.10 s** | 0.5 s warm / 6.0 s cold |
| Memory, idle with no page | **23–25 MB** | 581–584 MB (whole process tree) |
| Memory, peak in the run | 516–1,435 MB | 1,775–1,800 MB |
| CPU, idle with no page | **0.0 %** | not measured (Chrome is not kept running by Friday's default) |
| CPU, whole 23-page run | 37–91 s | 16–30 s |
| Median load, usable pages | 2.5–2.6 s | 0.9–1.7 s |
| Page → Markdown | built in (`LP.getMarkdown`) | not available (the agent's own text extraction) |

Obscura is far cheaper to keep around and to start; Chrome is faster on heavy JavaScript. With parking and the idle stop,
a quiet Friday costs nothing for the browser.

## 5. Local fixture suite (both engines)

`Sidecar/tests/integration` on Obscura: **30 pass, 1 expected failure** (the parent-frame access above): observation and
typed actions, fill and click with awaited navigation, open shadow DOM, covered targets refused, stale decisions refused,
navigation history, dialogs, CAPTCHA hand-off, flights search with filters and sort, follow-up on the open results page,
transient error retry, downloads with approval, uploads, drag in sortable lists, tracker blocking, parking and reopening,
idle stop, a hung page retried on a fresh engine, and the engine dying with a killed parent. `FRIDAY_TEST_BROWSER=managed`
runs the same suite on Chrome.

## 6. Still open

- Same-origin parent-frame access (upstream). Sites that need it: use Chrome from Settings ▸ Browser.
- Slow heavy JavaScript (airline and shop home pages). No client-side fix beyond tracker blocking.
- Real file downloads through `Browser.setDownloadBehavior` are untested; Friday downloads through its own HTTP client.
- Pages behind the user's own sign-in were not benchmarked: Friday must not type the user's passwords, and Obscura has
  no window to sign in through. Obscura keeps the cookies a site sets (`obscura.persistent_storage`, on by default), but
  it does not share them with Chrome or Safari; for an account-only page the agent stops at the sign-in wall and offers
  the page in the user's browser, or the user switches the agent to Chrome (Settings ▸ Browser).
