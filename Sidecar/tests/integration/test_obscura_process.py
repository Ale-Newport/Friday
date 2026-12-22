"""Friday's managed Obscura: loopback only, token-protected, and never outliving the process that started it."""

import asyncio
import json
import os
import signal
import subprocess
import sys
import textwrap
import time
import urllib.error
import urllib.request

import pytest
from conftest import VENDORED_OBSCURA

from jarvis.obscura import ManagedObscura, find_obscura

pytestmark = pytest.mark.skipif(not VENDORED_OBSCURA.exists(), reason="Scripts/fetch-obscura.sh has not been run")


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def wait_gone(pid: int, seconds: float = 5) -> bool:
    deadline = time.time() + seconds
    while time.time() < deadline:
        if not alive(pid):
            return True
        time.sleep(0.05)
    return False


async def test_it_listens_on_loopback_only_and_refuses_calls_without_the_token(tmp_path, monkeypatch):
    monkeypatch.setenv("FRIDAY_OBSCURA_BIN", str(VENDORED_OBSCURA))
    browser = ManagedObscura(find_obscura(tmp_path), tmp_path, persistent=False)
    try:
        ws = await browser.ensure_running()
        assert ws.startswith("ws://127.0.0.1:")
        port = int(ws.split(":")[2].split("/")[0])
        with pytest.raises(urllib.error.HTTPError) as refused:
            urllib.request.urlopen(f"http://127.0.0.1:{port}/json/version", timeout=5)
        assert refused.value.code == 401
        request = urllib.request.Request(f"http://127.0.0.1:{port}/json/version", headers=browser.headers)
        assert "Browser" in json.loads(urllib.request.urlopen(request, timeout=5).read())
        assert browser.pid and browser.rss_mb() and browser.rss_mb() < 600
    finally:
        pid = browser.pid
        browser.stop()
    assert pid and wait_gone(pid), "stop() must end the browser"


def test_the_browser_dies_with_a_killed_parent(tmp_path):
    """The sidecar can be SIGKILLed (a crash, a force quit): its Obscura must not linger."""
    script = textwrap.dedent(f"""
        import asyncio, os, sys, time
        sys.path.insert(0, {str(VENDORED_OBSCURA.parents[2] / "Sidecar")!r})
        os.environ["FRIDAY_OBSCURA_BIN"] = {str(VENDORED_OBSCURA)!r}
        from pathlib import Path
        from jarvis.obscura import ManagedObscura, find_obscura
        data = Path({str(tmp_path)!r})
        browser = ManagedObscura(find_obscura(data), data, persistent=False)
        asyncio.run(browser.ensure_running())
        print(browser.pid, flush=True)
        time.sleep(60)
    """)
    parent = subprocess.Popen([sys.executable, "-c", script], stdout=subprocess.PIPE, text=True)
    try:
        browser_pid = int(parent.stdout.readline())
        assert alive(browser_pid)
        parent.send_signal(signal.SIGKILL)
        parent.wait(5)
        assert wait_gone(browser_pid), "Obscura outlived the process that started it"
    finally:
        if parent.poll() is None:
            parent.kill()


async def test_trackers_are_not_loaded_and_idle_pages_are_parked_then_reopened(chrome, site):
    """Friday's browser skips listed trackers, parks an idle page (its scripts stop) and reopens it for the next task."""
    if chrome.mode != "obscura":
        pytest.skip("Obscura only")
    saved = list(chrome.blocked_urls)
    chrome.blocked_urls = saved + ["*/tracker.js*"]
    try:
        tab = await chrome.new_tab(f"{site.url}/with-tracker")
        page = await tab.observe()
        assert "clean" in page["text"] and "tracked" not in page["text"]
        assert await tab.park() and tab.parked_url.endswith("/with-tracker")
        assert chrome.status()["tabs"][-1]["url"].endswith("/with-tracker")  # status still names the page
        assert await tab.evaluate("location.href") == "about:blank"
        assert await tab.unpark() and (await tab.observe())["title"] == "Tracker demo"
        await chrome.close_tab(tab)
    finally:
        chrome.blocked_urls = saved


async def test_an_idle_engine_stops_and_the_conversation_page_comes_back(tmp_path, site, monkeypatch):
    from jarvis.browser import BrowserSession

    monkeypatch.setenv("FRIDAY_OBSCURA_BIN", str(VENDORED_OBSCURA))
    session = BrowserSession(tmp_path)
    session.allow_private_network, session.persistent_storage, session.auto_install = True, False, False
    session.stop_after_s = 0.2
    await session.connect("obscura")
    tab = await session.new_tab(f"{site.url}/wiki")
    pid = session.obscura.browser_pid
    session.last_used = time.monotonic() - 1
    task = session._idle_task
    await asyncio.wait_for(task, 10)  # the loop stops the engine and ends
    assert not session.connected and wait_gone(pid)
    assert session.idle_closed == {tab.id: f"{site.url}/wiki"}
    await session.shutdown()
