#!/usr/bin/env bash
set -euo pipefail

if [[ -z "${CANDIDATE_RUN_ID:-}" || ! "${CANDIDATE_RUN_ID}" =~ ^[0-9]+$ ]]; then
  echo "::error::mode requires a numeric approved candidate_run_id (got '${CANDIDATE_RUN_ID:-}'). Direct rebuild-on-publish is forbidden." >&2
  exit 1
fi
if [[ "${CANDIDATE_RUN_ID}" == "${GITHUB_RUN_ID:-}" ]]; then
  echo "::error::candidate_run_id (${CANDIDATE_RUN_ID}) must reference a completed prior candidate run, not the current run." >&2
  exit 1
fi

RAW_VER="${REQUESTED_VERSION:-1.8.6}"
REPO_ROOT_DIR="${ARMUX_REPO_ROOT_OVERRIDE:-$(pwd)}"
eval "$(python3 - "$REPO_ROOT_DIR/scripts/compute_build_version.py" "$RAW_VER" <<'PY'
import json, shlex, subprocess, sys
meta = json.loads(subprocess.check_output(
    [sys.executable, sys.argv[1], "--version", sys.argv[2]],
    text=True,
))
print("DISPLAY_VER=" + shlex.quote(meta["display_version"]))
print("MARKETING_VER=" + shlex.quote(meta["marketing_version"]))
print("BUILD_NUM=" + shlex.quote(str(meta["build_number"])))
print("IS_PRERELEASE=" + shlex.quote("true" if meta["is_prerelease"] else "false"))
print("VOICE_TAG=" + shlex.quote(meta["voice_tag"]))
PY
)"
VER="$DISPLAY_VER"
TAG="$VOICE_TAG"

RUN_JSON="$(gh api "repos/${GITHUB_REPOSITORY}/actions/runs/${CANDIDATE_RUN_ID}")"
RUN_HEAD_SHA="$(RUN_JSON_PAYLOAD="$RUN_JSON" python3 - "$CANDIDATE_RUN_ID" <<'PY'
import json, os, re, sys
exp_id = int(sys.argv[1])
run = json.loads(os.environ["RUN_JSON_PAYLOAD"])
if int(run.get("id", -1)) != exp_id:
    raise SystemExit(f"Run ID mismatch: {run.get('id')} != {exp_id}")
if run.get("status") != "completed" or run.get("conclusion") != "success":
    raise SystemExit(
        f"Candidate run {exp_id} is not completed/success: status={run.get('status')!r}, conclusion={run.get('conclusion')!r}"
    )
wf_path = str(run.get("path", ""))
if not wf_path.endswith(".github/workflows/build-voice-release.yml"):
    raise SystemExit(f"Candidate run {exp_id} belongs to unexpected workflow path: {wf_path!r}")
if str(run.get("event", "")) == "pull_request":
    raise SystemExit(f"Candidate run {exp_id} is a pull_request run with ephemeral Android key; refusing promotion!")
head_sha = str(run.get("head_sha", "")).strip().lower()
if not re.fullmatch(r"[0-9a-f]{40}", head_sha):
    raise SystemExit(f"Invalid candidate run head_sha: {head_sha!r}")
print(head_sha)
PY
)"

rm -rf voice-stage voice-release
mkdir -p voice-stage/manifest voice-stage/android voice-stage/apple voice-release
if [[ "${GH_DOWNLOAD_COMBINED_MODE:-0}" == "1" ]]; then
  gh run download "$CANDIDATE_RUN_ID" --repo "$GITHUB_REPOSITORY" \
    -n armux-safe-release-manifest \
    -n armux-safe-android-apk \
    -n armux-safe-apple \
    -D voice-stage
else
  gh run download "$CANDIDATE_RUN_ID" --repo "$GITHUB_REPOSITORY" -n armux-safe-release-manifest -D voice-stage/manifest
  gh run download "$CANDIDATE_RUN_ID" --repo "$GITHUB_REPOSITORY" -n armux-safe-android-apk -D voice-stage/android
  gh run download "$CANDIDATE_RUN_ID" --repo "$GITHUB_REPOSITORY" -n armux-safe-apple -D voice-stage/apple
fi

stage_exact_asset() {
  local stage_subdir="$1"
  local artifact_dir="$2"
  local filename="$3"
  local src=""
  for cand in \
    "voice-stage/${stage_subdir}/${filename}" \
    "voice-stage/${stage_subdir}/${artifact_dir}/${filename}" \
    "voice-stage/${artifact_dir}/${filename}"; do
    if [[ -s "$cand" ]]; then
      src="$cand"
      break
    fi
  done
  if [[ -z "$src" ]]; then
    echo "::error::Missing expected candidate artifact file '${filename}' (checked voice-stage/${stage_subdir}/ and voice-stage/${artifact_dir}/)" >&2
    exit 1
  fi
  cp -f "$src" "voice-release/${filename}"
}

stage_exact_asset "manifest" "armux-safe-release-manifest" "release-manifest.json"
stage_exact_asset "manifest" "armux-safe-release-manifest" "SHA256SUMS.txt"
stage_exact_asset "android"  "armux-safe-android-apk"      "ARMux-Safe-${VER}-android-arm64.apk"
stage_exact_asset "apple"    "armux-safe-apple"            "ARMux-Safe-${VER}-macos-arm64.pkg"
stage_exact_asset "apple"    "armux-safe-apple"            "ARMux-Safe-${VER}-ios-arm64.ipa"
stage_exact_asset "apple"    "armux-safe-apple"            "ARMux-Safe-${VER}-macos-app.zip"

MANIFEST_JSON="voice-release/release-manifest.json"
SHA256SUMS_TXT="voice-release/SHA256SUMS.txt"
MAC_PKG="voice-release/ARMux-Safe-${VER}-macos-arm64.pkg"
IOS_IPA="voice-release/ARMux-Safe-${VER}-ios-arm64.ipa"
SIDESTORE_IOS_IPA="voice-release/com.pockethud.voice.ios.ipa"
AND_APK="voice-release/ARMux-Safe-${VER}-android-arm64.apk"
MAC_ZIP="voice-release/ARMux-Safe-${VER}-macos-app.zip"
MAC_SH="voice-release/install-safe-mac.sh"
UPLOAD_PLAN_JSON="voice-release/promotion-upload-plan.json"
NOTES_OUT="${PROMOTION_NOTES_OUT:-/tmp/voice-notes.md}"

for req_file in "$MANIFEST_JSON" "$SHA256SUMS_TXT" "$MAC_PKG" "$IOS_IPA" "$AND_APK" "$MAC_ZIP"; do
  test -s "$req_file"
done

