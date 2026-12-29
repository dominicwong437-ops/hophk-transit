"""Offline mocked tests for T10b key pinning, --prod build mode, live adapters, and workflow wiring."""

from __future__ import annotations

import ast
import base64
import io
import json
import stat
import subprocess
import sys
import textwrap
import zipfile
from pathlib import Path
from typing import Any

import pytest
import yaml
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

from pipeline.tests.bbi_fixture_transport import mock_bbi_fixture_response
from pipeline.build_db import (
    LIVE_OPERATOR_ROUTE_FLOORS,
    LIVE_OPERATOR_STOP_FLOORS,
    build_database,
)
from pipeline.fetch_live import (
    FetchError,
    LiveFetcher,
    fetch_all_tier_a_snapshots,
    safe_unzip_gtfs,
)
from pipeline.signing import (
    DEFAULT_PUBLIC_KEYS_PATH,
    ManifestVerificationError,
    generate_ephemeral_keypair,
    load_public_keys,
    sign_manifest,
    verify_manifest,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
FIXTURES_DIR = REPO_ROOT / "pipeline" / "fixtures"
WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "publish_data.yml"


def _make_gtfs_zip(gtfs_dir: Path) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for p in sorted(gtfs_dir.glob("*.txt")):
            zf.write(p, arcname=p.name)
    return buf.getvalue()


def test_pinned_public_keys_k1_and_k2():
    reg = load_public_keys(DEFAULT_PUBLIC_KEYS_PATH)
    keys = reg["keys"]
    assert set(keys.keys()) == {"k1", "k2"}
    assert keys["k1"]["public_key_b64"] == "+llfsCFBBo44zYbVLTDkMD5GuKRP4+YZ6coJ77HuOSg="
    assert keys["k1"]["role"] == "active"
    assert keys["k1"]["status"] == "active"
    assert keys["k2"]["public_key_b64"] == "CIa//jlxNaXo3F89YoKMuFRboGh4lyF4FPj4cj6GkYs="
    assert keys["k2"]["role"] == "backup"
    assert keys["k2"]["status"] == "active"
    for kid, entry in keys.items():
        assert entry["algorithm"] == "ed25519"
        raw = base64.b64decode(entry["public_key_b64"], validate=True)
        assert len(raw) == 32
        Ed25519PublicKey.from_public_bytes(raw)
        assert "priv" not in json.dumps(entry).lower()

    # Signature from an unrelated ephemeral key claiming key_id='k1' MUST fail closed
    eph_priv, _ = generate_ephemeral_keypair()
    mf = {
        "schema_version": 2,
        "min_app_version": "0.1.0",
        "data_version": "test-1",
        "dry_run": False,
        "allow_quarantine": False,
        "quarantine_allowed": False,
        "unexpected_quarantine_count": 0,
        "failed_gates": [],
    }
    signed = sign_manifest(mf, eph_priv, "k1")
    with pytest.raises(ManifestVerificationError):
        verify_manifest(signed, reg)


def test_build_db_prod_mode_guards_and_quarantine_report(tmp_path: Path):
    out_db = tmp_path / "prod.db"
    out_gz = tmp_path / "prod.db.gz"
    out_mf = tmp_path / "prod_manifest.json"
    qr_path = tmp_path / "quarantine_report.json"

    # Reject prod + allow_quarantine in API and CLI
    with pytest.raises(ValueError):
        build_database(out_db, out_mf, prod=True, allow_quarantine=True)
    proc_bad = subprocess.run(
        [
            sys.executable,
            "-m",
            "pipeline.build_db",
            "--prod",
            "--allow-quarantine",
            "--out",
            str(out_db),
            "--manifest",
            str(out_mf),
        ],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
    )
    assert proc_bad.returncode == 2
    assert not out_db.exists()

    # Fixture build with --prod MUST fail live floors AND quarantine_empty, keep dry_run=True,
    # write NO db/gz/manifest, and emit ONLY quarantine_report.json
    mf = build_database(
        out_db,
        out_mf,
        gz_out_path=out_gz,
        prod=True,
        quarantine_report_path=qr_path,
        data_version="prod-fixture-fail",
    )
    assert mf["dry_run"] is True
    assert "operator_fixture_floors" in mf["failed_gates"]
    assert "quarantine_empty" in mf["failed_gates"]
    assert not out_db.exists() and not out_gz.exists() and not out_mf.exists()
    assert qr_path.exists()
    qr = json.loads(qr_path.read_text(encoding="utf-8"))
    assert qr["expected_excluded_count"] == 8
    assert qr["unexpected_quarantine_count"] == 4
    assert len(qr["unexpected_sample"]) == 4

    # Live floors are strictly >> 1 across major operators
    assert LIVE_OPERATOR_ROUTE_FLOORS["KMB"] >= 200
    assert LIVE_OPERATOR_ROUTE_FLOORS["CTB"] >= 100
    assert LIVE_OPERATOR_ROUTE_FLOORS["GMB"] >= 200
    assert LIVE_OPERATOR_STOP_FLOORS["KMB/LWB"] >= 1000
    assert LIVE_OPERATOR_STOP_FLOORS["CTB"] >= 500


def test_build_db_prod_clean_emits_dry_run_false(tmp_path: Path):
    # Copy clean fixtures and strip intentional bad rows so strict --prod passes with custom floors
    clean_dir = tmp_path / "clean_fx"
    for sub in ("gtfs_en", "gtfs_tc", "kmb", "ctb", "nlb", "gmb", "mtr_x4", "bbi"):
        src = FIXTURES_DIR / sub
        dst = clean_dir / sub
        dst.mkdir(parents=True)
        for p in src.iterdir():
            if p.is_file():
                (dst / p.name).write_bytes(p.read_bytes())

    # Remove intentional fixture defects from copied gtfs_en/tc and kmb
    for gdir in (clean_dir / "gtfs_en", clean_dir / "gtfs_tc"):
        for fname, drop in (
            ("routes.txt", "UNK"),
            ("trips.txt", "T1001_BAD"),
        ):
            lines = (gdir / fname).read_text(encoding="utf-8").splitlines()
            (gdir / fname).write_text("\n".join(l for l in lines if drop not in l) + "\n", encoding="utf-8")
    kmb_routes = json.loads((clean_dir / "kmb" / "routes.json").read_text(encoding="utf-8"))
    kmb_routes["data"] = [r for r in kmb_routes["data"] if r.get("bound") in ("I", "O")]
    (clean_dir / "kmb" / "routes.json").write_text(json.dumps(kmb_routes), encoding="utf-8")
    kmb_rs = json.loads((clean_dir / "kmb" / "route_stops.json").read_text(encoding="utf-8"))
    kmb_rs["data"] = [r for r in kmb_rs["data"] if r.get("stop") != "ORPHAN999"]
    (clean_dir / "kmb" / "route_stops.json").write_text(json.dumps(kmb_rs), encoding="utf-8")

    # Provide TD Routes & Fares XML covering fixture GTFS route_ids so journey_time_populated passes.
    jt_dir = clean_dir / "td_routes_fares_xml"
    jt_dir.mkdir(parents=True, exist_ok=True)
    jt_items = "".join(
        f"<ROUTE><ROUTE_ID>{rid}</ROUTE_ID><JOURNEY_TIME>35</JOURNEY_TIME></ROUTE>"
        for rid in ("1001", "1002", "1003", "1005", "1006", "1007", "1008", "1009", "1010", "2002337", "2006408", "4001", "4002", "7005", "7006")
    )
    (jt_dir / "ROUTE_BUS.xml").write_bytes(
        f'<?xml version="1.0" encoding="UTF-8"?><dataroot>{jt_items}</dataroot>'.encode("utf-8")
    )

    out_db = tmp_path / "ok.db"
    out_mf = tmp_path / "ok_manifest.json"
    mf = build_database(
        out_db,
        out_mf,
        fixtures_dir=clean_dir,
        prod=True,
        operator_floors={k: 1 for k in LIVE_OPERATOR_ROUTE_FLOORS},
        operator_stop_floors={k: 1 for k in LIVE_OPERATOR_STOP_FLOORS},
        data_version="prod-clean-1",
    )
    assert mf["failed_gates"] == []
    assert mf["dry_run"] is False
    assert mf["allow_quarantine"] is False
    assert mf["unexpected_quarantine_count"] == 0
    assert mf["expected_excluded_count"] == 8
    assert out_db.exists() and out_mf.exists()


def test_safe_unzip_gtfs_guards(tmp_path: Path):
    # Valid zip extracts .txt files
    valid_bytes = _make_gtfs_zip(FIXTURES_DIR / "gtfs_en")
    out_ok = tmp_path / "ok"
    extracted = safe_unzip_gtfs(valid_bytes, out_ok)
    assert "routes.txt" in extracted and "stops.txt" in extracted

    # Zip-slip ../ rejected
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as zf:
        zf.writestr("../escape.txt", "pwn")
    with pytest.raises(FetchError):
        safe_unzip_gtfs(buf.getvalue(), tmp_path / "slip")

    # Absolute path rejected
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as zf:
        zf.writestr("/etc/passwd.txt", "pwn")
    with pytest.raises(FetchError):
        safe_unzip_gtfs(buf.getvalue(), tmp_path / "abs")

    # Symlink rejected
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as zf:
        zi = zipfile.ZipInfo("link.txt")
        zi.external_attr = (stat.S_IFLNK | 0o777) << 16
        zf.writestr(zi, "/etc/passwd")
    with pytest.raises(FetchError):
        safe_unzip_gtfs(buf.getvalue(), tmp_path / "sym")

    # Uncompressed size cap rejected
    with pytest.raises(FetchError):
        safe_unzip_gtfs(valid_bytes, tmp_path / "bomb", max_total_bytes=10)


def test_fetch_all_tier_a_snapshots_mocked_e2e(tmp_path: Path):
    gtfs_en_zip = _make_gtfs_zip(FIXTURES_DIR / "gtfs_en")
    gtfs_tc_zip = _make_gtfs_zip(FIXTURES_DIR / "gtfs_tc")
    ctb_routes = json.loads((FIXTURES_DIR / "ctb" / "routes.json").read_text(encoding="utf-8"))
    ctb_rs = json.loads((FIXTURES_DIR / "ctb" / "route_stops.json").read_text(encoding="utf-8"))
    ctb_stops = json.loads((FIXTURES_DIR / "ctb" / "stops.json").read_text(encoding="utf-8"))
    nlb_routes = json.loads((FIXTURES_DIR / "nlb" / "routes.json").read_text(encoding="utf-8"))
    nlb_stops = json.loads((FIXTURES_DIR / "nlb" / "stops.json").read_text(encoding="utf-8"))
    gmb_routes = json.loads((FIXTURES_DIR / "gmb" / "routes.json").read_text(encoding="utf-8"))
    gmb_details = json.loads((FIXTURES_DIR / "gmb" / "route_details.json").read_text(encoding="utf-8"))
    gmb_rs = json.loads((FIXTURES_DIR / "gmb" / "route_stops.json").read_text(encoding="utf-8"))
    gmb_stops = json.loads((FIXTURES_DIR / "gmb" / "stops.json").read_text(encoding="utf-8"))

    routes_map: dict[str, bytes] = {
        "https://static.data.gov.hk/td/pt-headway-en/gtfs.zip": gtfs_en_zip,
        "https://static.data.gov.hk/td/pt-headway-tc/gtfs.zip": gtfs_tc_zip,
        "https://data.etabus.gov.hk/v1/transport/kmb/route/": (FIXTURES_DIR / "kmb" / "routes.json").read_bytes(),
        "https://data.etabus.gov.hk/v1/transport/kmb/stop": (FIXTURES_DIR / "kmb" / "stops.json").read_bytes(),
        "https://data.etabus.gov.hk/v1/transport/kmb/route-stop": (FIXTURES_DIR / "kmb" / "route_stops.json").read_bytes(),
        "https://rt.data.gov.hk/v2/transport/citybus/route/CTB": json.dumps(ctb_routes).encode("utf-8"),
        "https://rt.data.gov.hk/v2/transport/nlb/route.php?action=list": json.dumps(nlb_routes).encode("utf-8"),
        "https://data.etagmb.gov.hk/route": json.dumps(gmb_routes).encode("utf-8"),
        "https://opendata.mtr.com.hk/data/mtr_lines_and_stations.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_lines_and_stations.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/mtr_lines_fares.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_lines_fares.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/light_rail_routes_and_stops.csv": (FIXTURES_DIR / "mtr_x4" / "lrt_routes_and_stops.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/light_rail_fares.csv": (FIXTURES_DIR / "mtr_x4" / "lrt_fares.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/mtr_bus_routes.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_bus_routes.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/mtr_bus_stops.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_bus_stops.csv").read_bytes(),
        "https://data.gov.hk/en-data/dataset/hk-landsd-openmap-development-hkms-digital-geocom/igeocom.json": (FIXTURES_DIR / "mtr_x4" / "landsd_igeocom.json").read_bytes(),
    }

    def fake_transport(url: str, _method: str, _body: bytes | None, _timeout: float):
        if url in routes_map:
            return 200, routes_map[url], {}
        if "portal.csdi.gov.hk/" in url:
            return 200, (FIXTURES_DIR / "mtr_x4" / "csdi_mtr_mst.geojson").read_bytes(), {}
        if "/citybus/route-stop/CTB/" in url:
            parts = url.rstrip("/").split("/")
            rcode, direction = parts[-2], parts[-1]
            dcode = "O" if direction == "outbound" else "I"
            rows = [r for r in ctb_rs["data"] if r["route"] == rcode and r["dir"] == dcode]
            return 200, json.dumps({"data": rows}).encode("utf-8"), {}
        if "/citybus/stop/" in url:
            sid = url.rstrip("/").split("/")[-1]
            hit = next((s for s in ctb_stops["data"] if s["stop"] == sid), {})
            return 200, json.dumps({"data": hit}).encode("utf-8"), {}
        if "nlb/stop.php?action=list&routeId=" in url:
            rid = url.split("routeId=")[1]
            return 200, json.dumps({"stops": nlb_stops["routeStops"].get(rid, [])}).encode("utf-8"), {}
        if url.startswith("https://data.etagmb.gov.hk/route/"):
            parts = url.rstrip("/").split("/")
            reg, code = parts[-2], parts[-1]
            rows = [d for d in gmb_details["data"] if d["region"] == reg and d["route_code"] == code]
            return 200, json.dumps({"data": rows}).encode("utf-8"), {}
        if url.startswith("https://data.etagmb.gov.hk/route-stop/"):
            parts = url.rstrip("/").split("/")
            rid, rseq = int(parts[-2]), int(parts[-1])
            rows = [r for r in gmb_rs["data"] if r["route_id"] == rid and r["route_seq"] == rseq]
            return 200, json.dumps({"data": {"route_stops": rows}}).encode("utf-8"), {}
        if url.startswith("https://data.etagmb.gov.hk/stop/"):
            sid = int(url.rstrip("/").split("/")[-1])
            hit = next((s for s in gmb_stops["data"] if s["stop_id"] == sid), {})
            return 200, json.dumps({"data": hit}).encode("utf-8"), {}
        if (bbi_resp := mock_bbi_fixture_response(url)) is not None:
            return bbi_resp
        return 404, b"not found", {}

    now = [0.0]
    fetcher = LiveFetcher(
        tmp_path / "live_raw",
        min_interval_sec=0.0,
        transport=fake_transport,
        clock=lambda: now[0],
        sleeper=lambda s: now.__setitem__(0, now[0] + s),
    )
    raw_mf = fetch_all_tier_a_snapshots(
        fetcher,
        igeocom_url="https://data.gov.hk/en-data/dataset/hk-landsd-openmap-development-hkms-digital-geocom/igeocom.json",
    )
    assert raw_mf["file_count"] > 20
    assert raw_mf["stats"]["request_count"] == raw_mf["file_count"]
    assert raw_mf["stats"]["bytes_fetched"] > 0

    snap_dir = tmp_path / "live_raw" / "snapshots"
    for rel in (
        "gtfs_en/routes.txt",
        "gtfs_tc/routes.txt",
        "kmb/routes.json",
        "ctb/routes.json",
        "ctb/stops.json",
        "nlb/stops.json",
        "gmb/route_details.json",
        "mtr_x4/mtr_lines_and_stations.csv",
        "mtr_x4/lrt_routes_and_stops.csv",
    ):
        assert (snap_dir / rel).exists(), f"Missing {rel}"

    # Materialized snapshot dir feeds straight into build_database (using repo curated OSM rail snapshot)!
    mf = build_database(
        tmp_path / "from_live.db",
        tmp_path / "from_live_manifest.json",
        fixtures_dir=snap_dir,
        allow_quarantine=True,
        data_version="mock-live-1",
    )
    assert mf["failed_gates"] == []
    assert mf["table_counts"]["route"] >= 20


def test_t10b_publish_workflow_wiring():
    raw_yaml = WORKFLOW_PATH.read_text(encoding="utf-8")
    wf = yaml.safe_load(raw_yaml)

    triggers = wf.get("on") or wf.get(True)
    assert set(triggers.keys()) == {"schedule", "workflow_dispatch"}
    assert triggers["schedule"] == [{"cron": "0 19 * * 6"}]
    assert triggers["workflow_dispatch"]["inputs"]["dry_run"]["default"] is True

    # ZERO ${{ }} in run blocks; valid Python syntax in all inline python blocks
    for jname, job in wf["jobs"].items():
        for step in job.get("steps", []):
            run = step.get("run", "")
            assert "${{" not in run, f"Unsafe expr in {jname}/{step.get('name')}"
            if "python3 - <<'PY'" in run:
                block = run.split("python3 - <<'PY'\n", 1)[1].split("\nPY", 1)[0]
                ast.parse(textwrap.dedent(block))

    # Live job MUST run fetch_live -> build_db --prod (NO --allow-quarantine) -> upload artifact on fail
    live_steps = wf["jobs"]["publish_live"]["steps"]
    live_runs = "\n".join(s.get("run", "") for s in live_steps)
    assert "pipeline.fetch_live" in live_runs
    assert "pipeline.build_db" in live_runs
    assert "--prod" in live_runs
    assert "--allow-quarantine" not in live_runs
    assert "--quarantine-report" in live_runs
    assert any(s.get("name") == "Upload quarantine split report on build failure" and s.get("if") == "failure()" for s in live_steps)
    assert "prev_manifest.json" in live_runs
    assert "validate_prev_manifest_url" in live_runs
    assert "verify_prev_manifest" in live_runs
    assert "if mf_sha and actual_sha != mf_sha" not in live_runs
    # All uses: actions must be pinned to full 40-char commit SHAs (no floating @v4 tags)
    import re
    for jname, job in wf["jobs"].items():
        for step in job.get("steps", []):
            uses = step.get("uses")
            if uses:
                assert re.fullmatch(r"[^@]+@[0-9a-f]{40}", uses), f"Unpinned action in {jname}: {uses}"
    assert raw_yaml.index("Fetch live Tier-A sources") < raw_yaml.index("Build strict production SQLite DB") < raw_yaml.index("Run delta gate vs previous live manifest") < raw_yaml.index("Sign manifest") < raw_yaml.index("Create immutable GitHub Release") < raw_yaml.index("Verify Release assets") < raw_yaml.index("Deploy to GitHub Pages")


def test_prev_manifest_url_sha_and_signature_guards():
    import hashlib
    from pipeline.rollback import RollbackError, validate_prev_manifest_url, verify_prev_manifest

    repo = "dominicwong437-ops/hophk-transit"
    # Valid URLs
    ok_rel = f"https://github.com/{repo}/releases/download/data-1/manifest.json"
    ok_pages = "https://dominicwong437-ops.github.io/hophk-transit/v1/manifest.json"
    assert validate_prev_manifest_url(ok_rel, repo) == ok_rel
    assert validate_prev_manifest_url(ok_pages, repo) == ok_pages

    # Disallowed hosts / paths / schemes / traversal
    for bad_url in (
        None,
        "",
        f"http://github.com/{repo}/releases/download/data-1/manifest.json",
        f"https://user:pass@github.com/{repo}/releases/download/data-1/manifest.json",
        f"https://github.com/{repo}:8443/releases/download/data-1/manifest.json",
        f"https://github.com/{repo}/raw/main/manifest.json",
        "https://github.com/other/repo/releases/download/data-1/manifest.json",
        "https://evil.example/dominicwong437-ops/hophk-transit/releases/download/data-1/manifest.json",
        "https://dominicwong437-ops.github.io/other-repo/v1/manifest.json",
        "https://other.github.io/hophk-transit/v1/manifest.json",
        f"https://github.com/{repo}/releases/download/../other/manifest.json",
        f"https://github.com/{repo}/releases/download/%2e%2e/other/manifest.json",
    ):
        with pytest.raises(RollbackError):
            validate_prev_manifest_url(bad_url, repo)

    priv_b64, pub_b64 = generate_ephemeral_keypair()
    reg = {
        "version": 1,
        "keys": {
            "k1": {"algorithm": "ed25519", "public_key_b64": pub_b64, "role": "active", "status": "active"}
        },
    }
    base_mf = {
        "schema_version": 2,
        "min_app_version": "0.1.0",
        "data_version": "data-1",
        "dry_run": False,
        "allow_quarantine": False,
        "quarantine_allowed": False,
        "unexpected_quarantine_count": 0,
        "failed_gates": [],
    }
    signed = sign_manifest(base_mf, priv_b64, "k1")
    mf_bytes = json.dumps(signed, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    mf_sha = hashlib.sha256(mf_bytes).hexdigest()

    # Valid case passes
    verified = verify_prev_manifest(
        {"data_version": "data-1", "manifest_url": ok_rel, "manifest_sha256": mf_sha},
        mf_bytes,
        github_repository=repo,
        public_keys_registry=reg,
    )
    assert verified["data_version"] == "data-1"

    # Missing, empty, malformed, uppercase, or mismatched sha256 fails closed
    for bad_sha in (None, "", "   ", "abc", mf_sha.upper(), "0" * 64):
        with pytest.raises(RollbackError):
            verify_prev_manifest(
                {"data_version": "data-1", "manifest_url": ok_rel, "manifest_sha256": bad_sha},
                mf_bytes,
                github_repository=repo,
                public_keys_registry=reg,
            )

    # Bad Ed25519 signature (even with matching sha256) fails closed
    other_priv, _ = generate_ephemeral_keypair()
    bad_sig_mf = sign_manifest(base_mf, other_priv, "k1")
    bad_sig_bytes = json.dumps(bad_sig_mf).encode("utf-8")
    with pytest.raises(RollbackError):
        verify_prev_manifest(
            {
                "data_version": "data-1",
                "manifest_url": ok_rel,
                "manifest_sha256": hashlib.sha256(bad_sig_bytes).hexdigest(),
            },
            bad_sig_bytes,
            github_repository=repo,
            public_keys_registry=reg,
        )

    # Bad host fails closed even when sha256 and signature match
    with pytest.raises(RollbackError):
        verify_prev_manifest(
            {
                "data_version": "data-1",
                "manifest_url": "https://evil.example/manifest.json",
                "manifest_sha256": mf_sha,
            },
            mf_bytes,
            github_repository=repo,
            public_keys_registry=reg,
        )


def test_fetch_live_gmb_invalid_ids_quarantined_and_igeocom_host_guard(tmp_path: Path):
    gtfs_en_zip = _make_gtfs_zip(FIXTURES_DIR / "gtfs_en")
    gtfs_tc_zip = _make_gtfs_zip(FIXTURES_DIR / "gtfs_tc")
    ig_bytes = (FIXTURES_DIR / "mtr_x4" / "landsd_igeocom.json").read_bytes()
    ig_url = "https://data.gov.hk/en-data/dataset/hk-landsd-openmap-development-hkms-digital-geocom/igeocom.json"

    gmb_routes = {"data": {"routes": {"HKI": ["1"]}}}
    gmb_detail_mixed = {
        "data": [
            {
                "route_id": 2000101,
                "directions": [
                    {"route_seq": 1, "orig_en": "A", "dest_en": "B"},
                    {"route_seq": 0, "orig_en": "BAD", "dest_en": "ZERO"},
                    {"route_seq": -2, "orig_en": "BAD", "dest_en": "NEG"},
                    {"route_seq": True, "orig_en": "BAD", "dest_en": "BOOL"},
                    {"route_seq": "../evil", "orig_en": "BAD", "dest_en": "SLIP"},
                ],
            },
            {"route_id": 0, "directions": [{"route_seq": 1}]},
            {"route_id": "123/456", "route_seq": 1},
            {"route_id": None, "route_seq": 1},
            {"route_id": "2000102", "route_seq": "2"},
        ]
    }

    seen_urls: list[str] = []
    routes_map: dict[str, bytes] = {
        "https://static.data.gov.hk/td/pt-headway-en/gtfs.zip": gtfs_en_zip,
        "https://static.data.gov.hk/td/pt-headway-tc/gtfs.zip": gtfs_tc_zip,
        "https://data.etabus.gov.hk/v1/transport/kmb/route/": b'{"data":[]}',
        "https://data.etabus.gov.hk/v1/transport/kmb/stop": b'{"data":[]}',
        "https://data.etabus.gov.hk/v1/transport/kmb/route-stop": b'{"data":[]}',
        "https://rt.data.gov.hk/v2/transport/citybus/route/CTB": b'{"data":[]}',
        "https://rt.data.gov.hk/v2/transport/nlb/route.php?action=list": b'{"routes":[]}',
        "https://data.etagmb.gov.hk/route": json.dumps(gmb_routes).encode("utf-8"),
        "https://data.etagmb.gov.hk/route/HKI/1": json.dumps(gmb_detail_mixed).encode("utf-8"),
        "https://data.etagmb.gov.hk/route-stop/2000101/1": json.dumps({"data": {"route_stops": []}}).encode("utf-8"),
        "https://data.etagmb.gov.hk/route-stop/2000102/2": json.dumps({"data": {"route_stops": []}}).encode("utf-8"),
        "https://opendata.mtr.com.hk/data/mtr_lines_and_stations.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_lines_and_stations.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/mtr_lines_fares.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_lines_fares.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/light_rail_routes_and_stops.csv": (FIXTURES_DIR / "mtr_x4" / "lrt_routes_and_stops.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/light_rail_fares.csv": (FIXTURES_DIR / "mtr_x4" / "lrt_fares.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/mtr_bus_routes.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_bus_routes.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/mtr_bus_stops.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_bus_stops.csv").read_bytes(),
        ig_url: ig_bytes,
    }

    def fake_transport(url: str, _method: str, _body: bytes | None, _timeout: float):
        seen_urls.append(url)
        if url in routes_map:
            return 200, routes_map[url], {}
        if "portal.csdi.gov.hk/" in url:
            return 200, (FIXTURES_DIR / "mtr_x4" / "csdi_mtr_mst.geojson").read_bytes(), {}
        if (bbi_resp := mock_bbi_fixture_response(url)) is not None:
            return bbi_resp
        return 404, b"not found", {}

    now = [0.0]
    fetcher = LiveFetcher(
        tmp_path / "gmb_q",
        min_interval_sec=0.0,
        transport=fake_transport,
        clock=lambda: now[0],
        sleeper=lambda s: now.__setitem__(0, now[0] + s),
    )
    raw_mf = fetch_all_tier_a_snapshots(fetcher, igeocom_url=ig_url)
    assert raw_mf["gmb_quarantined_count"] == 7
    assert (tmp_path / "gmb_q" / "raw" / "gmb_quarantined.json").exists()
    rs_urls = [u for u in seen_urls if "/route-stop/" in u]
    assert rs_urls == [
        "https://data.etagmb.gov.hk/route-stop/2000101/1",
        "https://data.etagmb.gov.hk/route-stop/2000102/2",
    ]
    details = json.loads((tmp_path / "gmb_q" / "snapshots" / "gmb" / "route_details.json").read_text(encoding="utf-8"))["data"]
    assert [(d["route_id"], d["route_seq"]) for d in details] == [(2000101, 1), (2000102, 2)]

    # --igeocom-url with wrong host / scheme / userinfo / port MUST fail closed before transport
    for bad_ig in (
        "https://evil.example/igeocom.json",
        "http://data.gov.hk/igeocom.json",
        "https://user:pass@data.gov.hk/igeocom.json",
        "https://data.gov.hk:8443/igeocom.json",
    ):
        ig_calls: list[str] = []
        f_bad = LiveFetcher(
            tmp_path / "ig_bad",
            min_interval_sec=0.0,
            transport=lambda u, _m, _b, _t: (ig_calls.append(u) or (200, b"{}", {})),
            clock=lambda: now[0],
            sleeper=lambda s: now.__setitem__(0, now[0] + s),
        )
        with pytest.raises(FetchError):
            f_bad.fetch_one("landsd_igeocom", "snapshots/mtr_x4/landsd_igeocom.json", url_override=bad_ig)
        assert ig_calls == []


def test_t0_spike_baseline_guard():
    from pipeline.rollback import is_t0_spike_baseline

    raw_yaml = WORKFLOW_PATH.read_text(encoding="utf-8")
    assert "is_t0_spike_baseline" in raw_yaml

    t0_placeholder = {
        "schema_version": 1,
        "build_id": "t0-spike",
        "db_url": "https://github.com/dominicwong437-ops/hophk-transit/releases/download/t0-spike/seed_dummy.sqlite.gz",
        "db_sha256": "0" * 64,
        "pmtiles_url": "https://example.com/dummy.pmtiles",
    }
    # 1. t0-placeholder + history.json 404 (None) -> baseline ok
    assert is_t0_spike_baseline(None, t0_placeholder) is True

    # 2. t0-placeholder + history.json 200 (list, even empty) -> NOT baseline (fail closed)
    assert is_t0_spike_baseline([], t0_placeholder) is False
    assert is_t0_spike_baseline([{"data_version": "v1"}], t0_placeholder) is False

    # 3. non-t0 missing manifest_url -> NOT baseline (fail closed)
    assert is_t0_spike_baseline(None, {"schema_version": 1, "build_id": "prod-1"}) is False
    assert is_t0_spike_baseline(None, {"schema_version": 2, "build_id": "t0-spike"}) is False
    assert is_t0_spike_baseline(None, {"schema_version": True, "build_id": "t0-spike"}) is False

    # 4. t0 with manifest_url or manifest_sha256 present -> normal verify path
    assert is_t0_spike_baseline(None, {**t0_placeholder, "manifest_url": "https://github.com/dominicwong437-ops/hophk-transit/releases/download/t0-spike/manifest.json"}) is False
    assert is_t0_spike_baseline(None, {**t0_placeholder, "manifest_sha256": "a" * 64}) is False


def test_fetch_live_gzip_403_retry_diag_and_kmb_fallback(tmp_path: Path):
    import gzip
    from pipeline.fetch_live import safe_decompress_gzip

    # 1. Safe gzip decompress + size cap + invalid gzip
    raw = b'{"ok":true,"msg":"hello"}'
    gz = gzip.compress(raw)
    assert safe_decompress_gzip(gz, {"content-encoding": "gzip"}) == raw
    assert safe_decompress_gzip(raw, {}) == raw
    with pytest.raises(FetchError):
        safe_decompress_gzip(gz, {"content-encoding": "gzip"}, max_bytes=5)
    with pytest.raises(FetchError):
        safe_decompress_gzip(b"not-gzip", {"content-encoding": "gzip"})

    # 2. 403 retry succeeds + default min_interval_sec == 1.0
    now = [0.0]
    sleeps: list[float] = []
    attempts = [0]

    def retry_403_ok(_u: str, _m: str, _b: bytes | None, _t: float):
        attempts[0] += 1
        if attempts[0] == 1:
            return 403, b"temporarily blocked", {"retry-after": "1.2", "server": "cloudflare", "cf-ray": "abc-HKG"}
        return 200, b'{"data":[]}', {}

    f_ok = LiveFetcher(
        tmp_path / "r403_ok",
        max_retries=2,
        transport=retry_403_ok,
        clock=lambda: now[0],
        sleeper=lambda s: (sleeps.append(s), now.__setitem__(0, now[0] + s)),
    )
    assert f_ok.min_interval_sec == 0.2
    assert f_ok.interval_for_host("data.etabus.gov.hk") == 1.0
    assert f_ok.interval_for_host("rt.data.gov.hk") == 0.2
    rec = f_ok.fetch_one("kmb_route", "kmb/routes.json")
    assert rec["cached"] is False
    assert attempts[0] == 2
    assert sleeps and sleeps[0] >= 1.2

    # 3. 403 retry exhausted includes status, CDN headers, and body truncated <= 200 chars
    long_body = ("WAF_BLOCK_" * 40).encode("utf-8")

    def always_403(_u: str, _m: str, _b: bytes | None, _t: float):
        return (
            403,
            long_body,
            {"server": "cloudflare", "cf-ray": "xyz-HKG", "x-cache": "MISS", "via": "1.1 cdn"},
        )

    f_fail = LiveFetcher(
        tmp_path / "r403_fail",
        min_interval_sec=0.0,
        max_retries=1,
        backoff_base_sec=0.0,
        transport=always_403,
        clock=lambda: now[0],
        sleeper=lambda s: now.__setitem__(0, now[0] + s),
    )
    with pytest.raises(FetchError) as exc_info:
        f_fail.fetch_one("kmb_route_stop", "kmb/route_stops.json")
    err_msg = str(exc_info.value)
    assert "http_403" in err_msg
    assert "server=cloudflare" in err_msg
    assert "cf-ray=xyz-HKG" in err_msg
    assert "x-cache=MISS" in err_msg
    assert "via=1.1 cdn" in err_msg
    body_part = err_msg.split("body=", 1)[1].strip("'")
    assert len(body_part) <= 200

    # 4. Bulk kmb_route_stop 403 -> automatic per-route fallback + quarantine invalid route key
    gtfs_en_zip = _make_gtfs_zip(FIXTURES_DIR / "gtfs_en")
    gtfs_tc_zip = _make_gtfs_zip(FIXTURES_DIR / "gtfs_tc")
    ig_url = "https://data.gov.hk/en-data/dataset/hk-landsd-openmap-development-hkms-digital-geocom/igeocom.json"
    kmb_routes = {
        "data": [
            {"route": "1A", "bound": "O", "service_type": "1"},
            {"route": "BAD", "bound": "X", "service_type": "1"},
        ]
    }
    routes_map: dict[str, bytes] = {
        "https://static.data.gov.hk/td/pt-headway-en/gtfs.zip": gtfs_en_zip,
        "https://static.data.gov.hk/td/pt-headway-tc/gtfs.zip": gtfs_tc_zip,
        "https://data.etabus.gov.hk/v1/transport/kmb/route/": json.dumps(kmb_routes).encode("utf-8"),
        "https://data.etabus.gov.hk/v1/transport/kmb/stop": b'{"data":[]}',
        "https://data.etabus.gov.hk/v1/transport/kmb/route-stop/1A/outbound/1": json.dumps(
            {"data": [{"route": "1A", "bound": "O", "service_type": "1", "seq": "1", "stop": "S1"}]}
        ).encode("utf-8"),
        "https://rt.data.gov.hk/v2/transport/citybus/route/CTB": b'{"data":[]}',
        "https://rt.data.gov.hk/v2/transport/nlb/route.php?action=list": b'{"routes":[]}',
        "https://data.etagmb.gov.hk/route": b'{"data":{"routes":{}}}',
        "https://opendata.mtr.com.hk/data/mtr_lines_and_stations.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_lines_and_stations.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/mtr_lines_fares.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_lines_fares.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/light_rail_routes_and_stops.csv": (FIXTURES_DIR / "mtr_x4" / "lrt_routes_and_stops.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/light_rail_fares.csv": (FIXTURES_DIR / "mtr_x4" / "lrt_fares.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/mtr_bus_routes.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_bus_routes.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/mtr_bus_stops.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_bus_stops.csv").read_bytes(),
        ig_url: (FIXTURES_DIR / "mtr_x4" / "landsd_igeocom.json").read_bytes(),
    }

    def fb_transport(url: str, _m: str, _b: bytes | None, _t: float):
        if url == "https://data.etabus.gov.hk/v1/transport/kmb/route-stop":
            return 403, b"forbidden bulk", {"server": "cloudflare"}
        if url in routes_map:
            return 200, routes_map[url], {}
        if "portal.csdi.gov.hk/" in url:
            return 200, (FIXTURES_DIR / "mtr_x4" / "csdi_mtr_mst.geojson").read_bytes(), {}
        if (bbi_resp := mock_bbi_fixture_response(url)) is not None:
            return bbi_resp
        return 404, b"not found", {}

    f_fb = LiveFetcher(
        tmp_path / "kmb_fb",
        min_interval_sec=0.0,
        max_retries=1,
        backoff_base_sec=0.0,
        transport=fb_transport,
        clock=lambda: now[0],
        sleeper=lambda s: now.__setitem__(0, now[0] + s),
    )
    raw_mf = fetch_all_tier_a_snapshots(f_fb, igeocom_url=ig_url)
    assert raw_mf["kmb_route_stop_fallback"] is True
    assert raw_mf["kmb_route_stop_fallback_routes"] == 1
    assert raw_mf["kmb_route_stop_quarantined_count"] == 1
    combined = json.loads((tmp_path / "kmb_fb" / "snapshots" / "kmb" / "route_stops.json").read_text(encoding="utf-8"))
    assert len(combined["data"]) == 1 and combined["data"][0]["route"] == "1A"


def test_fetch_live_per_host_pacing_parallel_failfast_and_progress(tmp_path: Path):
    import threading
    import time as _time

    # 1. Workflow publish_live timeout-minutes: 90
    wf = yaml.safe_load(WORKFLOW_PATH.read_text(encoding="utf-8"))
    assert wf["jobs"]["publish_live"]["timeout-minutes"] == 90

    # 2. Per-host pacing: data.etabus.gov.hk=1.0s, other hosts=0.2s, independent across hosts
    now = [0.0]
    sleeps: list[tuple[str, float]] = []
    cur_host = [""]

    def pacing_transport(url: str, _m: str, _b: bytes | None, _t: float):
        return 200, b'{"data":[]}', {}

    f_pace = LiveFetcher(
        tmp_path / "pace",
        transport=pacing_transport,
        clock=lambda: now[0],
        sleeper=lambda s: (sleeps.append((cur_host[0], round(s, 4))), now.__setitem__(0, now[0] + s)),
    )
    assert f_pace.min_interval_sec == 0.2
    assert f_pace.interval_for_host("data.etabus.gov.hk") == 1.0
    assert f_pace.interval_for_host("data.etagmb.gov.hk") == 0.5
    assert f_pace.interval_for_host("rt.data.gov.hk") == 0.2

    cur_host[0] = "kmb1"
    f_pace.fetch_one("kmb_route", "kmb/r.json", use_cache=False)
    cur_host[0] = "rt1"
    f_pace.fetch_one("ctb_route", "ctb/r.json", use_cache=False)
    # Different host right after KMB MUST NOT sleep
    assert not [s for h, s in sleeps if h == "rt1"]
    cur_host[0] = "rt2"
    f_pace.fetch_one("nlb_route", "nlb/r.json", use_cache=False)
    # Same host rt.data.gov.hk sleeps 0.2s (NOT 1.0s!)
    assert [s for h, s in sleeps if h == "rt2"] == [0.2]
    cur_host[0] = "kmb2"
    f_pace.fetch_one("kmb_stop", "kmb/s.json", use_cache=False)
    # KMB waited 1.0s since kmb1 (already elapsed 0.2s on rt2 -> sleeps 0.8s)
    assert [s for h, s in sleeps if h == "kmb2"] == [0.8]

    # 3. Bounded parallelism (<=8) + deterministic output order
    active = 0
    max_active = 0
    act_lock = threading.Lock()
    items = [f"S{i:02d}" for i in range(12)]

    def parallel_transport(url: str, _m: str, _b: bytes | None, _t: float):
        nonlocal active, max_active
        with act_lock:
            active += 1
            if active > max_active:
                max_active = active
        try:
            # Make early items slower so completion order != submission order
            if url.endswith("S00") or url.endswith("S01"):
                _time.sleep(0.05)
            else:
                _time.sleep(0.005)
            return 200, f'{{"id":"{url.rsplit("/", 1)[-1]}"}}'.encode("utf-8"), {}
        finally:
            with act_lock:
                active -= 1

    f_par = LiveFetcher(
        tmp_path / "par",
        min_interval_sec=0.0,
        host_min_intervals={},
        transport=parallel_transport,
    )
    recs = f_par.fetch_fanout(
        "ctb_stop",
        items,
        lambda sid: f"https://rt.data.gov.hk/v2/transport/citybus/stop/{sid}",
        lambda sid: f"ctb/{sid}.json",
        max_workers=20,  # MUST be clamped to <= 8
    )
    assert max_active <= 8
    assert [r["file"] for r in recs] == [f"ctb/{sid}.json" for sid in items]

    # 4. Fail-fast in fetch_fanout: first FetchError aborts remaining work
    ff_calls: list[str] = []
    ff_lock = threading.Lock()

    def ff_transport(url: str, _m: str, _b: bytes | None, _t: float):
        with ff_lock:
            ff_calls.append(url)
        if url.endswith("S00"):
            return 404, b"missing", {}
        _time.sleep(0.02)
        return 200, b"{}", {}

    f_ff = LiveFetcher(
        tmp_path / "ff",
        min_interval_sec=0.0,
        host_min_intervals={},
        max_retries=0,
        transport=ff_transport,
    )
    with pytest.raises(FetchError):
        f_ff.fetch_fanout(
            "ctb_stop",
            [f"S{i:02d}" for i in range(16)],
            lambda sid: f"https://rt.data.gov.hk/v2/transport/citybus/stop/{sid}",
            lambda sid: f"ctb/{sid}.json",
            max_workers=2,
        )
    assert len(ff_calls) < 16

    # 5. Progress logs + fail-fast in fetch_all_tier_a_snapshots (no raw_manifest.json on error)
    gtfs_en_zip = _make_gtfs_zip(FIXTURES_DIR / "gtfs_en")
    gtfs_tc_zip = _make_gtfs_zip(FIXTURES_DIR / "gtfs_tc")
    ig_url = "https://data.gov.hk/en-data/dataset/hk-landsd-openmap-development-hkms-digital-geocom/igeocom.json"
    ok_routes = {
        "https://static.data.gov.hk/td/pt-headway-en/gtfs.zip": gtfs_en_zip,
        "https://static.data.gov.hk/td/pt-headway-tc/gtfs.zip": gtfs_tc_zip,
        "https://data.etabus.gov.hk/v1/transport/kmb/route/": b'{"data":[]}',
        "https://data.etabus.gov.hk/v1/transport/kmb/stop": b'{"data":[]}',
        "https://data.etabus.gov.hk/v1/transport/kmb/route-stop": b'{"data":[]}',
        "https://rt.data.gov.hk/v2/transport/citybus/route/CTB": b'{"data":[]}',
        "https://rt.data.gov.hk/v2/transport/nlb/route.php?action=list": b'{"routes":[]}',
        "https://data.etagmb.gov.hk/route": b'{"data":{"routes":{}}}',
        "https://opendata.mtr.com.hk/data/mtr_lines_and_stations.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_lines_and_stations.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/mtr_lines_fares.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_lines_fares.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/light_rail_routes_and_stops.csv": (FIXTURES_DIR / "mtr_x4" / "lrt_routes_and_stops.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/light_rail_fares.csv": (FIXTURES_DIR / "mtr_x4" / "lrt_fares.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/mtr_bus_routes.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_bus_routes.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/mtr_bus_stops.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_bus_stops.csv").read_bytes(),
        ig_url: (FIXTURES_DIR / "mtr_x4" / "landsd_igeocom.json").read_bytes(),
    }
    logs: list[str] = []

    def ok_transport(url: str, _m: str, _b: bytes | None, _t: float):
        if url in ok_routes:
            return 200, ok_routes[url], {}
        if "portal.csdi.gov.hk/" in url:
            return 200, (FIXTURES_DIR / "mtr_x4" / "csdi_mtr_mst.geojson").read_bytes(), {}
        if (bbi_resp := mock_bbi_fixture_response(url)) is not None:
            return bbi_resp
        return 404, b"not found", {}

    f_log = LiveFetcher(
        tmp_path / "logs_ok",
        min_interval_sec=0.0,
        host_min_intervals={},
        transport=ok_transport,
    )
    raw_mf = fetch_all_tier_a_snapshots(
        f_log,
        igeocom_url=ig_url,
        max_workers=8,
        log_fn=logs.append,
        progress_every=1,
    )
    joined = "\n".join(logs)
    assert "stage=gtfs start" in joined and "stage=gtfs done" in joined
    assert "stage=kmb start" in joined and "stage=mtr_x4 done" in joined
    assert "progress source=" in joined and "retries=" in joined
    assert "[fetch_live] summary files=" in joined
    # Deterministic stage ordering in raw_manifest.json
    sids = [r["source_id"] for r in raw_mf["files"]]
    assert sids[0] == "td_gtfs_en" and sids[1] == "td_gtfs_tc"
    assert sids.index("kmb_route") < sids.index("ctb_route") < sids.index("nlb_route") < sids.index("gmb_route") < sids.index("mtr_lines_and_stations")
    assert "csdi_mtr_mst" not in sids and "landsd_igeocom" not in sids


def test_osm_rail_snapshot_schema_json_diag_and_no_live_overpass(tmp_path: Path):
    import sqlite3
    from pipeline.build_db import evaluate_gates
    from pipeline.etl.mtr import DEFAULT_OSM_RAIL_PATH, HK_LAT_MAX, HK_LAT_MIN, HK_LON_MAX, HK_LON_MIN
    from pipeline.fetch_live import _read_json_rel

    # 1. No live Overpass in publish_data.yml
    wf_text = WORKFLOW_PATH.read_text(encoding="utf-8").lower()
    assert "overpass" not in wf_text

    # 2. Snapshot size <= 200KB, schema, provenance, ODbL notice, counts, HK bbox
    raw = DEFAULT_OSM_RAIL_PATH.read_bytes()
    assert len(raw) <= 200 * 1024
    snap = json.loads(raw.decode("utf-8"))
    assert snap["source_id"] == "osm_rail_stations"
    assert snap["licence"] == "ODbL-1.0"
    assert snap["licence_url"].startswith("https://")
    assert "OpenStreetMap" in snap["attribution"]
    assert snap["fetched_at"]
    stations = snap["stations"]
    mtr_refs = {s["ref"] for s in stations if s["mode"] == "MTR"}
    lrt_refs = {s["ref"] for s in stations if s["mode"] == "LRT"}
    assert len(mtr_refs) == 97
    assert len(lrt_refs) == 68
    for s in stations:
        assert HK_LAT_MIN <= float(s["lat"]) <= HK_LAT_MAX
        assert HK_LON_MIN <= float(s["lon"]) <= HK_LON_MAX

    # 3. _read_json_rel includes content-type + first 200 chars on invalid JSON (e.g. XML exception)
    xml_exc = b"\n<ExceptionReport><ExceptionText>" + (b"BAD_FORMAT_" * 30) + b"</ExceptionText></ExceptionReport>"
    f = LiveFetcher(
        tmp_path / "diag_json",
        min_interval_sec=0.0,
        host_min_intervals={},
        transport=lambda _u, _m, _b, _t: (200, xml_exc, {"content-type": "text/xml; charset=utf-8"}),
    )
    rec = f.fetch_one("csdi_mtr_mst", "snapshots/mtr_x4/csdi_mtr_mst.geojson", use_cache=False)
    assert rec["content_type"] == "text/xml; charset=utf-8"
    with pytest.raises(FetchError) as exc_info:
        _read_json_rel(f, rec["file"])
    msg = str(exc_info.value)
    assert "content-type='text/xml; charset=utf-8'" in msg
    assert "body=" in msg
    assert "<ExceptionReport>" in msg
    body_part = msg.split("body=", 1)[1].split(" (", 1)[0].strip("'")
    assert len(body_part) <= 200

    # 4. osm_rail_coord_coverage gate fails when below 95%
    conn = sqlite3.connect(":memory:")
    conn.executescript((REPO_ROOT / "pipeline" / "schema" / "ddl.sql").read_text(encoding="utf-8"))
    gates = evaluate_gates(
        conn,
        [],
        rail_coord_coverage_below_threshold=[{"operator": "MTR", "matched": 80, "total": 97, "ratio": 0.8247, "min_required": 0.95}],
    )
    cov_gate = next(g for g in gates if g["name"] == "osm_rail_coord_coverage")
    assert cov_gate["passed"] is False
    conn.close()


def test_t10b_fix6_adaptive_403_cooldown_cache_ttl_and_workflow(tmp_path: Path):
    from datetime import datetime, timedelta, timezone

    # 1. Workflow cache/restore + cache/save(if: always) + timeout 90 + preserves /tmp/t10_raw
    raw_yaml = WORKFLOW_PATH.read_text(encoding="utf-8")
    wf = yaml.safe_load(raw_yaml)
    assert wf["jobs"]["publish_live"]["timeout-minutes"] == 90
    steps = wf["jobs"]["publish_live"]["steps"]
    restore_step = next(s for s in steps if s.get("name") == "Restore raw fetch resume cache")
    save_step = next(s for s in steps if s.get("name") == "Save raw fetch resume cache (always, incl. partial failure)")
    assert restore_step["uses"] == "actions/cache/restore@0057852bfaa89a56745cba8c7296529d2fc39830"
    assert save_step["uses"] == "actions/cache/save@0057852bfaa89a56745cba8c7296529d2fc39830"
    assert save_step["if"] == "always()"
    assert "hashFiles('pipeline/source_register.yaml', 'pipeline/fetch_live.py')" in restore_step["with"]["key"]
    assert "restore-keys" in restore_step["with"]
    assert "rm -rf /tmp/t10_raw" not in raw_yaml

    # 2. GMB 0.5s override + adaptive 403 doubling (0.5 -> 1.0 -> 2.0 -> 2.0 cap) + cooldown 5/15/30/60/60 max 5
    now = [0.0]
    sleeps: list[float] = []
    base_wall = datetime(2026, 12, 26, 12, 0, 0, tzinfo=timezone.utc)
    wall = [base_wall]

    f_gmb = LiveFetcher(
        tmp_path / "gmb_cd",
        transport=lambda _u, _m, _b, _t: (403, b"cloudfront block", {"server": "CloudFront"}),
        clock=lambda: now[0],
        sleeper=lambda s: (sleeps.append(s), now.__setitem__(0, now[0] + s)),
        wall_clock=lambda: wall[0],
    )
    assert f_gmb.max_retries == 5
    assert f_gmb.interval_for_host("data.etagmb.gov.hk") == 0.5
    assert f_gmb.interval_for_host("data.etabus.gov.hk") == 1.0
    assert f_gmb.interval_for_host("rt.data.gov.hk") == 0.2

    with pytest.raises(FetchError):
        f_gmb.fetch_one("gmb_route", "gmb/routes.json", use_cache=False)

    # Adaptive interval doubled and capped at 2.0s
    assert f_gmb.interval_for_host("data.etagmb.gov.hk") == 2.0
    # 5 cooldown sleeps for 5 retries: 5, 15, 30, 60, 60 (plus any adaptive host pacing <=2.0s)
    cooldown_sleeps = [s for s in sleeps if s >= 5.0]
    assert cooldown_sleeps == [5.0, 15.0, 30.0, 60.0, 60.0]

    # Retry-After > cooldown honored (capped at 60s)
    ra_sleeps: list[float] = []
    ra_calls = [0]

    def ra_transport(_u: str, _m: str, _b: bytes | None, _t: float):
        ra_calls[0] += 1
        if ra_calls[0] == 1:
            return 429, b"slow", {"retry-after": "25"}
        return 200, b'{"data":[]}', {}

    f_ra = LiveFetcher(
        tmp_path / "ra_cd",
        min_interval_sec=0.0,
        host_min_intervals={},
        transport=ra_transport,
        clock=lambda: now[0],
        sleeper=lambda s: ra_sleeps.append(s),
        wall_clock=lambda: wall[0],
    )
    f_ra.fetch_one("ctb_route", "ctb/routes.json", use_cache=False)
    assert ra_sleeps == [25.0]

    # 3. Cache TTL (<=24h hit, >24h refetch, missing/invalid fetched_at refetch, invalid JSON refetch)
    calls = [0]

    def ok_json_transport(_u: str, _m: str, _b: bytes | None, _t: float):
        calls[0] += 1
        return 200, b'{"data":[]}', {"content-type": "application/json"}

    f_cache = LiveFetcher(
        tmp_path / "cache_ttl",
        min_interval_sec=0.0,
        host_min_intervals={},
        transport=ok_json_transport,
        clock=lambda: now[0],
        sleeper=lambda s: now.__setitem__(0, now[0] + s),
        wall_clock=lambda: wall[0],
    )
    rec1 = f_cache.fetch_one("kmb_route", "kmb/routes.json")
    assert rec1["cached"] is False and calls[0] == 1
    assert f_cache.resume_state_count() == 1

    # Within 24h -> cache hit
    wall[0] = base_wall + timedelta(hours=23)
    rec2 = f_cache.fetch_one("kmb_route", "kmb/routes.json")
    assert rec2["cached"] is True and calls[0] == 1

    # Past 24h -> refetch
    wall[0] = base_wall + timedelta(hours=25)
    rec3 = f_cache.fetch_one("kmb_route", "kmb/routes.json")
    assert rec3["cached"] is False and calls[0] == 2

    # Invalid fetched_at -> refetch
    key = "kmb_route:https://data.etabus.gov.hk/v1/transport/kmb/route/"
    f_cache._state[key]["fetched_at"] = "not-a-timestamp"
    rec4 = f_cache.fetch_one("kmb_route", "kmb/routes.json")
    assert rec4["cached"] is False and calls[0] == 3

    # Invalid JSON body (even with matching sha256 & fresh fetched_at) -> refetch
    import hashlib
    bad_json = b"{not-json"
    (tmp_path / "cache_ttl" / "kmb" / "routes.json").write_bytes(bad_json)
    f_cache._state[key]["sha256"] = hashlib.sha256(bad_json).hexdigest()
    rec5 = f_cache.fetch_one("kmb_route", "kmb/routes.json")
    assert rec5["cached"] is False and calls[0] == 4





