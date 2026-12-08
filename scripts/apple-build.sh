#!/usr/bin/env bash
set -euo pipefail

# POS Hub -> GitHub Actions macOS Runner Build Script (iOS & macOS)
# Supports:
#   - HMX POS (Flutter) -> iOS (.ipa -> TestFlight)
#   - HMX POS (Flutter) -> macOS (.dmg -> POS Hub, or .pkg -> Mac App Store / TestFlight)
#   - POS Logger (Flutter pos_cache) -> iOS (.ipa -> TestFlight)
#   - Capacitor (pos-capacitor) -> iOS (.ipa -> TestFlight)

require_env() {
  local name="$1"
  local val="${!name:-}"
  if [ -z "${val// }" ]; then
    echo "Error: required environment variable '$name' is missing or empty." >&2
    exit 1
  fi
}

post_callback() {
  local status="$1"
  local message="$2"
  local version="${3:-${BUILT_VERSION:-}}"
  local commit="${4:-${BUILT_COMMIT_SHA:-}}"
  local store_url="${5:-}"

  if [ -z "${POS_HUB_CALLBACK_URL:-}" ] || [ -z "${POS_HUB_CALLBACK_TOKEN:-}" ]; then
    return 0
  fi

  local run_url=""
  if [ -n "${GITHUB_SERVER_URL:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ] && [ -n "${GITHUB_RUN_ID:-}" ]; then
    run_url="${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
  fi

  python3 - "$status" "$message" "$version" "$commit" "$run_url" "$store_url" <<'PY' > /tmp/pos_hub_apple_cb.json
import json, sys
status, message, version, commit, build_url, store_url = sys.argv[1:7]
payload = {
    "status": status,
    "message": message,
}
if version:
    payload["version"] = version
if commit:
    payload["commit"] = commit
if build_url:
    payload["build_url"] = build_url
if store_url:
    payload["store_url"] = store_url
json.dump(payload, sys.stdout)
PY

  curl -sS --max-time 20 --retry 2 --retry-delay 3 -X POST "$POS_HUB_CALLBACK_URL" \
    -H "Authorization: Bearer $POS_HUB_CALLBACK_TOKEN" \
    -H "X-POS-Hub-Callback-Token: $POS_HUB_CALLBACK_TOKEN" \
    -H "Content-Type: application/json" \
    --data-binary @/tmp/pos_hub_apple_cb.json >/dev/null || true
}

normalize_apple_credentials() {
  if [ -n "${APP_STORE_CONNECT_PRIVATE_KEY:-}" ] || [ -n "${APP_STORE_CONNECT_KEY_IDENTIFIER:-}" ]; then
    python3 - <<'PY'
import os
from pathlib import Path
from cryptography.hazmat.primitives.serialization import (
    Encoding,
    NoEncryption,
    PrivateFormat,
    load_pem_private_key,
)

raw = os.environ.get("APP_STORE_CONNECT_PRIVATE_KEY", "").strip()
key_id = os.environ.get("APP_STORE_CONNECT_KEY_IDENTIFIER", "").strip()

if raw.startswith("@file:"):
    raw = Path(os.path.expandvars(raw[6:])).expanduser().read_text()
elif raw.startswith("@env:"):
    raw = os.environ.get(raw[5:], "").strip()
elif raw and not raw.startswith("-----BEGIN") and Path(raw).expanduser().is_file():
    raw = Path(raw).expanduser().read_text()

if not raw and key_id:
    for d in ("./private_keys", "~/private_keys", "~/.private_keys", "~/.appstoreconnect/private_keys"):
        p = Path(d).expanduser() / f"AuthKey_{key_id}.p8"
        if p.is_file():
            raw = p.read_text()
            break

if raw:
    raw = raw.replace("\\n", "\n").strip()
    if "-----BEGIN PRIVATE KEY-----" in raw and "\n" not in raw:
        body = (
            raw.replace("-----BEGIN PRIVATE KEY-----", "")
            .replace("-----END PRIVATE KEY-----", "")
            .replace(" ", "")
        )
        lines = "\n".join(body[i : i + 64] for i in range(0, len(body), 64))
        raw = f"-----BEGIN PRIVATE KEY-----\n{lines}\n-----END PRIVATE KEY-----\n"
    key_obj = load_pem_private_key(raw.encode(), password=None)
    pem_bytes = key_obj.private_bytes(Encoding.PEM, PrivateFormat.PKCS8, NoEncryption())
    out_path = Path("/tmp/asc_api_key.p8")
    out_path.write_bytes(pem_bytes)
    out_path.chmod(0o600)
PY
    if [ -f /tmp/asc_api_key.p8 ]; then
      export APP_STORE_CONNECT_PRIVATE_KEY="@file:/tmp/asc_api_key.p8"
    fi
  fi

  if [ -n "${CERTIFICATE_PRIVATE_KEY:-}" ]; then
    CERTIFICATE_PRIVATE_KEY=$(python3 - <<'PY'
import os
raw = os.environ.get("CERTIFICATE_PRIVATE_KEY", "").replace("\\n", "\n").strip()
if "-----BEGIN" in raw and "\n" not in raw:
    import re
    m = re.match(r"^(-----BEGIN [^-]+-----)(.+)(-----END [^-]+-----)$", raw)
    if m:
        body = m.group(2).replace(" ", "")
        lines = "\n".join(body[i : i + 64] for i in range(0, len(body), 64))
        raw = f"{m.group(1)}\n{lines}\n{m.group(3)}"
print(raw)
PY
)
    export CERTIFICATE_PRIVATE_KEY
    echo "::add-mask::$CERTIFICATE_PRIVATE_KEY"
  fi
}

prune_duplicate_certificates() {
  local bundle_id="$1"
  local keychain_path="$2"
  python3 - "$bundle_id" "$keychain_path" <<'PY'
import hashlib, plistlib, re, subprocess, sys
from pathlib import Path
from cryptography import x509
from cryptography.hazmat.primitives.serialization import Encoding

bundle_id, keychain_path = sys.argv[1], sys.argv[2]

prof_dirs = [
    Path.home() / "Library" / "MobileDevice" / "Provisioning Profiles",
    Path.home() / "Library" / "Developer" / "Xcode" / "UserData" / "Provisioning Profiles",
]

allowed_sha256 = {}
for prof_dir in prof_dirs:
    if not prof_dir.is_dir():
        continue
    for prof in sorted(list(prof_dir.glob("*.mobileprovision")) + list(prof_dir.glob("*.provisionprofile"))):
        try:
            xml_bytes = subprocess.check_output(["security", "cms", "-D", "-i", str(prof)])
            plist = plistlib.loads(xml_bytes)
            prof_name = plist.get("Name", prof.name)
            entitlements = plist.get("Entitlements", {})
            app_id = str(
                entitlements.get("application-identifier")
                or entitlements.get("com.apple.application-identifier")
                or ""
            ).strip()
            prof_bundle = app_id.split(".", 1)[1] if "." in app_id else app_id
            if bundle_id and prof_bundle and prof_bundle != bundle_id:
                print(f"Removing non-matching profile '{prof_name}' ({prof_bundle} != {bundle_id})")
                prof.unlink(missing_ok=True)
                continue
            for cert_der in plist.get("DeveloperCertificates", []):
                digest = hashlib.sha256(bytes(cert_der)).hexdigest()
                allowed_sha256[digest] = prof_name
                print(f"Matching profile '{prof_name}' ({prof_bundle}) allows cert sha256={digest[:16]}...")
        except Exception as exc:
            print(f"Warning: could not inspect profile {prof}: {exc}")

if not allowed_sha256:
    print(f"Warning: no DeveloperCertificates found in provisioning profiles for {bundle_id}; skipping keychain prune.")
    raise SystemExit(0)

dump = subprocess.check_output(
    ["security", "find-certificate", "-a", "-Z", "-p", keychain_path],
    text=True,
)
blocks = re.findall(
    r"SHA-1 hash:\s*([0-9A-Fa-f]{40}).*?(-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----)",
    dump,
    flags=re.DOTALL,
)

app_cert_prefixes = (
    "Apple Distribution",
    "iPhone Distribution",
    "Apple Development",
    "iPhone Developer",
    "Mac App Distribution",
    "3rd Party Mac Developer Application",
)

matched, unmatched = [], []
for sha1_hex, pem_text in blocks:
    try:
        cert = x509.load_pem_x509_certificate(pem_text.encode())
        try:
            bc = cert.extensions.get_extension_for_class(x509.BasicConstraints).value
            if bc.ca:
                continue
        except x509.ExtensionNotFound:
            pass
        cn_attrs = cert.subject.get_attributes_for_oid(x509.NameOID.COMMON_NAME)
        cn = cn_attrs[0].value if cn_attrs else ""
        if not any(cn.startswith(prefix) for prefix in app_cert_prefixes):
            continue
        digest = hashlib.sha256(cert.public_bytes(Encoding.DER)).hexdigest()
        serial_hex = format(cert.serial_number, "X")
        print(f"Keychain signing cert '{cn}': serial={serial_hex} sha1={sha1_hex} sha256={digest[:16]}...")
        if digest in allowed_sha256:
            matched.append((sha1_hex, serial_hex, digest))
        else:
            unmatched.append((sha1_hex, serial_hex, digest))
    except Exception as exc:
        print(f"Warning: could not inspect keychain cert {sha1_hex}: {exc}")

if matched and unmatched:
    for sha1_hex, serial_hex, digest in unmatched:
        print(f"Deleting duplicate keychain cert serial={serial_hex} ({digest[:12]}) not in profile for {bundle_id}")
        subprocess.check_call(["security", "delete-certificate", "-Z", sha1_hex, keychain_path])
elif not matched and unmatched:
    allowed_list = ", ".join(sorted(k[:16] for k in allowed_sha256))
    found_list = ", ".join(f"{serial}:{d[:16]}" for _, serial, d in unmatched)
    raise SystemExit(
        f"Certificate mismatch for {bundle_id}: keychain certificates ({found_list}) "
        f"are not included in the provisioning profile (allowed sha256: {allowed_list})."
    )
PY
}

setup_ios_signing() {
  local bundle_id="$1"
  local project_path="$2"
  keychain initialize
  local keychain_path
  keychain_path=$(keychain get-default)
  if curl -fsSL "https://www.apple.com/certificateauthority/AppleWWDRCAG3.cer" -o /tmp/AppleWWDRCAG3.cer; then
    security import /tmp/AppleWWDRCAG3.cer -k "$keychain_path" -T /usr/bin/codesign || true
  fi
  local cert_dir="$HOME/Library/Developer/Xcode/UserData/Certificates"
  mkdir -p "$cert_dir"
  app-store-connect fetch-signing-files "$bundle_id" --type IOS_APP_STORE --certificates-dir="$cert_dir" --create
  keychain add-certificates --allow-all-applications
  prune_duplicate_certificates "$bundle_id" "$keychain_path"
  security set-key-partition-list -S apple-tool:,apple:,codesign:,productsign: -s -k "" "$keychain_path" || true
  keychain list-certificates || true
  xcode-project use-profiles --project "$project_path"
}

ensure_export_compliance_plist() {
  local plist_path="$1"
  if [ -f "$plist_path" ]; then
    /usr/libexec/PlistBuddy -c "Print :ITSAppUsesNonExemptEncryption" "$plist_path" >/dev/null 2>&1 || \
      /usr/libexec/PlistBuddy -c "Add :ITSAppUsesNonExemptEncryption bool false" "$plist_path" 2>/dev/null || true
  fi
}

distribute_to_external_testflight() {
  local pub_log="$1"
  python3 - "$pub_log" <<'PY'
import base64, json, os, re, sys, time, urllib.error, urllib.parse, urllib.request
from pathlib import Path
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature
from cryptography.hazmat.primitives.serialization import load_pem_private_key

pub_log_path = Path(sys.argv[1])
log_text = pub_log_path.read_text(errors="ignore") if pub_log_path.is_file() else ""

issuer_id = os.environ.get("APP_STORE_CONNECT_ISSUER_ID", "").strip()
key_id = os.environ.get("APP_STORE_CONNECT_KEY_IDENTIFIER", "").strip()
raw_key = os.environ.get("APP_STORE_CONNECT_PRIVATE_KEY", "").strip()

pem_bytes = b""
if Path("/tmp/asc_api_key.p8").is_file():
    pem_bytes = Path("/tmp/asc_api_key.p8").read_bytes()
else:
    if raw_key.startswith("@file:"):
        p = Path(os.path.expandvars(raw_key[6:])).expanduser()
        if p.is_file():
            raw_key = p.read_text()
    elif raw_key.startswith("@env:"):
        raw_key = os.environ.get(raw_key[5:], "").strip()
    elif raw_key and not raw_key.startswith("-----BEGIN") and Path(raw_key).expanduser().is_file():
        raw_key = Path(raw_key).expanduser().read_text()
    if not raw_key and key_id:
        for d in ("./private_keys", "~/private_keys", "~/.private_keys", "~/.appstoreconnect/private_keys"):
            p = Path(d).expanduser() / f"AuthKey_{key_id}.p8"
            if p.is_file():
                raw_key = p.read_text()
                break
    if raw_key:
        raw_key = raw_key.replace("\\n", "\n").strip()
        if "-----BEGIN PRIVATE KEY-----" in raw_key and "\n" not in raw_key:
            body = (
                raw_key.replace("-----BEGIN PRIVATE KEY-----", "")
                .replace("-----END PRIVATE KEY-----", "")
                .replace(" ", "")
            )
            lines = "\n".join(body[i : i + 64] for i in range(0, len(body), 64))
            raw_key = f"-----BEGIN PRIVATE KEY-----\n{lines}\n-----END PRIVATE KEY-----\n"
        pem_bytes = raw_key.encode()

if not issuer_id or not key_id or not pem_bytes:
    print("Warning: App Store Connect API credentials unavailable for post-upload external TestFlight distribution; skipping.")
    raise SystemExit(0)

def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")

try:
    priv_key = load_pem_private_key(pem_bytes, password=None)
except Exception as exc:
    print(f"Warning: Could not parse App Store Connect private key for external TestFlight check: {exc}")
    raise SystemExit(0)

def make_jwt() -> str:
    now = int(time.time())
    hdr = b64url(json.dumps({"alg": "ES256", "kid": key_id, "typ": "JWT"}, separators=(",", ":")).encode())
    pld = b64url(json.dumps({"iss": issuer_id, "iat": now - 30, "exp": now + 900, "aud": "appstoreconnect-v1"}, separators=(",", ":")).encode())
    signing_input = f"{hdr}.{pld}".encode("ascii")
    der_sig = priv_key.sign(signing_input, ec.ECDSA(hashes.SHA256()))
    r, s = decode_dss_signature(der_sig)
    raw_sig = r.to_bytes(32, "big") + s.to_bytes(32, "big")
    return f"{hdr}.{pld}.{b64url(raw_sig)}"

token = make_jwt()

def asc_api(method: str, path: str, payload=None):
    url = path if path.startswith("https://") else f"https://api.appstoreconnect.apple.com{path}"
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/json",
    }
    if data is not None:
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=25) as resp:
            raw = resp.read().decode("utf-8", "ignore").strip()
            parsed = json.loads(raw) if raw else None
            return resp.status, parsed, ""
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", "ignore").strip()
        detail = raw[:300]
        try:
            err_json = json.loads(raw)
            errs = err_json.get("errors") or []
            if errs:
                parts = [f"{it.get('title', '')}: {it.get('detail', '')}".strip(": ") for it in errs]
                detail = "; ".join(p for p in parts if p) or detail
        except Exception:
            pass
        return e.code, None, detail
    except Exception as exc:
        return 0, None, str(exc)

