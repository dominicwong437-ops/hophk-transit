"""Tier-A live data fetcher + snapshot adapters for all 7 HopHK ETL loaders (T10a/T10b).

Design rules:
- Strict licence_tier == "A" gate from pipeline/source_register.yaml before ANY fetch.
- Enforces https:// scheme (no userinfo) and exact host match vs registered source URL host.
- Resolves rel_path and cached file paths strictly inside out_dir (rejects ../, abs, symlinks).
- Safe GTFS unzip with zip-slip, symlink, absolute path, and zip-bomb guards.
- Per-host rate-limit spacing, exponential backoff on 429/5xx/timeouts (honoring Retry-After).
- On-disk cache + resume state verified by SHA-256; corrupted cached files are re-fetched.
- Tracks request_count, cache_hits, retry_count, bytes_fetched, elapsed_sec.
- Atomic writes (temp file + os.replace); fail-closed on ANY source or fanout error.
- Never writes raw fetched snapshots into git; always targets an explicit out_dir/cache_dir.
- Supports injectable transport/clock/sleep for 100% offline mocked tests.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import gzip
import hashlib
import io
import json
import math
import os
import random
import stat
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from collections.abc import Callable
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import yaml

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_REGISTER_PATH = REPO_ROOT / "pipeline" / "source_register.yaml"
DEFAULT_GMB_SEED_PATH = REPO_ROOT / "pipeline" / "data" / "gmb_stops_seed.json.gz"
DEFAULT_GMB_SEED_META_PATH = REPO_ROOT / "pipeline" / "data" / "gmb_stops_seed.meta.json"

RETRYABLE_HTTP_STATUS = frozenset({403, 429, 500, 502, 503, 504})
MAX_GTFS_FILES = 100
MAX_GTFS_UNCOMPRESSED_BYTES = 250 * 1024 * 1024
MAX_DECOMPRESSED_BYTES = 250 * 1024 * 1024
MAX_GMB_SEED_RAW_BYTES = 50 * 1024 * 1024
DEFAULT_MIN_INTERVAL_SEC = 0.2
DEFAULT_HOST_MIN_INTERVALS: dict[str, float] = {
    "data.etabus.gov.hk": 1.0,
    "data.etagmb.gov.hk": 0.5,
}
ADAPTIVE_HOST_INTERVAL_CAP_SEC = 2.0
COOLDOWN_SCHEDULE_403_429: tuple[float, ...] = (5.0, 15.0, 30.0, 60.0, 60.0)
COOLDOWN_CAP_SEC = 60.0
DEFAULT_MAX_RETRIES = 5
CACHE_TTL_SEC = 86400.0
GMB_STOP_TTL_SEC = 30.0 * 86400.0
DEFAULT_GMB_REFRESH_LIMIT = 100
GMB_HK_LAT_MIN, GMB_HK_LAT_MAX = 22.1, 22.6
GMB_HK_LON_MIN, GMB_HK_LON_MAX = 113.8, 114.5
DEFAULT_MAX_WORKERS = 8
MAX_WORKERS = 8
PROGRESS_EVERY_FETCHES = 100
PROGRESS_INTERVAL_SEC = 30.0
DIAGNOSTIC_HEADERS = ("server", "cf-ray", "x-cache", "via")
USER_AGENT = "HopHK-Pipeline/1.0 (+https://github.com/dominicwong437-ops/hophk-transit)"

CSDI_MTR_MST_WFS_QUERY = (
    "service=WFS&version=2.0.0&request=GetFeature"
    "&typeNames=csdi:PedRouteRelTerminalPoly"
    "&outputFormat=application/json&srsName=EPSG:4326"
)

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


BBI_EXCEPTION_TIER = "B_bbi_exception"
# Full CTB BBI scheme ID probe range (1..60); fetch_bbi_snapshots skips 404/empty IDs gracefully.
CTB_BBI_SCHEME_IDS: tuple[int, ...] = tuple(range(1, 61))
CTB_BBI_REQUIRED_SCHEME_IDS: tuple[int, ...] = (2, 3, 4, 10, 20)
HKBUS_FANDOM_BBI_TITLES: tuple[str, ...] = (
    "九巴與香港電車轉乘優惠計劃",
    "九巴與進智公交轉乘優惠計劃",
    "城門隧道轉車站",
)
HKRAIL_FANDOM_BBI_TITLES: tuple[str, ...] = (
    "港鐵轉乘優惠",
    "輕鐵轉車票",
    "港鐵巴士",
)
BBI_FANDOM_LICENSE = "CC-BY-SA"
BBI_FANDOM_LICENSE_URL = "https://www.fandom.com/licensing"


def load_bbi_exception_register(register_path: Path = DEFAULT_REGISTER_PATH) -> dict[str, dict[str, Any]]:
    entries = yaml.safe_load(Path(register_path).read_text(encoding="utf-8"))
    if not isinstance(entries, list):
        raise ValueError("source_register.yaml must be a list")
    return {
        str(e["source_id"]): e
        for e in entries
        if e.get("licence_tier") == BBI_EXCEPTION_TIER
    }


def require_bbi_exception_source(source_id: str, register_path: Path = DEFAULT_REGISTER_PATH) -> dict[str, Any]:
    reg = load_bbi_exception_register(register_path)
    if source_id not in reg:
        raise FetchError(f"Source '{source_id}' is not licence_tier == '{BBI_EXCEPTION_TIER}' (rejected)")
    entry = reg[source_id]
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


def safe_unzip_gtfs(
    zip_bytes: bytes,
    dst_dir: Path,
    *,
    max_files: int = MAX_GTFS_FILES,
    max_total_bytes: int = MAX_GTFS_UNCOMPRESSED_BYTES,
) -> list[str]:
    """Safely extract GTFS .txt files with zip-slip, symlink, and zip-bomb guards."""
    dst_dir = Path(dst_dir)
    dst_dir.mkdir(parents=True, exist_ok=True)
    dst_resolved = dst_dir.resolve()
    extracted: list[str] = []
    total_bytes = 0

    try:
        zf = zipfile.ZipFile(io.BytesIO(zip_bytes))
    except zipfile.BadZipFile as exc:
        raise FetchError(f"Invalid GTFS zip archive: {exc}") from exc

    with zf:
        infos = zf.infolist()
        if len(infos) > max_files:
            raise FetchError(f"GTFS zip exceeds max_files ({len(infos)} > {max_files})")

        staged: list[tuple[str, bytes]] = []
        for info in infos:
            name = info.filename
            if not name or "\x00" in name:
                raise FetchError(f"Unsafe zip member name: {name!r}")
            # Reject symlinks (Unix S_IFLNK)
            unix_mode = info.external_attr >> 16
            if stat.S_ISLNK(unix_mode):
                raise FetchError(f"Symlink rejected in GTFS zip: {name!r}")
            if name.endswith("/"):
                continue
            if "\\" in name:
                raise FetchError(f"Backslash rejected in GTFS zip member: {name!r}")
            rel = Path(name)
            if rel.is_absolute() or ".." in rel.parts:
                raise FetchError(f"Zip-slip path rejected in GTFS zip: {name!r}")
            target = (dst_dir / rel).resolve()
            if target == dst_resolved or not target.is_relative_to(dst_resolved):
                raise FetchError(f"GTFS zip member escapes target dir: {name!r}")

            if info.file_size < 0:
                raise FetchError(f"Negative file size in GTFS zip: {name!r}")
            total_bytes += info.file_size
            if total_bytes > max_total_bytes:
                raise FetchError(f"GTFS zip exceeds uncompressed size cap ({total_bytes} > {max_total_bytes})")

            if rel.suffix.lower() != ".txt":
                continue
            data = zf.read(info)
            if len(data) != info.file_size:
                total_bytes += len(data) - info.file_size
                if total_bytes > max_total_bytes:
                    raise FetchError("GTFS zip exceeds uncompressed size cap")
            staged.append((rel.as_posix(), data))

        if not staged:
            raise FetchError("GTFS zip contains no .txt files")

        for rel_name, data in staged:
            target = (dst_dir / rel_name).resolve()
            if not target.is_relative_to(dst_resolved):
                raise FetchError(f"GTFS zip member escapes target dir: {rel_name!r}")
            _write_bytes_atomic(target, data)
            extracted.append(rel_name)

    return sorted(extracted)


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


def safe_decompress_gzip(data: bytes, headers: dict[str, str], *, max_bytes: int = MAX_DECOMPRESSED_BYTES) -> bytes:
    """Safely decompress gzip HTTP response body with strict output size cap."""
    enc = headers.get("content-encoding", "").lower()
    if "gzip" not in enc:
        return data
    try:
        with gzip.GzipFile(fileobj=io.BytesIO(data), mode="rb") as gf:
            chunks: list[bytes] = []
            total = 0
            while True:
                chunk = gf.read(65536)
                if not chunk:
                    break
                total += len(chunk)
                if total > max_bytes:
                    raise FetchError(f"Gzip response exceeds max decompressed size cap ({total} > {max_bytes})")
                chunks.append(chunk)
            return b"".join(chunks)
    except OSError as exc:
        raise FetchError(f"Invalid gzip response body: {exc}") from exc


def _format_http_error_diag(status: int, data: bytes, headers: dict[str, str]) -> str:
    """Format concise non-2xx diagnostics (status, truncated body <=200 chars, CDN headers)."""
    parts = [f"http_{status}"]
    hdr_bits = [f"{k}={headers[k]}" for k in DIAGNOSTIC_HEADERS if headers.get(k)]
    if hdr_bits:
        parts.append("headers={" + ", ".join(hdr_bits) + "}")
    if data:
        snippet = " ".join(data[:1024].decode("utf-8", errors="replace").split())[:200]
        if snippet:
            parts.append(f"body={snippet!r}")
    return " ".join(parts)


def default_urllib_transport(
    url: str,
    method: str,
    body: bytes | None,
    timeout: float,
) -> tuple[int, bytes, dict[str, str]]:
    req = urllib.request.Request(
        url,
        data=body,
        method=method,
        headers={
            "User-Agent": USER_AGENT,
            "Accept": "application/json, */*",
            "Accept-Encoding": "gzip",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            headers = {k.lower(): v for k, v in resp.headers.items()}
            raw = resp.read()
            return resp.status, safe_decompress_gzip(raw, headers), headers
    except urllib.error.HTTPError as exc:
        headers = {k.lower(): v for k, v in (exc.headers.items() if exc.headers else [])}
        raw = exc.read()
        try:
            raw = safe_decompress_gzip(raw, headers)
        except FetchError:
            pass
        return exc.code, raw, headers


class LiveFetcher:
    """Rate-limited, resumable, fail-closed fetcher restricted to Tier-A sources."""

    def __init__(
        self,
        out_dir: Path,
        *,
        register_path: Path = DEFAULT_REGISTER_PATH,
        min_interval_sec: float = DEFAULT_MIN_INTERVAL_SEC,
        host_min_intervals: dict[str, float] | None = None,
        timeout_sec: float = 30.0,
        max_retries: int = DEFAULT_MAX_RETRIES,
        backoff_base_sec: float = 0.5,
        backoff_cap_sec: float = 10.0,
        cache_ttl_sec: float = CACHE_TTL_SEC,
        transport: TransportFn = default_urllib_transport,
        clock: Callable[[], float] = time.monotonic,
        sleeper: Callable[[float], None] = time.sleep,
        wall_clock: Callable[[], datetime] | None = None,
    ) -> None:
        self.out_dir = Path(out_dir)
        self.out_dir.mkdir(parents=True, exist_ok=True)
        self._out_dir_resolved = self.out_dir.resolve()
        self.register_path = Path(register_path)
        self.min_interval_sec = float(min_interval_sec)
        overrides = DEFAULT_HOST_MIN_INTERVALS if host_min_intervals is None else host_min_intervals
        self.host_min_intervals: dict[str, float] = {k.lower(): float(v) for k, v in overrides.items()}
        self.timeout_sec = timeout_sec
        self.max_retries = max_retries
        self.backoff_base_sec = backoff_base_sec
        self.backoff_cap_sec = backoff_cap_sec
        self.cache_ttl_sec = float(cache_ttl_sec)
        self.transport = transport
        self.clock = clock
        self.sleeper = sleeper
        self.wall_clock = wall_clock or (lambda: datetime.now(timezone.utc))

        self._locks_guard = threading.Lock()
        self._host_locks: dict[str, threading.Lock] = {}
        self._state_lock = threading.Lock()
        self._stats_lock = threading.Lock()
        self._last_host_call: dict[str, float] = {}
        self.state_path = self.out_dir / "resume_state.json"
        self._state: dict[str, dict[str, Any]] = self._load_state()
        self._start_time = self.clock()
        self.request_count = 0
        self.cache_hits = 0
        self.retry_count = 0
        self.bytes_fetched = 0

    def interval_for_host(self, host: str) -> float:
        with self._locks_guard:
            return self.host_min_intervals.get(host.lower(), self.min_interval_sec)

    def _bump_host_interval(self, host: str) -> float:
        """Double the host's pacing interval on HTTP 403, capped at ADAPTIVE_HOST_INTERVAL_CAP_SEC."""
        h = host.lower()
        with self._locks_guard:
            cur = self.host_min_intervals.get(h, self.min_interval_sec)
            if cur <= 0:
                return 0.0
            new_val = min(ADAPTIVE_HOST_INTERVAL_CAP_SEC, cur * 2.0)
            self.host_min_intervals[h] = new_val
            return new_val

    def resume_state_count(self) -> int:
        with self._state_lock:
            return len(self._state)

    def stats(self) -> dict[str, Any]:
        with self._stats_lock:
            return {
                "request_count": self.request_count,
                "cache_hits": self.cache_hits,
                "retry_count": self.retry_count,
                "bytes_fetched": self.bytes_fetched,
                "elapsed_sec": round(max(0.0, self.clock() - self._start_time), 3),
            }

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
        parsed = urllib.parse.urlparse(url)
        host = (parsed.hostname or parsed.netloc).lower()
        with self._locks_guard:
            hlock = self._host_locks.get(host)
            if hlock is None:
                hlock = threading.Lock()
                self._host_locks[host] = hlock
        interval = self.interval_for_host(host)
        with hlock:
            now = self.clock()
            last = self._last_host_call.get(host)
            if last is not None:
                wait = interval - (now - last)
                if wait > 0:
                    self.sleeper(wait)
            self._last_host_call[host] = self.clock()

    def _is_cache_fresh(self, fetched_at_raw: Any) -> bool:
        if not isinstance(fetched_at_raw, str) or not fetched_at_raw.strip():
            return False
        try:
            ts = datetime.fromisoformat(fetched_at_raw.strip().replace("Z", "+00:00"))
        except ValueError:
            return False
        if ts.tzinfo is None:
            ts = ts.replace(tzinfo=timezone.utc)
        age_sec = (self.wall_clock() - ts).total_seconds()
        return 0.0 <= age_sec <= self.cache_ttl_sec

    def _try_cache(self, cache_key: str) -> dict[str, Any] | None:
        with self._state_lock:
            rec = self._state.get(cache_key)
            rec = dict(rec) if isinstance(rec, dict) else None
        if rec is None:
            return None
        rel_file = rec.get("file")
        expected_sha = rec.get("sha256")
        if not rel_file or not expected_sha:
            return None
        path = self._safe_resolve_path(str(rel_file))
        if not path.exists():
            return None
        if not self._is_cache_fresh(rec.get("fetched_at")):
            return None
        if _sha256_file(path) != expected_sha:
            # Corrupted cache entry: invalidate and re-fetch.
            return None
        if path.suffix.lower() in (".json", ".geojson"):
            try:
                json.loads(path.read_text(encoding="utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError):
                return None
        with self._stats_lock:
            self.cache_hits += 1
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
        abort_event: threading.Event | None = None,
        allow_bbi_exception: bool = False,
    ) -> dict[str, Any]:
        """Fetch a single Tier-A (or opt-in B_bbi_exception) snapshot atomically with retry/backoff/cache/resume."""
        if abort_event is not None and abort_event.is_set():
            raise FetchError(f"Aborted before fetching {source_id}")
        if allow_bbi_exception:
            meta = require_bbi_exception_source(source_id, self.register_path)
            licence_tier = BBI_EXCEPTION_TIER
        else:
            meta = require_tier_a_source(source_id, self.register_path)
            licence_tier = "A"
        registered_url = str(meta["url"])
        url = validate_source_url(url_override or registered_url, registered_url, source_id)
        host = (urllib.parse.urlparse(url).hostname or "").lower()
        dst = self._safe_resolve_path(rel_path)
        http_method = (method or str(meta.get("method") or "GET")).upper()
        key = cache_key or f"{source_id}:{url}"

        if use_cache:
            cached = self._try_cache(key)
            if cached is not None:
                return cached

        last_err: str | None = None
        for attempt in range(self.max_retries + 1):
            if abort_event is not None and abort_event.is_set():
                raise FetchError(f"Aborted while fetching {source_id}")
            self._throttle(url)
            with self._stats_lock:
                self.request_count += 1
                if attempt > 0:
                    self.retry_count += 1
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
                with self._stats_lock:
                    self.bytes_fetched += len(data)
                sha = _sha256_bytes(data)
                rec = {
                    "source_id": source_id,
                    "licence_tier": licence_tier,
                    "url": url,
                    "file": rel_path,
                    "sha256": sha,
                    "size_bytes": len(data),
                    "fetched_at": self.wall_clock().isoformat().replace("+00:00", "Z"),
                    "content_type": headers.get("content-type", ""),
                    "cached": False,
                }
                with self._state_lock:
                    self._state[key] = {k: v for k, v in rec.items() if k != "cached"}
                    self._save_state()
                return rec

            if status == 403:
                self._bump_host_interval(host)
            last_err = _format_http_error_diag(status, data, headers)
            if status in RETRYABLE_HTTP_STATUS and attempt < self.max_retries:
                retry_after = headers.get("retry-after")
                if status in (403, 429):
                    idx = min(attempt, len(COOLDOWN_SCHEDULE_403_429) - 1)
                    delay = COOLDOWN_SCHEDULE_403_429[idx]
                    cap = COOLDOWN_CAP_SEC
                else:
                    delay = self.backoff_base_sec * (2 ** attempt)
                    if delay > 0:
                        delay += random.uniform(0.0, delay * 0.25)
                    cap = self.backoff_cap_sec
                if retry_after is not None:
                    try:
                        delay = max(delay, float(retry_after))
                    except ValueError:
                        pass
                self.sleeper(min(cap, delay))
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
        max_workers: int = 1,
        abort_event: threading.Event | None = None,
    ) -> list[dict[str, Any]]:
        """Fail-closed per-route/stop fanout with bounded parallelism, deterministic order, and resume."""
        require_tier_a_source(source_id, self.register_path)
        if not items:
            return []
        workers = max(1, min(int(max_workers), MAX_WORKERS))
        if workers == 1 or len(items) == 1:
            records: list[dict[str, Any]] = []
            for item in items:
                url = url_builder(item)
                rel_path = rel_path_builder(item)
                records.append(self.fetch_one(
                    source_id,
                    rel_path,
                    url_override=url,
                    cache_key=f"{source_id}:{item}",
                    use_cache=use_cache,
                    abort_event=abort_event,
                ))
            return records

        local_abort = abort_event or threading.Event()
        results: list[dict[str, Any] | None] = [None] * len(items)

        def _worker(idx: int, item: str) -> tuple[int, dict[str, Any]]:
            if local_abort.is_set():
                raise FetchError(f"Aborted fanout for {source_id}")
            rec = self.fetch_one(
                source_id,
                rel_path_builder(item),
                url_override=url_builder(item),
                cache_key=f"{source_id}:{item}",
                use_cache=use_cache,
                abort_event=local_abort,
            )
            return idx, rec

        first_exc: BaseException | None = None
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
            futures = [ex.submit(_worker, i, item) for i, item in enumerate(items)]
            for fut in concurrent.futures.as_completed(futures):
                try:
                    idx, rec = fut.result()
                    results[idx] = rec
                except BaseException as exc:
                    if first_exc is None:
                        first_exc = exc
                        local_abort.set()
                        for other in futures:
                            other.cancel()
        if first_exc is not None:
            raise first_exc
        return [r for r in results if r is not None]

    def write_raw_manifest(
        self,
        records: list[dict[str, Any]],
        manifest_path: Path | None = None,
        *,
        extra: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        """Write raw SHA-256 manifest + request/time stats for fetched Tier-A snapshots."""
        out = manifest_path or (self.out_dir / "raw_manifest.json")
        payload: dict[str, Any] = {
            "generated_at": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
            "file_count": len(records),
            "stats": self.stats(),
            "files": records,
        }
        if extra:
            payload.update(extra)
        _write_json_atomic(out, payload)
        return payload


def _parse_positive_int(value: Any) -> int | None:
    """Return value as int if it is a strict positive integer (rejects bool, float, paths, <=0)."""
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value if value > 0 else None
    if isinstance(value, str):
        s = value.strip()
        if s.isdigit():
            iv = int(s)
            return iv if iv > 0 else None
    return None


def _parse_utc_iso(raw: Any) -> datetime | None:
    if not isinstance(raw, str) or not raw.strip():
        return None
    try:
        dt = datetime.fromisoformat(raw.strip().replace("Z", "+00:00"))
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc)


