"""Ed25519 manifest signing and fail-closed verification for HopHK Transit (T10a).

Canonical signing bytes:
  UTF-8 JSON with sort_keys=True, separators=(",", ":"), ensure_ascii=False,
  excluding ONLY the top-level "signature" field (so "key_id", "dry_run",
  "allow_quarantine", "unexpected_quarantine_count", hashes, counts, etc. are signed).

Custody rules:
- Private keys live ONLY in GitHub Secrets (or offline backup), never in git/logs/CLI args.
- Public keys are pinned in pipeline/keys/public_keys.json by key_id.
- Placeholder empty registry fails closed on verification until T10b keys are pinned.
"""

from __future__ import annotations

import argparse
import base64
import binascii
import json
import os
import tempfile
from pathlib import Path
from typing import Any

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_PUBLIC_KEYS_PATH = REPO_ROOT / "pipeline" / "keys" / "public_keys.json"


class ManifestVerificationError(ValueError):
    """Raised when a manifest fails fail-closed verification."""


def canonical_manifest_bytes(manifest: dict[str, Any]) -> bytes:
    """Return exact canonical UTF-8 JSON bytes excluding only 'signature'."""
    payload = {k: v for k, v in manifest.items() if k != "signature"}
    return json.dumps(payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


def generate_ephemeral_keypair() -> tuple[str, str]:
    """Generate an ephemeral Ed25519 (private_key_b64, public_key_b64) pair for tests."""
    priv = Ed25519PrivateKey.generate()
    pub = priv.public_key()
    priv_raw = priv.private_bytes(
        encoding=serialization.Encoding.Raw,
        format=serialization.PrivateFormat.Raw,
        encryption_algorithm=serialization.NoEncryption(),
    )
    pub_raw = pub.public_bytes(
        encoding=serialization.Encoding.Raw,
        format=serialization.PublicFormat.Raw,
    )
    return base64.b64encode(priv_raw).decode("ascii"), base64.b64encode(pub_raw).decode("ascii")


def load_public_keys(path: Path = DEFAULT_PUBLIC_KEYS_PATH) -> dict[str, Any]:
    """Load and validate pipeline/keys/public_keys.json registry."""
    data = json.loads(Path(path).read_text(encoding="utf-8"))
    if not isinstance(data, dict) or not isinstance(data.get("keys"), dict):
        raise ManifestVerificationError("Invalid public_keys.json format")
    return data


def _check_prod_invariants(manifest: dict[str, Any]) -> None:
    if not isinstance(manifest, dict):
        raise ManifestVerificationError("Manifest must be a JSON object")
    if manifest.get("dry_run") is not False:
        raise ManifestVerificationError("Manifest rejected: dry_run must be false")
    if manifest.get("allow_quarantine") is True or manifest.get("quarantine_allowed") is True:
        raise ManifestVerificationError("Manifest rejected: allow_quarantine must be false")
    if int(manifest.get("unexpected_quarantine_count", 0) or 0) > 0:
        raise ManifestVerificationError("Manifest rejected: unexpected_quarantine_count must be 0")
    if manifest.get("failed_gates"):
        raise ManifestVerificationError(f"Manifest rejected: failed gates {manifest['failed_gates']}")


def _decode_b64_exact(b64_val: Any, expected_len: int, label: str) -> bytes:
    if not isinstance(b64_val, str) or not b64_val.strip():
        raise ManifestVerificationError(f"Missing or invalid {label}")
    try:
        raw = base64.b64decode(b64_val.encode("ascii"), validate=True)
    except (binascii.Error, UnicodeEncodeError, ValueError) as exc:
        raise ManifestVerificationError(f"Invalid base64 {label}") from exc
    if len(raw) != expected_len:
        raise ManifestVerificationError(f"Invalid {label} length: expected {expected_len}, got {len(raw)}")
    return raw


def sign_manifest(
    manifest: dict[str, Any],
    private_key_b64: str,
    key_id: str,
    *,
    require_prod: bool = True,
) -> dict[str, Any]:
    """Return a copy of manifest signed with Ed25519 under key_id."""
    if not isinstance(key_id, str) or not key_id.strip():
        raise ManifestVerificationError("key_id must be a non-empty string")
    if require_prod:
        _check_prod_invariants(manifest)

    priv_raw = _decode_b64_exact(private_key_b64, 32, "private_key_b64")
    priv = Ed25519PrivateKey.from_private_bytes(priv_raw)

    signed = dict(manifest)
    signed["key_id"] = key_id.strip()
    signed.pop("signature", None)
    sig = priv.sign(canonical_manifest_bytes(signed))
    signed["signature"] = base64.b64encode(sig).decode("ascii")
    return signed


def verify_manifest(
    manifest: dict[str, Any],
    public_keys_registry: dict[str, Any],
) -> None:
    """Fail-closed verification of production invariants and Ed25519 signature."""
    _check_prod_invariants(manifest)

    key_id = manifest.get("key_id")
    if not isinstance(key_id, str) or not key_id.strip():
        raise ManifestVerificationError("Manifest rejected: missing key_id")

    keys = public_keys_registry.get("keys") if isinstance(public_keys_registry, dict) else None
    if not isinstance(keys, dict) or key_id not in keys:
        raise ManifestVerificationError(f"Manifest rejected: unknown key_id '{key_id}'")

    entry = keys[key_id]
    if not isinstance(entry, dict):
        raise ManifestVerificationError(f"Manifest rejected: invalid key entry for '{key_id}'")
    if entry.get("algorithm") != "ed25519":
        raise ManifestVerificationError(f"Manifest rejected: unsupported algorithm for '{key_id}'")
    if entry.get("status") != "active":
        raise ManifestVerificationError(f"Manifest rejected: key_id '{key_id}' is not active")

    pub_raw = _decode_b64_exact(entry.get("public_key_b64"), 32, "public_key_b64")
    sig_raw = _decode_b64_exact(manifest.get("signature"), 64, "signature")

    pub = Ed25519PublicKey.from_public_bytes(pub_raw)
    try:
        pub.verify(sig_raw, canonical_manifest_bytes(manifest))
    except InvalidSignature as exc:
        raise ManifestVerificationError("Manifest rejected: invalid Ed25519 signature") from exc


def _write_json_atomic(path: Path, data: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(dir=path.parent, prefix=".hophk_sig_", suffix=".json.tmp")
    os.close(fd)
    tmp_path = Path(tmp_name)
    try:
        tmp_path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        os.replace(tmp_path, path)
    finally:
        if tmp_path.exists():
            tmp_path.unlink()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Sign or verify HopHK manifests with Ed25519.")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_sign = sub.add_parser("sign", help="Sign a production manifest using a private key from an env var.")
    p_sign.add_argument("--manifest", required=True, type=Path)
    p_sign.add_argument("--out", required=True, type=Path)
    p_sign.add_argument("--key-id", required=True)
    p_sign.add_argument("--privkey-env", default="ED25519_PRIVATE_KEY")

    p_verify = sub.add_parser("verify", help="Verify a production manifest against pinned public keys.")
    p_verify.add_argument("--manifest", required=True, type=Path)
    p_verify.add_argument("--keys", type=Path, default=DEFAULT_PUBLIC_KEYS_PATH)

    args = parser.parse_args(argv)
    if args.cmd == "sign":
        priv_b64 = os.environ.get(args.privkey_env, "")
        if not priv_b64.strip():
            raise SystemExit(f"Missing private key in env var {args.privkey_env}")
        manifest = json.loads(args.manifest.read_text(encoding="utf-8"))
        signed = sign_manifest(manifest, priv_b64, args.key_id, require_prod=True)
        _write_json_atomic(args.out, signed)
        print(json.dumps({"signed": True, "key_id": signed["key_id"], "out": str(args.out)}))
        return 0

    manifest = json.loads(args.manifest.read_text(encoding="utf-8"))
    registry = load_public_keys(args.keys)
    verify_manifest(manifest, registry)
    print(json.dumps({"verified": True, "key_id": manifest["key_id"], "data_version": manifest.get("data_version")}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
