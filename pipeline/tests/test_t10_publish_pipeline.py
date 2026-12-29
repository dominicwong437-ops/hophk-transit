"""Offline tests for T10a signing, delta gate, rollback, Tier-A fetcher, and publish workflow."""

from __future__ import annotations

import base64
import hashlib
import json
import subprocess
import sys
from pathlib import Path
from typing import Any

import pytest
import yaml

from pipeline.delta_gate import evaluate_delta_gate
from pipeline.fetch_live import FetchError, LiveFetcher
from pipeline.rollback import (
    RollbackError,
    build_latest_pointer,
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

    reordered = dict(reversed(list(signed.items())))
    assert canonical_manifest_bytes(signed) == canonical_manifest_bytes(reordered)
    assert b'"signature"' not in canonical_manifest_bytes(signed)
    assert b'"key_id":"k-active"' in canonical_manifest_bytes(signed)

    verify_manifest(signed, reg)


def test_signing_fail_closed_cases():
    priv_b64, reg = _ephemeral_registry("k1")
    signed = sign_manifest(_base_prod_manifest(), priv_b64, "k1")

    with pytest.raises(ManifestVerificationError):
        verify_manifest({**signed, "data_version": "tampered"}, reg)
    with pytest.raises(ManifestVerificationError):
        verify_manifest({**signed, "gz_sha256": "0" * 64}, reg)
    with pytest.raises(ManifestVerificationError):
        verify_manifest({**signed, "key_id": "k2"}, reg)
    with pytest.raises(ManifestVerificationError):
        verify_manifest(signed, {"version": 1, "keys": {}})

    _, revoked_reg = _ephemeral_registry("k1", status="revoked")
    revoked_reg["keys"]["k1"]["public_key_b64"] = reg["keys"]["k1"]["public_key_b64"]
    with pytest.raises(ManifestVerificationError):
        verify_manifest(signed, revoked_reg)

    with pytest.raises(ManifestVerificationError):
        verify_manifest({**signed, "signature": "not-valid-b64!!!"}, reg)
    with pytest.raises(ManifestVerificationError):
        verify_manifest({**signed, "signature": base64.b64encode(b"short").decode("ascii")}, reg)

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

    repo_reg = load_public_keys(DEFAULT_PUBLIC_KEYS_PATH)
    assert set(repo_reg["keys"].keys()) == {"k1", "k2"}
    with pytest.raises(ManifestVerificationError):
        verify_manifest(signed, repo_reg)


def test_delta_gate_baseline_pass_and_holds(tmp_path: Path):
    prev = _base_prod_manifest("v1")
    res_base = evaluate_delta_gate(prev, None)
    assert res_base["passed"] is True and res_base["baseline"] is True

    ok = _base_prod_manifest(
        "v2",
        raw_size_bytes=1200,
        gz_size_bytes=320,
        operator_route_counts={"KMB": 60, "CTB": 24, "GMB": 20},
        operator_stop_counts={"KMB": 300, "CTB": 120, "GMB": 100},
    )
    assert evaluate_delta_gate(ok, prev)["passed"] is True

    bad_route = _base_prod_manifest("v2", operator_route_counts={"KMB": 39, "CTB": 30, "GMB": 20})
    assert any(h["reason"] == "operator_route_delta_exceeded:KMB" for h in evaluate_delta_gate(bad_route, prev)["holds"])

    bad_stop = _base_prod_manifest("v2", operator_stop_counts={"KMB": 250, "CTB": 150, "GMB": 125})
    assert any(h["reason"] == "operator_stop_delta_exceeded:GMB" for h in evaluate_delta_gate(bad_stop, prev)["holds"])

    bad_size = _base_prod_manifest("v2", raw_size_bytes=1250, gz_size_bytes=500)
    reasons = {h["reason"] for h in evaluate_delta_gate(bad_size, prev)["holds"]}
    assert "raw_size_bytes_delta_exceeded" in reasons and "gz_size_bytes_delta_exceeded" in reasons

    bad_op = _base_prod_manifest("v2", operator_route_counts={"KMB": 50, "CTB": 30, "NEWOP": 10})
    reasons = {h["reason"] for h in evaluate_delta_gate(bad_op, prev)["holds"]}
    assert "operator_route_delta_exceeded:GMB" in reasons
    assert "operator_route_delta_exceeded:NEWOP" in reasons

    assert any(h["reason"] == "schema_version_changed" for h in evaluate_delta_gate(_base_prod_manifest("v2", schema_version=3), prev)["holds"])
    assert any(h["reason"] == "min_app_version_changed" for h in evaluate_delta_gate(_base_prod_manifest("v2", min_app_version="0.2.0"), prev)["holds"])

    # CLI: --prev provided but missing MUST fail closed (exit 1), NOT act as baseline
    curr_path = tmp_path / "curr.json"
    curr_path.write_text(json.dumps(prev), encoding="utf-8")
    proc = subprocess.run(
        [
            sys.executable,
            "-m",
            "pipeline.delta_gate",
            "--current",
            str(curr_path),
            "--prev",
            str(tmp_path / "does_not_exist.json"),
        ],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
    )
    assert proc.returncode == 1
    out = json.loads(proc.stdout)
    assert out["passed"] is False
    assert out["holds"][0]["reason"] == "prev_manifest_missing"


def test_delta_gate_allow_schema_bump(tmp_path: Path):
    prev_v2 = _base_prod_manifest("v2", schema_version=2, min_app_version="0.1.0")
    curr_v3 = _base_prod_manifest("v3", schema_version=3, min_app_version="0.1.0")
    prev_v3 = _base_prod_manifest("v3", schema_version=3, min_app_version="0.1.0")
    curr_v4 = _base_prod_manifest("v4", schema_version=4, min_app_version="0.1.0")
    curr_v3_app = _base_prod_manifest("v3", schema_version=3, min_app_version="0.2.0")

    # 2 -> 3 with exact 2:3 allowlist passes
    res_ok = evaluate_delta_gate(curr_v3, prev_v2, allow_schema_bump=(2, 3))
    assert res_ok["passed"] is True
    assert res_ok["holds"] == []
    assert res_ok["deltas"]["schema_version_bump_allowed"] == {"prev": 2, "curr": 3}

    # 2 -> 3 without flag still holds
    res_no_flag = evaluate_delta_gate(curr_v3, prev_v2)
    assert res_no_flag["passed"] is False
    assert any(h["reason"] == "schema_version_changed" for h in res_no_flag["holds"])

    # 3 -> 4 with 2:3 allowlist holds
    res_wrong_bump = evaluate_delta_gate(curr_v4, prev_v3, allow_schema_bump=(2, 3))
    assert res_wrong_bump["passed"] is False
    assert any(h["reason"] == "schema_version_changed" for h in res_wrong_bump["holds"])

    # 3 -> 4 passes ONLY with exact 3:4 allowlist
    res_3_to_4_ok = evaluate_delta_gate(curr_v4, prev_v3, allow_schema_bump=(3, 4))
    assert res_3_to_4_ok["passed"] is True
    assert res_3_to_4_ok["holds"] == []
    assert res_3_to_4_ok["deltas"]["schema_version_bump_allowed"] == {"prev": 3, "curr": 4}

    # 3 -> 4 without allowlist holds
    res_3_to_4_no_flag = evaluate_delta_gate(curr_v4, prev_v3)
    assert res_3_to_4_no_flag["passed"] is False
    assert any(h["reason"] == "schema_version_changed" for h in res_3_to_4_no_flag["holds"])

    # 4 -> 5 with 3:4 allowlist still holds
    prev_v4 = _base_prod_manifest("v4", schema_version=4, min_app_version="0.1.0")
    curr_v5 = _base_prod_manifest("v5", schema_version=5, min_app_version="0.1.0")
    res_4_to_5_wrong = evaluate_delta_gate(curr_v5, prev_v4, allow_schema_bump=(3, 4))
    assert res_4_to_5_wrong["passed"] is False
    assert any(h["reason"] == "schema_version_changed" for h in res_4_to_5_wrong["holds"])

    # min_app_version change still holds even when schema bump matches
    res_app_change = evaluate_delta_gate(curr_v3_app, prev_v2, allow_schema_bump=(2, 3))
    assert res_app_change["passed"] is False
    assert any(h["reason"] == "min_app_version_changed" for h in res_app_change["holds"])

    # CLI end-to-end check
    prev_p = tmp_path / "prev_v2.json"
    curr_p = tmp_path / "curr_v3.json"
    prev_p.write_text(json.dumps(prev_v2), encoding="utf-8")
    curr_p.write_text(json.dumps(curr_v3), encoding="utf-8")
    proc_ok = subprocess.run(
        [
            sys.executable, "-m", "pipeline.delta_gate",
            "--current", str(curr_p), "--prev", str(prev_p), "--allow-schema-bump", "2:3",
        ],
        cwd=REPO_ROOT, capture_output=True, text=True,
    )
    assert proc_ok.returncode == 0
    assert json.loads(proc_ok.stdout)["passed"] is True


def test_delta_gate_allow_bbi_bootstrap(tmp_path: Path):
    def _with_bbi(ver: str, count: int) -> dict:
        m = _base_prod_manifest(ver, schema_version=3, min_app_version="0.1.0")
        m["table_counts"] = {"bbi_rule": count}
        return m

    prev_0 = _with_bbi("v1", 0)
    curr_90996 = _with_bbi("v2", 90996)
    prev_100 = _with_bbi("v1", 100)
    curr_100000 = _with_bbi("v2", 100000)
    curr_0 = _with_bbi("v2", 0)

    # 1. prev=0 -> curr=90996 WITH allow_bbi_bootstrap passes and records allowance
    res_ok = evaluate_delta_gate(curr_90996, prev_0, allow_bbi_bootstrap=True)
    assert res_ok["passed"] is True
    assert res_ok["holds"] == []
    assert res_ok["deltas"]["bbi_rule_bootstrap_allowed"] == {"prev": 0, "curr": 90996}

    # 2. prev=0 -> curr=90996 WITHOUT allow_bbi_bootstrap holds
    res_no_flag = evaluate_delta_gate(curr_90996, prev_0)
    assert res_no_flag["passed"] is False
    assert any(h["reason"] == "bbi_rule_delta_exceeded" for h in res_no_flag["holds"])
    assert "bbi_rule_bootstrap_allowed" not in res_no_flag["deltas"]

    # 3. prev=100 -> curr=100000 WITH allow_bbi_bootstrap still holds
    res_nonzero = evaluate_delta_gate(curr_100000, prev_100, allow_bbi_bootstrap=True)
    assert res_nonzero["passed"] is False
    assert any(h["reason"] == "bbi_rule_delta_exceeded" for h in res_nonzero["holds"])
    assert "bbi_rule_bootstrap_allowed" not in res_nonzero["deltas"]

    # 4. prev=0 -> curr=0 WITH allow_bbi_bootstrap matches existing rule (_ratio_delta(0, 0) == 0.0 -> passes)
    res_zero_zero = evaluate_delta_gate(curr_0, prev_0, allow_bbi_bootstrap=True)
    assert res_zero_zero["passed"] is True
    assert res_zero_zero["holds"] == []
    assert res_zero_zero["deltas"]["bbi_rule"] == {"prev": 0, "curr": 0, "ratio": 0.0}
    assert "bbi_rule_bootstrap_allowed" not in res_zero_zero["deltas"]

    # CLI end-to-end check
    prev_p = tmp_path / "prev_bbi0.json"
    curr_p = tmp_path / "curr_bbi90996.json"
    prev_p.write_text(json.dumps(prev_0), encoding="utf-8")
    curr_p.write_text(json.dumps(curr_90996), encoding="utf-8")
    proc_ok = subprocess.run(
        [
            sys.executable, "-m", "pipeline.delta_gate",
            "--current", str(curr_p), "--prev", str(prev_p), "--allow-bbi-bootstrap",
        ],
        cwd=REPO_ROOT, capture_output=True, text=True,
    )
    assert proc_ok.returncode == 0
    out_ok = json.loads(proc_ok.stdout)
    assert out_ok["passed"] is True
    assert out_ok["deltas"]["bbi_rule_bootstrap_allowed"] == {"prev": 0, "curr": 90996}

    proc_hold = subprocess.run(
        [
            sys.executable, "-m", "pipeline.delta_gate",
            "--current", str(curr_p), "--prev", str(prev_p),
        ],
        cwd=REPO_ROOT, capture_output=True, text=True,
    )
    assert proc_hold.returncode == 1
    assert any(h["reason"] == "bbi_rule_delta_exceeded" for h in json.loads(proc_hold.stdout)["holds"])


def test_rollback_unsigned_pointer_verification_and_cli_default(tmp_path: Path):
    priv_b64, reg = _ephemeral_registry("k1")
    history: list[dict[str, Any]] = []
    manifest_bytes_by_ver: dict[str, bytes] = {}
    for ver in ("v1", "v2", "v3", "v4"):
        mf = sign_manifest(_base_prod_manifest(ver), priv_b64, "k1")
        raw_bytes = json.dumps(mf, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        manifest_bytes_by_ver[ver] = raw_bytes
        history = record_release_history(
            history,
            mf,
            release_tag=f"data-{ver}",
            db_url=f"https://example.com/data-{ver}/hophk.db.gz",
            manifest_url=f"https://example.com/data-{ver}/manifest.json",
            manifest_sha256=_sha256_hex(raw_bytes),
        )
    assert [h["data_version"] for h in history] == ["v4", "v3", "v2"]

    hist_path = tmp_path / "history.json"
    latest_path = tmp_path / "latest.json"
    keys_path = tmp_path / "public_keys.json"
    log_path = tmp_path / "rollback.jsonl"
    hist_path.write_text(json.dumps(history), encoding="utf-8")
    keys_path.write_text(json.dumps(reg), encoding="utf-8")
    initial_pointer = build_latest_pointer(history[0], manifest_sha256=history[0]["manifest_sha256"])
    latest_path.write_text(json.dumps(initial_pointer), encoding="utf-8")

    # Reject empty reason / missing version / omitted asset_verifier without skip flag
    with pytest.raises(RollbackError):
        execute_rollback(hist_path, latest_path, reg, target_version="v2", reason="  ", skip_asset_verify=True)
    with pytest.raises(RollbackError):
        execute_rollback(hist_path, latest_path, reg, target_version="v1", reason="too old", skip_asset_verify=True)
    with pytest.raises(RollbackError):
        execute_rollback(hist_path, latest_path, reg, target_version="v2", reason="no verifier")

    # Asset hash mismatch or fetched manifest SHA/sig mismatch fails closed
    v2_mf = history[2]["manifest"]
    with pytest.raises(RollbackError):
        execute_rollback(
            hist_path,
            latest_path,
            reg,
            target_version="v2",
            reason="hash check",
            asset_verifier=lambda _e: {
                "gz_sha256": "f" * 64,
                "gz_size_bytes": v2_mf["gz_size_bytes"],
                "manifest_bytes": manifest_bytes_by_ver["v2"],
            },
        )
    with pytest.raises(RollbackError):
        execute_rollback(
            hist_path,
            latest_path,
            reg,
            target_version="v2",
            reason="bad mf bytes",
            asset_verifier=lambda _e: {
                "gz_sha256": v2_mf["gz_sha256"],
                "gz_size_bytes": v2_mf["gz_size_bytes"],
                "manifest_bytes": b'{"tampered":true}',
            },
        )

    zero_mf = sign_manifest(_base_prod_manifest("vz", table_counts={"route": 0, "stop": 1, "route_stop": 1}), priv_b64, "k1")
    with pytest.raises(RollbackError):
        verify_rollback_target({"manifest": zero_mf}, reg)
    assert json.loads(latest_path.read_text(encoding="utf-8"))["data_version"] == "v4"

    # Tampered target in history fails closed
    bad_hist = json.loads(json.dumps(history))
    bad_hist[2]["manifest"]["raw_size_bytes"] = 999999
    bad_hist_path = tmp_path / "bad_history.json"
    bad_hist_path.write_text(json.dumps(bad_hist), encoding="utf-8")
    with pytest.raises(RollbackError):
        execute_rollback(bad_hist_path, latest_path, reg, target_version="v2", reason="tampered", skip_asset_verify=True)

    # Valid rollback writes UNSIGNED pointer; signed manifest in history remains valid/unmutated
    event = execute_rollback(
        hist_path,
        latest_path,
        reg,
        target_version="v2",
        reason="Regression in v4",
        log_path=log_path,
        asset_verifier=lambda _e: {
            "gz_sha256": v2_mf["gz_sha256"],
            "gz_size_bytes": v2_mf["gz_size_bytes"],
            "manifest_bytes": manifest_bytes_by_ver["v2"],
        },
    )
    assert event["previous_version"] == "v4"
    assert event["target_version"] == "v2"
    assert event["asset_verified"] is True

    latest_after = json.loads(latest_path.read_text(encoding="utf-8"))
    assert set(latest_after.keys()) == {
        "data_version",
        "release_tag",
        "db_url",
        "manifest_url",
        "manifest_sha256",
        "rollback_from",
        "rollback_reason",
    }
    assert "signature" not in latest_after
    assert latest_after["data_version"] == "v2"
    assert latest_after["manifest_sha256"] == _sha256_hex(manifest_bytes_by_ver["v2"])
    # History signed manifest still verifies cleanly!
    verify_manifest(json.loads(hist_path.read_text(encoding="utf-8"))[2]["manifest"], reg)
    assert len(log_path.read_text(encoding="utf-8").strip().splitlines()) == 1

    # CLI with explicit --skip-asset-verify succeeds offline
    cli_ok = subprocess.run(
        [
            sys.executable,
            "-m",
            "pipeline.rollback",
            "--history",
            str(hist_path),
            "--latest",
            str(latest_path),
            "--keys",
            str(keys_path),
            "--target-version",
            "v3",
            "--reason",
            "offline test",
            "--skip-asset-verify",
        ],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
    )
    assert cli_ok.returncode == 0, cli_ok.stderr
    assert json.loads(cli_ok.stdout)["asset_verified"] is False


def test_fetch_live_tier_a_security_retry_cache_and_fanout(tmp_path: Path):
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

    out_dir = tmp_path / "raw"
    outside_dir = tmp_path / "outside"
    outside_dir.mkdir()
    fetcher = LiveFetcher(
        out_dir,
        min_interval_sec=0.5,
        max_retries=3,
        backoff_base_sec=0.25,
        backoff_cap_sec=5.0,
        transport=fake_transport,
        clock=fake_clock,
        sleeper=fake_sleep,
    )

    # Non-Tier-A (B_eta_exception / excluded) sources rejected before any transport call
    for bad_sid in ("tram_eta", "star_ferry_eta", "gtfs_excluded_agencies"):
        with pytest.raises(FetchError):
            fetcher.fetch_one(bad_sid, f"{bad_sid}.json")

    # Scheme / host / userinfo / port overrides rejected before any transport call
    for bad_url in (
        "http://data.etabus.gov.hk/v1/transport/kmb/route/",
        "https://evil.example/v1/transport/kmb/route/",
        "https://user:pass@data.etabus.gov.hk/v1/transport/kmb/route/",
        "https://data.etabus.gov.hk:8443/v1/transport/kmb/route/",
    ):
        with pytest.raises(FetchError):
            fetcher.fetch_one("kmb_route", "kmb/bad.json", url_override=bad_url)

    # Path traversal, absolute path, and symlink escape rejected before any transport call
    escape_link = out_dir / "link_out"
    escape_link.symlink_to(outside_dir)
    for bad_rel in (
        "../escape.txt",
        "kmb/../../escape.txt",
        str(outside_dir / "abs.txt"),
        "link_out/escaped.json",
    ):
        with pytest.raises(FetchError):
            fetcher.fetch_one("kmb_route", bad_rel)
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
    (out_dir / "kmb/routes.json").write_bytes(b"CORRUPTED")
    rec3 = fetcher.fetch_one("kmb_route", "kmb/routes.json")
    assert rec3["cached"] is False
    assert len(calls) == 4

    # Poisoned resume_state.json entry pointing outside out_dir fails closed on cache read
    fetcher._state["kmb_route:https://data.etabus.gov.hk/v1/transport/kmb/route/"]["file"] = "../outside/pwn.json"
    with pytest.raises(FetchError):
        fetcher.fetch_one("kmb_route", "kmb/routes.json")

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
    assert (out_dir / "raw_manifest.json").exists()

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

    triggers = wf.get("on") or wf.get(True)
    assert set(triggers.keys()) == {"schedule", "workflow_dispatch"}
    assert triggers["schedule"] == [{"cron": "0 19 * * 6"}]
    assert triggers["workflow_dispatch"]["inputs"]["dry_run"]["default"] is True
    assert triggers["workflow_dispatch"]["inputs"]["allow_schema_bump"]["default"] == ""
    assert triggers["workflow_dispatch"]["inputs"]["allow_bbi_bootstrap"]["type"] == "boolean"
    assert triggers["workflow_dispatch"]["inputs"]["allow_bbi_bootstrap"]["default"] is False
    assert triggers["workflow_dispatch"]["inputs"]["max_delta_override"]["type"] == "string"
    assert triggers["workflow_dispatch"]["inputs"]["max_delta_override"]["default"] == ""

    assert wf["permissions"] == {"contents": "read"}
    assert wf["concurrency"] == {"group": "publish-data", "cancel-in-progress": False}
    assert wf["jobs"]["dry_run_build"]["permissions"] == {"contents": "read"}
    assert "github.event_name == 'schedule'" in wf["jobs"]["publish_live"]["if"]
    assert "github.event_name == 'workflow_dispatch'" in wf["jobs"]["dry_run_build"]["if"]

    # ZERO ${{ }} expression interpolation inside any run: block (GHA injection guard)
    for job_name, job in wf["jobs"].items():
        for step in job.get("steps", []):
            run_script = step.get("run", "")
            assert "${{" not in run_script, f"Unsafe expression in {job_name}/{step.get('name')}"

    assert "--allow-schema-bump 2:3" not in raw_yaml
    assert "^[A-Za-z0-9._-]{1,64}$" in raw_yaml
    assert "Fetch existing Pages history.json and latest.json" in raw_yaml
    assert "build_latest_pointer" in raw_yaml
    assert "manifest_sha256" in raw_yaml
    assert "gh release view" in raw_yaml
    assert "gh release delete" not in raw_yaml
    assert "pipeline.signing verify" in raw_yaml
    assert "pipeline.signing sign" in raw_yaml
    assert "--privkey-env ED25519_PRIVATE_KEY" in raw_yaml
    assert raw_yaml.index("Verify Release assets") < raw_yaml.index("Deploy to GitHub Pages")


@pytest.mark.parametrize(
    ("event_name", "override_val", "expected_rc", "expected_arg"),
    [
        ("workflow_dispatch", "0.21", 0, "--max-delta 0.21"),
        ("workflow_dispatch", "0.25", 0, "--max-delta 0.25"),
        ("workflow_dispatch", "0.20", 1, None),
        ("workflow_dispatch", "0.30", 1, None),
        ("workflow_dispatch", "abc", 1, None),
        ("workflow_dispatch", "nan", 1, None),
        ("workflow_dispatch", "inf", 1, None),
        ("workflow_dispatch", "", 0, ""),
        ("schedule", "0.21", 0, ""),
    ],
)
def test_publish_workflow_max_delta_override_validation(
    tmp_path: Path,
    event_name: str,
    override_val: str,
    expected_rc: int,
    expected_arg: str | None,
) -> None:
    import yaml

    wf = yaml.safe_load((REPO_ROOT / ".github" / "workflows" / "publish_data.yml").read_text(encoding="utf-8"))
    step = next(
        s for s in wf["jobs"]["publish_live"]["steps"]
        if s.get("name") == "Run delta gate vs previous live manifest (404=baseline)"
    )
    run_script = step["run"].replace(
        'python3 -m pipeline.delta_gate "${DELTA_ARGS[@]}"',
        'echo "ARGS:${DELTA_ARGS[*]}"',
    )
    prev_dir = tmp_path / "t10_prev"
    prev_dir.mkdir()
    (prev_dir / "prev_manifest.json").write_text("{}", encoding="utf-8")
    script = run_script.replace("/tmp/t10_prev", str(prev_dir))

    env = {
        "PATH": "/opt/pyenv/versions/3.12.16/bin:/usr/local/bin:/usr/bin:/bin",
        "EVENT_NAME": event_name,
        "INPUT_ALLOW_SCHEMA_BUMP": "",
        "INPUT_ALLOW_BBI_BOOTSTRAP": "false",
        "INPUT_MAX_DELTA_OVERRIDE": override_val,
    }
    proc = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True)
    assert proc.returncode == expected_rc, f"stderr={proc.stderr!r} stdout={proc.stdout!r}"
    if expected_rc == 0:
        if expected_arg:
            assert expected_arg in proc.stdout
        else:
            assert "--max-delta" not in proc.stdout
    else:
        assert "Invalid max_delta_override" in proc.stderr

