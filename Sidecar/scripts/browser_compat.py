"""Browser compatibility and cost: the same public pages through Obscura and through Chrome, one load each.

    .venv/bin/python scripts/browser_compat.py --engine obscura --out /tmp/obscura.json
    JARVIS_CHROME_FLAGS="--headless=new --mute-audio" .venv/bin/python scripts/browser_compat.py --engine managed --out /tmp/chrome.json
    .venv/bin/python scripts/browser_compat.py --compare /tmp/obscura.json /tmp/chrome.json

Each page is opened once per run, a second apart, read-only (the TodoMVC demo is the one interactive check: it types one
to-do into a public demo app made for exactly that). A page that shows a CAPTCHA or bot check is recorded as such and left
alone. Numbers are measurements of one run on one machine, not claims; docs/OBSCURA_COMPATIBILITY.md has the results.
"""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import platform
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from jarvis import safety  # noqa: E402
from jarvis.browser import BrowserSession  # noqa: E402

SITES: list[tuple[str, str, str]] = [
    ("search", "DuckDuckGo (HTML)", "https://html.duckduckgo.com/html/?q=tiempo+en+madrid"),
    ("search", "Bing", "https://www.bing.com/search?q=weather+zurich"),
    ("search", "Google", "https://www.google.com/search?q=tiempo+madrid&hl=es"),
    ("informative", "Wikipedia (es)", "https://es.wikipedia.org/wiki/Z%C3%BArich"),
    ("informative", "MDN", "https://developer.mozilla.org/en-US/docs/Web/API/Fetch_API"),
    ("informative", "Apple (es)", "https://www.apple.com/es/"),
    ("news", "BBC News", "https://www.bbc.com/news"),
    ("news", "El País", "https://elpais.com/"),
    ("news", "The Guardian", "https://www.theguardian.com/international"),
    ("shop", "Amazon.es search", "https://www.amazon.es/s?k=auriculares+bluetooth"),
    ("shop", "IKEA (es)", "https://www.ikea.com/es/es/"),
    ("shop", "PcComponentes", "https://www.pccomponentes.com/"),
    ("airline", "Iberia", "https://www.iberia.com/es/"),
    ("airline", "Ryanair", "https://www.ryanair.com/es/es"),
    ("airline", "Vueling", "https://www.vueling.com/es"),
    ("hotel", "Booking.com search", "https://www.booking.com/searchresults.es.html?ss=Z%C3%BArich"),
    ("hotel", "Hotels.com", "https://www.hotels.com/"),
    ("react", "react.dev", "https://react.dev/"),
    ("spa", "GitHub repository", "https://github.com/h4ckf0r0day/obscura"),
    ("spa", "TodoMVC React", "https://todomvc.com/examples/react/dist/"),
    ("dynamic", "XE currency converter", "https://www.xe.com/currencyconverter/convert/?Amount=850&From=CHF&To=EUR"),
    ("dynamic", "timeanddate world clock", "https://www.timeanddate.com/worldclock/"),
    ("dynamic", "AEMET Madrid", "https://www.aemet.es/es/eltiempo/prediccion/municipios/madrid-id28079"),
]


def tree_rss_mb(root: int | None) -> int | None:
    """Resident memory of a process and all its descendants (Chrome is many processes; Obscura is one)."""
    if not root:
        return None
    out = subprocess.run(["ps", "-A", "-o", "pid=,ppid=,rss="], capture_output=True, text=True).stdout
    children: dict[int, list[int]] = {}
    rss: dict[int, int] = {}
    for line in out.splitlines():
        pid, ppid, kb = (int(x) for x in line.split())
        children.setdefault(ppid, []).append(pid)
        rss[pid] = kb
    total, stack = 0, [root]
    while stack:
        pid = stack.pop()
        total += rss.get(pid, 0)
        stack.extend(children.get(pid, []))
    return total // 1024


def tree_cpu_seconds(root: int | None) -> float | None:
    if not root:
        return None
    out = subprocess.run(["ps", "-A", "-o", "pid=,ppid=,time="], capture_output=True, text=True).stdout
    children: dict[int, list[int]] = {}
    cpu: dict[int, float] = {}
    for line in out.splitlines():
        pid, ppid, t = line.split()
        children.setdefault(int(ppid), []).append(int(pid))
        minutes, _, seconds = t.rpartition(":")
        hours, _, minutes = minutes.rpartition(":")
        cpu[int(pid)] = float(hours or 0) * 3600 + float(minutes or 0) * 60 + float(seconds)
    total, stack = 0.0, [int(root)]
    while stack:
        pid = stack.pop()
        total += cpu.get(pid, 0.0)
        stack.extend(children.get(pid, []))
    return round(total, 2)


def engine_pid(session: BrowserSession) -> int | None:
    if session.mode == "obscura" and session.obscura:
        return session.obscura.browser_pid
    if session.managed and session.managed.process:
        return session.managed.process.pid
    return None