app_id = os.environ.get("APP_STORE_APP_ID", "").strip()
bundle_id = os.environ.get("BUNDLE_ID", "").strip()
ver_name = os.environ.get("APP_VERSION_NAME", "").strip()
build_num = os.environ.get("BUILD_NUMBER", "").strip()
primary_locale = "en-US"

if app_id:
    code, resp, _ = asc_api("GET", f"/v1/apps/{urllib.parse.quote(app_id)}")
    if code == 200 and resp and isinstance(resp.get("data"), dict):
        primary_locale = resp["data"].get("attributes", {}).get("primaryLocale") or primary_locale
elif bundle_id:
    code, resp, _ = asc_api("GET", f"/v1/apps?filter[bundleId]={urllib.parse.quote(bundle_id)}&limit=1")
    if code == 200 and resp and resp.get("data"):
        app_id = resp["data"][0].get("id", "")
        primary_locale = resp["data"][0].get("attributes", {}).get("primaryLocale") or primary_locale

build_id = ""
for pat in (
    r"--\s*Build\s*--\s+Id:\s*([0-9a-fA-F-]{36})",
    r"Creating new Beta App Review Submission:\s*build:\s*([0-9a-fA-F-]{36})",
    r"Submit build\s*['\"]?([0-9a-fA-F-]{36})['\"]?\s*to TestFlight",
):
    m = re.search(pat, log_text)
    if m:
        build_id = m.group(1)
        break

