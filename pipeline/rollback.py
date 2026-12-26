"""Verified rollback manager using history.json (last 3 releases) without rebuild (T10a).

Verifies target manifest Ed25519 signature, SHA-256 hashes, and positive core table counts
before atomically repointing latest.json. Records rollback reason to an audit log.
"""

from __future__ import annotations

import argparse
import json
import os
import tempfile
from collections.abc import Callable
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from pipeline.signing import (
    DEFAULT_PUBLIC_KEYS_PATH,
    ManifestVerificationError,
    load_public_keys,
    verify_manifest,
)

MAX_HISTORY = 3
REQUIRED_POSITIVE_TABLES = ("route", "stop", "route_stop")


class RollbackError(ValueError):
    """Raised when a rollback fails closed."""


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


def record_release_history(
    history: list[dict[str, Any]],
    manifest: dict[str, Any],
    *,
    release_tag: str,
    db_url: str,
    manifest_url: str,
    max_history: int = MAX_HISTORY,
) -> list[dict[str, Any]]:
    """Prepend a release entry and retain only the newest max_history entries."""
    dv = manifest.get("data_version")
    if not dv:
        raise RollbackError("Manifest missing data_version")
    entry = {
        "data_version": dv,
        "release_tag": release_tag,
        "db_url": db_url,
        "manifest_url": manifest_url,
        "recorded_at": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
        "manifest": manifest,
    }
    filtered = [h for h in history if h.get("data_version") != dv]
    return ([entry] + filtered)[:max_history]


def verify_rollback_target(
    entry: dict[str, Any],
    public_keys_registry: dict[str, Any],
    *,
    actual_gz_sha256: str | None = None,
    actual_gz_size_bytes: int | None = None,
) -> dict[str, Any]:
    """Verify target release entry signature, hashes, and positive core table counts."""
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

    if actual_gz_sha256 is not None and actual_gz_sha256 != gz_sha:
        raise RollbackError("Rollback asset gz_sha256 mismatch")
    if actual_gz_size_bytes is not None and actual_gz_size_bytes != gz_size:
        raise RollbackError("Rollback asset gz_size_bytes mismatch")

    return manifest


def execute_rollback(
    history_path: Path,
    latest_path: Path,
    public_keys_registry: dict[str, Any],
    *,
    target_version: str,
    reason: str,
    log_path: Path | None = None,
    asset_verifier: Callable[[dict[str, Any]], dict[str, Any]] | None = None,
) -> dict[str, Any]:
    """Atomically repoint latest.json to a verified release from history.json without rebuild."""
    clean_reason = (reason or "").strip()
    if not clean_reason:
        raise RollbackError("Rollback reason is required")

    history = json.loads(Path(history_path).read_text(encoding="utf-8"))
    if not isinstance(history, list):
        raise RollbackError("history.json must be a JSON list")

    target_entry = next((e for e in history if e.get("data_version") == target_version), None)
    if target_entry is None:
        raise RollbackError(f"Target version '{target_version}' not found in history.json")

    actual_sha = None
    actual_size = None
    if asset_verifier is not None:
        info = asset_verifier(target_entry)
        actual_sha = info.get("gz_sha256")
        actual_size = info.get("gz_size_bytes")

    verified_manifest = verify_rollback_target(
        target_entry,
        public_keys_registry,
        actual_gz_sha256=actual_sha,
        actual_gz_size_bytes=actual_size,
    )

    prev_version = None
    if Path(latest_path).exists():
        try:
            prev_data = json.loads(Path(latest_path).read_text(encoding="utf-8"))
            prev_version = prev_data.get("data_version")
        except (json.JSONDecodeError, OSError):
            prev_version = None

    latest_payload = {
        **verified_manifest,
        "release_tag": target_entry.get("release_tag"),
        "db_url": target_entry.get("db_url"),
        "manifest_url": target_entry.get("manifest_url"),
        "rollback_from": prev_version,
        "rollback_reason": clean_reason,
    }
    _write_json_atomic(Path(latest_path), latest_payload)

    event = {
        "timestamp": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
        "previous_version": prev_version,
        "target_version": target_version,
        "release_tag": target_entry.get("release_tag"),
        "reason": clean_reason,
    }
    if log_path is not None:
        log_path = Path(log_path)
        log_path.parent.mkdir(parents=True, exist_ok=True)
        with log_path.open("a", encoding="utf-8") as f:
            f.write(json.dumps(event, ensure_ascii=False) + "\n")

    return event


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Rollback latest.json to a verified history.json release.")
    parser.add_argument("--history", required=True, type=Path)
    parser.add_argument("--latest", required=True, type=Path)
    parser.add_argument("--keys", type=Path, default=DEFAULT_PUBLIC_KEYS_PATH)
    parser.add_argument("--target-version", required=True)
    parser.add_argument("--reason", required=True)
    parser.add_argument("--log", type=Path, default=None)
    args = parser.parse_args(argv)

    registry = load_public_keys(args.keys)
    event = execute_rollback(
        args.history,
        args.latest,
        registry,
        target_version=args.target_version,
        reason=args.reason,
        log_path=args.log,
    )
    print(json.dumps(event, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
