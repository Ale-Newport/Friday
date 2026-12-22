# Browser agent: from Chrome to Obscura

Since December 2026 Friday's browser agent runs on **Obscura** (github.com/h4ckf0r0day/obscura, Apache-2.0), a headless
browser engine in Rust with V8 that speaks the Chrome DevTools Protocol. A normal installation of Friday needs no Google
Chrome, Chromium, ChromeDriver, Chrome window or Chrome profile. Chrome remains available, only by the user's explicit
choice in Settings ▸ Browser; Friday never falls back to it on its own.

```text
FridayPlanner ──► web.task (FridayBrowser, Swift) ──► Python sidecar (jarvis) ──► CDP over loopback ──► obscura serve ──► web
                                                          │
                                                          └── ManagedObscura: install, verify, start, watch, park, stop
```

## What stayed and what changed

The planning and execution layers did not change: the text-model planner, Laya's element choices, `page.js`
(observation, identity, freshness, settling), typed tools, approvals for consequential clicks, CAPTCHA and sign-in
detection, follow-ups on the open page. Only the engine underneath changed, plus small adapters for what Obscura does
differently (`OBSCURA_COMPATIBILITY.md` §2).

Interfaces considered: **CDP** (chosen, the agent already speaks it; one connection, flat sessions), Playwright's
`connectOverCDP` and Puppeteer (same protocol with another dependency and their own known hangs against Obscura,
upstream #807), Obscura's MCP server (built for a model calling tools directly; Friday's planner already has typed
tools), and the CLI (`obscura fetch/scrape`, one-shot, needs the separate `obscura-worker`). Obscura's own
`LP.getMarkdown` CDP domain is used where Markdown is cheaper than the agent's own extraction.

## Process management (`Sidecar/jarvis/obscura.py`)

| Concern | How |
|---|---|
| Pinned version | `0.2.9`; `Vendor/Obscura/obscura.lock` and `obscura.py` hold the archive and binary SHA-256 |
| Installation | Release builds embed it (`Contents/Helpers/obscura`, `Scripts/embed-engine-files.sh`); otherwise the sidecar downloads the pinned archive over HTTPS on first use, checks the archive's SHA-256 (the one in the release's `SHA256SUMS`), extracts only `obscura` (tar `filter="data"`) and checks the binary's SHA-256 |
| Integrity at every start | the binary must match its pinned SHA-256, or be the copy sealed into Friday.app (the build checks the pin before signing; at run time the app's `CodeResources` must name the binary's exact cdhash and `codesign --verify --strict` must pass). Anything else is never run. Never taken from `PATH` |
| ARM64 | the `aarch64-macos` build; other architectures get `obscura_unsupported` |
| Start | on demand, at the first web task: `serve --host 127.0.0.1 --port 0 --ready-file …`, ready in ≈0.1 s |
| Loopback and authentication | binds 127.0.0.1 only (refused otherwise); a fresh 48-byte token per start (`OBSCURA_CDP_TOKEN`), sent as a Bearer header; Obscura checks it in constant time and checks Host/Origin |
| Isolation | a scrubbed environment (no user tokens or proxies), its own `HOME`/`TMPDIR` under the sidecar's data directory (mode 0700), storage in `obscura-storage` (0700) or a throwaway directory |
| SSRF | Obscura's private-network guard stays on; it is lifted only when the user enables local URLs for the agent (`agent.allow_local_urls`, off by default), the same switch the sidecar's own URL check uses |
| File access | `--allow-file-access` is never passed: pages cannot read local files |
| Limits | `--max-connections 8`; recycled between tasks above 1.5 GB; per-navigation timeouts (25 s) |
| Health and recovery | the connection is watched; an exit is reported (`obscura_exited`) and the next task starts a new process; an empty page gets one retry on a fresh engine per task |
| Idle | pages parked after 30 s without a task (their scripts stop; the page is reopened by the next task); the engine stops after 5 idle minutes (0 MB, 0 % CPU) |
| Shutdown and orphans | stopped with the sidecar; a `/bin/sh` watchdog holds the sidecar's pipe and stops Obscura if the sidecar dies in any way, including SIGKILL; a pid file lets the next start reap a leftover from the same data directory |
| Updates | change the version and both hashes together (`obscura.lock`, `obscura.py`), run `Scripts/fetch-obscura.sh`, re-run `scripts/browser_compat.py` and the integration suite |

