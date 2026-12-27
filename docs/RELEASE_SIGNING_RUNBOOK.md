# HopHK Transit — Android Release Signing Custody Runbook (Item 9)

HopHK Transit uses **offline keystore custody** paired with **GitHub Actions Secrets** for CI release signing (matching the existing Ed25519 `k1`/`k2` custody model).

> **NEVER commit any `.jks`, `.keystore`, `key.properties`, or password to git.**

## 1. Generate the Release Keystore Offline

Run on an offline/trusted machine with JDK 17+ (`keytool` included):

```bash
keytool -genkeypair -v \
  -keystore hophk-release.jks \
  -storetype PKCS12 \
  -alias hophk-release \
  -keyalg RSA \
  -keysize 4096 \
  -validity 10000 \
  -dname "CN=HopHK Transit,O=HopHK,C=HK"
```

Store `hophk-release.jks` and both passwords in **at least two offline encrypted backups** (e.g., password manager + encrypted offline drive). Losing this keystore prevents signing future in-place app updates.

## 2. Base64-Encode the Keystore

- **Linux:**
  ```bash
  base64 -w 0 hophk-release.jks > hophk-release.jks.b64
  ```
- **macOS:**
  ```bash
  base64 -i hophk-release.jks | tr -d '\n' > hophk-release.jks.b64
  ```

Delete `hophk-release.jks.b64` after pasting it into GitHub Secrets.

## 3. Provision GitHub Secrets

In **GitHub repo → Settings → Secrets and variables → Actions → New repository secret**, add these exact 4 secrets:

| Secret Name | Value |
|---|---|
| `ANDROID_KEYSTORE_BASE64` | Single-line base64 string of `hophk-release.jks` |
| `ANDROID_KEYSTORE_PASSWORD` | Keystore password (`-storepass`) |
| `ANDROID_KEY_ALIAS` | Key alias (e.g., `hophk-release`) |
| `ANDROID_KEY_PASSWORD` | Key password (`-keypass`; same as storepass for PKCS12) |

## 4. Cut a Signed Release

Trigger **Actions → Release Signed APK (Item 9) → Run workflow**:

- `version`: SemVer `X.Y.Z` (e.g., `0.1.0`; empty uses `app/pubspec.yaml`)
- `build_number`: optional monotonic `versionCode` (empty uses `github.run_number`)
- `dry_run`: `true` to verify build + `apksigner` + `SHA256SUMS.txt` without publishing; `false` to publish immutable GitHub Release `app-v<version>` with `arm64-v8a`, `armeabi-v7a`, `x86_64` APKs + `SHA256SUMS.txt`.

If any of the 4 secrets is missing when `dry_run=false`, both the workflow preflight and Gradle (`REQUIRE_RELEASE_SIGNING=true`) **fail closed** and refuse to fall back to debug signing.