APKSIGNER="${APKSIGNER_BIN:-}"
if [[ -z "$APKSIGNER" ]]; then
  SDK_ROOT="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-/usr/local/lib/android/sdk}}"
  if [[ -x "$SDK_ROOT/build-tools/35.0.0/apksigner" ]]; then
    APKSIGNER="$SDK_ROOT/build-tools/35.0.0/apksigner"
  else
    APKSIGNER="$(find "$SDK_ROOT/build-tools" -type f -name apksigner ! -path '*-rc*' 2>/dev/null | sort -V | tail -n 1 || true)"
  fi
  if [[ ( -z "$APKSIGNER" || ! -x "$APKSIGNER" ) && "${ALLOW_SDK_INSTALL:-1}" == "1" ]]; then
    curl -fsSL -L "https://dl.google.com/android/repository/commandlinetools-linux-11076708_latest.zip" -o /tmp/cmdtools.zip
    mkdir -p "$SDK_ROOT/cmdline-tools"
    unzip -q /tmp/cmdtools.zip -d "$SDK_ROOT/cmdline-tools"
    mv "$SDK_ROOT/cmdline-tools/cmdline-tools" "$SDK_ROOT/cmdline-tools/latest"
    yes | "$SDK_ROOT/cmdline-tools/latest/bin/sdkmanager" --sdk_root="$SDK_ROOT" --licenses >/dev/null || true
    "$SDK_ROOT/cmdline-tools/latest/bin/sdkmanager" --sdk_root="$SDK_ROOT" "build-tools;35.0.0"
    APKSIGNER="$SDK_ROOT/build-tools/35.0.0/apksigner"
  fi
fi
if [[ -z "$APKSIGNER" || ! -x "$APKSIGNER" ]]; then
  echo "::error::apksigner executable not found! Refusing promotion without APK signature verification." >&2
  exit 1
fi

CERT_REPORT="$("$APKSIGNER" verify --verbose --print-certs "$AND_APK" 2>&1)"
printf '%s\n' "$CERT_REPORT"
ACTUAL_CERT_SHA256="$(printf '%s\n' "$CERT_REPORT" | grep -ioE 'certificate SHA-256 digest:[[:space:]]*[0-9a-f]{64}' | head -n 1 | awk '{print tolower($NF)}')"
if [[ -z "$ACTUAL_CERT_SHA256" || "$ACTUAL_CERT_SHA256" != "$EXPECTED_ANDROID_CERT_SHA256" ]]; then
  echo "::error::Promotion gate blocked: APK cert SHA-256 '${ACTUAL_CERT_SHA256}' != pinned '${EXPECTED_ANDROID_CERT_SHA256}'" >&2
  exit 1
fi

EXPECTED_MANIFEST_ED25519_PUB_HEX="${ARMUX_MANIFEST_ED25519_PUB_HEX_OVERRIDE:-b994000b25e8ccb38370c62287b5b4870acd7d66d99f8d01bb77abca4145febe}"

TARGET_SHA="$(python3 - \
  "$MANIFEST_JSON" "$SHA256SUMS_TXT" "$CANDIDATE_RUN_ID" "$RUN_HEAD_SHA" \
  "$DISPLAY_VER" "$MARKETING_VER" "$BUILD_NUM" "$IS_PRERELEASE" "$VOICE_TAG" "$EXPECTED_ANDROID_CERT_SHA256" \
  "$MAC_PKG" "$IOS_IPA" "$AND_APK" "$MAC_ZIP" "$EXPECTED_MANIFEST_ED25519_PUB_HEX" <<'PY'
import base64, hashlib, json, pathlib, re, subprocess, sys, tempfile

(
    manifest_p,
    sums_p,
    exp_run_id,
    exp_head_sha,
    exp_ver,
    exp_mkt_ver,
    exp_build,
    exp_pre,
    exp_tag,
    exp_cert,
    pkg_p,
    ipa_p,
    apk_p,
    zip_p,
    exp_ed25519_pub_hex,
) = sys.argv[1:16]

m = json.loads(pathlib.Path(manifest_p).read_text(encoding="utf-8"))
if m.get("version") != exp_ver:
    raise SystemExit(f"Manifest version {m.get('version')!r} != expected {exp_ver!r}")
if m.get("marketing_version") != exp_mkt_ver:
    raise SystemExit(f"Manifest marketing_version {m.get('marketing_version')!r} != expected {exp_mkt_ver!r}")
if int(m.get("build_number", -1)) != int(exp_build):
    raise SystemExit(f"Manifest build_number {m.get('build_number')!r} != expected {exp_build!r}")
if bool(m.get("is_prerelease")) != (exp_pre.lower() == "true"):
    raise SystemExit("Manifest is_prerelease mismatch")
if m.get("voice_tag") != exp_tag:
    raise SystemExit(f"Manifest voice_tag {m.get('voice_tag')!r} != expected {exp_tag!r}")
if str(m.get("candidate_run_id", "")) != str(exp_run_id):
    raise SystemExit(f"Manifest candidate_run_id {m.get('candidate_run_id')!r} != {exp_run_id!r}")
if str(m.get("event_name", "")) == "pull_request":
    raise SystemExit("Refusing to promote a pull_request manifest")
if str(m.get("apk_cert_sha256", "")).lower() != exp_cert.lower():
    raise SystemExit(f"Manifest apk_cert_sha256 {m.get('apk_cert_sha256')!r} != pinned {exp_cert!r}")

git_sha = str(m.get("git_sha", "")).strip().lower()
if len(git_sha) != 40 or git_sha != exp_head_sha.lower():
    raise SystemExit(f"Manifest git_sha {git_sha!r} != run head_sha {exp_head_sha!r}")

sums_map: dict[str, str] = {}
for raw_line in pathlib.Path(sums_p).read_text(encoding="utf-8").splitlines():
    line = raw_line.strip()
    if not line or line.startswith("#"):
        continue
    parts = line.split()
    if len(parts) != 2:
        raise SystemExit(f"Malformed SHA256SUMS.txt line: {raw_line!r}")
    digest, fname = parts[0].lower(), parts[1]
    if fname in sums_map:
        raise SystemExit(f"Duplicate filename in SHA256SUMS.txt: {fname!r}")
    sums_map[fname] = digest

checks = [
    ("macos_pkg", pkg_p),
    ("ios_ipa", ipa_p),
    ("android_apk", apk_p),
    ("macos_app_zip", zip_p),
]
if len(sums_map) != len(checks):
    raise SystemExit(f"Expected {len(checks)} entries in SHA256SUMS.txt, got {len(sums_map)}: {sorted(sums_map)}")

assets = m.get("assets", {})
for key, p_str in checks:
    p = pathlib.Path(p_str)
    data = p.read_bytes()
    if not data:
        raise SystemExit(f"Empty asset file: {p}")
    actual_sha = hashlib.sha256(data).hexdigest().lower()
    rec = assets.get(key)
    if not isinstance(rec, dict):
        raise SystemExit(f"Missing asset entry {key!r} in release-manifest.json")
    if rec.get("name") != p.name:
        raise SystemExit(f"{key} filename mismatch: {rec.get('name')!r} != {p.name!r}")
    if int(rec.get("size_bytes", -1)) != len(data):
        raise SystemExit(f"{key} size mismatch: {rec.get('size_bytes')} != {len(data)}")
    if str(rec.get("sha256", "")).lower() != actual_sha:
        raise SystemExit(f"{key} SHA-256 mismatch against release-manifest.json")
    if sums_map.get(p.name) != actual_sha:
        raise SystemExit(f"{key} ({p.name}) SHA-256 mismatch against SHA256SUMS.txt")

