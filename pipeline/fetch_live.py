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
import gzip
import hashlib
import io
import json
import os
import random
import stat
import tempfile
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

RETRYABLE_HTTP_STATUS = frozenset({403, 429, 500, 502, 503, 504})
MAX_GTFS_FILES = 100
MAX_GTFS_UNCOMPRESSED_BYTES = 250 * 1024 * 1024
MAX_DECOMPRESSED_BYTES = 250 * 1024 * 1024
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
        min_interval_sec: float = 1.0,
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
        self._start_time = self.clock()
        self.request_count = 0
        self.cache_hits = 0
        self.retry_count = 0
        self.bytes_fetched = 0

    def stats(self) -> dict[str, Any]:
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
                self.bytes_fetched += len(data)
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

            last_err = _format_http_error_diag(status, data, headers)
            if status in RETRYABLE_HTTP_STATUS and attempt < self.max_retries:
                retry_after = headers.get("retry-after")
                delay = self.backoff_base_sec * (2 ** attempt)
                # Bounded jitter (0..25% of base delay) to avoid thundering herd on 403/429/5xx
                if delay > 0:
                    delay += random.uniform(0.0, delay * 0.25)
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


def _read_json_rel(fetcher: LiveFetcher, rel_path: str) -> Any:
    path = fetcher._safe_resolve_path(rel_path)
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise FetchError(f"Invalid JSON in fetched snapshot '{rel_path}': {exc}") from exc


