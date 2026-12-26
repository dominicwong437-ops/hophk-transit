"""Verified rollback manager using history.json (last 3 releases) without rebuild (T10a).

latest.json is an UNSIGNED pointer:
  {data_version, release_tag, db_url, manifest_url, manifest_sha256, [rollback_from, rollback_reason]}
Signed manifests inside Releases and history.json entries are NEVER mutated.

Before atomically repointing latest.json, rollback verifies:
- target manifest Ed25519 signature + prod invariants
- SHA-256 hashes and positive core table counts
- fetched actual asset (db.gz) SHA-256 + size AND fetched manifest SHA-256 + signature
  (unless caller explicitly opts into skip_asset_verify / --skip-asset-verify).
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import tempfile
import urllib.parse
import urllib.request
from collections.abc import Callable
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from pipeline.signing import (
    DEFAULT_PUBLIC_KEYS_PATH,
    ManifestVerificationError,
    canonical_manifest_bytes,
    load_public_keys,
    verify_manifest,
)

MAX_HISTORY = 3
REQUIRED_POSITIVE_TABLES = ("route", "stop", "route_stop")


class RollbackError(ValueError):
    """Raised when a rollback fails closed."""


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _write_json_atomic(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(dir=path.parent, prefix=".hophk_rb_", suffix=".json.tmp")
    os.close(fd)
    tmp_path = Path(tmp_name)
    try:
        tmp_path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        os.replace(tmp_path, path)
    finally:
        if tmp_path.exists():
            tmp_path.unlink()


def _require_https_url(url: Any, label: str) -> str:
    if not isinstance(url, str) or not url.strip():
        raise RollbackError(f"Missing {label}")
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme != "https" or not parsed.hostname or parsed.username or parsed.password:
        raise RollbackError(f"Invalid {label}: must be https:// URL without userinfo")
    return url


def is_t0_spike_baseline(prev_hist: Any, prev_latest: Any) -> bool:
    """Return True ONLY when history.json is 404 (None) and latest.json is the exact T0 spike placeholder."""
    if prev_hist is not None:
        return False
    if not isinstance(prev_latest, dict):
        return False
    sv = prev_latest.get("schema_version")
    return (
        prev_latest.get("build_id") == "t0-spike"
        and not isinstance(sv, bool)
        and sv == 1
        and "manifest_url" not in prev_latest
        and "manifest_sha256" not in prev_latest
    )


def validate_prev_manifest_url(url: Any, github_repository: str) -> str:
    """Restrict previous manifest URL to HTTPS github.com/<repo>/releases/... or <owner>.github.io/<repo>/..."""
    if not isinstance(github_repository, str) or "/" not in github_repository:
        raise RollbackError(f"Invalid github_repository: {github_repository!r}")
    owner, name = github_repository.split("/", 1)
    owner = owner.strip()
    name = name.strip()
    if not owner or not name or "/" in name:
        raise RollbackError(f"Invalid github_repository: {github_repository!r}")

    clean_url = _require_https_url(url, "manifest_url")
    parsed = urllib.parse.urlparse(clean_url)
    host = (parsed.hostname or "").lower()
    if parsed.port not in (None, 443):
        raise RollbackError(f"Invalid manifest_url port: {parsed.port}")

    unquoted_path = urllib.parse.unquote(parsed.path)
    if "\\" in unquoted_path or "\x00" in unquoted_path:
        raise RollbackError("Invalid manifest_url path characters")
    segs = [s for s in unquoted_path.split("/") if s]
    if any(s in (".", "..") for s in segs):
        raise RollbackError("Invalid manifest_url path traversal segment")

    owner_l = owner.lower()
    name_l = name.lower()
    segs_l = [s.lower() for s in segs]

    is_gh_release = (
        host == "github.com"
        and len(segs_l) >= 4
        and segs_l[0] == owner_l
        and segs_l[1] == name_l
        and segs_l[2] == "releases"
    )
    is_gh_pages = (
        host == f"{owner_l}.github.io"
        and (
            (len(segs_l) >= 2 and segs_l[0] == name_l)
            or (name_l == f"{owner_l}.github.io" and len(segs_l) >= 1)
        )
    )
    if not (is_gh_release or is_gh_pages):
        raise RollbackError(
            f"manifest_url host/path rejected (must be github.com/{owner}/{name}/releases/... or {owner}.github.io/{name}/...): {clean_url}"
        )
    return clean_url


def verify_prev_manifest(
    latest_pointer: dict[str, Any],
    manifest_bytes: bytes,
    *,
    github_repository: str,
    public_keys_registry: dict[str, Any],
) -> dict[str, Any]:
    """Fail-closed validation of previous live manifest URL, SHA-256, prod invariants, and Ed25519 signature."""
    if not isinstance(latest_pointer, dict):
        raise RollbackError("latest.json must be a JSON object")
    validate_prev_manifest_url(latest_pointer.get("manifest_url"), github_repository)

    expected_sha = latest_pointer.get("manifest_sha256")
    if (
        not isinstance(expected_sha, str)
        or len(expected_sha) != 64
        or any(c not in "0123456789abcdef" for c in expected_sha)
    ):
        raise RollbackError("Existing latest.json missing valid non-empty lowercase hex manifest_sha256")

    actual_sha = _sha256_bytes(manifest_bytes)
    if actual_sha != expected_sha:
        raise RollbackError(f"Previous manifest SHA-256 mismatch ({actual_sha} != {expected_sha})")

    try:
        prev_mf = json.loads(manifest_bytes.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise RollbackError("Previous manifest is not valid JSON") from exc
    if not isinstance(prev_mf, dict):
        raise RollbackError("Previous manifest must be a JSON object")

    try:
        verify_manifest(prev_mf, public_keys_registry)
    except ManifestVerificationError as exc:
        raise RollbackError(f"Previous manifest failed Ed25519 verification: {exc}") from exc

    expected_dv = latest_pointer.get("data_version")
    if expected_dv is not None and prev_mf.get("data_version") != expected_dv:
        raise RollbackError(
            f"Previous manifest data_version mismatch ({prev_mf.get('data_version')} != {expected_dv})"
        )
    return prev_mf


def build_latest_pointer(
    entry: dict[str, Any],
    *,
    manifest_sha256: str,
    rollback_from: str | None = None,
    rollback_reason: str | None = None,
) -> dict[str, Any]:
    """Build unsigned latest.json pointer without mutating the signed manifest."""
    pointer: dict[str, Any] = {
        "data_version": entry["data_version"],
        "release_tag": entry["release_tag"],
        "db_url": entry["db_url"],
        "manifest_url": entry["manifest_url"],
        "manifest_sha256": manifest_sha256,
    }
    if rollback_from is not None:
        pointer["rollback_from"] = rollback_from
    if rollback_reason is not None:
        pointer["rollback_reason"] = rollback_reason
    return pointer


def record_release_history(
    history: list[dict[str, Any]],
    manifest: dict[str, Any],
    *,
    release_tag: str,
    db_url: str,
    manifest_url: str,
    manifest_sha256: str | None = None,
    max_history: int = MAX_HISTORY,
) -> list[dict[str, Any]]:
    """Prepend a release entry (keeping signed manifest untouched) and retain last max_history."""
    dv = manifest.get("data_version")
    if not dv:
        raise RollbackError("Manifest missing data_version")
    mf_sha = manifest_sha256 or _sha256_bytes(canonical_manifest_bytes(manifest))
    entry = {
        "data_version": dv,
        "release_tag": release_tag,
        "db_url": db_url,
        "manifest_url": manifest_url,
        "manifest_sha256": mf_sha,
        "recorded_at": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
        "manifest": dict(manifest),
    }
    filtered = [h for h in history if h.get("data_version") != dv]
    return ([entry] + filtered)[:max_history]


def default_asset_verifier(entry: dict[str, Any], timeout: float = 30.0) -> dict[str, Any]:
    """Fetch remote release manifest.json and hophk.db.gz over HTTPS and return hashes/sizes."""
    db_url = _require_https_url(entry.get("db_url"), "db_url")
    mf_url = _require_https_url(entry.get("manifest_url"), "manifest_url")

    def _fetch(url: str) -> bytes:
        req = urllib.request.Request(url, headers={"User-Agent": "HopHK-Rollback/1.0"})
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            if not (200 <= resp.status < 300):
                raise RollbackError(f"Asset fetch failed ({url}): HTTP {resp.status}")
            return resp.read()

    mf_bytes = _fetch(mf_url)
    db_bytes = _fetch(db_url)
    return {
        "manifest_bytes": mf_bytes,
        "manifest_sha256": _sha256_bytes(mf_bytes),
        "gz_sha256": _sha256_bytes(db_bytes),
        "gz_size_bytes": len(db_bytes),
    }


def verify_rollback_target(
    entry: dict[str, Any],
    public_keys_registry: dict[str, Any],
    *,
    actual_gz_sha256: str | None = None,
    actual_gz_size_bytes: int | None = None,
    actual_manifest_bytes: bytes | None = None,
    actual_manifest_sha256: str | None = None,
) -> tuple[dict[str, Any], str]:
    """Verify target release entry signature, hashes, and positive core table counts.

    Returns (verified_manifest, manifest_sha256).
    """
    manifest = entry.get("manifest")
    if not isinstance(manifest, dict):
        raise RollbackError("History entry missing manifest object")

    try:
        verify_manifest(manifest, public_keys_registry)
    except ManifestVerificationError as exc:
        raise RollbackError(str(exc)) from exc

    raw_sha = manifest.get("raw_sha256")
    gz_sha = manifest.get("gz_sha256")
    gz_size = manifest.get("gz_size_bytes")
    if not (isinstance(raw_sha, str) and len(raw_sha) == 64):
        raise RollbackError("Target manifest missing valid raw_sha256")
    if not (isinstance(gz_sha, str) and len(gz_sha) == 64):
        raise RollbackError("Target manifest missing valid gz_sha256")
    if not (isinstance(gz_size, int) and gz_size > 0):
        raise RollbackError("Target manifest missing positive gz_size_bytes")

    table_counts = manifest.get("table_counts") or {}
    for tbl in REQUIRED_POSITIVE_TABLES:
        if int(table_counts.get(tbl) or 0) <= 0:
            raise RollbackError(f"Target manifest has non-positive count for table '{tbl}'")

    expected_mf_sha = entry.get("manifest_sha256") or _sha256_bytes(canonical_manifest_bytes(manifest))

    if actual_manifest_bytes is not None:
        computed_mf_sha = _sha256_bytes(actual_manifest_bytes)
        if actual_manifest_sha256 is not None and actual_manifest_sha256 != computed_mf_sha:
            raise RollbackError("Rollback fetched manifest_sha256 mismatch")
        actual_manifest_sha256 = computed_mf_sha
        try:
            fetched_mf = json.loads(actual_manifest_bytes.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise RollbackError("Rollback fetched manifest is not valid JSON") from exc
        try:
            verify_manifest(fetched_mf, public_keys_registry)
        except ManifestVerificationError as exc:
            raise RollbackError(f"Fetched manifest failed verification: {exc}") from exc
        if fetched_mf.get("data_version") != manifest.get("data_version"):
            raise RollbackError("Fetched manifest data_version mismatch")
        if fetched_mf.get("gz_sha256") != gz_sha or fetched_mf.get("gz_size_bytes") != gz_size:
            raise RollbackError("Fetched manifest asset metadata mismatch")

    if actual_manifest_sha256 is not None and actual_manifest_sha256 != expected_mf_sha:
        raise RollbackError("Rollback asset manifest_sha256 mismatch")
    if actual_gz_sha256 is not None and actual_gz_sha256 != gz_sha:
        raise RollbackError("Rollback asset gz_sha256 mismatch")
    if actual_gz_size_bytes is not None and actual_gz_size_bytes != gz_size:
        raise RollbackError("Rollback asset gz_size_bytes mismatch")

    return manifest, expected_mf_sha


def execute_rollback(
    history_path: Path,
    latest_path: Path,
    public_keys_registry: dict[str, Any],
    *,
    target_version: str,
    reason: str,
    log_path: Path | None = None,
    asset_verifier: Callable[[dict[str, Any]], dict[str, Any]] | None = None,
    skip_asset_verify: bool = False,
) -> dict[str, Any]:
    """Atomically repoint unsigned latest.json pointer to a verified history.json release."""
    clean_reason = (reason or "").strip()
    if not clean_reason:
        raise RollbackError("Rollback reason is required")

    history = json.loads(Path(history_path).read_text(encoding="utf-8"))
    if not isinstance(history, list):
        raise RollbackError("history.json must be a JSON list")

    target_entry = next((e for e in history if e.get("data_version") == target_version), None)
    if target_entry is None:
        raise RollbackError(f"Target version '{target_version}' not found in history.json")

    if asset_verifier is None and not skip_asset_verify:
        raise RollbackError("Asset verifier is required unless skip_asset_verify=True")

    actual_gz_sha = None
    actual_gz_size = None
    actual_mf_bytes = None
    actual_mf_sha = None
    if asset_verifier is not None and not skip_asset_verify:
        info = asset_verifier(target_entry)
        actual_gz_sha = info.get("gz_sha256")
        actual_gz_size = info.get("gz_size_bytes")
        actual_mf_bytes = info.get("manifest_bytes")
        actual_mf_sha = info.get("manifest_sha256")
        if actual_gz_sha is None or actual_gz_size is None:
            raise RollbackError("Asset verifier must return gz_sha256 and gz_size_bytes")

    _verified_manifest, manifest_sha256 = verify_rollback_target(
        target_entry,
        public_keys_registry,
        actual_gz_sha256=actual_gz_sha,
        actual_gz_size_bytes=actual_gz_size,
        actual_manifest_bytes=actual_mf_bytes,
        actual_manifest_sha256=actual_mf_sha,
    )

    prev_version = None
    if Path(latest_path).exists():
        try:
            prev_data = json.loads(Path(latest_path).read_text(encoding="utf-8"))
            prev_version = prev_data.get("data_version")
        except (json.JSONDecodeError, OSError):
            prev_version = None

    pointer = build_latest_pointer(
        target_entry,
        manifest_sha256=manifest_sha256,
        rollback_from=prev_version,
        rollback_reason=clean_reason,
    )
    _write_json_atomic(Path(latest_path), pointer)

    event = {
        "timestamp": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
        "previous_version": prev_version,
        "target_version": target_version,
        "release_tag": target_entry.get("release_tag"),
        "manifest_sha256": manifest_sha256,
        "asset_verified": not skip_asset_verify,
        "reason": clean_reason,
    }
    if log_path is not None:
        log_path = Path(log_path)
        log_path.parent.mkdir(parents=True, exist_ok=True)
        with log_path.open("a", encoding="utf-8") as f:
            f.write(json.dumps(event, ensure_ascii=False) + "\n")

    return event


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Rollback unsigned latest.json pointer to a verified history.json release.")
    parser.add_argument("--history", required=True, type=Path)
    parser.add_argument("--latest", required=True, type=Path)
    parser.add_argument("--keys", type=Path, default=DEFAULT_PUBLIC_KEYS_PATH)
    parser.add_argument("--target-version", required=True)
    parser.add_argument("--reason", required=True)
    parser.add_argument("--log", type=Path, default=None)
    parser.add_argument(
        "--skip-asset-verify",
        action="store_true",
        help="Offline/emergency only: skip remote HTTPS asset sha256/size/manifest verification.",
    )
    args = parser.parse_args(argv)

    registry = load_public_keys(args.keys)
    verifier = None if args.skip_asset_verify else default_asset_verifier
    event = execute_rollback(
        args.history,
        args.latest,
        registry,
        target_version=args.target_version,
        reason=args.reason,
        log_path=args.log,
        asset_verifier=verifier,
        skip_asset_verify=args.skip_asset_verify,
    )
    print(json.dumps(event, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
