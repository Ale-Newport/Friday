"""Obscura: Friday's own headless browser (https://github.com/h4ckf0r0day/obscura, Apache-2.0).

Friday runs one Obscura process per app, on demand, and talks to it over the same Chrome DevTools Protocol the agent
already speaks (browser-level socket, flattened sessions). No Chrome, Chromium, ChromeDriver or browser window.

Security model (see docs/OBSCURA_MIGRATION.md):

* the CDP server listens on 127.0.0.1 only, on a port the OS picks, and refuses any connection without a random
  per-launch bearer token (Obscura's `OBSCURA_CDP_TOKEN`, ≥ 32 bytes) — other local programs cannot drive it;
* `file://` stays disabled (Obscura's default), so neither a page nor a CDP client can read local files;
* Obscura's SSRF guard stays on: pages cannot reach loopback, the LAN or link-local addresses (tests that use the
  local fixture site opt out explicitly);
* the identity is honest: a macOS Chrome-compatible user agent that says "Friday", never a stealth fingerprint;
* cookies and storage live in a private (0700) directory that Friday can wipe; tasks that need no login use a
  throwaway storage directory;
* the process gets a scrubbed environment and a private working directory, is watched for memory growth (upstream
  issue #783) and restarted when idle, and is always stopped when Friday quits.

The binary is pinned: version, release asset and SHA-256 below. Updating Obscura means changing these three values
after re-running the compatibility suite (docs/OBSCURA_COMPATIBILITY.md); a binary that does not match is never run.
"""

from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import os
import platform
import plistlib
import secrets
import shutil
import signal
import subprocess
import tarfile
import tempfile
import time
import urllib.request
from dataclasses import dataclass
from pathlib import Path

log = logging.getLogger("jarvis.obscura")

VERSION = "0.2.9"
RELEASE_URL = "https://github.com/h4ckf0r0day/obscura/releases/download/v{version}/{asset}"
# SHA-256 of the release archive (from the release's SHA256SUMS, checked on download) and of the `obscura` binary
# inside it (checked before every launch).
ASSETS = {
    "arm64": {
        "asset": "obscura-aarch64-macos.tar.gz",
        "archive_sha256": "4b3dbc9326c935954c6e7f7f119d5e0919b7e9c8647e713f415b87bd036813ca",
    },
}
BINARY_SHA256 = {"0.2.9/arm64": "16a5ab8e7147841eba6645bb0fc47374c9e9184edb0b54f8bfd0efbd343a0b83"}

USER_AGENT = (
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 "
    "Safari/537.36 Friday/1.0"
)
MAX_CONNECTIONS = 8
# Obscura's resident memory above which it is restarted at the next idle moment (it grows on long sessions, #783).
RSS_LIMIT_MB = 1_500

ERROR_CODES = ("obscura_not_installed", "obscura_integrity", "obscura_exited", "obscura_timeout", "obscura_unsupported")


class ObscuraError(RuntimeError):
    def __init__(self, message: str, code: str = "obscura_exited"):
        super().__init__(message)
        self.code = code


def machine() -> str:
    return "arm64" if platform.machine() in {"arm64", "aarch64"} else platform.machine()


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


@dataclass
class ObscuraInstall:
    path: Path
    version: str
    verified: bool


def candidates(data_dir: Path | None) -> list[Path]:
    """Where the pinned binary may be: the app bundle (FRIDAY_OBSCURA_BIN, set by the host app), then Friday's own
    install directory. Never a binary found on PATH: only the pinned, verified one runs."""
    paths: list[Path] = []
    if env := os.environ.get("FRIDAY_OBSCURA_BIN"):
        paths.append(Path(env))
    if data_dir is not None:
        paths.append(install_dir(data_dir) / "obscura")
    return paths


def install_dir(data_dir: Path) -> Path:
    return data_dir / "obscura" / f"{VERSION}-{machine()}"


def expected_binary_hash() -> str | None:
    return BINARY_SHA256.get(f"{VERSION}/{machine()}")


_verified: dict[tuple[str, int, int], bool] = {}