if not build_id and app_id and build_num:
    q = f"/v1/builds?filter[app]={urllib.parse.quote(app_id)}&filter[version]={urllib.parse.quote(build_num)}&sort=-uploadedDate&limit=5"
    code, resp, _ = asc_api("GET", q)
    if code == 200 and resp and resp.get("data"):
        build_id = resp["data"][0].get("id", "")

if not build_id:
    print("Warning: Uploaded build ID could not be resolved from App Store Connect yet (still processing); skipping external TestFlight group assignment.")
    raise SystemExit(0)

code, bresp, _ = asc_api("GET", f"/v1/builds/{urllib.parse.quote(build_id)}")
if code == 200 and bresp and isinstance(bresp.get("data"), dict):
    battrs = bresp["data"].get("attributes") or {}
    proc_state = str(battrs.get("processingState") or "").upper()
    if proc_state in ("INVALID", "FAILED"):
        print(f"Error: App Store Connect marked build {build_id} processingState={proc_state}", file=sys.stderr)
        raise SystemExit(2)
    if battrs.get("usesNonExemptEncryption") is None:
        asc_api(
            "PATCH",
            f"/v1/builds/{urllib.parse.quote(build_id)}",
            {"data": {"type": "builds", "id": build_id, "attributes": {"usesNonExemptEncryption": False}}},
        )

whats_new = (os.environ.get("POSHUB_RELEASE_NOTES_CUSTOM") or "").strip()
if not whats_new:
    if ver_name and build_num:
        whats_new = f"Update v{ver_name} ({build_num}) - bug fixes and performance improvements."
    else:
        whats_new = "Bug fixes and performance improvements."
whats_new = whats_new[:3900]

lcode, lresp, _ = asc_api("GET", f"/v1/builds/{urllib.parse.quote(build_id)}/betaBuildLocalizations?limit=50")
if lcode == 200 and lresp is not None:
    locs = lresp.get("data") or []
    if locs:
        for loc in locs:
            loc_id = loc.get("id", "")
            existing_notes = (loc.get("attributes", {}).get("whatsNew") or "").strip()
            if loc_id and not existing_notes:
                asc_api(
                    "PATCH",
                    f"/v1/betaBuildLocalizations/{urllib.parse.quote(loc_id)}",
                    {"data": {"type": "betaBuildLocalizations", "id": loc_id, "attributes": {"whatsNew": whats_new}}},
                )
    else:
        asc_api(
            "POST",
            "/v1/betaBuildLocalizations",
            {
                "data": {
                    "type": "betaBuildLocalizations",
                    "attributes": {"locale": primary_locale, "whatsNew": whats_new},
                    "relationships": {"build": {"data": {"type": "builds", "id": build_id}}},
                }
            },
        )

external_groups = []
if app_id:
    gcode, gresp, gerr = asc_api("GET", f"/v1/apps/{urllib.parse.quote(app_id)}/betaGroups?limit=200")
    if gcode == 200 and gresp is not None:
        all_groups = gresp.get("data") or []
        external_groups = [g for g in all_groups if g.get("attributes", {}).get("isInternalGroup") is False]
        if not external_groups:
            print(f"Info: External TestFlight is not set up yet for app {app_id} (no external beta groups configured in App Store Connect). Build {build_id} is uploaded and available in Internal Testing.")
        else:
            for g in external_groups:
                gid = g.get("id", "")
                gname = g.get("attributes", {}).get("name") or gid
                acode, _, aerr = asc_api(
                    "POST",
                    f"/v1/betaGroups/{urllib.parse.quote(gid)}/relationships/builds",
                    {"data": [{"type": "builds", "id": build_id}]},
                )
                if 200 <= acode < 300:
                    print(f"Assigned build {build_id} to External TestFlight group '{gname}'.")
                else:
                    print(f"Warning: External TestFlight group '{gname}' could not receive build {build_id} yet (HTTP {acode}: {aerr}); continuing because binary upload succeeded.")
    else:
        print(f"Warning: Could not query TestFlight beta groups for app {app_id} (HTTP {gcode}: {gerr}); continuing because binary upload succeeded.")

rcode, rresp, _ = asc_api("GET", f"/v1/builds/{urllib.parse.quote(build_id)}/betaAppReviewSubmission")
existing_sub = (rresp or {}).get("data") if rcode == 200 else None
if existing_sub:
    state = existing_sub.get("attributes", {}).get("betaReviewState", "SUBMITTED")
    print(f"TestFlight External Beta App Review status for build {build_id}: {state}")
elif external_groups:
    scode, _, serr = asc_api(
        "POST",
        "/v1/betaAppReviewSubmissions",
        {"data": {"type": "betaAppReviewSubmissions", "relationships": {"build": {"data": {"type": "builds", "id": build_id}}}}},
    )
    if 200 <= scode < 300:
        print(f"Submitted build {build_id} to TestFlight External Beta App Review.")
    else:
        print(f"Warning: TestFlight External Beta App Review submission skipped/pending for build {build_id} (HTTP {scode}: {serr}); binary upload succeeded.")
PY
}

publish_to_testflight() {
  local artifact_path="$1"
  local pub_log="/tmp/poshub_asc_publish.log"
  rm -f "$pub_log"

  set +e
  app-store-connect publish --path "$artifact_path" --testflight 2>&1 | tee "$pub_log"
  local pub_rc=${PIPESTATUS[0]}
  set -e

  if [ "$pub_rc" -ne 0 ]; then
    if ! python3 - "$pub_log" <<'PY'
import re, sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(errors="ignore")

fatal_patterns = (
    r"Failed to upload archive",
    r"Processing state:\s*(?:INVALID|FAILED)\b",
    r"previousBundleVersion",
    r"bundle version must be higher",
    r"ASSET_DESCRIPTION\.ITMS-",
    r"ERROR ITMS-",
)
if any(re.search(p, text, re.IGNORECASE) for p in fatal_patterns):
    raise SystemExit(1)

upload_succeeded = any(
    re.search(p, text, re.IGNORECASE)
    for p in (
        r"Processing state:\s*VALID\b",
        r"Processed build and beta details are",
        r"Successfully uploaded archive",
        r"No errors uploading",
        r"Submit build .* to TestFlight beta review",
        r"Creating new Beta App Review Submission",
        r"betaAppReviewSubmissions",
        r"v1/betaGroups",
        r"v1/betaBuildLocalizations",
        r"v1/buildBetaDetails",
        r"Another build in the same train is already in beta review",
    )
)
raise SystemExit(0 if upload_succeeded else 1)
PY
    then
      return "$pub_rc"
    fi
    echo "Warning: Binary was successfully uploaded to App Store Connect / TestFlight, while initial TestFlight External Beta Review returned a non-fatal error (exit $pub_rc). Proceeding with best-effort External TestFlight sync."
  fi

  set +e
  distribute_to_external_testflight "$pub_log"
  local ext_rc=$?
  set -e
  if [ "$ext_rc" -eq 2 ]; then
    return 1
  fi
  return 0
}