def _validate_gmb_stop_entry(stop_id: str, entry: Any) -> tuple[dict[str, Any] | None, str | None]:
    sid = str(stop_id).strip()
    if not sid or not sid.isascii() or not sid.isdigit() or int(sid) <= 0:
        return None, "invalid_stop_id"
    if not isinstance(entry, dict):
        return None, "entry_not_object"
    lat_raw = entry.get("lat")
    lon_raw = entry.get("lon")
    if isinstance(lat_raw, bool) or isinstance(lon_raw, bool):
        return None, "coords_bool"
    try:
        lat = float(lat_raw)
        lon = float(lon_raw)
    except (TypeError, ValueError):
        return None, "coords_parse_error"
    if not (math.isfinite(lat) and math.isfinite(lon)):
        return None, "coords_nonfinite"
    if not (GMB_HK_LAT_MIN <= lat <= GMB_HK_LAT_MAX and GMB_HK_LON_MIN <= lon <= GMB_HK_LON_MAX):
        return None, "coords_out_of_hk_bounds"
    name_tc = str(entry.get("name_tc") or "").strip()
    name_en = str(entry.get("name_en") or "").strip()
    fetched_at = str(entry.get("fetched_at") or "").strip()
    if not fetched_at:
        return None, "missing_fetched_at"
    return {
        "name_tc": name_tc,
        "name_en": name_en,
        "lat": lat,
        "lon": lon,
        "fetched_at": fetched_at,
    }, None


