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
    for sub in ("gtfs_en", "gtfs_tc", "kmb", "ctb", "nlb", "gmb", "mtr_x4"):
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
        "mtr_x4/csdi_mtr_mst.geojson",
        "mtr_x4/landsd_igeocom.json",
    ):
        assert (snap_dir / rel).exists(), f"Missing {rel}"

    # Materialized snapshot dir feeds straight into build_database!
    mf = build_database(
        tmp_path / "from_live.db",
        tmp_path / "from_live_manifest.json",
        fixtures_dir=snap_dir,
        allow_quarantine=True,
        data_version="mock-live-1",
    )
    assert mf["failed_gates"] == []
    assert mf["table_counts"]["route"] >= 20

    # Non-JSON landsd_igeocom fails closed with actionable FetchError
    routes_map["https://data.gov.hk/en-data/dataset/hk-landsd-openmap-development-hkms-digital-geocom/igeocom.json"] = b"<html>portal</html>"
    bad_fetcher = LiveFetcher(
        tmp_path / "live_bad_ig",
        min_interval_sec=0.0,
        transport=fake_transport,
        clock=lambda: now[0],
        sleeper=lambda s: now.__setitem__(0, now[0] + s),
    )
    with pytest.raises(FetchError):
        fetch_all_tier_a_snapshots(
            bad_fetcher,
            igeocom_url="https://data.gov.hk/en-data/dataset/hk-landsd-openmap-development-hkms-digital-geocom/igeocom.json",
        )
    assert not (tmp_path / "live_bad_ig" / "raw_manifest.json").exists()


def test_t10b_publish_workflow_wiring():
    raw_yaml = WORKFLOW_PATH.read_text(encoding="utf-8")
    wf = yaml.safe_load(raw_yaml)

    triggers = wf.get("on") or wf.get(True)
    assert set(triggers.keys()) == {"workflow_dispatch"}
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
    assert raw_yaml.index("Fetch live Tier-A sources") < raw_yaml.index("Build strict production SQLite DB") < raw_yaml.index("Run delta gate vs previous live manifest") < raw_yaml.index("Sign manifest") < raw_yaml.index("Create immutable GitHub Release") < raw_yaml.index("Verify Release assets") < raw_yaml.index("Deploy to GitHub Pages")