async def visit(session: BrowserSession, category: str, name: str, url: str) -> dict:
    row: dict = {"category": category, "name": name, "url": url}
    tab = None
    try:
        started = time.perf_counter()
        tab = await session.new_tab("about:blank")
        nav = await tab.goto(url, wait="load", timeout=25)
        row["load_ms"] = nav["ms"]
        row["load_event"] = nav["loaded"]
        await asyncio.sleep(1.0)  # let scripts render what they render after load
        t = time.perf_counter()
        page = await tab.observe()
        row["observe_ms"] = round((time.perf_counter() - t) * 1000)
        row.update(title=page["title"][:80], final_url=page["url"], status=page.get("status"), text_chars=len(page["text"]),
                   actions=len(page["actions"]) - 1, links=sum(1 for a in page["actions"] if a.get("href")))
        row["inner_text_chars"] = int(await tab.evaluate("document.body ? document.body.innerText.length : 0") or 0)
        found = safety.detect_challenge(page)
        row["challenge"] = found[0] if found else None
        if session.mode == "obscura":
            t = time.perf_counter()
            try:
                md = await tab._send("LP.getMarkdown", {}, timeout=20)
                row["markdown_chars"] = len(md.get("markdown", "") or "")
            except Exception as error:  # noqa: BLE001
                row["markdown_error"] = str(error)[:120]
            row["markdown_ms"] = round((time.perf_counter() - t) * 1000)
        t = time.perf_counter()
        try:
            shot = await tab.screenshot_bytes()
            row["screenshot_kb"] = len(shot) // 1024
        except Exception as error:  # noqa: BLE001
            row["screenshot_error"] = str(error)[:120]
        row["screenshot_ms"] = round((time.perf_counter() - t) * 1000)
        if name == "TodoMVC React":
            row["interaction"] = await todo_interaction(tab, page)
        row["total_ms"] = round((time.perf_counter() - started) * 1000)
        row["ok"] = row["inner_text_chars"] > 1000 and not row["challenge"]
    except Exception as error:  # noqa: BLE001
        row["ok"] = False
        row["error"] = f"{type(error).__name__}: {str(error)[:160]}"
    finally:
        if tab is not None:
            try:
                await session.close_tab(tab)
            except Exception:  # noqa: BLE001
                pass
    row["engine_rss_mb"] = tree_rss_mb(engine_pid(session))
    return row


async def todo_interaction(tab, page: dict) -> str:
    """Type a to-do and press Enter in the React demo, as the agent would; check the list grew."""
    field = next((a for a in page["actions"] if a.get("kind") == "fill"), None)
    if field is None:
        return "no input observed"
    try:
        await tab.act(field, page, text="Comprar pan")
        await tab.observe()
        await tab.press("Enter")
        after = await tab.observe()
        return "added" if "Comprar pan" in after["text"] else "not added"
    except Exception as error:  # noqa: BLE001
        return f"error: {str(error)[:100]}"


async def run(engine: str) -> dict:
    data = Path(tempfile.mkdtemp(prefix="friday-compat-"))
    session = BrowserSession(data)
    session.persistent_storage = False
    t = time.perf_counter()
    status = await session.connect(engine, wait=60)
    startup_ms = round((time.perf_counter() - t) * 1000)
    if status["state"] != "connected":
        raise SystemExit(f"{engine} did not connect: {status.get('error')}")
    idle_rss = tree_rss_mb(engine_pid(session))
    rows = []
    for category, name, url in SITES:
        rows.append(await visit(session, category, name, url))
        r = rows[-1]
        print(f"{engine:8} {category:11} {name:26} ok={r.get('ok')!s:5} load={r.get('load_ms', '-')!s:>6} ms text={r.get('text_chars', '-')!s:>6} "
              f"actions={r.get('actions', '-')!s:>4} {r.get('challenge') or r.get('error') or ''}", flush=True)
        await asyncio.sleep(1.0)
    cpu = tree_cpu_seconds(engine_pid(session))
    peak = max((r["engine_rss_mb"] or 0) for r in rows)
    await session.shutdown()
    return {"engine": engine, "machine": platform.machine(), "macos": platform.mac_ver()[0], "when": time.strftime("%Y-%m-%d %H:%M"),
            "startup_ms": startup_ms, "idle_rss_mb": idle_rss, "peak_rss_mb": peak, "cpu_seconds": cpu, "rows": rows}


def compare(a_path: str, b_path: str) -> None:
    a, b = json.loads(Path(a_path).read_text()), json.loads(Path(b_path).read_text())
    print(f"| Page | {a['engine']} | {b['engine']} |\n|---|---|---|")
    for ra, rb in zip(a["rows"], b["rows"], strict=False):
        def cell(r):
            if r.get("error"):
                return "✗ " + r["error"].split(":")[0]
            if r.get("challenge"):
                return f"challenge ({r['challenge']})"
            mark = "✓" if r["ok"] else "✗ little content"
            return f"{mark} {r['load_ms']} ms, {r['text_chars']} chars, {r['actions']} controls" + (f", {r['interaction']}" if r.get("interaction") else "")
        print(f"| {ra['category']}: {ra['name']} | {cell(ra)} | {cell(rb)} |")
    for label, key in [("start-up", "startup_ms"), ("idle RSS MB", "idle_rss_mb"), ("peak RSS MB", "peak_rss_mb"), ("CPU s (whole run)", "cpu_seconds")]:
        print(f"| {label} | {a.get(key)} | {b.get(key)} |")
    for r in (a, b):
        loads = [x["load_ms"] for x in r["rows"] if x.get("ok")]
        if loads:
            print(f"{r['engine']}: {sum(1 for x in r['rows'] if x.get('ok'))}/{len(r['rows'])} usable; load median {statistics.median(loads):.0f} ms")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--engine", choices=["obscura", "managed"], default="obscura")
    parser.add_argument("--out")
    parser.add_argument("--compare", nargs=2)
    args = parser.parse_args()
    if args.compare:
        compare(*args.compare)
        return
    if args.engine == "managed" and "--headless" not in os.environ.get("JARVIS_CHROME_FLAGS", ""):
        raise SystemExit('Run Chrome headless and muted for this: JARVIS_CHROME_FLAGS="--headless=new --mute-audio"')
    result = asyncio.run(run(args.engine))
    text = json.dumps(result, indent=1, ensure_ascii=False)
    if args.out:
        Path(args.out).write_text(text)
    else:
        print(text)


if __name__ == "__main__":
    main()