setup_fvm_flutter() {
  local app_dir="$1"
  local fvm_root=""
  if [ -f "$app_dir/.fvmrc" ] || [ -f "$app_dir/.fvm/fvm_config.json" ]; then
    fvm_root="$app_dir"
  elif [ -n "${SOURCE_DIR:-}" ] && { [ -f "$SOURCE_DIR/.fvmrc" ] || [ -f "$SOURCE_DIR/.fvm/fvm_config.json" ]; }; then
    fvm_root="$SOURCE_DIR"
  fi
  if [ -n "$fvm_root" ]; then
    echo "Using FVM configuration in $fvm_root..."
    local fvm_ver=""
    fvm_ver=$(python3 - "$fvm_root" <<'PY'
import json, sys
from pathlib import Path
root = Path(sys.argv[1])
for name, key in ((".fvmrc", "flutter"), (".fvm/fvm_config.json", "flutterSdkVersion")):
    p = root / name
    if not p.is_file():
        continue
    raw = p.read_text().strip()
    if not raw:
        continue
    if raw.startswith("{"):
        data = json.loads(raw)
        val = str(data.get(key, "")).strip()
        if val:
            print(val)
            raise SystemExit(0)
    else:
        print(raw.split()[0])
        raise SystemExit(0)
PY
)
    if [ -n "$fvm_ver" ]; then
      echo "Installing and activating Flutter $fvm_ver inside $app_dir via FVM..."
      (cd "$app_dir" && fvm install "$fvm_ver" && (fvm use "$fvm_ver" --force --skip-pub-get || fvm use "$fvm_ver" --force))
    else
      (cd "$fvm_root" && fvm install)
    fi
  else
    echo "No .fvmrc found; installing stable Flutter via FVM..."
    (cd "$app_dir" && fvm install stable && (fvm use stable --force --skip-pub-get || fvm use stable --force))
  fi
  cd "$app_dir"
}

align_ios_deployment_target() {
  python3 - <<'PY'
import re
from pathlib import Path

def parse_ver(v):
    return tuple(int(p) for p in v.split(".") if p.isdigit())

podspecs = []
for pattern in (
    "ios/.symlinks/flutter/*/Flutter.podspec",
    "ios/Flutter/Flutter.podspec",
    "ios/.symlinks/plugins/*/ios/*.podspec",
):
    podspecs.extend(Path(".").glob(pattern))

pat = re.compile(r"(?:s\.platform\s*=\s*:ios\s*,|s\.ios\.deployment_target\s*=)\s*['\"]([0-9]+(?:\.[0-9]+)*)['\"]")
required_ver = None
for spec in podspecs:
    try:
        text = spec.read_text(errors="ignore")
    except Exception:
        continue
    for m in pat.finditer(text):
        v = m.group(1)
        if required_ver is None or parse_ver(v) > parse_ver(required_ver):
            required_ver = v

if not required_ver:
    raise SystemExit(0)

podfile = Path("ios/Podfile")
if podfile.is_file():
    pf_text = podfile.read_text()
    m = re.search(r"(?m)^\s*#?\s*platform\s*:ios\s*,\s*['\"]([0-9]+(?:\.[0-9]+)*)['\"]", pf_text)
    current = m.group(1) if m else "12.0"
    if parse_ver(required_ver) > parse_ver(current):
        print(f"Raising iOS deployment target from {current} to {required_ver} to match Flutter/plugin podspecs")
        pf_text = re.sub(
            r"(?m)^\s*#?\s*platform\s*:ios\s*,\s*['\"][0-9]+(?:\.[0-9]+)*['\"]",
            f"platform :ios, '{required_ver}'",
            pf_text,
            count=1,
        )
        podfile.write_text(pf_text)

        pbx = Path("ios/Runner.xcodeproj/project.pbxproj")
        if pbx.is_file():
            pbx_text = pbx.read_text()
            pbx_text = re.sub(
                r"(IPHONEOS_DEPLOYMENT_TARGET\s*=\s*)[0-9]+(?:\.[0-9]+)*;",
                rf"\g<1>{required_ver};",
                pbx_text,
            )
            pbx.write_text(pbx_text)
PY
}

align_macos_deployment_target() {
  python3 - <<'PY'
import re
from pathlib import Path

def parse_ver(v):
    return tuple(int(p) for p in v.split(".") if p.isdigit())

podspecs = []
main_spec = Path("macos/Flutter/ephemeral/FlutterMacOS.podspec")
if main_spec.is_file():
    podspecs.append(main_spec)
plugins_dir = Path("macos/Flutter/ephemeral/.symlinks/plugins")
if plugins_dir.is_dir():
    podspecs.extend(plugins_dir.glob("*/macos/*.podspec"))

pat = re.compile(r"(?:s\.platform\s*=\s*:osx\s*,|s\.osx\.deployment_target\s*=)\s*['\"]([0-9]+(?:\.[0-9]+)*)['\"]")
required_ver = None
for spec in podspecs:
    try:
        text = spec.read_text(errors="ignore")
    except Exception:
        continue
    for m in pat.finditer(text):
        v = m.group(1)
        if required_ver is None or parse_ver(v) > parse_ver(required_ver):
            required_ver = v

if not required_ver:
    raise SystemExit(0)

podfile = Path("macos/Podfile")
if podfile.is_file():
    pf_text = podfile.read_text()
    m = re.search(r"(?m)^\s*#?\s*platform\s*:osx\s*,\s*['\"]([0-9]+(?:\.[0-9]+)*)['\"]", pf_text)
    current = m.group(1) if m else "10.14"
    if parse_ver(required_ver) > parse_ver(current):
        print(f"Raising macOS deployment target from {current} to {required_ver} to match FlutterMacOS/plugin podspecs")
        pf_text = re.sub(
            r"(?m)^\s*#?\s*platform\s*:osx\s*,\s*['\"][0-9]+(?:\.[0-9]+)*['\"]",
            f"platform :osx, '{required_ver}'",
            pf_text,
            count=1,
        )
        pf_text = re.sub(
            r"(config\.build_settings\['MACOSX_DEPLOYMENT_TARGET'\]\.to_f\s*<\s*)[0-9]+(?:\.[0-9]+)*",
            rf"\g<1>{required_ver}",
            pf_text,
        )
        pf_text = re.sub(
            r"(config\.build_settings\['MACOSX_DEPLOYMENT_TARGET'\]\s*=\s*)['\"][0-9]+(?:\.[0-9]+)*['\"]",
            rf"\g<1>'{required_ver}'",
            pf_text,
        )
        podfile.write_text(pf_text)

        pbx = Path("macos/Runner.xcodeproj/project.pbxproj")
        if pbx.is_file():
            pbx_text = pbx.read_text()
            pbx_text = re.sub(
                r"(MACOSX_DEPLOYMENT_TARGET\s*=\s*)[0-9]+(?:\.[0-9]+)*;",
                rf"\g<1>{required_ver};",
                pbx_text,
            )
            pbx.write_text(pbx_text)
PY
}

require_env POSHUB_WORK_DIR
require_env POSHUB_ARTIFACT_DIR
require_env POSHUB_PLATFORM
require_env POSHUB_APP_TYPE
require_env POSHUB_REPO_URL
require_env POSHUB_BUILD_BRANCH

PLATFORM=$(echo "$POSHUB_PLATFORM" | tr '[:upper:]' '[:lower:]' | xargs)
APP_TYPE=$(echo "$POSHUB_APP_TYPE" | tr '[:upper:]' '[:lower:]' | xargs)
DIST_TARGET=$(echo "${POS_HUB_DISTRIBUTION_TARGET:-pos_hub}" | tr '[:upper:]' '[:lower:]' | xargs)
if [ "$PLATFORM" = "ios" ]; then
  DIST_TARGET="app_store"
