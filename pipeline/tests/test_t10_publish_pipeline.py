"""Offline tests for T10a signing, delta gate, rollback, Tier-A fetcher, and publish workflow."""

from __future__ import annotations

import base64
import hashlib
import json
from pathlib import Path
from typing import Any

import pytest
import yaml

from pipeline.delta_gate import evaluate_delta_gate
from pipeline.fetch_live import FetchError, LiveFetcher
from pipeline.rollback import (
    RollbackError,
    execute_rollback,
    record_release_history,
    verify_rollback_target,
)
from pipeline.signing import (
    DEFAULT_PUBLIC_KEYS_PATH,
    ManifestVerificationError,
    canonical_manifest_bytes,
    generate_ephemeral_keypair,
    load_public_keys,
    sign_manifest,
    verify_manifest,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "publish_data.yml"


def _sha256_hex(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()


def _base_prod_manifest(data_version: str = "20261226-01", **overrides: Any) -> dict[str, Any]:
    mf: dict[str, Any] = {
        "schema_version": 2,
        "min_app_version": "0.1.0",
        "data_version": data_version,
        "dry_run": False,
        "allow_quarantine": False,
        "quarantine_allowed": False,
        "unexpected_quarantine_count": 0,
        "expected_excluded_count": 8,
        "failed_gates": [],
        "raw_sha256": _sha256_hex(b"raw-" + data_version.encode("utf-8")),
        "raw_size_bytes": 1000,
        "gz_sha256": _sha256_hex(b"gz-" + data_version.encode("utf-8")),
        "gz_size_bytes": 400,
        "table_counts": {"route": 100, "stop": 500, "route_stop": 2000},
        "operator_route_counts": {"KMB": 50, "CTB": 30, "GMB": 20},
        "operator_stop_counts": {"KMB": 250, "CTB": 150, "GMB": 100},
        "signature": None,
    }
    mf.update(overrides)
    return mf


def _ephemeral_registry(key_id: str = "k1", status: str = "active") -> tuple[str, dict[str, Any]]:
    priv_b64, pub_b64 = generate_ephemeral_keypair()
    registry = {
        "version": 1,
        "keys": {
            key_id: {
                "algorithm": "ed25519",
                "public_key_b64": pub_b64,
                "role": "active",
                "status": status,
            }
        },
    }
    return priv_b64, registry


def test_signing_roundtrip_and_canonical_bytes():
    priv_b64, reg = _ephemeral_registry("k-active")
    mf = _base_prod_manifest()
    signed = sign_manifest(mf, priv_b64, "k-active")
    assert signed["key_id"] == "k-active"
    assert isinstance(signed["signature"], str) and len(base64.b64decode(signed["signature"])) == 64

    # Canonical bytes exclude signature only and ignore dict insertion order
    reordered = dict(reversed(list(signed.items())))
    assert canonical_manifest_bytes(signed) == canonical_manifest_bytes(reordered)
    assert b'"signature"' not in canonical_manifest_bytes(signed)
    assert b'"key_id":"k-active"' in canonical_manifest_bytes(signed)

    verify_manifest(signed, reg)


def test_signing_fail_closed_cases():
    priv_b64, reg = _ephemeral_registry("k1")
    signed = sign_manifest(_base_prod_manifest(), priv_b64, "k1")

    # Tampered data field
    with pytest.raises(ManifestVerificationError):
        verify_manifest({**signed, "data_version": "tampered"}, reg)

    # Tampered hash
    with pytest.raises(ManifestVerificationError):
        verify_manifest({**signed, "gz_sha256": "0" * 64}, reg)

    # Tampered key_id
    with pytest.raises(ManifestVerificationError):
        verify_manifest({**signed, "key_id": "k2"}, reg)

    # Unknown key_id
    with pytest.raises(ManifestVerificationError):
        verify_manifest(signed, {"version": 1, "keys": {}})

    # Retired/revoked key
    _, revoked_reg = _ephemeral_registry("k1", status="revoked")
    revoked_reg["keys"]["k1"]["public_key_b64"] = reg["keys"]["k1"]["public_key_b64"]
    with pytest.raises(ManifestVerificationError):
        verify_manifest(signed, revoked_reg)

    # Bad base64 / truncated signature
    with pytest.raises(ManifestVerificationError):
        verify_manifest({**signed, "signature": "not-valid-b64!!!"}, reg)
    with pytest.raises(ManifestVerificationError):
        verify_manifest({**signed, "signature": base64.b64encode(b"short").decode("ascii")}, reg)

    # Prod invariants fail closed on sign AND verify
    for bad in (
        {"dry_run": True},
        {"allow_quarantine": True},
        {"quarantine_allowed": True},
        {"unexpected_quarantine_count": 1},
        {"failed_gates": ["hk_bbox"]},
    ):
        with pytest.raises(ManifestVerificationError):
            sign_manifest(_base_prod_manifest(**bad), priv_b64, "k1")
        bad_signed = sign_manifest(_base_prod_manifest(**bad), priv_b64, "k1", require_prod=False)
        with pytest.raises(ManifestVerificationError):
            verify_manifest(bad_signed, reg)

    # Repo placeholder public_keys.json has no private keys and fails closed
    repo_reg = load_public_keys(DEFAULT_PUBLIC_KEYS_PATH)
    assert repo_reg["keys"] == {}
    assert "private" not in json.dumps(repo_reg).lower().replace("never commit private keys", "").replace("private half", "")
    with pytest.raises(ManifestVerificationError):
        verify_manifest(signed, repo_reg)


def test_delta_gate_baseline_pass_and_holds():
    prev = _base_prod_manifest("v1")

    # First baseline passes automatically
    res_base = evaluate_delta_gate(prev, None)
    assert res_base["passed"] is True and res_base["baseline"] is True

    # Exactly 20% change passes
    ok = _base_prod_manifest(
        "v2",
        raw_size_bytes=1200,
        gz_size_bytes=320,
        operator_route_counts={"KMB": 60, "CTB": 24, "GMB": 20},
        operator_stop_counts={"KMB": 300, "CTB": 120, "GMB": 100},
    )
    assert evaluate_delta_gate(ok, prev)["passed"] is True

    # >20% operator route drop holds
    bad_route = _base_prod_manifest("v2", operator_route_counts={"KMB": 39, "CTB": 30, "GMB": 20})
    r = evaluate_delta_gate(bad_route, prev)
    assert r["passed"] is False
    assert any(h["reason"] == "operator_route_delta_exceeded:KMB" for h in r["holds"])

    # >20% operator stop surge holds
    bad_stop = _base_prod_manifest("v2", operator_stop_counts={"KMB": 250, "CTB": 150, "GMB": 125})
    assert any(h["reason"] == "operator_stop_delta_exceeded:GMB" for h in evaluate_delta_gate(bad_stop, prev)["holds"])

    # >20% size delta holds
    bad_size = _base_prod_manifest("v2", raw_size_bytes=1250, gz_size_bytes=500)
    reasons = {h["reason"] for h in evaluate_delta_gate(bad_size, prev)["holds"]}
    assert "raw_size_bytes_delta_exceeded" in reasons and "gz_size_bytes_delta_exceeded" in reasons

    # Operator removed/added holds
    bad_op = _base_prod_manifest("v2", operator_route_counts={"KMB": 50, "CTB": 30, "NEWOP": 10})
    reasons = {h["reason"] for h in evaluate_delta_gate(bad_op, prev)["holds"]}
    assert "operator_route_delta_exceeded:GMB" in reasons
    assert "operator_route_delta_exceeded:NEWOP" in reasons

    # schema_version or min_app_version change holds
    assert any(h["reason"] == "schema_version_changed" for h in evaluate_delta_gate(_base_prod_manifest("v2", schema_version=3), prev)["holds"])
    assert any(h["reason"] == "min_app_version_changed" for h in evaluate_delta_gate(_base_prod_manifest("v2", min_app_version="0.2.0"), prev)["holds"])


def test_rollback_history_verification_and_repoint(tmp_path: Path):
    priv_b64, reg = _ephemeral_registry("k1")
    history: list[dict[str, Any]] = []
    for ver in ("v1", "v2", "v3", "v4"):
        mf = sign_manifest(_base_prod_manifest(ver), priv_b64, "k1")
        history = record_release_history(
            history,
            mf,
            release_tag=f"data-{ver}",
            db_url=f"https://example.com/data-{ver}/hophk.db.gz",
            manifest_url=f"https://example.com/data-{ver}/manifest.json",
        )
    # Retains last 3 newest-first (v1 evicted)
    assert [h["data_version"] for h in history] == ["v4", "v3", "v2"]

    hist_path = tmp_path / "history.json"
    latest_path = tmp_path / "latest.json"
    log_path = tmp_path / "rollback.jsonl"
    hist_path.write_text(json.dumps(history), encoding="utf-8")
    latest_path.write_text(json.dumps(history[0]["manifest"]), encoding="utf-8")

    # Reject empty reason / missing version / tampered signature / asset mismatch / zero count
    with pytest.raises(RollbackError):
        execute_rollback(hist_path, latest_path, reg, target_version="v2", reason="  ")
    with pytest.raises(RollbackError):
        execute_rollback(hist_path, latest_path, reg, target_version="v1", reason="too old")
    with pytest.raises(RollbackError):
        execute_rollback(
            hist_path,
            latest_path,
            reg,
            target_version="v2",
            reason="hash check",
            asset_verifier=lambda _e: {"gz_sha256": "f" * 64, "gz_size_bytes": 400},
        )
    zero_mf = sign_manifest(_base_prod_manifest("vz", table_counts={"route": 0, "stop": 1, "route_stop": 1}), priv_b64, "k1")
    with pytest.raises(RollbackError):
        verify_rollback_target({"manifest": zero_mf}, reg)
    # latest.json must remain v4 after failed rollbacks
    assert json.loads(latest_path.read_text(encoding="utf-8"))["data_version"] == "v4"

    # Tampered target in history fails closed
    bad_hist = json.loads(json.dumps(history))
    bad_hist[2]["manifest"]["raw_size_bytes"] = 999999
    bad_hist_path = tmp_path / "bad_history.json"
    bad_hist_path.write_text(json.dumps(bad_hist), encoding="utf-8")
    with pytest.raises(RollbackError):
        execute_rollback(bad_hist_path, latest_path, reg, target_version="v2", reason="tampered")

    # Valid rollback repoints latest.json and logs reason
    v2_mf = history[2]["manifest"]
    event = execute_rollback(
        hist_path,
        latest_path,
        reg,
        target_version="v2",
        reason="Regression in v4",
        log_path=log_path,
        asset_verifier=lambda _e: {"gz_sha256": v2_mf["gz_sha256"], "gz_size_bytes": v2_mf["gz_size_bytes"]},
    )
    assert event["previous_version"] == "v4"
    assert event["target_version"] == "v2"
    latest_after = json.loads(latest_path.read_text(encoding="utf-8"))
    assert latest_after["data_version"] == "v2"
    assert latest_after["rollback_from"] == "v4"
    assert latest_after["rollback_reason"] == "Regression in v4"
    log_lines = log_path.read_text(encoding="utf-8").strip().splitlines()
    assert len(log_lines) == 1 and json.loads(log_lines[0])["reason"] == "Regression in v4"


def test_fetch_live_tier_a_retry_ratelimit_cache_and_fanout(tmp_path: Path):
    # Fake clock + sleeper for instant deterministic tests
    now = [0.0]
    sleeps: list[float] = []

    def fake_clock() -> float:
        return now[0]

    def fake_sleep(sec: float) -> None:
        sleeps.append(sec)
        now[0] += sec

    calls: list[str] = []
    responses: dict[str, list[tuple[int, bytes, dict[str, str]]]] = {
        "https://data.etabus.gov.hk/v1/transport/kmb/route/": [
            (429, b"slow", {"retry-after": "1.5"}),
            (503, b"err", {}),
            (200, b'{"data":[]}', {}),
        ],
    }

    def fake_transport(url: str, _method: str, _body: bytes | None, _timeout: float):
        calls.append(url)
        queue = responses.get(url)
        if queue:
            return queue.pop(0)
        return 200, f'{{"url":"{url}"}}'.encode("utf-8"), {}

    fetcher = LiveFetcher(
        tmp_path / "raw",
        min_interval_sec=0.5,
        max_retries=3,
        backoff_base_sec=0.25,
        backoff_cap_sec=5.0,
        transport=fake_transport,
        clock=fake_clock,
        sleeper=fake_sleep,
    )

    # Tier-B and excluded sources rejected before any transport call
    for bad_sid in ("hkkf_route", "fortune_ferry", "tram_eta", "gtfs_excluded_agencies"):
        with pytest.raises(FetchError):
            fetcher.fetch_one(bad_sid, f"{bad_sid}.json")
    assert calls == []

    # Retries 429 (honors Retry-After=1.5) and 503 then succeeds
    rec = fetcher.fetch_one("kmb_route", "kmb/routes.json")
    assert rec["cached"] is False
    assert rec["licence_tier"] == "A"
    assert len(calls) == 3
    assert sleeps[0] >= 1.5

    # Cache hit skips transport
    rec2 = fetcher.fetch_one("kmb_route", "kmb/routes.json")
    assert rec2["cached"] is True
    assert len(calls) == 3

    # Corrupted cache file is automatically re-fetched
    (tmp_path / "raw" / "kmb/routes.json").write_bytes(b"CORRUPTED")
    rec3 = fetcher.fetch_one("kmb_route", "kmb/routes.json")
    assert rec3["cached"] is False
    assert len(calls) == 4

    # Fanout rate-limits per-host calls and writes raw SHA-256 manifest
    sleeps.clear()
    fanout_recs = fetcher.fetch_fanout(
        "ctb_stop",
        ["001", "002"],
        lambda sid: f"https://rt.data.gov.hk/v2/transport/citybus/stop/{sid}",
        lambda sid: f"ctb/stop_{sid}.json",
    )
    assert len(fanout_recs) == 2
    assert any(s >= 0.5 for s in sleeps)
    mf = fetcher.write_raw_manifest(fanout_recs)
    assert mf["file_count"] == 2
    assert (tmp_path / "raw" / "raw_manifest.json").exists()

    # Fail-closed when retries exhausted
    def always_500(_url: str, _method: str, _body: bytes | None, _timeout: float):
        return 500, b"boom", {}

    bad_fetcher = LiveFetcher(tmp_path / "raw_fail", max_retries=1, transport=always_500, clock=fake_clock, sleeper=fake_sleep)
    with pytest.raises(FetchError):
        bad_fetcher.fetch_one("nlb_route", "nlb/routes.json")
    assert not (tmp_path / "raw_fail" / "nlb/routes.json").exists()


def test_publish_workflow_yaml_safety():
    raw_yaml = WORKFLOW_PATH.read_text(encoding="utf-8")
    wf = yaml.safe_load(raw_yaml)

    # workflow_dispatch only — no schedule trigger!
    # Note: PyYAML 1.1 loads bare `on:` as boolean True.
    triggers = wf.get("on") or wf.get(True)
    assert set(triggers.keys()) == {"workflow_dispatch"}
    assert triggers["workflow_dispatch"]["inputs"]["dry_run"]["default"] is True

    # Least privilege + concurrency lock
    assert wf["permissions"] == {"contents": "read"}
    assert wf["concurrency"]["cancel-in-progress"] is False
    assert wf["jobs"]["dry_run_build"]["permissions"] == {"contents": "read"}

    # Immutable release check, no delete/recreate, verify before Pages flip, env-only signing key
    assert "gh release view" in raw_yaml
    assert "gh release delete" not in raw_yaml
    assert "pipeline.signing verify" in raw_yaml
    assert "pipeline.signing sign" in raw_yaml
    assert "--privkey-env ED25519_PRIVATE_KEY" in raw_yaml
    assert raw_yaml.index("Verify Release assets") < raw_yaml.index("Deploy to GitHub Pages")