## Security model

- **The page is data.** Page text reaches the planner wrapped as untrusted content (`safety.untrusted`), with a flag
  when it looks like instructions. Nothing a page says can call a macOS tool: the agent's tools are browser-only, and
  the planner's tool calls are validated against the user's request in Friday.
- **Consequential actions** (purchases, payments, sends, deletions, account changes, downloads, uploads) pause for the
  user's approval, in the user's language, exactly as with Chrome.
- **Credentials**: the agent never types passwords or payment details. Cookies that sites set live in Obscura's storage
  directory (0700), separate from the user's own browsers; Settings ▸ Browser can turn keeping them off or clear them.
  API keys (text model) stay in the Keychain, as before.
- **CAPTCHAs, bot checks and sign-in walls** are never solved or bypassed. With Obscura there is no window to act in,
  so the task stops at that page; the result names the page and Friday offers to open it in the user's default browser
  (`system.open_url`). Obscura's stealth features (fingerprint forging) are never enabled.
- **Uploads** come only from folders the user approved; downloads go to `~/Downloads/Friday`.

## Settings and migration

| Setting | Values | Default |
|---|---|---|
| `chrome.mode` (the engine; name kept for compatibility) | `obscura`, `managed` (Chrome, Friday profile), `existing` (the user's running Chrome) | `obscura` |
| `obscura.persistent_storage` | keep cookies and site data between tasks | on |
| `agent.allow_local_urls` | the agent may open loopback/private addresses (also lifts Obscura's SSRF guard) | off |

Settings schema 2 migrates saved preferences once: the old default, `managed` Chrome, becomes `obscura`; an explicit
choice of the user's own running Chrome (`existing`) is kept. After the migration a later choice of Chrome is respected.

Settings ▸ Browser shows the engine, its version and integrity, its state (running / idle), memory and start-up time,
a test button, "keep cookies and sign-ins", "clear browsing data", the recent web tasks, and, folded away, the Chrome
options.

## Verifying that Chrome is not used

- The default path never calls `chrome.find_chrome` or launches anything but `obscura`: the onboarding checks report the
  browser engine, not Chrome; `jarvis/browser.py` launches Chrome only in the `managed`/`existing` modes.
- Playwright and Puppeteer are not dependencies (`Sidecar/pyproject.toml`), so nothing downloads or starts a bundled
  Chromium.
- Measured: while the whole sidecar suite ran (278 tests on Obscura), a watcher sampling `pgrep -x "Google Chrome"`
  every 0.5 s saw no Chrome process. The Chrome-only tests (`test_existing_chrome.py`, and the suite under
  `FRIDAY_TEST_BROWSER=managed`) and the Chrome comparison runs are opt-in; the comparison runs headless and muted.

## Before and after

| | Chrome (before) | Obscura (after) |
|---|---|---|
| Requirement | Google Chrome installed | nothing (embedded or downloaded, 68 MB archive) |
| Window | a Chrome window (Friday profile) | none |
| Start-up | 0.5–6.0 s | 0.1 s |
| Idle memory | 581 MB (process tree) | 23 MB, then 0 after the idle stop |
| Peak memory, 23 pages | 1.8 GB | 0.5–1.4 GB |
| Median page load (usable pages) | 0.9–1.7 s | 2.5 s |
| CPU, 23 pages | 16–30 s | 37–91 s |
| Integration suite (fixture site) | ran on Chrome | 30 pass, 1 expected failure, on Obscura |
| Public pages usable (run 1) | 16 / 23 | 16 / 23 |

Obscura is the better default for Friday's usage pattern (short tasks, long idle periods, a laptop): almost free when
idle and instant to start. Chrome is faster on heavy JavaScript and handles same-origin parent-frame access; the user
can choose it for sites that need it.
