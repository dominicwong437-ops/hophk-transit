"""Tier-A live data fetcher with rate-limiting, backoff retries, cache/resume, and SHA-256 manifest (T10a).

Design rules:
- Strict licence_tier == "A" gate from pipeline/source_register.yaml before ANY fetch.
- Enforces https:// scheme (no userinfo) and exact host match vs registered source URL host.
- Resolves rel_path and cached file paths strictly inside out_dir (rejects ../, abs, symlinks).
- Per-host rate-limit spacing, exponential backoff on 429/5xx/timeouts (honoring Retry-After).
- On-disk cache + resume state verified by SHA-256; corrupted cached files are re-fetched.
- Atomic writes (temp file + os.replace); fail-closed on any source or fanout error.
- Never writes raw fetched snapshots into git; always targets an explicit out_dir/cache_dir.
- Supports injectable transport/clock/sleep for 100% offline mocked tests.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Callable
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import yaml

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_REGISTER_PATH = REPO_ROOT / "pipeline" / "source_register.yaml"

RETRYABLE_HTTP_STATUS = frozenset({429, 500, 502, 503, 504})

TransportFn = Callable[[str, str, bytes | None, float], tuple[int, bytes, dict[str, str]]]


class FetchError(RuntimeError):
    """Raised when a live fetch fails closed or violates Tier-A licensing/security rules."""


def load_tier_a_register(register_path: Path = DEFAULT_REGISTER_PATH) -> dict[str, dict[str, Any]]:
    entries = yaml.safe_load(Path(register_path).read_text(encoding="utf-8"))
    if not isinstance(entries, list):
        raise ValueError("source_register.yaml must be a list")
    return {
        str(e["source_id"]): e
        for e in entries
        if e.get("licence_tier") == "A"
    }


def require_tier_a_source(source_id: str, register_path: Path = DEFAULT_REGISTER_PATH) -> dict[str, Any]:
    tier_a = load_tier_a_register(register_path)
    if source_id not in tier_a:
        raise FetchError(f"Source '{source_id}' is not licence_tier == 'A' (rejected)")
    entry = tier_a[source_id]
    if not entry.get("url"):
        raise FetchError(f"Source '{source_id}' has no URL configured")
    return entry


def validate_source_url(url: str, registered_url: str, source_id: str) -> str:
    """Enforce https:// scheme (no userinfo) and exact hostname match against register entry."""
    reg_parsed = urllib.parse.urlparse(registered_url)
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme != "https":
        raise FetchError(f"Source '{source_id}' URL must use https:// scheme: {url}")
    if parsed.username or parsed.password:
        raise FetchError(f"Source '{source_id}' URL must not contain userinfo")
    if not parsed.hostname or not reg_parsed.hostname:
        raise FetchError(f"Source '{source_id}' URL missing hostname")
    if parsed.hostname.lower() != reg_parsed.hostname.lower():
        raise FetchError(
            f"Source '{source_id}' URL host '{parsed.hostname}' does not match registered host '{reg_parsed.hostname}'"
        )
    if parsed.port not in (None, 443) and parsed.port != reg_parsed.port:
        raise FetchError(f"Source '{source_id}' URL port '{parsed.port}' does not match registered port")
    return url


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def _write_bytes_atomic(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(dir=path.parent, prefix=".hophk_fetch_", suffix=".tmp")
    os.close(fd)
    tmp_path = Path(tmp_name)
    try:
        tmp_path.write_bytes(data)
        os.replace(tmp_path, path)
    finally:
        if tmp_path.exists():
            tmp_path.unlink()


def _write_json_atomic(path: Path, data: Any) -> None:
    _write_bytes_atomic(path, (json.dumps(data, ensure_ascii=False, indent=2) + "\n").encode("utf-8"))


def default_urllib_transport(
    url: str,
    method: str,
    body: bytes | None,
    timeout: float,
) -> tuple[int, bytes, dict[str, str]]:
    req = urllib.request.Request(url, data=body, method=method, headers={"User-Agent": "HopHK-Pipeline/1.0"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            headers = {k.lower(): v for k, v in resp.headers.items()}
            return resp.status, resp.read(), headers
    except urllib.error.HTTPError as exc:
        headers = {k.lower(): v for k, v in (exc.headers.items() if exc.headers else [])}
        return exc.code, exc.read(), headers


class LiveFetcher:
    """Rate-limited, resumable, fail-closed fetcher restricted to Tier-A sources."""

    def __init__(
        self,
        out_dir: Path,
        *,
        register_path: Path = DEFAULT_REGISTER_PATH,
        min_interval_sec: float = 0.25,
        timeout_sec: float = 30.0,
        max_retries: int = 3,
        backoff_base_sec: float = 0.5,
        backoff_cap_sec: float = 10.0,
        transport: TransportFn = default_urllib_transport,
        clock: Callable[[], float] = time.monotonic,
        sleeper: Callable[[float], None] = time.sleep,
    ) -> None:
        self.out_dir = Path(out_dir)
        self.out_dir.mkdir(parents=True, exist_ok=True)
        self._out_dir_resolved = self.out_dir.resolve()
        self.register_path = Path(register_path)
        self.min_interval_sec = min_interval_sec
        self.timeout_sec = timeout_sec
        self.max_retries = max_retries
        self.backoff_base_sec = backoff_base_sec
        self.backoff_cap_sec = backoff_cap_sec
        self.transport = transport
        self.clock = clock
        self.sleeper = sleeper

        self._last_host_call: dict[str, float] = {}
        self.state_path = self.out_dir / "resume_state.json"
        self._state: dict[str, dict[str, Any]] = self._load_state()

    def _safe_resolve_path(self, rel_path: str) -> Path:
        if not isinstance(rel_path, str) or not rel_path or "\x00" in rel_path:
            raise FetchError(f"Invalid relative output path: {rel_path!r}")
        rel = Path(rel_path)
        if rel.is_absolute() or ".." in rel.parts:
            raise FetchError(f"Path traversal or absolute path rejected: {rel_path!r}")
        candidate = self.out_dir / rel
        resolved = candidate.resolve()
        if resolved == self._out_dir_resolved or not resolved.is_relative_to(self._out_dir_resolved):
            raise FetchError(f"Resolved path escapes out_dir: {rel_path!r}")
        return resolved

    def _load_state(self) -> dict[str, dict[str, Any]]:
        if self.state_path.exists():
            data = json.loads(self.state_path.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                return data
        return {}

    def _save_state(self) -> None:
        _write_json_atomic(self.state_path, self._state)

    def _throttle(self, url: str) -> None:
        host = urllib.parse.urlparse(url).netloc.lower()
        now = self.clock()
        last = self._last_host_call.get(host)
        if last is not None:
            wait = self.min_interval_sec - (now - last)
            if wait > 0:
                self.sleeper(wait)
        self._last_host_call[host] = self.clock()

    def _try_cache(self, cache_key: str) -> dict[str, Any] | None:
        rec = self._state.get(cache_key)
        if not isinstance(rec, dict):
            return None
        rel_file = rec.get("file")
        expected_sha = rec.get("sha256")
        if not rel_file or not expected_sha:
            return None
        path = self._safe_resolve_path(str(rel_file))
        if not path.exists():
            return None
        if _sha256_file(path) != expected_sha:
            # Corrupted cache entry: invalidate and re-fetch.
            return None
        return {**rec, "cached": True}

    def fetch_one(
        self,
        source_id: str,
        rel_path: str,
        *,
        url_override: str | None = None,
        method: str | None = None,
        body: bytes | None = None,
        cache_key: str | None = None,
        use_cache: bool = True,
    ) -> dict[str, Any]:
        """Fetch a single Tier-A snapshot atomically with retry/backoff/cache/resume."""
        meta = require_tier_a_source(source_id, self.register_path)
        registered_url = str(meta["url"])
        url = validate_source_url(url_override or registered_url, registered_url, source_id)
        dst = self._safe_resolve_path(rel_path)
        http_method = (method or str(meta.get("method") or "GET")).upper()
        key = cache_key or f"{source_id}:{url}"

        if use_cache:
            cached = self._try_cache(key)
            if cached is not None:
                return cached

        last_err: str | None = None
        for attempt in range(self.max_retries + 1):
            self._throttle(url)
            try:
                status, data, headers = self.transport(url, http_method, body, self.timeout_sec)
            except Exception as exc:
                last_err = f"transport_error:{exc}"
                if attempt < self.max_retries:
                    delay = min(self.backoff_cap_sec, self.backoff_base_sec * (2 ** attempt))
                    self.sleeper(delay)
                    continue
                raise FetchError(f"Failed fetching {source_id} ({url}): {last_err}") from exc

            if 200 <= status < 300:
                _write_bytes_atomic(dst, data)
                sha = _sha256_bytes(data)
                rec = {
                    "source_id": source_id,
                    "licence_tier": "A",
                    "url": url,
                    "file": rel_path,
                    "sha256": sha,
                    "size_bytes": len(data),
                    "fetched_at": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
                    "cached": False,
                }
                self._state[key] = {k: v for k, v in rec.items() if k != "cached"}
                self._save_state()
                return rec

            last_err = f"http_{status}"
            if status in RETRYABLE_HTTP_STATUS and attempt < self.max_retries:
                retry_after = headers.get("retry-after")
                delay = self.backoff_base_sec * (2 ** attempt)
                if retry_after is not None:
                    try:
                        delay = max(delay, float(retry_after))
                    except ValueError:
                        pass
                self.sleeper(min(self.backoff_cap_sec, delay))
                continue
            raise FetchError(f"Failed fetching {source_id} ({url}): {last_err}")

        raise FetchError(f"Failed fetching {source_id} ({url}): {last_err}")

    def fetch_fanout(
        self,
        source_id: str,
        items: list[str],
        url_builder: Callable[[str], str],
        rel_path_builder: Callable[[str], str],
        *,
        use_cache: bool = True,
    ) -> list[dict[str, Any]]:
        """Fail-closed per-route/stop fanout using rate-limiting, retry, and resume."""
        require_tier_a_source(source_id, self.register_path)
        records: list[dict[str, Any]] = []
        for item in items:
            url = url_builder(item)
            rel_path = rel_path_builder(item)
            rec = self.fetch_one(
                source_id,
                rel_path,
                url_override=url,
                cache_key=f"{source_id}:{item}",
                use_cache=use_cache,
            )
            records.append(rec)
        return records

    def write_raw_manifest(self, records: list[dict[str, Any]], manifest_path: Path | None = None) -> dict[str, Any]:
        """Write raw SHA-256 manifest for fetched Tier-A snapshots."""
        out = manifest_path or (self.out_dir / "raw_manifest.json")
        payload = {
            "generated_at": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
            "file_count": len(records),
            "files": records,
        }
        _write_json_atomic(out, payload)
        return payload