sig_hex = str(m.get("manifest_sig_ed25519", "")).strip().lower()
pub_hex = exp_ed25519_pub_hex.strip().lower()
if not re.fullmatch(r"[0-9a-f]{128}", sig_hex):
    raise SystemExit(f"Missing or malformed manifest_sig_ed25519 in release-manifest.json: {sig_hex!r}")
if not re.fullmatch(r"[0-9a-f]{64}", pub_hex):
    raise SystemExit(f"Malformed expected Ed25519 public key hex: {pub_hex!r}")

zip_rec = assets["macos_app_zip"]
canonical_msg = (
    f"ARMuxManifestV1|{exp_ver}|{int(exp_build)}|{exp_tag}|"
    f"{zip_rec['name']}|{int(zip_rec['size_bytes'])}|{str(zip_rec['sha256']).strip().lower()}"
).encode("utf-8")
spki_der = bytes.fromhex("302a300506032b6570032100" + pub_hex)
pub_pem = "-----BEGIN PUBLIC KEY-----\n" + base64.b64encode(spki_der).decode("ascii") + "\n-----END PUBLIC KEY-----\n"
with tempfile.TemporaryDirectory() as td:
    td_p = pathlib.Path(td)
    (td_p / "pub.pem").write_text(pub_pem, encoding="utf-8")
    (td_p / "msg.bin").write_bytes(canonical_msg)
    (td_p / "sig.bin").write_bytes(bytes.fromhex(sig_hex))
    vrc = subprocess.run(
        [
            "openssl", "pkeyutl", "-verify", "-pubin",
            "-inkey", str(td_p / "pub.pem"),
            "-rawin", "-in", str(td_p / "msg.bin"),
            "-sigfile", str(td_p / "sig.bin"),
        ],
        capture_output=True,
        text=True,
    )
    if vrc.returncode != 0:
        raise SystemExit(f"Ed25519 manifest_sig_ed25519 verification failed: {vrc.stderr.strip()}")

print(git_sha)
PY
)"

if gh release view "$TAG" --repo "$GITHUB_REPOSITORY" >/dev/null 2>&1; then
  echo "::error::GitHub Release '${TAG}' already exists! Refusing same-tag binary overwrite; bump version/revision instead." >&2
  exit 1
fi

if TAG_REF_JSON="$(gh api "repos/${GITHUB_REPOSITORY}/git/ref/tags/${TAG}" 2>/dev/null)"; then
  TAG_OBJ_TYPE="$(python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("object",{}).get("type",""))' <<<"$TAG_REF_JSON")"
  TAG_OBJ_SHA="$(python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("object",{}).get("sha","").lower())' <<<"$TAG_REF_JSON")"
  if [[ "$TAG_OBJ_TYPE" == "tag" ]]; then
    TAG_COMMIT_SHA="$(gh api "repos/${GITHUB_REPOSITORY}/git/tags/${TAG_OBJ_SHA}" --jq '.object.sha' | tr '[:upper:]' '[:lower:]')"
  else
    TAG_COMMIT_SHA="$TAG_OBJ_SHA"
  fi
  if [[ "$TAG_COMMIT_SHA" != "$TARGET_SHA" ]]; then
    echo "::error::Existing Git tag '${TAG}' points to ${TAG_COMMIT_SHA}, which does not match candidate git_sha ${TARGET_SHA}!" >&2
    exit 1
  fi
fi

SHA_MAC="$(sha256sum "$MAC_PKG" | awk '{print tolower($1)}')"
SHA_IOS="$(sha256sum "$IOS_IPA" | awk '{print tolower($1)}')"
SHA_AND="$(sha256sum "$AND_APK" | awk '{print tolower($1)}')"
SHA_ZIP="$(sha256sum "$MAC_ZIP" | awk '{print tolower($1)}')"
SZ_MAC="$(du -h "$MAC_PKG" | awk '{print $1}')"
SZ_IOS="$(du -h "$IOS_IPA" | awk '{print $1}')"
SZ_AND="$(du -h "$AND_APK" | awk '{print $1}')"
SZ_ZIP="$(du -h "$MAC_ZIP" | awk '{print $1}')"

# Stage byte-identical bundle-ID-named IPA so SideStore (`sidestore://install?url=.../com.pockethud.voice.ios.ipa`)
# verifies `url.deletingPathExtension().lastPathComponent == CFBundleIdentifier` natively with default settings!
cp -f "$IOS_IPA" "$SIDESTORE_IOS_IPA"
SHA_SIDESTORE_IOS="$(sha256sum "$SIDESTORE_IOS_IPA" | awk '{print tolower($1)}')"
if [[ "$SHA_SIDESTORE_IOS" != "$SHA_IOS" ]]; then
  echo "::error::SideStore alias IPA SHA-256 mismatch: ${SHA_SIDESTORE_IOS} != ${SHA_IOS}" >&2
  exit 1
fi

cat <<'SH_TEMPLATE' > "$MAC_SH"
#!/bin/bash
set -euo pipefail

EXPECTED_PKG_SHA256="__EXPECTED_PKG_SHA256__"
PKG_URL="${ARMUX_INSTALL_PKG_URL_OVERRIDE:-https://github.com/__GITHUB_REPO__/releases/download/__VOICE_TAG__/ARMux-Safe-__DISPLAY_VER__-macos-arm64.pkg}"
MIRROR_PKG_URL="${ARMUX_INSTALL_MIRROR_PKG_URL_OVERRIDE:-https://cnb.cool/xinna2001/armux/-/releases/download/__VOICE_TAG__/ARMux-Safe-__DISPLAY_VER__-macos-arm64.pkg}"
APP_BUNDLE="${ARMUX_SAFE_APP_PATH_OVERRIDE:-/Applications/ARMux-Safe.app}"
TMP_PKG="$(mktemp "${TMPDIR:-/tmp}/ARMuxSafe.XXXXXX.pkg")"
ACTIVE_CURL_PID=""
cleanup_installer_temp() {
  if [[ -n "${ACTIVE_CURL_PID:-}" ]]; then
    kill "${ACTIVE_CURL_PID}" 2>/dev/null || true
    wait "${ACTIVE_CURL_PID}" 2>/dev/null || true
  fi
  rm -f "${TMP_PKG}"
}
trap 'cleanup_installer_temp' EXIT