def fetch_all_tier_a_snapshots(
    fetcher: LiveFetcher,
    *,
    igeocom_url: str | None = None,
    use_cache: bool = True,
) -> dict[str, Any]:
    """Fetch all Tier-A sources and materialize exact snapshot layout for all 7 ETL loaders.

    Layout under fetcher.out_dir / "snapshots":
      gtfs_en/*.txt, gtfs_tc/*.txt, kmb/{routes,stops,route_stops}.json,
      ctb/{routes,stops,route_stops}.json, nlb/{routes,stops}.json,
      gmb/{routes,route_details,route_stops,stops}.json,
      mtr_x4/{mtr_lines_and_stations.csv,mtr_lines_fares.csv,lrt_routes_and_stops.csv,
              lrt_fares.csv,mtr_bus_routes.csv,mtr_bus_stops.csv,
              csdi_mtr_mst.geojson,landsd_igeocom.json}
    Fails closed on any fetch/parse/zip error without writing raw_manifest.json.
    """
    records: list[dict[str, Any]] = []
    snap_dir = fetcher.out_dir / "snapshots"

    # 1. TD GTFS EN & TC (safe unzip with zip-slip guard)
    for sid, sub in (("td_gtfs_en", "gtfs_en"), ("td_gtfs_tc", "gtfs_tc")):
        rec = fetcher.fetch_one(sid, f"raw/{sid}.zip", use_cache=use_cache)
        records.append(rec)
        zip_bytes = fetcher._safe_resolve_path(rec["file"]).read_bytes()
        safe_unzip_gtfs(zip_bytes, snap_dir / sub)

    # 2. KMB/LWB bulk JSON (with per-route fallback if bulk route-stop returns 403)
    kmb_route_rec = fetcher.fetch_one("kmb_route", "snapshots/kmb/routes.json", use_cache=use_cache)
    records.append(kmb_route_rec)
    kmb_stop_rec = fetcher.fetch_one("kmb_stop", "snapshots/kmb/stops.json", use_cache=use_cache)
    records.append(kmb_stop_rec)
    kmb_fallback_meta: dict[str, Any] = {}
    try:
        kmb_rs_rec = fetcher.fetch_one("kmb_route_stop", "snapshots/kmb/route_stops.json", use_cache=use_cache)
        records.append(kmb_rs_rec)
    except FetchError as exc:
        if "http_403" not in str(exc):
            raise
        kmb_routes_raw = _read_json_rel(fetcher, kmb_route_rec["file"]).get("data", [])
        kmb_rs_combined: list[dict[str, Any]] = []
        kmb_rs_quarantined: list[dict[str, Any]] = []
        kmb_rs_routes_ok = 0
        for r in kmb_routes_raw if isinstance(kmb_routes_raw, list) else []:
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
            )
            records.append(rs_rec)
            rs_rows = _read_json_rel(fetcher, rs_rec["file"]).get("data", [])
            if isinstance(rs_rows, list):
                kmb_rs_combined.extend(rs_rows)
            kmb_rs_routes_ok += 1
        rs_bytes = (json.dumps({"type": "RouteStopList", "data": kmb_rs_combined}, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
        rs_dst = fetcher._safe_resolve_path("snapshots/kmb/route_stops.json")
        _write_bytes_atomic(rs_dst, rs_bytes)
        kmb_fallback_meta = {
            "kmb_route_stop_fallback": True,
            "kmb_route_stop_fallback_routes": kmb_rs_routes_ok,
            "kmb_route_stop_quarantined_count": len(kmb_rs_quarantined),
        }
        if kmb_rs_quarantined:
            _write_json_atomic(fetcher.out_dir / "raw" / "kmb_route_stop_quarantined.json", kmb_rs_quarantined)
            kmb_fallback_meta["kmb_route_stop_quarantined"] = kmb_rs_quarantined

    # 3. CTB route list -> per-(route, direction) route-stops -> per-stop metadata
    ctb_route_rec = fetcher.fetch_one("ctb_route", "raw/ctb_routes.json", use_cache=use_cache)
    records.append(ctb_route_rec)
    ctb_routes_raw = _read_json_rel(fetcher, ctb_route_rec["file"]).get("data", [])
    ctb_route_entries: list[dict[str, Any]] = []
    ctb_route_stops: list[dict[str, Any]] = []
    ctb_stop_ids: set[str] = set()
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
            )
            records.append(rs_rec)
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
    for sid_val in sorted(ctb_stop_ids):
        s_rec = fetcher.fetch_one(
            "ctb_stop",
            f"raw/ctb_stop/{sid_val}.json",
            url_override=f"https://rt.data.gov.hk/v2/transport/citybus/stop/{urllib.parse.quote(sid_val, safe='')}",
            cache_key=f"ctb_stop:{sid_val}",
            use_cache=use_cache,
        )
        records.append(s_rec)
        s_payload = _read_json_rel(fetcher, s_rec["file"]).get("data")
        if isinstance(s_payload, dict) and s_payload:
            ctb_stops.append(s_payload)
    _write_json_atomic(snap_dir / "ctb" / "routes.json", {"type": "RouteList", "version": "2.0", "data": ctb_route_entries})
    _write_json_atomic(snap_dir / "ctb" / "route_stops.json", {"type": "RouteStop", "version": "2.0", "data": ctb_route_stops})
    _write_json_atomic(snap_dir / "ctb" / "stops.json", {"type": "StopList", "version": "2.0", "data": ctb_stops})

    # 4. NLB route list -> per-route stops
    nlb_route_rec = fetcher.fetch_one("nlb_route", "snapshots/nlb/routes.json", use_cache=use_cache)
    records.append(nlb_route_rec)
    nlb_routes = _read_json_rel(fetcher, nlb_route_rec["file"]).get("routes", [])
    nlb_route_stops: dict[str, list[dict[str, Any]]] = {}
    for r in nlb_routes:
        rid = str(r.get("routeId", "")).strip()
        if not rid:
            continue
        ns_rec = fetcher.fetch_one(
            "nlb_stop",
            f"raw/nlb_stop/{rid}.json",
            url_override=f"https://rt.data.gov.hk/v2/transport/nlb/stop.php?action=list&routeId={urllib.parse.quote(rid, safe='')}",
            cache_key=f"nlb_stop:{rid}",
            use_cache=use_cache,
        )
        records.append(ns_rec)
        nlb_route_stops[rid] = _read_json_rel(fetcher, ns_rec["file"]).get("stops", [])
    _write_json_atomic(snap_dir / "nlb" / "stops.json", {"routeStops": nlb_route_stops})

    # 5. GMB route list -> per-(region, route_code) detail -> per-(route_id, route_seq) route-stops -> per-stop
    gmb_route_rec = fetcher.fetch_one("gmb_route", "raw/gmb_routes.json", use_cache=use_cache)
    records.append(gmb_route_rec)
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
    gmb_quarantined: list[dict[str, Any]] = []
    for r_item in gmb_routes_norm:
        reg, code = r_item["region"], r_item["route_code"]
        d_rec = fetcher.fetch_one(
            "gmb_route_detail",
            f"raw/gmb_detail/{urllib.parse.quote(reg, safe='')}_{urllib.parse.quote(code, safe='')}.json",
            url_override=f"https://data.etagmb.gov.hk/route/{urllib.parse.quote(reg, safe='')}/{urllib.parse.quote(code, safe='')}",
            cache_key=f"gmb_route_detail:{reg}:{code}",
            use_cache=use_cache,
        )
        records.append(d_rec)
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
                        gmb_quarantined.append({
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
                    )
                    records.append(rs_rec)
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
                            gmb_stop_ids.add(str(rs["stop_id"]))
            else:
                raw_rseq = d.get("route_seq")
                rseq_int = _parse_positive_int(raw_rseq)
                if rid_int is None or rseq_int is None:
                    gmb_quarantined.append({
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
                )
                records.append(rs_rec)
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
                        gmb_stop_ids.add(str(rs["stop_id"]))
    gmb_stops: list[dict[str, Any]] = []
    for sid_val in sorted(gmb_stop_ids):
        gs_rec = fetcher.fetch_one(
            "gmb_stop",
            f"raw/gmb_stop/{urllib.parse.quote(sid_val, safe='')}.json",
            url_override=f"https://data.etagmb.gov.hk/stop/{urllib.parse.quote(sid_val, safe='')}",
            cache_key=f"gmb_stop:{sid_val}",
            use_cache=use_cache,
        )
        records.append(gs_rec)
        gs_data = _read_json_rel(fetcher, gs_rec["file"]).get("data", {})
        coords = (gs_data.get("coordinates") or {}).get("wgs84") or {}
        lat = gs_data.get("lat", coords.get("latitude"))
        lon = gs_data.get("lon", gs_data.get("long", coords.get("longitude")))
        gmb_stops.append({
            "stop_id": int(sid_val) if sid_val.isdigit() else sid_val,
            "name_tc": gs_data.get("name_tc", ""),
            "name_en": gs_data.get("name_en", ""),
            "lat": lat,
            "lon": lon,
        })
    _write_json_atomic(snap_dir / "gmb" / "routes.json", {"type": "GMBRouteList", "data": gmb_routes_norm})
    _write_json_atomic(snap_dir / "gmb" / "route_details.json", {"type": "GMBRouteDetail", "data": gmb_details})
    _write_json_atomic(snap_dir / "gmb" / "route_stops.json", {"type": "GMBRouteStop", "data": gmb_route_stops})
    _write_json_atomic(snap_dir / "gmb" / "stops.json", {"type": "GMBStop", "data": gmb_stops})

    # 6. MTRx4 CSVs + CSDI WFS GeoJSON + LandsD iGeoCom JSON
    for sid, fname in (
        ("mtr_lines_and_stations", "mtr_lines_and_stations.csv"),
        ("mtr_lines_fares", "mtr_lines_fares.csv"),
        ("lrt_routes_and_stops", "lrt_routes_and_stops.csv"),
        ("lrt_fares", "lrt_fares.csv"),
        ("mtr_bus_routes", "mtr_bus_routes.csv"),
        ("mtr_bus_stops", "mtr_bus_stops.csv"),
    ):
        records.append(fetcher.fetch_one(sid, f"snapshots/mtr_x4/{fname}", use_cache=use_cache))

    csdi_meta = require_tier_a_source("csdi_mtr_mst", fetcher.register_path)
    csdi_url = f"{csdi_meta['url']}?{CSDI_MTR_MST_WFS_QUERY}"
    csdi_rec = fetcher.fetch_one("csdi_mtr_mst", "snapshots/mtr_x4/csdi_mtr_mst.geojson", url_override=csdi_url, use_cache=use_cache)
    _read_json_rel(fetcher, csdi_rec["file"])
    records.append(csdi_rec)

    ig_rec = fetcher.fetch_one(
        "landsd_igeocom",
        "snapshots/mtr_x4/landsd_igeocom.json",
        url_override=igeocom_url,
        use_cache=use_cache,
    )
    ig_path = fetcher._safe_resolve_path(ig_rec["file"])
    try:
        ig_json = json.loads(ig_path.read_text(encoding="utf-8"))
        if not isinstance(ig_json, dict) or ig_json.get("type") != "FeatureCollection":
            raise FetchError("landsd_igeocom response is not a GeoJSON FeatureCollection (pass --igeocom-url pointing to the GeoJSON resource)")
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise FetchError(
            "landsd_igeocom response is not valid JSON GeoJSON (register URL may be a portal page; pass --igeocom-url)"
        ) from exc
    records.append(ig_rec)

    extra: dict[str, Any] = dict(kmb_fallback_meta)
    if gmb_quarantined:
        _write_json_atomic(fetcher.out_dir / "raw" / "gmb_quarantined.json", gmb_quarantined)
        extra["gmb_quarantined_count"] = len(gmb_quarantined)
        extra["gmb_quarantined"] = gmb_quarantined
    return fetcher.write_raw_manifest(records, extra=extra or None)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Fetch all Tier-A live sources into ETL snapshot layout.")
    parser.add_argument("--out", required=True, type=Path, help="Output directory outside git repo.")
    parser.add_argument("--min-interval", type=float, default=1.0, help="Per-host min spacing in seconds.")
    parser.add_argument("--max-retries", type=int, default=3, help="Max retries per request.")
    parser.add_argument("--igeocom-url", default=None, help="Optional direct LandsD iGeoCom GeoJSON URL (same host).")
    parser.add_argument("--no-cache", action="store_true", help="Disable resume cache.")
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
    )
    print(json.dumps({
        "file_count": manifest["file_count"],
        "stats": manifest["stats"],
        "snapshots_dir": str(args.out / "snapshots"),
    }, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