fi

BUNDLE_ID="${BUNDLE_ID:-${POSHUB_PACKAGE_NAME:-}}"
if [ -z "${BUNDLE_ID// }" ]; then
  echo "Error: BUNDLE_ID (or POSHUB_PACKAGE_NAME) is required for iOS/macOS builds." >&2
  exit 1
fi
APP_NAME="${APP_NAME:-${POSHUB_APP_NAME:-POS}}"
CLIENT_SLUG="${CLIENT_SLUG:-pos}"

normalize_apple_credentials

SOURCE_DIR="$POSHUB_WORK_DIR/source"
rm -rf "$SOURCE_DIR" "$POSHUB_ARTIFACT_DIR"
mkdir -p "$SOURCE_DIR" "$POSHUB_ARTIFACT_DIR"

export GCM_INTERACTIVE=Never
export GIT_OPTIONAL_LOCKS=0
if [ -n "${POSHUB_GIT_CLONE_TOKEN:-}" ]; then
  CLONE_USER="${POSHUB_GIT_CLONE_USERNAME:-oauth2}"
  [ -z "$CLONE_USER" ] && CLONE_USER="oauth2"
  CLONE_B64=$(printf '%s:%s' "$CLONE_USER" "$POSHUB_GIT_CLONE_TOKEN" | base64 | tr -d '\n')
  echo "::add-mask::$POSHUB_GIT_CLONE_TOKEN"
  echo "::add-mask::$CLONE_B64"
  REPO_ORIGIN=$(python3 -c 'import os, urllib.parse; u = urllib.parse.urlparse(os.environ["POSHUB_REPO_URL"]); print(f"{u.scheme}://{u.netloc}/") if u.scheme and u.netloc else print("")')
  export GIT_CONFIG_COUNT=1
  if [ -n "$REPO_ORIGIN" ]; then
    export GIT_CONFIG_KEY_0="http.${REPO_ORIGIN}.extraheader"
  else
    export GIT_CONFIG_KEY_0="http.extraheader"
  fi
  export GIT_CONFIG_VALUE_0="Authorization: Basic $CLONE_B64"
fi

echo "Cloning $POSHUB_REPO_URL branch $POSHUB_BUILD_BRANCH into $SOURCE_DIR..."
git clone --depth 1 --branch "$POSHUB_BUILD_BRANCH" "$POSHUB_REPO_URL" "$SOURCE_DIR"

if [ -n "${POSHUB_RELEASE_TO_COMMIT:-}" ]; then
  git -C "$SOURCE_DIR" fetch --depth 200 origin "$POSHUB_BUILD_BRANCH" || git -C "$SOURCE_DIR" fetch --unshallow origin
  git -C "$SOURCE_DIR" checkout --detach "$POSHUB_RELEASE_TO_COMMIT"
fi

BUILT_COMMIT_SHA=$(git -C "$SOURCE_DIR" rev-parse HEAD)
export BUILT_COMMIT_SHA
if [ -n "${GITHUB_ENV:-}" ]; then
  echo "BUILT_COMMIT_SHA=$BUILT_COMMIT_SHA" >> "$GITHUB_ENV"
fi

APP_DIR_REL="${POSHUB_APP_DIR:-}"
if [ -z "$APP_DIR_REL" ]; then
  if [ "$APP_TYPE" = "hmx" ]; then
    APP_DIR_REL="apps/pos"
  elif [ "$APP_TYPE" = "pos_logger" ]; then
    APP_DIR_REL="pos_cache"
  fi
fi
APP_DIR="$SOURCE_DIR"
if [ -n "$APP_DIR_REL" ]; then
  APP_DIR="$SOURCE_DIR/$APP_DIR_REL"
fi
if [ ! -d "$APP_DIR" ]; then
  echo "Error: app directory not found: $APP_DIR" >&2
  exit 1
fi
cd "$APP_DIR"

# Download and extract generated icon assets if auto-patch is enabled
if [ "${POSHUB_ICON_AUTO_PATCH:-false}" = "true" ] && [ -n "${POSHUB_ICON_ZIP_URL:-}" ] && [ -n "${POS_HUB_CALLBACK_TOKEN:-}" ]; then
  echo "Downloading client icon assets from POS Hub..."
  if curl -fsSL \
    -H "Authorization: Bearer $POS_HUB_CALLBACK_TOKEN" \
    -H "X-POS-Hub-Callback-Token: $POS_HUB_CALLBACK_TOKEN" \
    "$POSHUB_ICON_ZIP_URL" -o /tmp/poshub_icon.zip; then
    unzip -oq /tmp/poshub_icon.zip -d "$APP_DIR"
    rm -f /tmp/poshub_icon.zip
  else
    echo "Warning: could not download icon.zip from $POSHUB_ICON_ZIP_URL; using branch icons."
  fi
fi

# Resolve marketing version and optional explicit build number
RAW_VERSION="${POSHUB_TARGET_VERSION:-}"
if [ -z "$RAW_VERSION" ]; then
  if [ "$APP_TYPE" = "capacitor" ]; then
    RAW_VERSION=$(python3 - <<'PY'
import json
from pathlib import Path
pkg = json.loads(Path("package.json").read_text())
ver = str(pkg.get("version", "")).strip()
if not ver:
    raise SystemExit("version not found in package.json")
if "+" not in ver:
    gradle = Path("android/app/build.gradle")
    if gradle.is_file():
        import re
        m = re.search(r"versionCode\s*=?\s*(\d+)", gradle.read_text())
        if m and int(m.group(1)) > 1:
            ver = f"{ver}+{m.group(1)}"
print(ver)
PY
)
  else
    RAW_VERSION=$(python3 - <<'PY'
from pathlib import Path
for line in Path("pubspec.yaml").read_text().splitlines():
    line = line.strip()
    if line.startswith("version:"):
        print(line.split(":", 1)[1].strip().strip("'\""))
        raise SystemExit(0)
raise SystemExit("version not found in pubspec.yaml")
PY
)
  fi
fi

eval "$(python3 - "$RAW_VERSION" <<'PY'
import re, sys
raw = sys.argv[1].strip().strip("'\"")
match = re.match(r"^([0-9]+\.[0-9]+\.[0-9]+)(?:([+.])([0-9]+))?$", raw)
if not match:
    raise SystemExit(f"version {raw!r} must be MAJOR.MINOR.PATCH or MAJOR.MINOR.PATCH+BUILD")
print(f"APP_VERSION_NAME={match.group(1)}")
if match.group(3):
    print(f"APP_VERSION_CODE={match.group(3)}")
else:
    print("APP_VERSION_CODE=")
PY
)"

LATEST=0
if [ -n "${APP_STORE_APP_ID:-}" ] && [ -n "${APP_STORE_CONNECT_ISSUER_ID:-}" ] && [ -n "${APP_STORE_CONNECT_KEY_IDENTIFIER:-}" ]; then
  if [ "$PLATFORM" = "macos" ]; then
    LATEST=$(app-store-connect get-latest-app-store-build-number "$APP_STORE_APP_ID" --platform MAC_OS 2>/dev/null || echo 0)
  else
    LATEST=$(app-store-connect get-latest-app-store-build-number "$APP_STORE_APP_ID" 2>/dev/null || echo 0)
  fi
fi
[[ "$LATEST" =~ ^[0-9]+$ ]] || LATEST=0

if [ -n "${APP_VERSION_CODE:-}" ]; then
  BUILD_NUMBER="$APP_VERSION_CODE"
  if { [ "$PLATFORM" = "ios" ] || [ "$DIST_TARGET" = "app_store" ]; } && [ "$BUILD_NUMBER" -le "$LATEST" ]; then
    ERR_MSG="App Store Connect already has build number $BUILD_NUMBER for $APP_VERSION_NAME (latest is $LATEST); bump pubspec.yaml/package.json or set Target Version to a higher build number."
    echo "$ERR_MSG" >&2
    post_callback "failed" "$ERR_MSG" "${APP_VERSION_NAME}+${BUILD_NUMBER}" "$BUILT_COMMIT_SHA"
    exit 1
  fi