download_primary_with_speed_guard() {
  local url="${1}"
  local out_file="${2}"
  local ttfb_limit_sec="${ARMUX_PRIMARY_TTFB_LIMIT_SEC:-2.8}"
  local window_sec="${ARMUX_PRIMARY_WINDOW_SEC:-2.0}"
  local min_bps="${ARMUX_PRIMARY_MIN_BYTES_PER_SEC:-102400}"
  rm -f "${out_file}"

  local perl_bin=""
  for _perl_cand in "/usr/bin/perl5.34" "/usr/bin/perl5.30" "/usr/bin/perl"; do
    if [[ -x "${_perl_cand}" ]]; then
      perl_bin="${_perl_cand}"
      break
    fi
  done
  if [[ -z "${perl_bin}" ]]; then
    perl_bin="$(command -v perl 2>/dev/null || true)"
  fi

  if [[ -n "${perl_bin}" ]]; then
    "${perl_bin}" -e '
use Time::HiRes ();
my ($url, $out_file, $ttfb_limit, $win_sec, $min_bps) = @ARGV;
unlink($out_file);
my $has_mono = eval { Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()); 1 } ? 1 : 0;
sub mono_now {
  return $has_mono ? Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()) : Time::HiRes::time();
}
my $t_start = mono_now();
my $pid = fork();
exit(1) unless defined($pid);
if ($pid == 0) {
  $ENV{LC_ALL} = "C";
  exec("curl", "-fL", "-N", "-sS", "--noproxy", "127.0.0.1,localhost", "--connect-timeout", "3", "--max-time", "600", $url, "-o", $out_file);
  CORE::exit(127);
}
my $kill_child = sub {
  if ($pid && $pid > 0) {
    kill(9, $pid);
    waitpid($pid, 0);
    $pid = 0;
  }
};
$SIG{INT} = $SIG{TERM} = $SIG{HUP} = sub { $kill_child->(); exit(130); };
my $first_body_t = undef;
my @hist = ();
while (1) {
  my $now = mono_now();
  my $sz = (-f $out_file) ? ((-s _) || 0) : 0;
  if (!defined($first_body_t) && $sz > 0) {
    if (($now - $t_start) <= $ttfb_limit) {
      $first_body_t = $now;
      @hist = ([$now, $sz]);
    } else {
      $kill_child->();
      exit(1);
    }
  }
  my $reaped = waitpid($pid, 1);
  if ($reaped == $pid) {
    my $st = $?;
    $pid = 0;
    my $final_now = mono_now();
    my $final_sz = (-f $out_file) ? ((-s _) || 0) : 0;
    if (!defined($first_body_t) && $final_sz > 0 && ($final_now - $t_start) <= $ttfb_limit) {
      $first_body_t = $final_now;
    }
    if ($st == 0 && defined($first_body_t) && $final_sz > 0) {
      exit(0);
    }
    exit(1);
  }
  if (!defined($first_body_t)) {
    if (($now - $t_start) >= $ttfb_limit) {
      $kill_child->();
      exit(1);
    }
  } else {
    push @hist, [$now, $sz];
    while (@hist > 1 && ($now - $hist[1][0]) >= $win_sec) {
      shift @hist;
    }
    my $dt = $now - $hist[0][0];
    if ($dt >= $win_sec) {
      my $gained = $sz - $hist[0][1];
      if ($gained < ($min_bps * $dt)) {
        $kill_child->();
        exit(1);
      }
    }
  }
  select(undef, undef, undef, 0.025);
}
' -- "${url}" "${out_file}" "${ttfb_limit_sec}" "${window_sec}" "${min_bps}" &
    ACTIVE_CURL_PID="${!}"
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c '
import os, signal, subprocess, sys, time
url, out_file, ttfb_limit, win_sec, min_bps = sys.argv[1], sys.argv[2], float(sys.argv[3]), float(sys.argv[4]), float(sys.argv[5])
try:
    os.unlink(out_file)
except FileNotFoundError:
    pass
env = dict(os.environ, LC_ALL="C")
t_start = time.monotonic()
proc = subprocess.Popen(["curl", "-fL", "-N", "-sS", "--connect-timeout", "3", "--max-time", "600", url, "-o", out_file], env=env)
def kill_child(*_a):
    if proc.poll() is None:
        proc.kill()
        proc.wait()
for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    signal.signal(sig, lambda *_a: (kill_child(), sys.exit(130)))
first_body_t = None
hist = []
while True:
    now = time.monotonic()
    sz = os.path.getsize(out_file) if os.path.isfile(out_file) else 0
    if first_body_t is None and sz > 0:
        if (now - t_start) <= ttfb_limit:
            first_body_t = now
            hist = [(now, sz)]
        else:
            kill_child()
            sys.exit(1)
    rc = proc.poll()
    if rc is not None:
        final_now = time.monotonic()
        final_sz = os.path.getsize(out_file) if os.path.isfile(out_file) else 0
        if first_body_t is None and final_sz > 0 and (final_now - t_start) <= ttfb_limit:
            first_body_t = final_now
        sys.exit(0 if (rc == 0 and first_body_t is not None and final_sz > 0) else 1)
    if first_body_t is None:
        if (now - t_start) >= ttfb_limit:
            kill_child()
            sys.exit(1)
    else:
        hist.append((now, sz))
        while len(hist) > 1 and (now - hist[1][0]) >= win_sec:
            hist.pop(0)
        dt = now - hist[0][0]
        if dt >= win_sec and (sz - hist[0][1]) < (min_bps * dt):
            kill_child()
            sys.exit(1)
    time.sleep(0.025)
' "${url}" "${out_file}" "${ttfb_limit_sec}" "${window_sec}" "${min_bps}" &
    ACTIVE_CURL_PID="${!}"
  else
    LC_ALL=C curl -fL -sS --connect-timeout 3 --speed-time 2 --speed-limit 102400 --max-time 600 "${url}" -o "${out_file}" &
    ACTIVE_CURL_PID="${!}"
  fi

  local wait_rc=0
  wait "${ACTIVE_CURL_PID}" || wait_rc="${?}"
  ACTIVE_CURL_PID=""
  if [[ "${wait_rc}" -eq 0 && -s "${out_file}" ]]; then
    return 0
  fi
  return 1
}

echo "⬇️  正在下载 ARMUX-Safe-__DISPLAY_VER__ ..."
if [[ -n "${ARMUX_INSTALL_PKG_URL_OVERRIDE:-}" && -z "${ARMUX_INSTALL_MIRROR_PKG_URL_OVERRIDE:-}" ]]; then
  curl -fL --progress-bar "${PKG_URL}" -o "${TMP_PKG}"
else
  if ! download_primary_with_speed_guard "${PKG_URL}" "${TMP_PKG}"; then
    echo "⚠️  GitHub 官方源连接受限或响应过慢，自动切换至 CNB 国内镜像源继续下载..."
    LC_ALL=C curl -fL --noproxy "127.0.0.1,localhost" --connect-timeout 8 --speed-time 10 --speed-limit 16384 --max-time 600 --progress-bar "${MIRROR_PKG_URL}" -o "${TMP_PKG}"
  fi
fi