def resolve_gmb_seed_meta_path(seed_path: Path, meta_path: Path | None = None) -> Path:
    if meta_path is not None:
        return Path(meta_path)
    sp = Path(seed_path)
    if sp.name.endswith(".json.gz"):
        return sp.with_name(sp.name[:-len(".json.gz")] + ".meta.json")
    return sp.with_suffix(".meta.json")


def load_gmb_stops_seed(
    seed_path: Path = DEFAULT_GMB_SEED_PATH,
    meta_path: Path | None = None,
    *,
    max_raw_bytes: int = MAX_GMB_SEED_RAW_BYTES,
) -> tuple[dict[str, dict[str, Any]], dict[str, Any]]:
    """Load and verify compact GMB stops seed fail-closed (no silent fallback on corruption)."""
    sp = Path(seed_path)
    mp = resolve_gmb_seed_meta_path(sp, meta_path)
    if not sp.exists():
        raise FetchError(f"GMB stops seed missing: {sp}")
    if not mp.exists():
        raise FetchError(f"GMB stops seed metadata sidecar missing: {mp}")

    try:
        meta = json.loads(mp.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise FetchError(f"Corrupt GMB stops seed metadata '{mp}': {exc}") from exc
    if not isinstance(meta, dict):
        raise FetchError(f"Corrupt GMB stops seed metadata '{mp}': expected JSON object")

    expected_gz_sha = meta.get("gz_sha256")
    expected_raw_sha = meta.get("raw_sha256")
    expected_count = meta.get("stop_count")
    if not isinstance(expected_gz_sha, str) or len(expected_gz_sha) != 64:
        raise FetchError(f"Corrupt GMB stops seed metadata '{mp}': missing/invalid gz_sha256")
    if not isinstance(expected_raw_sha, str) or len(expected_raw_sha) != 64:
        raise FetchError(f"Corrupt GMB stops seed metadata '{mp}': missing/invalid raw_sha256")
    if not isinstance(expected_count, int) or isinstance(expected_count, bool) or expected_count <= 0:
        raise FetchError(f"Corrupt GMB stops seed metadata '{mp}': invalid stop_count")

    try:
        gz_bytes = sp.read_bytes()
    except OSError as exc:
        raise FetchError(f"Failed reading GMB stops seed '{sp}': {exc}") from exc

    actual_gz_sha = _sha256_bytes(gz_bytes)
    if actual_gz_sha != expected_gz_sha:
        raise FetchError(
            f"Corrupt GMB stops seed '{sp}': gz_sha256 mismatch ({actual_gz_sha} != {expected_gz_sha})"
        )

    try:
        with gzip.GzipFile(fileobj=io.BytesIO(gz_bytes), mode="rb") as gf:
            chunks: list[bytes] = []
            total = 0
            while True:
                chunk = gf.read(65536)
                if not chunk:
                    break
                total += len(chunk)
                if total > max_raw_bytes:
                    raise FetchError(
                        f"Corrupt GMB stops seed '{sp}': decompressed size exceeds cap ({total} > {max_raw_bytes})"
                    )
                chunks.append(chunk)
            raw_bytes = b"".join(chunks)
    except FetchError:
        raise
    except (OSError, EOFError) as exc:
        raise FetchError(f"Corrupt GMB stops seed '{sp}': invalid gzip payload ({exc})") from exc

    actual_raw_sha = _sha256_bytes(raw_bytes)
    if actual_raw_sha != expected_raw_sha:
        raise FetchError(
            f"Corrupt GMB stops seed '{sp}': raw_sha256 mismatch ({actual_raw_sha} != {expected_raw_sha})"
        )

    try:
        payload = json.loads(raw_bytes.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise FetchError(f"Corrupt GMB stops seed '{sp}': invalid UTF-8 JSON ({exc})") from exc
    if not isinstance(payload, dict) or payload.get("schema_version") != 1:
        raise FetchError(f"Corrupt GMB stops seed '{sp}': expected schema_version=1 JSON object")

    raw_stops = payload.get("stops")
    if not isinstance(raw_stops, dict) or not raw_stops:
        raise FetchError(f"Corrupt GMB stops seed '{sp}': missing/empty stops map")
    if len(raw_stops) != expected_count:
        raise FetchError(
            f"Corrupt GMB stops seed '{sp}': stop_count mismatch ({len(raw_stops)} != {expected_count})"
        )

    validated: dict[str, dict[str, Any]] = {}
    for sid, entry in raw_stops.items():
        clean, err = _validate_gmb_stop_entry(str(sid), entry)
        if err is not None or clean is None:
            raise FetchError(f"Corrupt GMB stops seed '{sp}': stop_id={sid!r} invalid ({err})")
        validated[str(sid).strip()] = clean

    return validated, meta


def load_gmb_stop_cache(cache_dir: Path) -> dict[str, dict[str, Any]]:
    """Load decoupled long-TTL GMB stop cache (returns {} if absent or unreadable)."""
    cache_path = Path(cache_dir) / "gmb_stops_cache.json"
    if not cache_path.exists():
        return {}
    try:
        payload = json.loads(cache_path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError):
        return {}
    if not isinstance(payload, dict) or payload.get("schema_version") != 1:
        return {}
    raw_stops = payload.get("stops")
    if not isinstance(raw_stops, dict):
        return {}
    out: dict[str, dict[str, Any]] = {}
    for sid, entry in raw_stops.items():
        clean, err = _validate_gmb_stop_entry(str(sid), entry)
        if err is None and clean is not None:
            out[str(sid).strip()] = clean
    return out


def save_gmb_stop_cache(
    cache_dir: Path,
    stops: dict[str, dict[str, Any]],
    *,
    ttl_sec: float = GMB_STOP_TTL_SEC,
) -> Path:
    cache_dir = Path(cache_dir)
    cache_dir.mkdir(parents=True, exist_ok=True)
    cache_path = cache_dir / "gmb_stops_cache.json"
    payload = {
        "schema_version": 1,
        "ttl_sec": int(ttl_sec),
        "updated_at": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
        "stop_count": len(stops),
        "stops": dict(sorted(stops.items())),
    }
    _write_json_atomic(cache_path, payload)
    return cache_path


def _read_json_rel(fetcher: LiveFetcher, rel_path: str, content_type: str = "") -> Any:
    path = fetcher._safe_resolve_path(rel_path)
    raw = path.read_bytes()
    ct = content_type
    if not ct:
        with fetcher._state_lock:
            for rec in fetcher._state.values():
                if rec.get("file") == rel_path and rec.get("content_type"):
                    ct = str(rec["content_type"])
                    break
    try:
        return json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        preview = " ".join(raw[:1024].decode("utf-8", errors="replace").split())[:200]
        ct_part = f" content-type={ct!r}" if ct else ""
        raise FetchError(
            f"Invalid JSON in fetched snapshot '{rel_path}':{ct_part} body={preview!r} ({exc})"
        ) from exc


class _ProgressLogger:
    """Thread-safe flushed progress logger for stage start/done, periodic ticks, and summary."""

    def __init__(
        self,
        fetcher: LiveFetcher,
        *,
        log_fn: Callable[[str], None] | None = None,
        every_n: int = PROGRESS_EVERY_FETCHES,
        every_sec: float = PROGRESS_INTERVAL_SEC,
    ) -> None:
        self._fetcher = fetcher
        self._log_fn = log_fn or (lambda msg: print(msg, flush=True))
        self._every_n = max(1, int(every_n))
        self._every_sec = max(0.0, float(every_sec))
        self._lock = threading.Lock()
        self._start = fetcher.clock()
        self._last_emit = self._start

    def _stats_suffix(self) -> tuple[float, int]:
        elapsed = round(max(0.0, self._fetcher.clock() - self._start), 2)
        with self._fetcher._stats_lock:
            retries = self._fetcher.retry_count
        return elapsed, retries

    def stage_start(self, stage: str) -> None:
        with self._lock:
            elapsed, retries = self._stats_suffix()
            self._last_emit = self._fetcher.clock()
            self._log_fn(f"[fetch_live] stage={stage} start elapsed={elapsed}s retries={retries}")

    def stage_done(self, stage: str, files: int) -> None:
        with self._lock:
            elapsed, retries = self._stats_suffix()
            self._last_emit = self._fetcher.clock()
            self._log_fn(f"[fetch_live] stage={stage} done files={files} elapsed={elapsed}s retries={retries}")

    def tick(self, source_id: str, host: str, done: int, total: int | None = None) -> None:
        with self._lock:
            now = self._fetcher.clock()
            due_count = done > 0 and done % self._every_n == 0
            due_time = (now - self._last_emit) >= self._every_sec
            if not (due_count or due_time):
                return
            self._last_emit = now
            elapsed = round(max(0.0, now - self._start), 2)
            with self._fetcher._stats_lock:
                retries = self._fetcher.retry_count
            total_s = str(total) if total is not None else "?"
            self._log_fn(
                f"[fetch_live] progress source={source_id} host={host} done={done}/{total_s} "
                f"elapsed={elapsed}s retries={retries}"
            )

    def summary(self, file_count: int, stats: dict[str, Any]) -> None:
        with self._lock:
            self._log_fn(
                f"[fetch_live] summary files={file_count} requests={stats['request_count']} "
                f"cache_hits={stats['cache_hits']} retries={stats['retry_count']} "
                f"bytes={stats['bytes_fetched']} elapsed={stats['elapsed_sec']}s"
            )


def fetch_all_tier_a_snapshots(
    fetcher: LiveFetcher,
    *,
    igeocom_url: str | None = None,
    use_cache: bool = True,
    max_workers: int = DEFAULT_MAX_WORKERS,
    log_fn: Callable[[str], None] | None = None,
    progress_every: int = PROGRESS_EVERY_FETCHES,
    progress_interval_sec: float = PROGRESS_INTERVAL_SEC,
    gmb_seed_path: Path | None = DEFAULT_GMB_SEED_PATH,
    gmb_seed_meta_path: Path | None = None,
    gmb_stop_cache_dir: Path | None = None,
    gmb_refresh_limit: int = DEFAULT_GMB_REFRESH_LIMIT,
    gmb_stop_ttl_sec: float = GMB_STOP_TTL_SEC,
) -> dict[str, Any]:
    """Fetch all Tier-A sources and materialize exact snapshot layout for all 7 ETL loaders.

    Runs the 6 operator stages across a bounded thread pool (<= 8 workers) with strict
    per-host pacing locks, fail-fast cancellation on the first error, deterministic
    record/manifest ordering, and flushed progress logging.
    Fails closed on any fetch/parse/zip/seed error without writing raw_manifest.json.
    """
    snap_dir = fetcher.out_dir / "snapshots"
    workers = max(1, min(int(max_workers), MAX_WORKERS))
    abort_event = threading.Event()
    progress = _ProgressLogger(
        fetcher,
        log_fn=log_fn,
        every_n=progress_every,
        every_sec=progress_interval_sec,
    )

    # Verify compact GMB stops seed BEFORE launching any network traffic (fail-closed; no silent refetch hammering).
    gmb_seed_stops: dict[str, dict[str, Any]] = {}
    gmb_seed_meta: dict[str, Any] | None = None
    if gmb_seed_path is not None:
        gmb_seed_stops, gmb_seed_meta = load_gmb_stops_seed(gmb_seed_path, gmb_seed_meta_path)

    eff_gmb_cache_dir = Path(gmb_stop_cache_dir) if gmb_stop_cache_dir is not None else (fetcher.out_dir / "gmb_stop_cache")
    eff_gmb_refresh_limit = max(0, int(gmb_refresh_limit))
    eff_gmb_ttl_sec = max(0.0, float(gmb_stop_ttl_sec))

    progress._log_fn(
        f"[fetch_live] resume_state_entries={fetcher.resume_state_count()} "
        f"cache_ttl_sec={int(fetcher.cache_ttl_sec)} gmb_seed_stops={len(gmb_seed_stops)} "
        f"gmb_stop_ttl_sec={int(eff_gmb_ttl_sec)} gmb_refresh_limit={eff_gmb_refresh_limit} "
        f"max_workers={workers} max_retries={fetcher.max_retries}"
    )

    kmb_fallback_meta: dict[str, Any] = {}
    gmb_quarantined: list[dict[str, Any]] = []
    gmb_stop_sync_meta: dict[str, Any] = {}
    meta_lock = threading.Lock()

    def _stage_gtfs() -> list[dict[str, Any]]:
        progress.stage_start("gtfs")
        recs: list[dict[str, Any]] = []
        items = (("td_gtfs_en", "gtfs_en"), ("td_gtfs_tc", "gtfs_tc"))
        for idx, (sid, sub) in enumerate(items, 1):
            rec = fetcher.fetch_one(sid, f"raw/{sid}.zip", use_cache=use_cache, abort_event=abort_event)
            recs.append(rec)
            host = (urllib.parse.urlparse(rec["url"]).hostname or "").lower()
            progress.tick(sid, host, idx, len(items))
            zip_bytes = fetcher._safe_resolve_path(rec["file"]).read_bytes()
            safe_unzip_gtfs(zip_bytes, snap_dir / sub)
        progress.stage_done("gtfs", len(recs))
        return recs

    def _stage_td_routes_fares_xml() -> list[dict[str, Any]]:
        progress.stage_start("td_routes_fares_xml")
        recs: list[dict[str, Any]] = []
        items = (
            ("td_route_bus_xml", "ROUTE_BUS.xml"),
            ("td_route_gmb_xml", "ROUTE_GMB.xml"),
            ("td_route_ferry_xml", "ROUTE_FERRY.xml"),
            ("td_route_tram_xml", "ROUTE_TRAM.xml"),
        )
        for idx, (sid, fname) in enumerate(items, 1):
            rec = fetcher.fetch_one(
                sid,
                f"snapshots/td_routes_fares_xml/{fname}",
                use_cache=use_cache,
                abort_event=abort_event,
            )
            recs.append(rec)
            host = (urllib.parse.urlparse(rec["url"]).hostname or "").lower()
            progress.tick(sid, host, idx, len(items))
        progress.stage_done("td_routes_fares_xml", len(recs))
        return recs

    def _stage_kmb() -> list[dict[str, Any]]:
        nonlocal kmb_fallback_meta
        progress.stage_start("kmb")
        recs: list[dict[str, Any]] = []
        kmb_route_rec = fetcher.fetch_one("kmb_route", "snapshots/kmb/routes.json", use_cache=use_cache, abort_event=abort_event)
        recs.append(kmb_route_rec)
        kmb_stop_rec = fetcher.fetch_one("kmb_stop", "snapshots/kmb/stops.json", use_cache=use_cache, abort_event=abort_event)
        recs.append(kmb_stop_rec)
        try:
            kmb_rs_rec = fetcher.fetch_one("kmb_route_stop", "snapshots/kmb/route_stops.json", use_cache=use_cache, abort_event=abort_event)
            recs.append(kmb_rs_rec)
        except FetchError as exc:
            if abort_event.is_set() or "http_403" not in str(exc):
                raise
            kmb_routes_raw = _read_json_rel(fetcher, kmb_route_rec["file"]).get("data", [])
            kmb_rs_combined: list[dict[str, Any]] = []
            kmb_rs_quarantined: list[dict[str, Any]] = []
            kmb_rs_routes_ok = 0
            total_kmb = len(kmb_routes_raw) if isinstance(kmb_routes_raw, list) else 0
            for idx, r in enumerate(kmb_routes_raw if isinstance(kmb_routes_raw, list) else [], 1):
                rcode = str(r.get("route", "")).strip().upper()
                bound = str(r.get("bound", "")).strip().upper()
                svc = str(r.get("service_type", "")).strip()
                direction = "outbound" if bound == "O" else "inbound" if bound == "I" else ""
                if not rcode or not direction or not svc.isdigit():
                    kmb_rs_quarantined.append({
                        "route": rcode,
                        "bound": bound,
                        "service_type": svc,
                        "reason": "invalid_kmb_route_key",
                    })
                    continue
                r_q = urllib.parse.quote(rcode, safe="")
                s_q = urllib.parse.quote(svc, safe="")
                rs_rec = fetcher.fetch_one(
                    "kmb_route_stop",
                    f"raw/kmb_rs/{r_q}_{bound}_{s_q}.json",
                    url_override=f"https://data.etabus.gov.hk/v1/transport/kmb/route-stop/{r_q}/{direction}/{s_q}",
                    cache_key=f"kmb_route_stop:{r_q}:{bound}:{s_q}",
                    use_cache=use_cache,
                    abort_event=abort_event,
                )
                recs.append(rs_rec)
                progress.tick("kmb_route_stop", "data.etabus.gov.hk", idx, total_kmb)
                rs_rows = _read_json_rel(fetcher, rs_rec["file"]).get("data", [])
                if isinstance(rs_rows, list):
                    kmb_rs_combined.extend(rs_rows)
                kmb_rs_routes_ok += 1
            rs_bytes = (json.dumps({"type": "RouteStopList", "data": kmb_rs_combined}, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
            rs_dst = fetcher._safe_resolve_path("snapshots/kmb/route_stops.json")
            _write_bytes_atomic(rs_dst, rs_bytes)
            fb_meta: dict[str, Any] = {
                "kmb_route_stop_fallback": True,
                "kmb_route_stop_fallback_routes": kmb_rs_routes_ok,
                "kmb_route_stop_quarantined_count": len(kmb_rs_quarantined),
            }
            if kmb_rs_quarantined:
                _write_json_atomic(fetcher.out_dir / "raw" / "kmb_route_stop_quarantined.json", kmb_rs_quarantined)
                fb_meta["kmb_route_stop_quarantined"] = kmb_rs_quarantined
            with meta_lock:
                kmb_fallback_meta = fb_meta
        progress.stage_done("kmb", len(recs))
        return recs

    def _stage_ctb() -> list[dict[str, Any]]:
        progress.stage_start("ctb")
        recs: list[dict[str, Any]] = []
        ctb_route_rec = fetcher.fetch_one("ctb_route", "raw/ctb_routes.json", use_cache=use_cache, abort_event=abort_event)
        recs.append(ctb_route_rec)
        ctb_routes_raw = _read_json_rel(fetcher, ctb_route_rec["file"]).get("data", [])
        ctb_route_entries: list[dict[str, Any]] = []
        ctb_route_stops: list[dict[str, Any]] = []
        ctb_stop_ids: set[str] = set()
        rs_total = len(ctb_routes_raw) * 2
        rs_done = 0
        for r in ctb_routes_raw:
            rcode = str(r.get("route", "")).strip().upper()
            if not rcode:
                continue
            for direction, bound_code in (("outbound", "O"), ("inbound", "I")):
                rs_rec = fetcher.fetch_one(
                    "ctb_route_stop",
                    f"raw/ctb_rs/{rcode}_{bound_code}.json",
                    url_override=f"https://rt.data.gov.hk/v2/transport/citybus/route-stop/CTB/{urllib.parse.quote(rcode, safe='')}/{direction}",
                    cache_key=f"ctb_route_stop:{rcode}:{direction}",
                    use_cache=use_cache,
                    abort_event=abort_event,
                )
                recs.append(rs_rec)
                rs_done += 1
                progress.tick("ctb_route_stop", "rt.data.gov.hk", rs_done, rs_total)
                rs_data = _read_json_rel(fetcher, rs_rec["file"]).get("data", [])
                if rs_data:
                    ctb_route_entries.append({
                        **r,
                        "co": "CTB",
                        "route": rcode,
                        "bound": r.get("bound") or bound_code,
                    })
                    for row in rs_data:
                        ctb_route_stops.append(row)
                        sid_val = str(row.get("stop", "")).strip()
                        if sid_val:
                            ctb_stop_ids.add(sid_val)
        ctb_stops: list[dict[str, Any]] = []
        sorted_stops = sorted(ctb_stop_ids)
        for idx, sid_val in enumerate(sorted_stops, 1):
            s_rec = fetcher.fetch_one(
                "ctb_stop",
                f"raw/ctb_stop/{sid_val}.json",
                url_override=f"https://rt.data.gov.hk/v2/transport/citybus/stop/{urllib.parse.quote(sid_val, safe='')}",
                cache_key=f"ctb_stop:{sid_val}",
                use_cache=use_cache,
                abort_event=abort_event,
            )
            recs.append(s_rec)
            progress.tick("ctb_stop", "rt.data.gov.hk", idx, len(sorted_stops))
            s_payload = _read_json_rel(fetcher, s_rec["file"]).get("data")
            if isinstance(s_payload, dict) and s_payload:
                ctb_stops.append(s_payload)
        _write_json_atomic(snap_dir / "ctb" / "routes.json", {"type": "RouteList", "version": "2.0", "data": ctb_route_entries})
        _write_json_atomic(snap_dir / "ctb" / "route_stops.json", {"type": "RouteStop", "version": "2.0", "data": ctb_route_stops})
        _write_json_atomic(snap_dir / "ctb" / "stops.json", {"type": "StopList", "version": "2.0", "data": ctb_stops})
        progress.stage_done("ctb", len(recs))
        return recs

    def _strip_parens(text: str) -> str:
        out: list[str] = []
        depth = 0
        for ch in text:
            if ch == "(":
                depth += 1
            elif ch == ")":
                if depth > 0:
                    depth -= 1
            elif depth == 0:
                out.append(ch)
        return " ".join("".join(out).lower().split())

    def _split_nlb_endpoints(name: str) -> tuple[str, str]:
        if ">" in name:
            a, b = name.split(">", 1)
            return _strip_parens(a), _strip_parens(b)
        return _strip_parens(name), ""

    def _normalize_live_nlb_routes(raw_routes: list[dict[str, Any]]) -> list[dict[str, Any]]:
        by_code: dict[str, list[dict[str, Any]]] = {}
        for r in raw_routes:
            code = str(r.get("routeNo", "")).strip().upper()
            if not code:
                continue
            by_code.setdefault(code, []).append(r)

        normalized: list[dict[str, Any]] = []
        for code in sorted(by_code):
            items = sorted(
                by_code[code],
                key=lambda x: (
                    int(str(x.get("routeId", ""))) if str(x.get("routeId", "")).strip().isdigit() else 0,
                    str(x.get("routeId", "")).strip(),
                ),
            )
            anchor_pair = _split_nlb_endpoints(str(items[0].get("routeName_e", "")))
            primary_taken: set[str] = set()
            for idx, r in enumerate(items):
                rec = dict(r)
                explicit_bound = str(r.get("bound") if r.get("bound") is not None else "").strip().upper()
                if explicit_bound in ("O", "I"):
                    bound = explicit_bound
                elif idx == 0:
                    bound = "O"
                else:
                    pair = _split_nlb_endpoints(str(r.get("routeName_e", "")))
                    rev = (pair[1], pair[0])
                    if anchor_pair[0] and anchor_pair[1] and pair == anchor_pair:
                        bound = "O"
                    elif anchor_pair[0] and anchor_pair[1] and rev == anchor_pair:
                        bound = "I"
                    else:
                        bound = "I" if len(items) == 2 and idx == 1 else "O"
                rec["bound"] = bound
                rid_s = str(r.get("routeId", "")).strip()
                if bound not in primary_taken:
                    rec["svc_type"] = str(r.get("svc_type") or "1").strip() or "1"
                    primary_taken.add(bound)
                else:
                    rec["svc_type"] = str(r.get("svc_type") or rid_s or "1").strip() or "1"
                normalized.append(rec)
        return normalized

    def _stage_nlb() -> list[dict[str, Any]]:
        progress.stage_start("nlb")
        recs: list[dict[str, Any]] = []
        nlb_route_rec = fetcher.fetch_one("nlb_route", "raw/nlb_routes.json", use_cache=use_cache, abort_event=abort_event)
        recs.append(nlb_route_rec)
        nlb_routes_raw = _read_json_rel(fetcher, nlb_route_rec["file"]).get("routes", [])
        nlb_routes_norm = _normalize_live_nlb_routes(nlb_routes_raw if isinstance(nlb_routes_raw, list) else [])
        _write_json_atomic(snap_dir / "nlb" / "routes.json", {"routes": nlb_routes_norm})
        nlb_route_stops: dict[str, list[dict[str, Any]]] = {}
        for idx, r in enumerate(nlb_routes_norm, 1):
            rid = str(r.get("routeId", "")).strip()
            if not rid:
                continue
            ns_rec = fetcher.fetch_one(
                "nlb_stop",
                f"raw/nlb_stop/{rid}.json",
                url_override=f"https://rt.data.gov.hk/v2/transport/nlb/stop.php?action=list&routeId={urllib.parse.quote(rid, safe='')}",
                cache_key=f"nlb_stop:{rid}",
                use_cache=use_cache,
                abort_event=abort_event,
            )
            recs.append(ns_rec)
            progress.tick("nlb_stop", "rt.data.gov.hk", idx, len(nlb_routes_norm))
            raw_stops = _read_json_rel(fetcher, ns_rec["file"]).get("stops", [])
            norm_stops: list[dict[str, Any]] = []
            for seq_idx, s in enumerate(raw_stops if isinstance(raw_stops, list) else [], 1):
                if isinstance(s, dict):
                    s_copy = dict(s)
                    if "seq" not in s_copy or s_copy["seq"] is None:
                        s_copy["seq"] = seq_idx
                    norm_stops.append(s_copy)
            nlb_route_stops[rid] = norm_stops
        _write_json_atomic(snap_dir / "nlb" / "stops.json", {"routeStops": nlb_route_stops})
        progress.stage_done("nlb", len(recs))
        return recs

    def _stage_gmb() -> list[dict[str, Any]]:
        nonlocal gmb_quarantined, gmb_stop_sync_meta
        progress.stage_start("gmb")
        recs: list[dict[str, Any]] = []
        gmb_route_rec = fetcher.fetch_one("gmb_route", "raw/gmb_routes.json", use_cache=use_cache, abort_event=abort_event)
        recs.append(gmb_route_rec)
        gmb_raw_data = _read_json_rel(fetcher, gmb_route_rec["file"]).get("data", {})
        gmb_route_pairs: list[tuple[str, str]] = []
        if isinstance(gmb_raw_data, dict) and isinstance(gmb_raw_data.get("routes"), dict):
            for reg, codes in sorted(gmb_raw_data["routes"].items()):
                for code in codes:
                    gmb_route_pairs.append((str(reg).upper(), str(code).upper()))
        elif isinstance(gmb_raw_data, list):
            for item in gmb_raw_data:
                gmb_route_pairs.append((str(item.get("region", "")).upper(), str(item.get("route_code", "")).upper()))
        gmb_routes_norm = [{"region": reg, "route_code": code} for reg, code in gmb_route_pairs if reg and code]
        gmb_details: list[dict[str, Any]] = []
        gmb_route_stops: list[dict[str, Any]] = []
        gmb_stop_ids: set[str] = set()
        gmb_rs_names: dict[str, tuple[str, str]] = {}
        local_quarantined: list[dict[str, Any]] = []

        def _record_rs_stop_name(rs_row: dict[str, Any], sid_str: str) -> None:
            ntc = str(rs_row.get("name_tc") or "").strip()
            nen = str(rs_row.get("name_en") or "").strip()
            if (ntc or nen) and sid_str not in gmb_rs_names:
                gmb_rs_names[sid_str] = (ntc, nen)

        for idx, r_item in enumerate(gmb_routes_norm, 1):
            reg, code = r_item["region"], r_item["route_code"]
            d_rec = fetcher.fetch_one(
                "gmb_route_detail",
                f"raw/gmb_detail/{urllib.parse.quote(reg, safe='')}_{urllib.parse.quote(code, safe='')}.json",
                url_override=f"https://data.etagmb.gov.hk/route/{urllib.parse.quote(reg, safe='')}/{urllib.parse.quote(code, safe='')}",
                cache_key=f"gmb_route_detail:{reg}:{code}",
                use_cache=use_cache,
                abort_event=abort_event,
            )
            recs.append(d_rec)
            progress.tick("gmb_route_detail", "data.etagmb.gov.hk", idx, len(gmb_routes_norm))
            d_data = _read_json_rel(fetcher, d_rec["file"]).get("data", [])
            for d in d_data if isinstance(d_data, list) else []:
                raw_rid = d.get("route_id")
                rid_int = _parse_positive_int(raw_rid)
                dirs = d.get("directions")
                if isinstance(dirs, list):
                    for dr in dirs:
                        raw_rseq = dr.get("route_seq")
                        rseq_int = _parse_positive_int(raw_rseq)
                        if rid_int is None or rseq_int is None:
                            local_quarantined.append({
                                "region": reg,
                                "route_code": code,
                                "route_id": raw_rid,
                                "route_seq": raw_rseq,
                                "reason": "invalid_gmb_route_id_or_seq",
                            })
                            continue
                        rid_q = urllib.parse.quote(str(rid_int), safe="")
                        rseq_q = urllib.parse.quote(str(rseq_int), safe="")
                        gmb_details.append({
                            "route_id": rid_int,
                            "region": reg,
                            "route_code": code,
                            "route_seq": rseq_int,
                            "orig_tc": dr.get("orig_tc", ""),
                            "orig_en": dr.get("orig_en", ""),
                            "dest_tc": dr.get("dest_tc", ""),
                            "dest_en": dr.get("dest_en", ""),
                        })
                        rs_rec = fetcher.fetch_one(
                            "gmb_route_stop",
                            f"raw/gmb_rs/{rid_q}_{rseq_q}.json",
                            url_override=f"https://data.etagmb.gov.hk/route-stop/{rid_q}/{rseq_q}",
                            cache_key=f"gmb_route_stop:{rid_q}:{rseq_q}",
                            use_cache=use_cache,
                            abort_event=abort_event,
                        )
                        recs.append(rs_rec)
                        rs_list = _read_json_rel(fetcher, rs_rec["file"]).get("data", {}).get("route_stops", [])
                        for rs in rs_list:
                            gmb_route_stops.append({
                                "route_id": rid_int,
                                "region": reg,
                                "route_code": code,
                                "route_seq": rseq_int,
                                "stop_seq": rs.get("stop_seq"),
                                "stop_id": rs.get("stop_id"),
                            })
                            if rs.get("stop_id") is not None:
                                sid_s = str(rs["stop_id"]).strip()
                                if sid_s:
                                    gmb_stop_ids.add(sid_s)
                                    _record_rs_stop_name(rs, sid_s)
                else:
                    raw_rseq = d.get("route_seq")
                    rseq_int = _parse_positive_int(raw_rseq)
                    if rid_int is None or rseq_int is None:
                        local_quarantined.append({
                            "region": reg,
                            "route_code": code,
                            "route_id": raw_rid,
                            "route_seq": raw_rseq,
                            "reason": "invalid_gmb_route_id_or_seq",
                        })
                        continue
                    rid_q = urllib.parse.quote(str(rid_int), safe="")
                    rseq_q = urllib.parse.quote(str(rseq_int), safe="")
                    gmb_details.append({**d, "route_id": rid_int, "route_seq": rseq_int})
                    rs_rec = fetcher.fetch_one(
                        "gmb_route_stop",
                        f"raw/gmb_rs/{rid_q}_{rseq_q}.json",
                        url_override=f"https://data.etagmb.gov.hk/route-stop/{rid_q}/{rseq_q}",
                        cache_key=f"gmb_route_stop:{rid_q}:{rseq_q}",
                        use_cache=use_cache,
                        abort_event=abort_event,
                    )
                    recs.append(rs_rec)
                    rs_payload = _read_json_rel(fetcher, rs_rec["file"]).get("data", {})
                    rs_list = rs_payload.get("route_stops", []) if isinstance(rs_payload, dict) else rs_payload
                    for rs in rs_list:
                        gmb_route_stops.append({
                            "route_id": rid_int,
                            "region": reg,
                            "route_code": code,
                            "route_seq": rseq_int,
                            "stop_seq": rs.get("stop_seq"),
                            "stop_id": rs.get("stop_id"),
                        })
                        if rs.get("stop_id") is not None:
                            sid_s = str(rs["stop_id"]).strip()
                            if sid_s:
                                gmb_stop_ids.add(sid_s)
                                _record_rs_stop_name(rs, sid_s)

        # Incremental GMB stop resolution: verified seed + decoupled long-TTL cache
        # + missing-only fail-closed fetch + bounded oldest-first rotating refresh.
        cache_stops = load_gmb_stop_cache(eff_gmb_cache_dir) if use_cache else {}
        known_stops: dict[str, dict[str, Any]] = {sid: dict(val) for sid, val in gmb_seed_stops.items()}
        for sid, c_entry in cache_stops.items():
            existing = known_stops.get(sid)
            if existing is None:
                known_stops[sid] = dict(c_entry)
            else:
                c_ts = _parse_utc_iso(c_entry.get("fetched_at"))
                e_ts = _parse_utc_iso(existing.get("fetched_at"))
                if c_ts is not None and (e_ts is None or c_ts > e_ts):
                    known_stops[sid] = dict(c_entry)

        now_utc = fetcher.wall_clock()
        epoch_utc = datetime(1970, 1, 1, tzinfo=timezone.utc)

        def _entry_is_stale(entry: dict[str, Any]) -> bool:
            ts = _parse_utc_iso(entry.get("fetched_at"))
            if ts is None:
                return True
            return (now_utc - ts).total_seconds() > eff_gmb_ttl_sec

        def _fetch_live_gmb_stop(sid_val: str, existing: dict[str, Any] | None = None) -> tuple[dict[str, Any], dict[str, Any]]:
            gs_rec = fetcher.fetch_one(
                "gmb_stop",
                f"raw/gmb_stop/{urllib.parse.quote(sid_val, safe='')}.json",
                url_override=f"https://data.etagmb.gov.hk/stop/{urllib.parse.quote(sid_val, safe='')}",
                cache_key=f"gmb_stop:{sid_val}",
                use_cache=False,
                abort_event=abort_event,
            )
            gs_data = _read_json_rel(fetcher, gs_rec["file"]).get("data", {})
            coords = (gs_data.get("coordinates") or {}).get("wgs84") or {}
            lat = gs_data.get("lat", coords.get("latitude"))
            lon = gs_data.get("lon", gs_data.get("long", coords.get("longitude")))
            rs_tc, rs_en = gmb_rs_names.get(sid_val, ("", ""))
            ex_tc = (existing or {}).get("name_tc", "")
            ex_en = (existing or {}).get("name_en", "")
            name_tc = str(gs_data.get("name_tc") or "").strip() or rs_tc or ex_tc
            name_en = str(gs_data.get("name_en") or "").strip() or rs_en or ex_en
            entry = {
                "name_tc": name_tc,
                "name_en": name_en,
                "lat": lat,
                "lon": lon,
                "fetched_at": gs_rec["fetched_at"],
            }
            return gs_rec, entry

        sorted_gmb_stops = sorted(gmb_stop_ids)
        missing_ids = [sid for sid in sorted_gmb_stops if sid not in known_stops]
        present_ids = [sid for sid in sorted_gmb_stops if sid in known_stops]

        # 1. Fetch ALL missing/new stops (FAIL-CLOSED).
        missing_fetched = 0
        cache_dirty = False
        for idx, sid_val in enumerate(missing_ids, 1):
            gs_rec, entry = _fetch_live_gmb_stop(sid_val)
            recs.append(gs_rec)
            missing_fetched += 1
            progress.tick("gmb_stop_missing", "data.etagmb.gov.hk", idx, len(missing_ids))
            known_stops[sid_val] = entry
            clean_entry, clean_err = _validate_gmb_stop_entry(sid_val, entry)
            if clean_err is None and clean_entry is not None:
                cache_stops[sid_val] = clean_entry
                cache_dirty = True

        # 2. Rotating refresh of oldest present stops (expired >30d prioritized first, capped at <= gmb_refresh_limit).
        def _refresh_sort_key(sid_val: str) -> tuple[int, datetime, str]:
            entry = known_stops[sid_val]
            stale_flag = 0 if _entry_is_stale(entry) else 1
            ts = _parse_utc_iso(entry.get("fetched_at")) or epoch_utc
            return (stale_flag, ts, sid_val)

        refresh_candidates = sorted(present_ids, key=_refresh_sort_key)
        refresh_ids = refresh_candidates[:eff_gmb_refresh_limit] if eff_gmb_refresh_limit > 0 else []

        refresh_attempted = 0
        refresh_succeeded = 0
        refresh_failed = 0
        for idx, sid_val in enumerate(refresh_ids, 1):
            if abort_event.is_set():
                raise FetchError("Aborted during gmb_stop rotating refresh")
            refresh_attempted += 1
            existing = known_stops[sid_val]
            try:
                gs_rec, entry = _fetch_live_gmb_stop(sid_val, existing=existing)
                clean_entry, clean_err = _validate_gmb_stop_entry(sid_val, entry)
                if clean_err is not None or clean_entry is None:
                    raise FetchError(f"Invalid refreshed gmb_stop {sid_val}: {clean_err}")
                recs.append(gs_rec)
                known_stops[sid_val] = clean_entry
                cache_stops[sid_val] = clean_entry
                cache_dirty = True
                refresh_succeeded += 1
                progress.tick("gmb_stop_refresh", "data.etagmb.gov.hk", idx, len(refresh_ids))
            except FetchError as exc:
                if abort_event.is_set():
                    raise
                refresh_failed += 1
                progress._log_fn(
                    f"[fetch_live] gmb_stop refresh_failed stop_id={sid_val} keeping_existing=true err={exc}"
                )

        if cache_dirty:
            save_gmb_stop_cache(eff_gmb_cache_dir, cache_stops, ttl_sec=eff_gmb_ttl_sec)

        stale_used_count = 0
        gmb_stops: list[dict[str, Any]] = []
        for sid_val in sorted_gmb_stops:
            entry = known_stops[sid_val]
            if _entry_is_stale(entry):
                stale_used_count += 1
            gmb_stops.append({
                "stop_id": int(sid_val) if sid_val.isdigit() else sid_val,
                "name_tc": entry.get("name_tc", ""),
                "name_en": entry.get("name_en", ""),
                "lat": entry.get("lat"),
                "lon": entry.get("lon"),
            })

        sync_summary = {
            "seed_enabled": gmb_seed_path is not None,
            "seed_stop_count": len(gmb_seed_stops),
            "seed_gz_sha256": (gmb_seed_meta or {}).get("gz_sha256"),
            "cache_loaded_count": len(cache_stops),
            "route_stop_unique_count": len(sorted_gmb_stops),
            "present_hit_count": len(present_ids),
            "missing_fetched_count": missing_fetched,
            "refresh_limit": eff_gmb_refresh_limit,
            "refresh_attempted_count": refresh_attempted,
            "refresh_succeeded_count": refresh_succeeded,
            "refresh_failed_count": refresh_failed,
            "stale_used_count": stale_used_count,
            "stop_ttl_sec": int(eff_gmb_ttl_sec),
        }
        progress._log_fn(
            f"[fetch_live] gmb_stop sync total={len(sorted_gmb_stops)} present_hits={len(present_ids)} "
            f"missing_fetched={missing_fetched} refresh_ok={refresh_succeeded}/{refresh_attempted} "
            f"refresh_failed={refresh_failed} stale_used={stale_used_count}"
        )

        _write_json_atomic(snap_dir / "gmb" / "routes.json", {"type": "GMBRouteList", "data": gmb_routes_norm})
        _write_json_atomic(snap_dir / "gmb" / "route_details.json", {"type": "GMBRouteDetail", "data": gmb_details})
        _write_json_atomic(snap_dir / "gmb" / "route_stops.json", {"type": "GMBRouteStop", "data": gmb_route_stops})
        _write_json_atomic(snap_dir / "gmb" / "stops.json", {"type": "GMBStop", "data": gmb_stops})
        with meta_lock:
            gmb_quarantined = local_quarantined
            gmb_stop_sync_meta = sync_summary
        progress.stage_done("gmb", len(recs))
        return recs

    def _stage_mtr_x4() -> list[dict[str, Any]]:
        progress.stage_start("mtr_x4")
        recs: list[dict[str, Any]] = []
        csv_items = (
            ("mtr_lines_and_stations", "mtr_lines_and_stations.csv"),
            ("mtr_lines_fares", "mtr_lines_fares.csv"),
            ("lrt_routes_and_stops", "lrt_routes_and_stops.csv"),
            ("lrt_fares", "lrt_fares.csv"),
            ("mtr_bus_routes", "mtr_bus_routes.csv"),
            ("mtr_bus_stops", "mtr_bus_stops.csv"),
        )
        for idx, (sid, fname) in enumerate(csv_items, 1):
            rec = fetcher.fetch_one(sid, f"snapshots/mtr_x4/{fname}", use_cache=use_cache, abort_event=abort_event)
            recs.append(rec)
            progress.tick(sid, "opendata.mtr.com.hk", idx, len(csv_items))

        progress.stage_done("mtr_x4", len(recs))
        return recs

    bbi_fetch_meta: dict[str, Any] = {}

    def _stage_bbi() -> list[dict[str, Any]]:
        nonlocal bbi_fetch_meta
        progress.stage_start("bbi")
        recs, bbi_summary = fetch_live_bbi_snapshots(
            fetcher,
            use_cache=use_cache,
            abort_event=abort_event,
        )
        with meta_lock:
            bbi_fetch_meta = bbi_summary
        progress.stage_done("bbi", len(recs))
        return recs

    # Fixed stage order ensures deterministic raw_manifest.json ordering across runs.
    stages: list[tuple[str, Callable[[], list[dict[str, Any]]]]] = [
        ("gtfs", _stage_gtfs),
        ("td_routes_fares_xml", _stage_td_routes_fares_xml),
        ("kmb", _stage_kmb),
        ("ctb", _stage_ctb),
        ("nlb", _stage_nlb),
        ("gmb", _stage_gmb),
        ("mtr_x4", _stage_mtr_x4),
        ("bbi", _stage_bbi),
    ]
    stage_records: dict[str, list[dict[str, Any]]] = {}
    pool_workers = min(workers, len(stages))
    first_exc: BaseException | None = None
    with concurrent.futures.ThreadPoolExecutor(max_workers=pool_workers) as ex:
        fut_to_name = {ex.submit(fn): name for name, fn in stages}
        for fut in concurrent.futures.as_completed(fut_to_name):
            name = fut_to_name[fut]
            try:
                stage_records[name] = fut.result()
            except BaseException as exc:
                if first_exc is None:
                    first_exc = exc
                    abort_event.set()
                    for other in fut_to_name:
                        other.cancel()
    if first_exc is not None:
        raise first_exc

    records: list[dict[str, Any]] = []
    for name, _ in stages:
        records.extend(stage_records[name])

    extra: dict[str, Any] = dict(kmb_fallback_meta)
    if bbi_fetch_meta:
        extra["bbi_fetch_summary"] = bbi_fetch_meta
    if gmb_stop_sync_meta:
        extra["gmb_stop_sync"] = gmb_stop_sync_meta
    if gmb_quarantined:
        _write_json_atomic(fetcher.out_dir / "raw" / "gmb_quarantined.json", gmb_quarantined)
        extra["gmb_quarantined_count"] = len(gmb_quarantined)
        extra["gmb_quarantined"] = gmb_quarantined
    manifest = fetcher.write_raw_manifest(records, extra=extra or None)
    progress.summary(manifest["file_count"], manifest["stats"])
    return manifest


def fetch_live_bbi_snapshots(
    fetcher: LiveFetcher,
    *,
    use_cache: bool = True,
    abort_event: threading.Event | None = None,
    ctb_scheme_ids: tuple[int, ...] = CTB_BBI_SCHEME_IDS,
    hkbus_titles: tuple[str, ...] = HKBUS_FANDOM_BBI_TITLES,
    hkrail_titles: tuple[str, ...] = HKRAIL_FANDOM_BBI_TITLES,
) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    """Fetch isolated B_bbi_exception sources into snapshots/bbi/ (fail-closed).

    Writes the exact snapshot layout expected by pipeline.etl.bbi.load_bbi_to_sqlite:
      - kmb_bbi_f1.json
      - kmb_bbi_b1.json
      - ctb_bbi_en.json
      - fandom_bbi.json
      - hkrail_fandom_bbi.json
    """
    snap_bbi_dir = fetcher.out_dir / "snapshots" / "bbi"
    snap_bbi_dir.mkdir(parents=True, exist_ok=True)
    recs: list[dict[str, Any]] = []
    source_summary: dict[str, Any] = {}
    fetched_at = fetcher.wall_clock().isoformat().replace("+00:00", "Z")

    # 1. KMB F1 (outbound) and B1 (inbound)
    for sid, fname in (
        ("kmb_bbi_f1", "kmb_bbi_f1.json"),
        ("kmb_bbi_b1", "kmb_bbi_b1.json"),
    ):
        rec = fetcher.fetch_one(
            sid,
            f"snapshots/bbi/{fname}",
            use_cache=use_cache,
            abort_event=abort_event,
            allow_bbi_exception=True,
        )
        raw = _read_json_rel(fetcher, rec["file"], str(rec.get("content_type") or ""))
        if not isinstance(raw, (dict, list)) or not raw:
            raise FetchError(f"Empty or invalid KMB BBI payload for {sid}")
        recs.append(rec)
        source_summary[sid] = {
            "url": rec["url"],
            "file": f"snapshots/bbi/{fname}",
            "sha256": rec["sha256"],
            "size_bytes": rec["size_bytes"],
            "fetched_at": rec["fetched_at"],
            "record_count": len(raw),
        }

    # 2. CTB BBI schemes: probe full scheme ID range (preferring TC Chinese stop names, fallback EN).
    ctb_meta = require_bbi_exception_source("ctb_bbi_en", fetcher.register_path)
    ctb_en_tmpl = str(ctb_meta["url"])
    ctb_tc_tmpl = ctb_en_tmpl.replace("/scheme/en/", "/scheme/tc/")
    ctb_schemes: list[dict[str, Any]] = []
    ctb_entry_total = 0
    ctb_succeeded_ids: list[int] = []
    for scheme_id in ctb_scheme_ids:
        is_required = scheme_id in CTB_BBI_REQUIRED_SCHEME_IDS
        entries: Any = None
        used_rec: dict[str, Any] | None = None
        for lang, tmpl in (("tc", ctb_tc_tmpl), ("en", ctb_en_tmpl)):
            sch_url = tmpl.replace("{scheme_id}", str(scheme_id))
            try:
                rec = fetcher.fetch_one(
                    "ctb_bbi_en",
                    f"raw/bbi/ctb_scheme_{lang}_{scheme_id}.json",
                    url_override=sch_url,
                    use_cache=use_cache,
                    abort_event=abort_event,
                    allow_bbi_exception=True,
                )
                raw_payload = _read_json_rel(fetcher, rec["file"], str(rec.get("content_type") or ""))
                cand_entries = (
                    raw_payload.get("data") or raw_payload.get("entries") or []
                    if isinstance(raw_payload, dict)
                    else raw_payload
                )
                if isinstance(cand_entries, list) and cand_entries:
                    entries = cand_entries
                    used_rec = rec
                    break
            except Exception:
                continue
        if not isinstance(entries, list) or not entries or used_rec is None:
            if is_required:
                raise FetchError(f"Empty or invalid required CTB BBI scheme payload for scheme_id={scheme_id}")
            continue
        ctb_schemes.append({"scheme_id": f"CTB:{scheme_id}", "entries": entries})
        ctb_succeeded_ids.append(scheme_id)
        ctb_entry_total += len(entries)
        recs.append(used_rec)
    ctb_out = snap_bbi_dir / "ctb_bbi_en.json"
    _write_json_atomic(ctb_out, ctb_schemes)
    source_summary["ctb_bbi_en"] = {
        "scheme_ids": ctb_succeeded_ids,
        "file": "snapshots/bbi/ctb_bbi_en.json",
        "sha256": _sha256_file(ctb_out),
        "size_bytes": ctb_out.stat().st_size,
        "fetched_at": fetched_at,
        "scheme_count": len(ctb_schemes),
        "entry_count": ctb_entry_total,
    }

    # 3. Fandom MediaWiki API (hkbus & hkrail CC BY-SA gap-fillers)
    for sid, titles, out_name in (
        ("hkbus_fandom_bbi", hkbus_titles, "fandom_bbi.json"),
        ("hkrail_fandom_bbi", hkrail_titles, "hkrail_fandom_bbi.json"),
    ):
        meta = require_bbi_exception_source(sid, fetcher.register_path)
        api_base = str(meta["url"])
        params = urllib.parse.urlencode({
            "action": "query",
            "prop": "revisions",
            "rvprop": "ids|content|timestamp",
            "rvslots": "main",
            "titles": "|".join(titles),
            "format": "json",
            "formatversion": "2",
        })
        api_url = f"{api_base}?{params}"
        rec = fetcher.fetch_one(
            sid,
            f"raw/bbi/{sid}.api.json",
            url_override=api_url,
            use_cache=use_cache,
            abort_event=abort_event,
            allow_bbi_exception=True,
        )
        payload = _read_json_rel(fetcher, rec["file"], str(rec.get("content_type") or ""))
        if not isinstance(payload, dict):
            raise FetchError(f"Invalid MediaWiki API JSON for {sid}")
        api_pages = (payload.get("query") or {}).get("pages") or []
        by_title = {str(p.get("title") or ""): p for p in api_pages if isinstance(p, dict)}
        out_pages: list[dict[str, Any]] = []
        wiki_base = api_base.rsplit("/api.php", 1)[0]
        optional_titles = {"城門隧道轉車站", "港鐵巴士"}
        for title in titles:
            pg = by_title.get(title)
            if not pg or pg.get("missing"):
                if title in optional_titles:
                    continue
                raise FetchError(f"Missing Fandom BBI wiki page '{title}' from {sid}")
            revs = pg.get("revisions") or []
            rev = revs[0] if revs and isinstance(revs[0], dict) else {}
            wikitext = ((rev.get("slots") or {}).get("main") or {}).get("content")
            if not isinstance(wikitext, str) or not wikitext.strip():
                raise FetchError(f"Empty wikitext for Fandom BBI wiki page '{title}' from {sid}")
            revid = str(rev.get("revid") or "")
            if not revid:
                raise FetchError(f"Missing revid for Fandom BBI wiki page '{title}' from {sid}")
            out_pages.append({
                "title": title,
                "revid": revid,
                "timestamp": str(rev.get("timestamp") or ""),
                "url": f"{wiki_base}/wiki/{urllib.parse.quote(title, safe='/:')}?oldid={revid}",
                "wikitext": wikitext,
            })
        out_path = snap_bbi_dir / out_name
        _write_json_atomic(out_path, {
            "license": BBI_FANDOM_LICENSE,
            "license_url": BBI_FANDOM_LICENSE_URL,
            "fetched_at": fetched_at,
            "pages": out_pages,
        })
        recs.append(rec)
        source_summary[sid] = {
            "url": api_base,
            "file": f"snapshots/bbi/{out_name}",
            "sha256": _sha256_file(out_path),
            "size_bytes": out_path.stat().st_size,
            "fetched_at": fetched_at,
            "page_count": len(out_pages),
            "pages": [{"title": p["title"], "revid": p["revid"], "timestamp": p["timestamp"]} for p in out_pages],
        }

    return recs, {
        "fetched_at": fetched_at,
        "snapshot_dir": str(snap_bbi_dir),
        "sources": source_summary,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Fetch all Tier-A live sources into ETL snapshot layout.")
    parser.add_argument("--out", required=True, type=Path, help="Output directory outside git repo.")
    parser.add_argument("--min-interval", type=float, default=DEFAULT_MIN_INTERVAL_SEC, help="Default per-host min spacing in seconds.")
    parser.add_argument("--max-workers", type=int, default=DEFAULT_MAX_WORKERS, help="Max concurrent workers across hosts (capped at 8).")
    parser.add_argument("--max-retries", type=int, default=DEFAULT_MAX_RETRIES, help="Max retries per request.")
    parser.add_argument("--igeocom-url", default=None, help="Optional direct LandsD iGeoCom GeoJSON URL (same host).")
    parser.add_argument("--no-cache", action="store_true", help="Disable resume cache.")
    parser.add_argument("--gmb-seed", type=Path, default=DEFAULT_GMB_SEED_PATH, help="Compact GMB stops seed (.json.gz).")
    parser.add_argument("--gmb-seed-meta", type=Path, default=None, help="Optional GMB stops seed metadata sidecar (.meta.json).")
    parser.add_argument("--gmb-stop-cache-dir", type=Path, default=None, help="Decoupled long-TTL GMB stop cache directory.")
    parser.add_argument("--gmb-refresh-limit", type=int, default=DEFAULT_GMB_REFRESH_LIMIT, help="Max oldest GMB stops to refresh per run.")
    parser.add_argument("--gmb-stop-ttl-days", type=float, default=30.0, help="GMB stop entry staleness TTL in days (default 30).")
    args = parser.parse_args(argv)

    fetcher = LiveFetcher(
        args.out,
        min_interval_sec=args.min_interval,
        max_retries=args.max_retries,
    )
    manifest = fetch_all_tier_a_snapshots(
        fetcher,
        igeocom_url=args.igeocom_url,
        use_cache=not args.no_cache,
        max_workers=args.max_workers,
        gmb_seed_path=args.gmb_seed,
        gmb_seed_meta_path=args.gmb_seed_meta,
        gmb_stop_cache_dir=args.gmb_stop_cache_dir,
        gmb_refresh_limit=args.gmb_refresh_limit,
        gmb_stop_ttl_sec=args.gmb_stop_ttl_days * 86400.0,
    )
    print(json.dumps({
        "file_count": manifest["file_count"],
        "stats": manifest["stats"],
        "gmb_stop_sync": manifest.get("gmb_stop_sync"),
        "bbi_fetch_summary": manifest.get("bbi_fetch_summary"),
        "snapshots_dir": str(args.out / "snapshots"),
    }, ensure_ascii=False, indent=2), flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