else
  if [ "$PLATFORM" = "ios" ] || [ "$DIST_TARGET" = "app_store" ]; then
    BUILD_NUMBER=$((LATEST + 1))
  else
    BUILD_NUMBER=1
  fi
fi

BUILT_VERSION="${APP_VERSION_NAME}+${BUILD_NUMBER}"
export APP_VERSION_NAME BUILD_NUMBER BUILT_VERSION
printf '%s' "$BUILT_VERSION" > "$POSHUB_ARTIFACT_DIR/version.txt"
if [ -n "${GITHUB_ENV:-}" ]; then
  echo "BUILT_VERSION=$BUILT_VERSION" >> "$GITHUB_ENV"
fi

echo "Resolved version: $BUILT_VERSION (App Store latest build: $LATEST, target: $DIST_TARGET)"
post_callback "building" "GitHub Actions macOS build started for v$BUILT_VERSION" "$BUILT_VERSION" "$BUILT_COMMIT_SHA"

# ---------------------------------------------------------------------------
# Capacitor iOS Flow
# ---------------------------------------------------------------------------
if [ "$APP_TYPE" = "capacitor" ]; then
  if [ "$PLATFORM" != "ios" ]; then
    echo "Error: Capacitor only supports iOS on macOS runners (requested: $PLATFORM)." >&2
    exit 1
  fi
  require_env APP_STORE_CONNECT_ISSUER_ID
  require_env APP_STORE_CONNECT_KEY_IDENTIFIER
  require_env APP_STORE_CONNECT_PRIVATE_KEY
  require_env CERTIFICATE_PRIVATE_KEY

  # Patch package.json, capacitor.config.json, www/poshub-config.js, and iOS project files
  python3 - "$APP_VERSION_NAME" "$BUILD_NUMBER" "$BUILT_VERSION" "$BUNDLE_ID" "$APP_NAME" <<'PY'
import json, os, re, sys
from pathlib import Path

ver_name, build_num, ver_full, bundle_id, app_name = sys.argv[1:6]
base_url = os.environ.get("POSHUB_BASE_URL", "").strip()
database = os.environ.get("POSHUB_DATABASE", "").strip()
token = os.environ.get("POSHUB_TOKEN", "").strip()
client_name = os.environ.get("POSHUB_CLIENT_NAME", "POS").strip()

pkg_path = Path("package.json")
if pkg_path.is_file():
    pkg = json.loads(pkg_path.read_text())
    pkg["version"] = ver_full
    pkg_path.write_text(json.dumps(pkg, indent=2) + "\n")

for cfg_path in (Path("capacitor.config.json"), Path("ios/App/App/capacitor.config.json")):
    if cfg_path.is_file():
        cfg = json.loads(cfg_path.read_text())
        if bundle_id:
            cfg["appId"] = bundle_id
        if app_name:
            cfg["appName"] = app_name
        if base_url and isinstance(cfg.get("server"), dict) and "url" in cfg["server"]:
            cfg["server"]["url"] = base_url
        cfg_path.write_text(json.dumps(cfg, indent=2) + "\n")

poshub_js = Path("www/poshub-config.js")
if poshub_js.is_file():
    content = poshub_js.read_text()
    updates = {
        "webUrl": base_url,
        "database": database,
        "posHubToken": token,
        "posHubClientName": client_name,
        "appVersion": ver_full,
    }
    for key, val in updates.items():
        if not val:
            continue
        escaped = val.replace("'", "\\'")
        content = re.sub(
            rf"(^\s*['\"]?{re.escape(key)}['\"]?\s*:\s*)['\"][^'\"]*['\"]",
            rf"\g<1>'{escaped}'",
            content,
            flags=re.MULTILINE,
        )
    poshub_js.write_text(content)

pbx = Path("ios/App/App.xcodeproj/project.pbxproj")
if pbx.is_file():
    txt = pbx.read_text()
    txt = re.sub(r"(PRODUCT_BUNDLE_IDENTIFIER\s*=\s*)[^;]+;", rf"\g<1>{bundle_id};", txt)
    txt = re.sub(r"(CURRENT_PROJECT_VERSION\s*=\s*)[^;]+;", rf"\g<1>{build_num};", txt)
    txt = re.sub(r"(MARKETING_VERSION\s*=\s*)[^;]+;", rf"\g<1>{ver_name};", txt)
    pbx.write_text(txt)
