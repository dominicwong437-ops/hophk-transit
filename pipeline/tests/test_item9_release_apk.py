"""Offline tests for Item 9 formal Android APK signing & release workflow."""

from __future__ import annotations

from pathlib import Path

import yaml

REPO_ROOT = Path(__file__).resolve().parents[2]
GITIGNORE_PATH = REPO_ROOT / ".gitignore"
ANDROID_GITIGNORE_PATH = REPO_ROOT / "app" / "android" / ".gitignore"
GRADLE_PATH = REPO_ROOT / "app" / "android" / "app" / "build.gradle.kts"
WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "release_apk.yml"
RUNBOOK_PATH = REPO_ROOT / "docs" / "RELEASE_SIGNING_RUNBOOK.md"


def test_item9_gitignore_excludes_keystores():
    root_lines = {
        line.strip()
        for line in GITIGNORE_PATH.read_text(encoding="utf-8").splitlines()
        if line.strip() and not line.strip().startswith("#")
    }
    assert "*.jks" in root_lines
    assert "*.keystore" in root_lines
    assert "key.properties" in root_lines

    android_lines = {
        line.strip()
        for line in ANDROID_GITIGNORE_PATH.read_text(encoding="utf-8").splitlines()
        if line.strip() and not line.strip().startswith("#")
    }
    assert "key.properties" in android_lines
    assert "**/*.jks" in android_lines
    assert "**/*.keystore" in android_lines


def test_item9_gradle_fail_closed_signing():
    gradle = GRADLE_PATH.read_text(encoding="utf-8")
    for env_name in (
        "ANDROID_KEYSTORE_PATH",
        "ANDROID_KEYSTORE_PASSWORD",
        "ANDROID_KEY_ALIAS",
        "ANDROID_KEY_PASSWORD",
        "REQUIRE_RELEASE_SIGNING",
    ):
        assert env_name in gradle, f"Missing {env_name} in build.gradle.kts"
    assert "key.properties" in gradle
    assert "GradleException" in gradle
    assert "Refusing to fall back to debug signing" in gradle


def test_item9_release_apk_workflow_safety():
    raw_yaml = WORKFLOW_PATH.read_text(encoding="utf-8")
    wf = yaml.safe_load(raw_yaml)

    triggers = wf.get("on") or wf.get(True)
    assert set(triggers.keys()) == {"workflow_dispatch"}
    inputs = triggers["workflow_dispatch"]["inputs"]
    assert "version" in inputs
    assert inputs["dry_run"]["default"] is True

    assert wf["concurrency"] == {"group": "release-apk", "cancel-in-progress": False}

    # ZERO ${{ }} expression interpolation inside any run: block
    for job_name, job in wf["jobs"].items():
        for step in job.get("steps", []):
            run_script = step.get("run", "")
            assert "${{" not in run_script, f"Unsafe expression in {job_name}/{step.get('name')}"

    for secret in (
        "ANDROID_KEYSTORE_BASE64",
        "ANDROID_KEYSTORE_PASSWORD",
        "ANDROID_KEY_ALIAS",
        "ANDROID_KEY_PASSWORD",
    ):
        assert f"secrets.{secret}" in raw_yaml

    assert 'REQUIRE_RELEASE_SIGNING: "true"' in raw_yaml
    assert "--release --split-per-abi" in raw_yaml
    assert "--build-name=" in raw_yaml
    assert "--build-number=" in raw_yaml
    assert "apksigner" in raw_yaml
    assert "SHA256SUMS.txt" in raw_yaml
    assert "CN=Android Debug" in raw_yaml
    assert "gh release view" in raw_yaml
    assert "gh release delete" not in raw_yaml
    assert "app-v" in raw_yaml

    steps = wf["jobs"]["release_apk"]["steps"]
    cleanup = next(s for s in steps if "Clean up temporary keystore" in s.get("name", ""))
    assert cleanup["if"] == "always()"

    publish = next(s for s in steps if "Publish immutable GitHub Release" in s.get("name", ""))
    assert "inputs.dry_run == false" in publish["if"]


def test_item9_runbook_documents_all_secrets():
    text = RUNBOOK_PATH.read_text(encoding="utf-8")
    assert "keytool -genkeypair" in text
    assert "base64" in text
    for secret in (
        "ANDROID_KEYSTORE_BASE64",
        "ANDROID_KEYSTORE_PASSWORD",
        "ANDROID_KEY_ALIAS",
        "ANDROID_KEY_PASSWORD",
    ):
        assert secret in text