if [[ -x "/usr/bin/openssl" ]]; then
  RAW_PKG_DGST="$(/usr/bin/openssl dgst -sha256 "${TMP_PKG}")"
  ACTUAL_PKG_SHA256="${RAW_PKG_DGST##*= }"
  ACTUAL_PKG_SHA256="${ACTUAL_PKG_SHA256//[[:space:]]/}"
elif command -v sha256sum >/dev/null 2>&1; then
  RAW_PKG_SHA256SUM="$(sha256sum "${TMP_PKG}")"
  ACTUAL_PKG_SHA256="${RAW_PKG_SHA256SUM%% *}"
elif command -v shasum >/dev/null 2>&1; then
  RAW_PKG_SHASUM="$(shasum -a 256 "${TMP_PKG}")"
  ACTUAL_PKG_SHA256="${RAW_PKG_SHASUM%% *}"
else
  RAW_PKG_OPENSSL="$(openssl dgst -sha256 "${TMP_PKG}")"
  ACTUAL_PKG_SHA256="${RAW_PKG_OPENSSL##*= }"
  ACTUAL_PKG_SHA256="${ACTUAL_PKG_SHA256//[[:space:]]/}"
fi
if [[ "${ACTUAL_PKG_SHA256}" =~ [A-F] ]]; then
  ACTUAL_PKG_SHA256="$(printf '%s' "${ACTUAL_PKG_SHA256}" | tr '[:upper:]' '[:lower:]')"
fi
if [[ "${ACTUAL_PKG_SHA256}" != "${EXPECTED_PKG_SHA256}" ]]; then
  echo "❌ 安装包 SHA-256 校验未通过（实际: ${ACTUAL_PKG_SHA256}，预期: ${EXPECTED_PKG_SHA256}），已拒绝触碰本机进程！" >&2
  exit 1
fi

if [[ "${ARMUX_SKIP_PKGUTIL_CHECK:-0}" != "1" ]] && command -v pkgutil >/dev/null 2>&1; then
  pkgutil --payload-files "${TMP_PKG}" >/dev/null
fi
if command -v xattr >/dev/null 2>&1; then
  xattr -dr com.apple.quarantine "${TMP_PKG}" 2>/dev/null || true
fi

HOST_OS="Linux"
if [[ -d "/System/Library/Frameworks" ]]; then
  HOST_OS="Darwin"
fi
FAST_PYTHON3=""
for _py_cand in \
  "/Library/Developer/CommandLineTools/usr/bin/python3" \
  "/Applications/Xcode.app/Contents/Developer/usr/bin/python3" \
  "/usr/bin/python3"; do
  if [[ -x "${_py_cand}" ]]; then
    FAST_PYTHON3="${_py_cand}"
    break
  fi
done
if [[ -z "${FAST_PYTHON3}" ]]; then
  FAST_PYTHON3="$(command -v python3 2>/dev/null || true)"
fi

CUR_UID="${EUID:-$(id -u)}"
if [[ "${CUR_UID}" == "0" ]]; then
  if [[ "${HOST_OS}" == "Darwin" ]]; then
    TARGET_UID="$(stat -f '%u' /dev/console 2>/dev/null || true)"
  else
    TARGET_UID="${SUDO_UID:-0}"
  fi
  if [[ -z "${TARGET_UID}" || "${TARGET_UID}" == "0" ]]; then
    echo "❌ 未检测到已登录的桌面用户会话（UID=0），已拒绝盲装！" >&2
    exit 1
  fi
  if [[ "${HOST_OS}" == "Darwin" ]]; then
    TARGET_USER="$(id -un "${TARGET_UID}")"
    TARGET_HOME="$(dscl . -read "/Users/${TARGET_USER}" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
  else
    TARGET_HOME="${HOME:-}"
  fi
else
  TARGET_UID="${CUR_UID}"
  TARGET_HOME="${HOME:-}"
fi
if [[ -z "${TARGET_HOME}" || ! -d "${TARGET_HOME}" ]]; then
  echo "❌ 无法确认目标用户目录（UID=${TARGET_UID}），已拒绝继续安装！" >&2
  exit 1
fi

BUNDLE_VERSION_RAW=""
if [[ -e "${APP_BUNDLE}" ]]; then
  if [[ -L "${APP_BUNDLE}" ]]; then
    echo "❌ 检测到异常符号链接应用包: ${APP_BUNDLE}，已中止安装！" >&2
    exit 1
  fi
  INFO_PLIST="${APP_BUNDLE}/Contents/Info.plist"
  if [[ ! -f "${INFO_PLIST}" ]]; then
    echo "❌ 现有应用缺少 Info.plist: ${INFO_PLIST}，已中止安装！" >&2
    exit 1
  fi
  BUNDLE_ID=""
  PLIST_XML=""
  FIRST_PLIST_LINE=""
  IFS= read -r FIRST_PLIST_LINE < "${INFO_PLIST}" || true
  if [[ "${FIRST_PLIST_LINE}" == "<?xml"* ]]; then
    PLIST_XML="$(<"${INFO_PLIST}")"
  elif [[ -x "/usr/bin/plutil" ]]; then
    PLIST_XML="$(/usr/bin/plutil -convert xml1 -o - "${INFO_PLIST}" 2>/dev/null || true)"
  fi
  if [[ -n "${PLIST_XML}" ]]; then
    WANT_PLIST_KEY=""
    while IFS= read -r xml_line; do
      if [[ "${xml_line}" == *"<key>CFBundleIdentifier</key>"* ]]; then
        WANT_PLIST_KEY="id"
      elif [[ "${xml_line}" == *"<key>CFBundleVersion</key>"* ]]; then
        WANT_PLIST_KEY="ver"
      elif [[ -n "${WANT_PLIST_KEY}" && "${xml_line}" == *"<string>"*"</string>"* ]]; then
        xml_val="${xml_line#*<string>}"
        xml_val="${xml_val%%</string>*}"
        if [[ "${WANT_PLIST_KEY}" == "id" && -z "${BUNDLE_ID}" ]]; then
          BUNDLE_ID="${xml_val}"
        elif [[ "${WANT_PLIST_KEY}" == "ver" && -z "${BUNDLE_VERSION_RAW}" ]]; then
          BUNDLE_VERSION_RAW="${xml_val}"
        fi
        WANT_PLIST_KEY=""
      elif [[ -n "${WANT_PLIST_KEY}" && "${xml_line}" == *"<key>"* ]]; then
        WANT_PLIST_KEY=""
      fi
    done <<< "${PLIST_XML}"
  fi
  if [[ -z "${BUNDLE_ID}" ]]; then
    if [[ -x "/usr/bin/plutil" ]]; then
      BUNDLE_ID="$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "${INFO_PLIST}" 2>/dev/null || true)"
      BUNDLE_VERSION_RAW="$(/usr/bin/plutil -extract CFBundleVersion raw -o - "${INFO_PLIST}" 2>/dev/null || true)"
    elif [[ -n "${FAST_PYTHON3}" ]]; then
      BUNDLE_ID="$("${FAST_PYTHON3}" -c 'import plistlib,sys; print(plistlib.load(open(sys.argv[1],"rb")).get("CFBundleIdentifier",""))' "${INFO_PLIST}" 2>/dev/null || true)"
      BUNDLE_VERSION_RAW="$("${FAST_PYTHON3}" -c 'import plistlib,sys; print(plistlib.load(open(sys.argv[1],"rb")).get("CFBundleVersion",""))' "${INFO_PLIST}" 2>/dev/null || true)"
    fi
  fi
  if [[ "${BUNDLE_ID}" != "com.pockethud.voice.macos" && "${BUNDLE_ID}" != "com.pockethud.voice" && "${BUNDLE_ID}" != "com.pockethud.voice.mac" ]]; then
    echo "❌ 现有应用 CFBundleIdentifier 校验不匹配（${BUNDLE_ID:-unknown}），已拒绝停止未知进程！" >&2
    exit 1
  fi
  for bin_rel in "Contents/MacOS/ARMuxSafe" "Contents/MacOS/pockethud-voice-bridge"; do
    if [[ -L "${APP_BUNDLE}/${bin_rel}" ]]; then
      echo "❌ 检测到异常符号链接可执行文件: ${APP_BUNDLE}/${bin_rel}，已中止安装！" >&2
      exit 1
    fi
  done