def sealed_in_app(path: Path) -> bool:
    """A copy signed into Friday.app (`Contents/Helpers/obscura`): the build checked it against the pinned SHA-256
    before signing, and from then on the app's own seal names this exact binary by its code-directory hash."""
    parts = path.resolve().parts
    if len(parts) < 5 or parts[-2:] != ("Helpers", "obscura") or parts[-3] != "Contents" or not parts[-4].endswith(".app"):
        return False
    app = Path(*parts[:-3])
    try:
        seal = plistlib.loads((app / "Contents" / "_CodeSignature" / "CodeResources").read_bytes())
        entry = seal.get("files2", {}).get("Helpers/obscura")
        expected = entry.get("cdhash") if isinstance(entry, dict) else None
        if not isinstance(expected, bytes):
            return False
        if subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(path)], capture_output=True, timeout=15).returncode:
            return False
        details = subprocess.run(["/usr/bin/codesign", "-dvvv", str(path)], capture_output=True, text=True, timeout=15).stderr
    except (OSError, ValueError, plistlib.InvalidFileException, subprocess.TimeoutExpired):
        return False
    return f"CDHash={expected.hex()}" in details


def verify(path: Path) -> bool:
    """The pinned build, byte for byte (downloads and the development copy), or the copy sealed into the app bundle.
    Cached per file identity: hashing 70 MB on every connect would cost a noticeable fraction of a second."""
    try:
        info = path.stat()
    except OSError:
        return False
    key = (str(path), info.st_size, info.st_mtime_ns)
    if key not in _verified:
        expected = expected_binary_hash()
        _verified[key] = bool(expected) and path.is_file() and (sha256(path) == expected or sealed_in_app(path))
    return _verified[key]


def find_obscura(data_dir: Path | None) -> ObscuraInstall | None:
    """The first verified candidate; otherwise the first one present, reported as unverified (it is never run)."""
    present = [path for path in candidates(data_dir) if path.is_file()]
    for path in present:
        if verify(path):
            return ObscuraInstall(path, VERSION, True)
    if present:
        log.warning("Obscura at %s does not match the pinned SHA-256; it will not be run", present[0])
        return ObscuraInstall(present[0], VERSION, False)
    return None


def install(data_dir: Path, *, timeout: float = 120) -> ObscuraInstall:
    """Downloads the pinned release archive, checks its SHA-256, and extracts the `obscura` binary only."""
    asset = ASSETS.get(machine())
    if asset is None:
        raise ObscuraError(f"Obscura {VERSION} has no build for this Mac ({machine()}).", "obscura_unsupported")
    target = install_dir(data_dir)
    target.mkdir(parents=True, exist_ok=True)
    os.chmod(target, 0o700)
    url = RELEASE_URL.format(version=VERSION, asset=asset["asset"])
    with tempfile.TemporaryDirectory(prefix="obscura-download-") as scratch:
        archive = Path(scratch) / asset["asset"]
        request = urllib.request.Request(url, headers={"User-Agent": "Friday"})
        with urllib.request.urlopen(request, timeout=timeout) as response, archive.open("wb") as out:  # noqa: S310 (fixed https URL)
            shutil.copyfileobj(response, out)
        if sha256(archive) != asset["archive_sha256"]:
            raise ObscuraError("The downloaded Obscura archive does not match its pinned SHA-256.", "obscura_integrity")
        with tarfile.open(archive) as tar:
            member = next((m for m in tar.getmembers() if Path(m.name).name == "obscura" and m.isfile()), None)
            if member is None:
                raise ObscuraError("The Obscura archive has no `obscura` binary.", "obscura_integrity")
            member.name = "obscura"
            tar.extract(member, path=scratch, filter="data")
        extracted = Path(scratch) / "obscura"
        if not verify(extracted):
            raise ObscuraError("The Obscura binary does not match its pinned SHA-256.", "obscura_integrity")
        destination = target / "obscura"
        shutil.move(str(extracted), destination)
        os.chmod(destination, 0o755)
    log.info("installed Obscura %s at %s", VERSION, target)
    return ObscuraInstall(destination, VERSION, True)


def _rss_mb(pid: int) -> int | None:
    try:
        out = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True, timeout=2).stdout.strip()
        return int(out) // 1024 if out else None
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None


def _command(pid: int) -> str:
    try:
        return subprocess.run(["ps", "-o", "command=", "-p", str(pid)], capture_output=True, text=True, timeout=2).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""


def _alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