PY

  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" ios/App/App/Info.plist 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION_NAME" ios/App/App/Info.plist 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" ios/App/App/Info.plist 2>/dev/null || true
  if [ -n "$APP_NAME" ] && [ "${POSHUB_SKIP_APP_NAME_PATCH:-false}" != "true" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $APP_NAME" ios/App/App/Info.plist 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME" ios/App/App/Info.plist 2>/dev/null || true
  fi
  ensure_export_compliance_plist "ios/App/App/Info.plist"

  npm install
  npm run build
  npx cap sync ios
  (cd ios/App && pod install --repo-update)

  setup_ios_signing "$BUNDLE_ID" "ios/App/App.xcodeproj"

  if [ -d "ios/App/App.xcworkspace" ]; then
    xcode-project build-ipa \
      --workspace "ios/App/App.xcworkspace" \
      --scheme "App" \
      --export-options-plist="$HOME/export_options.plist" \
      --archive-flags="-destination generic/platform=iOS"
  else
    xcode-project build-ipa \
      --project "ios/App/App.xcodeproj" \
      --scheme "App" \
      --export-options-plist="$HOME/export_options.plist" \
      --archive-flags="-destination generic/platform=iOS"
  fi

  IPA_FILE=$(find build -name "*.ipa" 2>/dev/null | head -n 1)
  if [ -z "$IPA_FILE" ]; then
    echo "Error: No .ipa found after xcode-project build-ipa" >&2
    exit 1
  fi
  publish_to_testflight "$IPA_FILE"
  exit 0
fi

if [ "$APP_TYPE" = "hmx" ] && [ -n "${POSHUB_SSO_CLIENT_ID:-}" ] && [ -f "lib/main.dart" ]; then
  python3 - "$POSHUB_SSO_CLIENT_ID" <<'PY'
import json, re, sys
from pathlib import Path

sso_id = sys.argv[1].strip()
main_path = Path("lib/main.dart")
if sso_id and main_path.is_file():
    src = main_path.read_text()
    idx = src.find("CoreConfig(")
    if idx >= 0:
        pos = src.find("(", idx)
        depth, quote, esc, end = 0, "", False, -1
        for i in range(pos, len(src)):
            ch = src[i]
            if quote:
                if esc:
                    esc = False
                elif ch == "\\":
                    esc = True
                elif ch == quote:
                    quote = ""
                continue
            if ch in ("'", '"'):
                quote = ch
            elif ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0:
                    end = i + 1
                    break
        if end > pos:
            block = src[idx:end]
            pat = re.compile(r"(\bssoClientId\s*:\s*)(?:'(?:\\.|[^'\\])*'|\"(?:\\.|[^\"\\])*\")")
            if pat.search(block):
                block = pat.sub(lambda m: m.group(1) + json.dumps(sso_id), block)
            else:
                inner = block[:-1].rstrip()
                if not inner.endswith((",", "(")):
                    inner += ","
                block = f"{inner}\n  ssoClientId: {json.dumps(sso_id)},\n)"
            updated = src[:idx] + block + src[end:]
            if updated != src:
                main_path.write_text(updated)
PY
fi

# ---------------------------------------------------------------------------
# HMX POS & POS Logger (Flutter) - iOS Flow
# ---------------------------------------------------------------------------
if [ "$PLATFORM" = "ios" ]; then
  require_env APP_STORE_CONNECT_ISSUER_ID
  require_env APP_STORE_CONNECT_KEY_IDENTIFIER
  require_env APP_STORE_CONNECT_PRIVATE_KEY
  require_env CERTIFICATE_PRIVATE_KEY

  sed -i '' -E "s/^version: .*/version: ${APP_VERSION_NAME}+${BUILD_NUMBER}/" pubspec.yaml
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" ios/Runner/Info.plist || true

  python3 - "$BUNDLE_ID" "$APP_NAME" "$APP_TYPE" <<'PY'
import os, re, sys
from pathlib import Path

bundle_id, app_name, app_type = sys.argv[1:4]
skip_name = os.environ.get("POSHUB_SKIP_APP_NAME_PATCH", "false").lower() == "true"

pbx = Path("ios/Runner.xcodeproj/project.pbxproj")
if pbx.is_file():
    txt = pbx.read_text()
    def repl_bundle(m):
        prefix, current = m.group(1), m.group(2).strip().strip("'\"")
        if current.endswith(".RunnerTests"):
            return f"{prefix}{bundle_id}.RunnerTests;"
        return f"{prefix}{bundle_id};"
    txt = re.sub(r"(PRODUCT_BUNDLE_IDENTIFIER\s*=\s*)([^;]+);", repl_bundle, txt)
    if app_name and not skip_name:
        escaped_name = app_name.replace('"', '\\"')
        txt = re.sub(
            r'(INFOPLIST_KEY_CFBundleDisplayName\s*=\s*)"[^"]*";',
            rf'\g<1>"{escaped_name}";',
            txt,
        )
    pbx.write_text(txt)

if app_type == "pos_logger":
    app_cfg = Path("lib/constants/app_config.dart")
    if app_cfg.is_file():
        cfg_txt = app_cfg.read_text()
        for key, val in (
            ("serverUrl", os.environ.get("POSHUB_BASE_URL", "").strip()),
            ("database", os.environ.get("POSHUB_DATABASE", "").strip()),
            ("posHubToken", os.environ.get("POSHUB_TOKEN", "").strip()),
            ("posHubClientName", os.environ.get("POSHUB_CLIENT_NAME", "").strip()),
        ):
            if not val:
                continue
            escaped = val.replace("\\", "\\\\").replace("'", "\\'")
            cfg_txt = re.sub(
                rf"(static\s+const\s+String\s+{re.escape(key)}\s*=\s*)'[^']*'",
                rf"\g<1>'{escaped}'",
                cfg_txt,
            )
        app_cfg.write_text(cfg_txt)
    if app_name and not skip_name:
        app_names = Path("lib/constants/app_names.dart")
        if app_names.is_file():
            names_txt = app_names.read_text()
            escaped = app_name.replace("\\", "\\\\").replace("'", "\\'")
            names_txt = re.sub(
                r"(static\s+const\s+(?:String\s+)?applicationName\s*=\s*)'[^']*'",
                rf"\g<1>'{escaped}'",
                names_txt,
            )
            app_names.write_text(names_txt)
PY

  if [ -n "$APP_NAME" ] && [ "${POSHUB_SKIP_APP_NAME_PATCH:-false}" != "true" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $APP_NAME" ios/Runner/Info.plist 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME" ios/Runner/Info.plist 2>/dev/null || true
  fi
  ensure_export_compliance_plist "ios/Runner/Info.plist"

  setup_ios_signing "$BUNDLE_ID" "ios/Runner.xcodeproj"

  setup_fvm_flutter "$APP_DIR"
  fvm flutter precache --ios
  fvm flutter pub get
  align_ios_deployment_target
  (cd ios && pod install --repo-update)

  fvm flutter build ipa --release \
    --build-name="$APP_VERSION_NAME" \
    --build-number="$BUILD_NUMBER" \
    --export-options-plist="$HOME/export_options.plist"

  IPA_FILE=$(find build -name "*.ipa" 2>/dev/null | head -n 1)
  if [ -z "$IPA_FILE" ]; then
    echo "Error: No .ipa found after flutter build ipa" >&2
    exit 1
  fi
  publish_to_testflight "$IPA_FILE"
  exit 0
fi

# ---------------------------------------------------------------------------
# HMX POS (Flutter) - macOS Flow (.dmg for POS Hub or .pkg for Mac App Store)
# ---------------------------------------------------------------------------
if [ "$PLATFORM" = "macos" ]; then
  sed -i '' -E "s/^version: .*/version: ${APP_VERSION_NAME}+${BUILD_NUMBER}/" pubspec.yaml
  if [ -n "$BUNDLE_ID" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" macos/Runner/Info.plist || true
    sed -i '' -E "s/^PRODUCT_BUNDLE_IDENTIFIER = .*/PRODUCT_BUNDLE_IDENTIFIER = $BUNDLE_ID/" \
      macos/Runner/Configs/AppInfo.xcconfig
    sed -i '' -E "s/PRODUCT_BUNDLE_IDENTIFIER = [^;]+;/PRODUCT_BUNDLE_IDENTIFIER = $BUNDLE_ID;/g" \
      macos/Runner.xcodeproj/project.pbxproj
  fi
  if [ -n "$APP_NAME" ] && [ "${POSHUB_SKIP_APP_NAME_PATCH:-false}" != "true" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME" macos/Runner/Info.plist || true
    /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $APP_NAME" macos/Runner/Info.plist || true
  fi
  if [ "$DIST_TARGET" = "app_store" ]; then
    ensure_export_compliance_plist "macos/Runner/Info.plist"
  fi

  setup_fvm_flutter "$APP_DIR"
  fvm flutter config --enable-macos-desktop
  fvm flutter precache --macos
  fvm flutter pub get
  align_macos_deployment_target
  (cd macos && pod install --repo-update)

  CERT_KEY="${MACOS_CERTIFICATE_PRIVATE_KEY:-${CERTIFICATE_PRIVATE_KEY:-}}"
  if [ "$DIST_TARGET" = "app_store" ]; then
    require_env APP_STORE_CONNECT_ISSUER_ID
    require_env APP_STORE_CONNECT_KEY_IDENTIFIER
    require_env APP_STORE_CONNECT_PRIVATE_KEY
    if [ -z "$CERT_KEY" ]; then
      echo "Error: CERTIFICATE_PRIVATE_KEY is required for Mac App Store builds." >&2
      exit 1
    fi
  fi

  keychain initialize
  KEYCHAIN_PATH=$(keychain get-default)
  for ca_url in \
    "https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer" \
    "https://www.apple.com/certificateauthority/DeveloperIDCA.cer" \
    "https://www.apple.com/certificateauthority/AppleWWDRCAG3.cer"; do
    ca_file="/tmp/$(basename "$ca_url")"
    if curl -fsSL "$ca_url" -o "$ca_file"; then
      security import "$ca_file" -k "$KEYCHAIN_PATH" -T /usr/bin/codesign -T /usr/bin/productsign || true
    fi
  done

  CERT_DIR="$HOME/Library/Developer/Xcode/UserData/Certificates"
  mkdir -p "$CERT_DIR"

  if [ "$DIST_TARGET" = "app_store" ]; then
    app-store-connect fetch-signing-files "$BUNDLE_ID" \
      --platform MAC_OS \
      --type MAC_APP_STORE \
      --certificate-key="$CERT_KEY" \
      --certificates-dir="$CERT_DIR" \
      --create
    app-store-connect certificates list \
      --type MAC_INSTALLER_DISTRIBUTION \
      --certificate-key="$CERT_KEY" \
      --certificates-dir="$CERT_DIR" \
      --save
    if ! compgen -G "$CERT_DIR/MAC_INSTALLER_DISTRIBUTION*.p12" > /dev/null; then
      app-store-connect certificates create \
        --type MAC_INSTALLER_DISTRIBUTION \
        --certificate-key="$CERT_KEY" \
        --certificates-dir="$CERT_DIR" \
        --save
    fi
    keychain add-certificates --allow-all-applications
    prune_duplicate_certificates "$BUNDLE_ID" "$KEYCHAIN_PATH"
    security set-key-partition-list -S apple-tool:,apple:,codesign:,productsign: -s -k "" "$KEYCHAIN_PATH" || true
    xcode-project use-profiles --project "macos/Runner.xcodeproj"
  else
    if [ -n "${MACOS_CERTIFICATE_P12:-}" ]; then
      echo "$MACOS_CERTIFICATE_P12" | base64 --decode > "$CERT_DIR/DEVELOPER_ID_APPLICATION_manual.p12"
      keychain add-certificates \
        --allow-all-applications \
        --certificate "$CERT_DIR/DEVELOPER_ID_APPLICATION_manual.p12" \
        --certificate-password "${MACOS_CERTIFICATE_PASSWORD:-}"
      security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "" "$KEYCHAIN_PATH" || true
    elif [ -n "$CERT_KEY" ] && [ -n "${APP_STORE_CONNECT_ISSUER_ID:-}" ] && [ -n "${APP_STORE_CONNECT_KEY_IDENTIFIER:-}" ] && [ -n "${APP_STORE_CONNECT_PRIVATE_KEY:-}" ]; then
      app-store-connect certificates list \
        --type DEVELOPER_ID_APPLICATION DEVELOPER_ID_APPLICATION_G2 \
        --certificate-key="$CERT_KEY" \
        --certificates-dir="$CERT_DIR" \
        --save || true
      if ! compgen -G "$CERT_DIR/DEVELOPER_ID_APPLICATION*.p12" > /dev/null; then
        app-store-connect certificates create \
          --type DEVELOPER_ID_APPLICATION \
          --certificate-key="$CERT_KEY" \
          --certificates-dir="$CERT_DIR" \
          --save || echo "Warning: Could not auto-create DEVELOPER_ID_APPLICATION certificate; falling back to ad-hoc signing (-)."
      fi
      if compgen -G "$CERT_DIR/*.p12" > /dev/null; then
        keychain add-certificates --allow-all-applications
        security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "" "$KEYCHAIN_PATH" || true
      else
        echo "No .p12 certificate found in $CERT_DIR; proceeding with ad-hoc signing (-) for POS Hub .dmg."
      fi
    else
      echo "Apple Developer ID credentials not configured; proceeding with ad-hoc signing (-) for POS Hub .dmg."
    fi
  fi

  fvm flutter build macos --release \
    --build-name="$APP_VERSION_NAME" \
    --build-number="$BUILD_NUMBER"

  APP_BUNDLE=$(find "$(pwd)/build/macos/Build/Products/Release" -name "*.app" -maxdepth 1 | head -n 1)
  if [ -z "$APP_BUNDLE" ]; then
    echo "Error: Built macOS .app bundle not found in build/macos/Build/Products/Release" >&2
    exit 1
  fi
  APP_DIR_OUT=$(dirname "$APP_BUNDLE")

  if [ "$DIST_TARGET" = "app_store" ]; then
    PACKAGE_NAME="$(basename "$APP_BUNDLE" .app).pkg"
    UNSIGNED_PKG="$APP_DIR_OUT/unsigned.pkg"
    SIGNED_PKG="$APP_DIR_OUT/$PACKAGE_NAME"
    xcrun productbuild --component "$APP_BUNDLE" /Applications/ "$UNSIGNED_PKG"
    INSTALLER_CERT_NAME=$(keychain list-certificates \
      | jq -r '.[] | select(.common_name | contains("Mac Installer Distribution") or contains("Mac Developer Installer") or contains("3rd Party Mac Developer Installer")) | .common_name' \
      | head -n 1)
    if [ -z "$INSTALLER_CERT_NAME" ]; then
      echo "Error: Mac Installer Distribution certificate not found in keychain." >&2
      exit 1
    fi
    xcrun productsign --sign "$INSTALLER_CERT_NAME" "$UNSIGNED_PKG" "$SIGNED_PKG"
    rm -f "$UNSIGNED_PKG"
    publish_to_testflight "$SIGNED_PKG"
    exit 0
  fi

  DEV_ID_CERT=$(keychain list-certificates 2>/dev/null \
    | jq -r '.[] | select(.common_name | contains("Developer ID Application")) | .common_name' \
    | head -n 1 || true)

  ENTITLEMENTS_ARGS=()
  if [ -f "macos/Runner/Release.entitlements" ]; then
    ENTITLEMENTS_ARGS=(--entitlements "macos/Runner/Release.entitlements")
  fi

  if [ -n "$DEV_ID_CERT" ]; then
    echo "Signing embedded frameworks and dylibs with: $DEV_ID_CERT"
    if [ -d "$APP_BUNDLE/Contents/Frameworks" ]; then
      find "$APP_BUNDLE/Contents/Frameworks" -type f -name "*.dylib" -print0 | while IFS= read -r -d '' bin; do
        codesign --force --verify --verbose --timestamp --options runtime --sign "$DEV_ID_CERT" "$bin"
      done
      find "$APP_BUNDLE/Contents/Frameworks" -maxdepth 2 -name "*.framework" -print0 | while IFS= read -r -d '' fw; do
        codesign --force --verify --verbose --timestamp --options runtime --sign "$DEV_ID_CERT" "$fw"
      done
    fi
    codesign --force --verify --verbose --timestamp --options runtime \
      "${ENTITLEMENTS_ARGS[@]}" \
      --sign "$DEV_ID_CERT" "$APP_BUNDLE"
    codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
  else
    echo "Developer ID Application certificate not found in keychain; signing .app bundle with ad-hoc identity (-)"
    codesign --force --deep "${ENTITLEMENTS_ARGS[@]}" --sign "-" "$APP_BUNDLE"
  fi

  DMG_NAME="${CLIENT_SLUG}-macos-${APP_VERSION_NAME}.dmg"
  DMG_PATH="$APP_DIR_OUT/$DMG_NAME"
  rm -f "$DMG_PATH"

  ICON_PATH="$(pwd)/macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_512.png"
  python3 - "$APP_NAME" "$ICON_PATH" "$APP_BUNDLE" <<'PY' > /tmp/appdmg.json
import json, os, sys
title, icon_path, app_bundle = sys.argv[1] or "POS", sys.argv[2], sys.argv[3]
spec = {
    "title": title[:27],
    "window": {"size": {"width": 600, "height": 400}},
    "format": "UDZO",
    "contents": [
        {"x": 180, "y": 190, "type": "file", "path": app_bundle},
        {"x": 420, "y": 190, "type": "link", "path": "/Applications"},
    ],
}
if os.path.isfile(icon_path):
    spec["icon"] = icon_path
json.dump(spec, sys.stdout, indent=2)
PY

  npx --yes appdmg /tmp/appdmg.json "$DMG_PATH"
  if [ -n "$DEV_ID_CERT" ]; then
    codesign --force --timestamp --sign "$DEV_ID_CERT" "$DMG_PATH"
    if [ -f /tmp/asc_api_key.p8 ] && [ -n "${APP_STORE_CONNECT_KEY_IDENTIFIER:-}" ] && [ -n "${APP_STORE_CONNECT_ISSUER_ID:-}" ]; then
      echo "Submitting $DMG_NAME to Apple Notarization service..."
      xcrun notarytool submit "$DMG_PATH" \
        --key /tmp/asc_api_key.p8 \
        --key-id "$APP_STORE_CONNECT_KEY_IDENTIFIER" \
        --issuer "$APP_STORE_CONNECT_ISSUER_ID" \
        --wait
      xcrun stapler staple "$DMG_PATH"
      xcrun stapler validate "$DMG_PATH"
    fi
  else
    codesign --force --sign "-" "$DMG_PATH"
  fi

  cp -f "$DMG_PATH" "$POSHUB_ARTIFACT_DIR/$DMG_NAME"
  printf '# Release Notes\n\nGenerated by POS Hub via GitHub Actions (macOS).' > "$POSHUB_ARTIFACT_DIR/release_notes.md"
  exit 0
fi

echo "Error: unsupported Apple platform '$PLATFORM'" >&2
exit 1