fi

STATE_ROOT_DIR="${ARMUX_STATE_DIR_OVERRIDE:-${TARGET_HOME}/.pockethud-voice}"
IPC_RUN_DIR="${ARMUX_IPC_RUN_DIR_OVERRIDE:-${STATE_ROOT_DIR}/run}"
SAW_IPC_STATUS_JSON=0

if [[ -e "${APP_BUNDLE}" && -x "${APP_BUNDLE}/Contents/MacOS/ARMuxSafe" && "${BUNDLE_VERSION_RAW}" =~ ^[0-9]+$ && "${BUNDLE_VERSION_RAW}" -ge 10704902 ]]; then
  if LC_ALL=C grep -aq -- "--status-json" "${APP_BUNDLE}/Contents/MacOS/ARMuxSafe" 2>/dev/null; then
    LIVE_STATUS_RAW=""
    if [[ -n "${FAST_PYTHON3}" ]]; then
      LIVE_STATUS_RAW="$(ARMUX_IPC_RUN_DIR_OVERRIDE="${ARMUX_IPC_RUN_DIR_OVERRIDE:-}" ARMUX_STATUS_RUN_DIRS_OVERRIDE="${ARMUX_STATUS_RUN_DIRS_OVERRIDE:-}" "${FAST_PYTHON3}" -c '