# Third-party advertising and analytics that Friday's browser does not load (as Safari's and Firefox's tracking protection
# would not): less CPU on heavy pages (about a fifth on an airline home page) and less of the user's browsing reported to
# trackers. Conservative on purpose — content, payments and sign-in providers are never on it.
TRACKER_PATTERNS = [
    "*doubleclick.net*", "*googlesyndication.com*", "*googletagmanager.com*", "*google-analytics.com*", "*googleadservices.com*",
    "*amazon-adsystem.com*", "*adsafeprotected.com*", "*scorecardresearch.com*", "*connect.facebook.net*", "*criteo.com*",
    "*criteo.net*", "*taboola.com*", "*outbrain.com*", "*hotjar.com*", "*nr-data.net*", "*adnxs.com*", "*rubiconproject.com*",
    "*pubmatic.com*", "*casalemedia.com*", "*quantserve.com*", "*chartbeat.com*", "*chartbeat.net*", "*clarity.ms*",
    "*analytics.tiktok.com*", "*moatads.com*", "*yieldmo.com*", "*bat.bing.com*",
]

# Runs `obscura serve` under /bin/sh so that it never outlives the sidecar, however the sidecar ends (even SIGKILL): the
# sidecar holds the write end of the shell's stdin, and when that closes the watcher stops the browser. macOS has no
# parent-death signal, so this pipe is the portable way to tie the two lifetimes together.
WATCHDOG = r"""
exec 3<&0 </dev/null
"$@" 3<&- &
child=$!
{ read -r _ <&3; kill -TERM "$child" 2>/dev/null; } &
watcher=$!
exec 3<&-
trap 'kill -TERM "$child" "$watcher" 2>/dev/null; wait "$child"; exit 143' TERM INT HUP
wait "$child"
status=$?
kill "$watcher" 2>/dev/null
exit "$status"
"""