import os, signal, subprocess, sys
p = subprocess.Popen([sys.argv[1], "--status-json"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
try:
    out, _ = p.communicate(timeout=2.5)
    sys.stdout.write(out.decode("utf-8", errors="replace").strip() if p.returncode == 0 else "__STATUS_ERR__")
except subprocess.TimeoutExpired:
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except Exception:
        p.kill()
    p.wait()
    sys.stdout.write("__STATUS_TIMEOUT__")
' "${APP_BUNDLE}/Contents/MacOS/ARMuxSafe" 2>/dev/null || echo "__STATUS_ERR__")"
    else
      LIVE_STATUS_RAW="$("${APP_BUNDLE}/Contents/MacOS/ARMuxSafe" --status-json 2>/dev/null || echo "__STATUS_ERR__")"
    fi
    LIVE_COMPACT="${LIVE_STATUS_RAW//[[:space:]]/}"
    if [[ -z "${LIVE_COMPACT}" || "${LIVE_COMPACT}" == "__STATUS_TIMEOUT__" || "${LIVE_COMPACT}" == "__STATUS_ERR__" || "${LIVE_COMPACT}" != \{*\} ]]; then
      echo "❌ 无法确认现有 ARMux-Safe 运行状态（${LIVE_COMPACT:-empty}），已拒绝盲目覆盖升级！请先正常退出应用后再重试。" >&2
      exit 1
    fi
    if [[ "${LIVE_COMPACT}" == *'"state_unknown":true'* || "${LIVE_COMPACT}" == *'"status_state":"unknown"'* ]]; then
      echo "❌ 现有 ARMux-Safe 状态不明（${LIVE_COMPACT}），已拒绝盲目覆盖升级！请先正常退出应用后再重试。" >&2
      exit 1
    fi
    if [[ "${LIVE_COMPACT}" == *'"status_state":"connected"'* || "${LIVE_COMPACT}" == *'"has_active_client":true'* ]]; then
      echo "❌ 检测到 ARMux-Safe 当前正在连接使用中，已暂停升级以保护工位隐私！请先断开会话后再重试。" >&2
      exit 1
    fi
    if [[ "${LIVE_COMPACT}" != *'"screen_locked":true'* ]] && ( [[ "${LIVE_COMPACT}" == *'"awaiting_lock_confirmation":true'* ]] || [[ "${LIVE_COMPACT}" == *'"disconnect_grace_active":true'* ]] ); then
      echo "❌ 检测到 ARMux-Safe 尚未完成锁屏防窥确认，已暂停升级！请确认电脑已锁屏后再重试。" >&2
      exit 1
    fi
  fi
fi
if [[ -e "${IPC_RUN_DIR}" ]]; then
  if [[ -L "${IPC_RUN_DIR}" || ! -d "${IPC_RUN_DIR}" ]]; then
    echo "❌ 运行态目录异常（非私有目录）: ${IPC_RUN_DIR}" >&2
    exit 1
  fi
  if [[ "${HOST_OS}" == "Darwin" ]]; then
    DIR_STAT="$(stat -f '%u:%Lp' "${IPC_RUN_DIR}")"
  else
    DIR_STAT="$(stat -c '%u:%a' "${IPC_RUN_DIR}")"
  fi
  DIR_UID="${DIR_STAT%%:*}"
  DIR_PERM="${DIR_STAT##*:}"
  if [[ "${DIR_UID}" != "${TARGET_UID}" || "${DIR_PERM}" != *00 ]]; then
    echo "❌ 运行态私有目录属主或权限异常（UID=${DIR_UID}，perm=${DIR_PERM}），已拒绝操作！" >&2
    exit 1
  fi
  shopt -s nullglob
  for status_json in "${IPC_RUN_DIR}"/*.json; do
    [[ -L "${status_json}" ]] && { echo "❌ 检测到异常状态文件软链: ${status_json}" >&2; exit 1; }
    RAW_STATUS_JSON="$(<"${status_json}")"
    COMPACT_JSON="${RAW_STATUS_JSON//[[:space:]]/}"
    if [[ -z "${COMPACT_JSON}" || "${COMPACT_JSON}" != \{*\} ]]; then
      echo "❌ 运行态状态文件不完整或损坏（${status_json}），无法确认空闲安全态，已中止升级！" >&2
      exit 1
    fi
    SAW_IPC_STATUS_JSON=1
    if [[ "${COMPACT_JSON}" == *'"has_active_client":true'* ]] || \
       [[ "${COMPACT_JSON}" == *'"active_client":true'* ]] || \
       [[ "${COMPACT_JSON}" == *'"session_active":true'* ]] || \
       [[ "${COMPACT_JSON}" == *'"awaiting_lock_confirmation":true'* ]] || \
       [[ "${COMPACT_JSON}" == *'"lock_pending":true'* ]] || \
       [[ "${COMPACT_JSON}" == *'"pending_lock_confirmation":true'* ]]; then
      echo "❌ 检测到 ARMux-Safe 存在活跃连接或尚未完成锁屏防窥确认，已暂停升级以保护工位隐私！请先断开会话并确认电脑已锁屏后再重试。" >&2
      exit 1
    fi
  done
  shopt -u nullglob
fi

is_verified_binary_running() {
  local exact_bin="${1}"
  [[ ! -e "${exact_bin}" ]] && return 1
  local pid=""
  local cmdline=""
  while read -r pid cmdline; do
    [[ -z "${pid}" ]] && continue
    if [[ "${cmdline}" == "${exact_bin}" || "${cmdline}" == "${exact_bin} "* ]]; then
      return 0
    fi
  done < <(ps -u "${TARGET_UID}" -o pid=,args= 2>/dev/null || true)
  return 1
}

if [[ "${SAW_IPC_STATUS_JSON}" -eq 0 ]]; then
  LEGACY_SESSION_FILE="${STATE_ROOT_DIR}/voice-session.json"
  LEGACY_BRIGHTNESS_FILE="${STATE_ROOT_DIR}/saved-brightness.txt"
  if [[ -L "${LEGACY_SESSION_FILE}" || -L "${LEGACY_BRIGHTNESS_FILE}" ]]; then
    echo "❌ 检测到异常历史运行态软链文件，已拒绝继续安装！" >&2
    exit 1
  fi
  if [[ -s "${LEGACY_BRIGHTNESS_FILE}" ]]; then
    echo "❌ 检测到屏幕防窥亮度备份尚未恢复（${LEGACY_BRIGHTNESS_FILE}），可能存在活跃旧版会话或未完成锁屏确认，请先正常退出旧版应用后再升级！" >&2
    exit 1
  fi
  if [[ -f "${LEGACY_SESSION_FILE}" ]]; then
    LEGACY_COMPACT_JSON="$(tr -d '[:space:]' < "${LEGACY_SESSION_FILE}" 2>/dev/null || true)"
    if [[ "${LEGACY_COMPACT_JSON}" == *'"has_active_client":true'* ]] || \
       [[ "${LEGACY_COMPACT_JSON}" == *'"active_client":true'* ]] || \
       [[ "${LEGACY_COMPACT_JSON}" == *'"session_active":true'* ]] || \
       [[ "${LEGACY_COMPACT_JSON}" == *'"connected":true'* ]] || \
       [[ "${LEGACY_COMPACT_JSON}" == *'"voice_connected":true'* ]] || \
       [[ "${LEGACY_COMPACT_JSON}" == *'"video_connected":true'* ]] || \
       [[ "${LEGACY_COMPACT_JSON}" == *'"awaiting_lock_confirmation":true'* ]] || \
       [[ "${LEGACY_COMPACT_JSON}" == *'"lock_pending":true'* ]] || \
       [[ "${LEGACY_COMPACT_JSON}" == *'"pending_lock_confirmation":true'* ]]; then
      echo "❌ 检测到旧版 ARMux-Safe 存在活跃会话或待锁屏状态（${LEGACY_SESSION_FILE}），请先正常断开并锁屏后再升级！" >&2
      exit 1
    fi
  fi
  if [[ -e "${APP_BUNDLE}" ]] && ( is_verified_binary_running "${APP_BUNDLE}/Contents/MacOS/ARMuxSafe" || is_verified_binary_running "${APP_BUNDLE}/Contents/MacOS/pockethud-voice-bridge" ); then
    if [[ "${BUNDLE_VERSION_RAW}" =~ ^[0-9]+$ ]] && [[ "${BUNDLE_VERSION_RAW}" -ge 10704900 ]]; then
      echo "❌ 检测到正在运行的 ARMux-Safe 缺少运行态状态快照（${IPC_RUN_DIR}），拒绝盲目覆盖升级！请先正常退出应用后再重试。" >&2
      exit 1
    fi
  fi
fi

if [[ "${ARMUX_INSTALL_DRY_RUN:-0}" == "1" ]]; then
  echo "DRY_RUN_PREFLIGHT_OK"
  exit 0
fi

stop_verified_binary() {
  local exact_bin="${1}"
  [[ ! -x "${exact_bin}" ]] && return 0
  local pid_list=""
  local pid=""
  local cmdline=""
  while read -r pid cmdline; do
    [[ -z "${pid}" ]] && continue
    if [[ "${cmdline}" == "${exact_bin}" || "${cmdline}" == "${exact_bin} "* ]]; then
      pid_list="${pid_list} ${pid}"
    fi
  done < <(ps -u "${TARGET_UID}" -o pid=,args= 2>/dev/null || true)
  [[ -z "${pid_list}" ]] && return 0
  # shellcheck disable=SC2086
  kill -TERM ${pid_list} 2>/dev/null || true
  local i=0
  for ((i = 0; i < 25; i++)); do
    local alive=0
    local p=""
    for p in ${pid_list}; do
      if kill -0 "${p}" 2>/dev/null; then
        alive=1
        break
      fi
    done
    [[ "${alive}" -eq 0 ]] && return 0
    sleep 0.2
  done
  echo "❌ 进程 ${exact_bin} 正在等待锁屏安全确认而暂缓退出，已中止覆盖安装以保留防窥保护。" >&2
  exit 1
}

stop_verified_binary "${APP_BUNDLE}/Contents/MacOS/ARMuxSafe"
stop_verified_binary "${APP_BUNDLE}/Contents/MacOS/pockethud-voice-bridge"

echo "🔧 请输入 Mac 开机密码完成一键安装..."
if ! sudo installer -pkg "${TMP_PKG}" -target /; then
  echo "⚠️ 安装未完成，正在重新拉起原有应用..." >&2
  [[ -d "${APP_BUNDLE}" ]] && open -a "${APP_BUNDLE}" || true
  exit 1
fi
open -a "${APP_BUNDLE}"
echo "✅ ARMUX-Safe-__DISPLAY_VER__ 已安装并启动！"
SH_TEMPLATE

python3 - "$MAC_SH" "$SHA_MAC" "$GITHUB_REPOSITORY" "$TAG" "$VER" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
txt = (
    p.read_text(encoding="utf-8")
    .replace("__EXPECTED_PKG_SHA256__", sys.argv[2])
    .replace("__GITHUB_REPO__", sys.argv[3])
    .replace("__VOICE_TAG__", sys.argv[4])
    .replace("__DISPLAY_VER__", sys.argv[5])
)
p.write_text(txt, encoding="utf-8")
PY
chmod 755 "$MAC_SH"
bash -n "$MAC_SH"

python3 - "$VER" "$TAG" "$BUILD_NUM" "$TARGET_SHA" "$EXPECTED_ANDROID_CERT_SHA256" \
  "$SZ_MAC" "$SZ_IOS" "$SZ_AND" "$SZ_ZIP" \
  "$SHA_MAC" "$SHA_IOS" "$SHA_AND" "$SHA_ZIP" > "$NOTES_OUT" <<'PY'
import sys, textwrap
(
    ver,
    tag,
    build_num,
    git_sha,
    cert_sha,
    sz_mac,
    sz_ios,
    sz_and,
    sz_zip,
    sha_mac,
    sha_ios,
    sha_and,
    sha_zip,
) = sys.argv[1:14]
notes = textwrap.dedent(f"""\
    **ARMUX-Safe-{ver}**（Build `{build_num}` · Commit `{git_sha[:12]}` · 连接时打开飞连即可使用）：

    - **Mac 底部原位一体更新胶囊**：Mac 端更新入口与下载验签进度统一收拢在主卡片下方居中青蓝胶囊原位切换，高亮不发灰、不再上下分裂重复显示。
    - **按住说话（豆包输入法 Fn 优先 + 手机本机听写回退）与独立分区头显键盘**：优先触发 Mac `DoubaoIme` `Fn` 语音输入，未安装时自动切换手机本机语音识别并按 `DICT_SIZE` 整句一次写入焦点处；保留独立 35% 头显虚拟键盘（支持上下换边与收起），`WAKE_OPTION` 仅限唤醒 `Skydive`。
    - **XREAL Eye 第一视角拍照与虚实结合录屏**：通过头显有线 USB 网络直取 `1280×720` HEVC 实景（零手机摄像头调用），支持一键拍照与 60% 居中悬浮窗 / 70% 半透明窗虚实合录自动写入手机相册。
    - **60fps 自适应低延迟桌面流 + 全双工 AI 语音 + 0 亮度防窥与软件内一键升级**：内核队列感知四档 ABR 动态调节，连接前物理音量与静音状态快照无爆音恢复，内置 Ed25519 验签一键更新与 SideStore 同源 `com.pockethud.voice.ios.ipa` 直装。

    > **Android 升级说明**：`v1.7.3` 及更早历史版本使用了单次临时构建证书签名，从 `<= 1.7.3` 升级到 `v1.7.4+` 时需一次性卸载旧版后重装；自 `v1.7.4` 起已永久锁定正式发布签名证书（SHA-256: `{cert_sha}`），后续所有版本均支持原位覆盖升级并保留连接配置。
    >
    > **macOS 权限说明**：当前公开构建包采用本地自签名（Ad-hoc）；跨版本升级后 macOS 可能会要求重新开启一次「录屏与系统录音」及「辅助功能」权限（升级后首次启动将自动刷新失效的旧版授权缓存并引导开启，同版本内尊重用户设置、绝不重复重置或弹窗）。

    ### ⚡ Mac 端一行命令极速安装（优先 GitHub，国内网络可直接用下方 CNB 镜像）
    ```bash
    # GitHub 官方源（脚本内置失败自动回退 CNB 国内镜像 + SHA-256 强校验）
    curl -fsSL https://github.com/xinna2001/armux/releases/download/{tag}/install-safe-mac.sh | bash

    # 纯国内网络直连 CNB 镜像源
    curl -fsSL https://cnb.cool/xinna2001/armux/-/releases/download/{tag}/install-safe-mac.sh | bash
    ```

    ### 📦 安装包下载
    - **Mac 端安装包（Apple Silicon PKG）**：`ARMux-Safe-{ver}-macos-arm64.pkg` ({sz_mac})
    - **Mac 端应用归档（Apple Silicon App ZIP · 支持软件内一键更新）**：`ARMux-Safe-{ver}-macos-app.zip` ({sz_zip})
    - **iPhone 原生双屏端（ARM64 · SideStore 直装同源包）**：`com.pockethud.voice.ios.ipa` / `ARMux-Safe-{ver}-ios-arm64.ipa` ({sz_ios})
      - *旧版 `<= 1.8.1` 一次性平滑升级*：在 Safari 地址栏粘贴打开 `sidestore://install?url=https://cnb.cool/xinna2001/armux/-/releases/download/{tag}/com.pockethud.voice.ios.ipa`（或 GitHub 同名链接 `sidestore://install?url=https://github.com/xinna2001/armux/releases/download/{tag}/com.pockethud.voice.ios.ipa`，亦可下载到「文件」用 SideStore `+` 导入一次）；升至 `v1.8.2+` 后直接点 App 标题旁青蓝胶囊即可一键跳转 SideStore 免卸载覆盖安装。
    - **Android 原生双屏端（ARM64 · `targetSdk 35`）**：`ARMux-Safe-{ver}-android-arm64.apk` ({sz_and})

    ### 🔐 SHA-256 校验值
    ```text
    {sha_mac}  ARMux-Safe-{ver}-macos-arm64.pkg
    {sha_ios}  ARMux-Safe-{ver}-ios-arm64.ipa
    {sha_ios}  com.pockethud.voice.ios.ipa
    {sha_and}  ARMux-Safe-{ver}-android-arm64.apk
    {sha_zip}  ARMux-Safe-{ver}-macos-app.zip
    ```
""")
sys.stdout.write(notes)
PY

python3 - "$UPLOAD_PLAN_JSON" "$VER" "$BUILD_NUM" "$IS_PRERELEASE" "$TAG" "$TARGET_SHA" "$CANDIDATE_RUN_ID" \
  "$MAC_PKG" "$IOS_IPA" "$SIDESTORE_IOS_IPA" "$AND_APK" "$MAC_ZIP" "$MAC_SH" "$MANIFEST_JSON" "$SHA256SUMS_TXT" <<'PY'
import hashlib, json, pathlib, sys
(
    out_p,
    ver,
    build_num,
    is_pre,
    tag,
    target_sha,
    cand_run_id,
    *asset_paths,
) = sys.argv[1:]
uploads = []
for p_str in asset_paths:
    p = pathlib.Path(p_str)
    b = p.read_bytes()
    uploads.append({
        "path": p_str,
        "name": p.name,
        "size_bytes": len(b),
        "sha256": hashlib.sha256(b).hexdigest(),
    })
plan = {
    "version": ver,
    "build_number": int(build_num),
    "is_prerelease": (is_pre.lower() == "true"),
    "voice_tag": tag,
    "title": f"ARMUX-Safe-{ver}",
    "target_git_sha": target_sha,
    "candidate_run_id": str(cand_run_id),
    "upload_assets": uploads,
}
pathlib.Path(out_p).write_text(json.dumps(plan, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
PY