class ManagedObscura:
    """One `obscura serve` process: started on demand, health-checked, restarted, always stopped."""

    def __init__(self, install: ObscuraInstall, data_dir: Path, *, allow_private_network: bool = False, persistent: bool = True):
        self.install = install
        self.root = data_dir / "obscura-run"
        self.storage = data_dir / "obscura-storage" if persistent else None
        self.allow_private_network = allow_private_network
        self.persistent = persistent
        self.token = ""
        self.process: subprocess.Popen | None = None  # the watchdog shell
        self.browser_pid: int | None = None  # obscura itself, from its ready file
        self.ws_url: str | None = None
        self.started_at: float | None = None
        self.startup_ms: float | None = None
        self.restarts = 0
        self._scratch_storage: Path | None = None

    @property
    def pid(self) -> int | None:
        if not (self.process and self.process.poll() is None):
            return None
        return self.browser_pid if self.browser_pid and _alive(self.browser_pid) else None

    @property
    def headers(self) -> dict[str, str]:
        return {"Authorization": f"Bearer {self.token}"}

    def rss_mb(self) -> int | None:
        return _rss_mb(self.pid) if self.pid else None

    def status(self) -> dict:
        return {
            "engine": "obscura", "version": self.install.version, "path": str(self.install.path),
            "verified": self.install.verified, "pid": self.pid, "rss_mb": self.rss_mb(),
            "startup_ms": round(self.startup_ms) if self.startup_ms else None, "restarts": self.restarts,
            "persistent_storage": self.storage is not None,
        }

    def _reap_orphan(self) -> None:
        """A previous Friday that crashed may have left its Obscura running: stop it (only ours, by pid file)."""
        pid_file = self.root / "obscura.pid"
        try:
            pid = int(pid_file.read_text().strip())
        except (OSError, ValueError):
            return
        if _alive(pid):
            if str(self.root) in _command(pid):
                log.info("stopping an Obscura left over from a previous run (pid %d)", pid)
                os.kill(pid, signal.SIGTERM)
        pid_file.unlink(missing_ok=True)

    async def ensure_running(self, timeout: float = 20) -> str:
        if self.pid and self.ws_url:
            return self.ws_url
        if not self.install.verified:
            raise ObscuraError("Obscura does not match its pinned SHA-256; reinstall it from Settings ▸ Browser.", "obscura_integrity")
        self.root.mkdir(parents=True, exist_ok=True)
        os.chmod(self.root, 0o700)
        self._reap_orphan()
        if self.storage is not None:
            self.storage.mkdir(parents=True, exist_ok=True)
            os.chmod(self.storage, 0o700)
            storage = self.storage
        else:
            self._scratch_storage = Path(tempfile.mkdtemp(prefix="storage-", dir=self.root))
            storage = self._scratch_storage
        ready = self.root / "ready.json"
        ready.unlink(missing_ok=True)
        self.token = secrets.token_urlsafe(36)
        args = [
            str(self.install.path), "serve", "--host", "127.0.0.1", "--port", "0", "--ready-file", str(ready),
            "--storage-dir", str(storage), "--user-agent", USER_AGENT, "--max-connections", str(MAX_CONNECTIONS), "--quiet",
        ]
        if self.allow_private_network:
            args.append("--allow-private-network")
        # A scrubbed environment: nothing of the user's shell (tokens, proxies) reaches the browser.
        env = {
            "PATH": "/usr/bin:/bin", "HOME": str(self.root), "TMPDIR": str(self.root), "LANG": os.environ.get("LANG", "en_US.UTF-8"),
            "TZ": os.environ.get("TZ", ""), "OBSCURA_CDP_TOKEN": self.token,
        }
        started = time.perf_counter()
        log_path = self.root / "obscura.log"  # a file, not a pipe: a pipe nobody drains would eventually block the browser
        with open(log_path, "wb") as log_file:
            self.process = subprocess.Popen(
                ["/bin/sh", "-c", WATCHDOG, "obscura-watchdog", *args], cwd=self.root, env={k: v for k, v in env.items() if v},
                stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=log_file, start_new_session=True,
            )
        self.browser_pid = None
        deadline = started + timeout
        while not ready.exists():
            if self.process.poll() is not None:
                detail = log_path.read_bytes()[-600:].decode(errors="replace") if log_path.exists() else ""
                self.stop()
                raise ObscuraError(f"Obscura exited during start-up ({self.process and self.process.returncode}). {detail}".strip(),
                                   "obscura_exited")
            if time.perf_counter() > deadline:
                self.stop()
                raise ObscuraError("Obscura did not start in time.", "obscura_timeout")
            await asyncio.sleep(0.01)
        info = json.loads(ready.read_text())
        self.browser_pid = int(info.get("pid") or 0) or None
        if self.browser_pid:
            (self.root / "obscura.pid").write_text(str(self.browser_pid))
        if info.get("host") != "127.0.0.1":
            self.stop()
            raise ObscuraError("Obscura did not bind to the loopback interface.", "obscura_exited")
        self.ws_url = f"ws://127.0.0.1:{int(info['port'])}{info.get('websocket_path', '/devtools/browser')}"
        self.started_at = time.time()
        self.startup_ms = (time.perf_counter() - started) * 1000
        log.info("Obscura %s ready in %.0f ms (pid %s)", self.install.version, self.startup_ms, self.browser_pid)
        return self.ws_url

    def needs_recycle(self) -> bool:
        rss = self.rss_mb()
        return rss is not None and rss > RSS_LIMIT_MB

    def stop(self, grace: float = 3.0) -> None:
        process, self.process, self.ws_url = self.process, None, None
        browser, self.browser_pid = self.browser_pid, None
        if process and process.poll() is None:
            process.terminate()  # the shell stops the browser and waits for it
            try:
                process.wait(grace)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(2)
        if process and process.stdin:
            process.stdin.close()  # the watcher (if the shell itself was killed) stops the browser on EOF
        if browser and _alive(browser):
            time.sleep(0.2)
            if _alive(browser) and str(self.root) in _command(browser):
                os.kill(browser, signal.SIGKILL)
        (self.root / "obscura.pid").unlink(missing_ok=True)
        if self._scratch_storage:
            shutil.rmtree(self._scratch_storage, ignore_errors=True)
            self._scratch_storage = None

    def restart_soon(self) -> None:
        self.restarts += 1
        self.stop()

    def wipe_storage(self) -> None:
        """Forgets every cookie and site storage Obscura kept (Settings ▸ Browser ▸ Clear browsing data)."""
        self.stop()
        if self.storage is not None:
            shutil.rmtree(self.storage, ignore_errors=True)
