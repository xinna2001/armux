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
TMP_BASE_DIR="${TMPDIR:-/tmp}"
TMP_BASE_DIR="${TMP_BASE_DIR%/}"
TMP_PKG="${TMP_BASE_DIR}/ARMuxSafe.${RANDOM}.${RANDOM}.${RANDOM}.pkg"
OWNED_TMP_PKG=""
DOWNLOADED_PKG_SHA256=""
PRECOMPUTED_BUNDLE_META_PAIR=""
PRECOMPUTED_IPC_DIR_STAT=""
EARLY_IPC_DIR="${ARMUX_IPC_RUN_DIR_OVERRIDE:-${ARMUX_STATE_DIR_OVERRIDE:-${HOME:-}/.pockethud-voice}/run}"
ACTIVE_CURL_PID=""
cleanup_installer_temp() {
  if [[ -n "${ACTIVE_CURL_PID:-}" ]]; then
    kill "${ACTIVE_CURL_PID}" 2>/dev/null || true
    wait "${ACTIVE_CURL_PID}" 2>/dev/null || true
  fi
  if [[ -n "${OWNED_TMP_PKG:-}" ]]; then
    rm -f "${OWNED_TMP_PKG}"
  fi
}
trap 'cleanup_installer_temp' EXIT

ensure_exclusive_tmp_pkg() {
  if [[ -n "${OWNED_TMP_PKG:-}" && "${OWNED_TMP_PKG}" == "${TMP_PKG}" && -f "${TMP_PKG}" && ! -L "${TMP_PKG}" ]]; then
    return 0
  fi
  local _tmp_try=""
  local _cand_pkg=""
  for _tmp_try in 1 2 3 4 5 6 7 8; do
    _cand_pkg="${TMP_PKG}"
    [[ "${_tmp_try}" -gt 1 ]] && _cand_pkg="${TMP_BASE_DIR}/ARMuxSafe.${RANDOM}.${RANDOM}.${RANDOM}.${_tmp_try}.pkg"
    if ( umask 077 && set -C && : > "${_cand_pkg}" ) 2>/dev/null; then
      TMP_PKG="${_cand_pkg}"
      OWNED_TMP_PKG="${_cand_pkg}"
      return 0
    fi
  done
  TMP_PKG="$(umask 077 && mktemp "${TMP_BASE_DIR}/ARMuxSafe.XXXXXX.pkg")"
  OWNED_TMP_PKG="${TMP_PKG}"
}

download_with_speed_guarded_mirror() {
  local primary_url="${1}"
  local mirror_url="${2}"
  local out_file="${3}"
  local expected_sha="${4}"
  local app_bundle_arg="${5}"
  local ipc_dir_arg="${6}"
  local ttfb_limit_sec="${ARMUX_PRIMARY_TTFB_LIMIT_SEC:-2.8}"
  local window_sec="${ARMUX_PRIMARY_WINDOW_SEC:-2.0}"
  local min_bps="${ARMUX_PRIMARY_MIN_BYTES_PER_SEC:-102400}"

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
    local dl_rc=0
    local dl_meta_out=""
    exec 4>&1
    dl_meta_out="$(
      export LC_ALL=C LANG=C
      exec 3>&1 1>&4
      exec "${perl_bin}" -e '
BEGIN {
  require Time::HiRes;
  our $HAS_MONO = eval { Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()); 1 } ? 1 : 0;
  sub mono_now {
    return $HAS_MONO ? Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()) : Time::HiRes::time();
  }
  our $T_BOOT = mono_now();
  our $T_BOOT_REAL = Time::HiRes::time();
}
use Errno qw(EINTR EAGAIN EWOULDBLOCK EINPROGRESS);
use Fcntl qw(O_RDWR O_WRONLY O_CREAT O_EXCL O_TRUNC F_GETFL F_SETFL O_NONBLOCK F_GETFD F_SETFD FD_CLOEXEC);
use Socket qw(AF_INET SOCK_STREAM SOL_SOCKET SO_ERROR pack_sockaddr_in inet_aton);

my ($primary_url, $mirror_url, $out_file, $expected_sha, $app_bundle_arg, $ipc_dir_arg, $ttfb_limit, $win_sec, $min_bps) = @ARGV;
my $curl_bin = (-x "/usr/bin/curl") ? "/usr/bin/curl" : "curl";
umask(0077);

# Avoid ~145ms Darwin select() timer-coalescing overshoot by waking ~180ms early and finishing in 1ms steps.
sub deadline_wait {
  my ($left) = @_;
  return 0.001 if $left <= 0.022;
  return ($left - 0.180) if $left > 0.200;
  return 0.005;
}

my $t_start = mono_now();
my $t_compiled_abs = $t_start;

my $meta_fh = undef;
my $spawn_lag = 0.0;
if (open($meta_fh, ">&=3")) {
  binmode($meta_fh);
  my $mfl = fcntl($meta_fh, F_GETFD, 0);
  fcntl($meta_fh, F_SETFD, $mfl | FD_CLOEXEC) if defined($mfl);
  my @pst = Time::HiRes::stat($meta_fh);
  if (@pst && defined($pst[10]) && $pst[10] > 1000000000 && $pst[10] != int($pst[10])) {
    my $raw_lag = $T_BOOT_REAL - $pst[10];
    if ($raw_lag > 0.0 && $raw_lag < 1.5) {
      $spawn_lag = $raw_lag;
    }
  }
}

# Account for Bash->Perl execve delay measured from the FD 3 pipe creation clock,
# AND separately enforce a post-GET >= 2.555s real network TTFB floor below.
my $max_spawn_credit = ($ttfb_limit > 2.555) ? ($ttfb_limit - 2.555) : 0.0;
my $spawn_credit = ($spawn_lag > $max_spawn_credit) ? $max_spawn_credit : $spawn_lag;
$t_start = $T_BOOT - $spawn_credit;
my $t_compiled = $t_compiled_abs - $T_BOOT;

my $out_fh = undef;
if (!sysopen($out_fh, $out_file, O_RDWR | O_CREAT | O_EXCL, 0600)) {
  if (defined($meta_fh)) { close($meta_fh); }
  exit(75);
}
# Only the creating process owns cleanup until a successful handoff to Bash.
my $creator_pid = $$;
END {
  unlink($out_file) if defined($creator_pid) && $creator_pid == $$;
}
chmod(0600, $out_fh);
binmode($out_fh);
my $t_pkg_open = mono_now() - $T_BOOT;

my $sha_loaded = 0;
my $preload_sha = sub {
  if (!$sha_loaded) {
    require Digest::SHA;
    $sha_loaded = 1;
  }
};

my $active_pid = 0;
my $active_rd = undef;
my $active_sock = undef;
my $primary_req_obs = -1.0;
my $burst_end_obs = -1.0;
my $last_ttfb_obs = -1.0;
my $last_done_obs = -1.0;

my $reap_child = sub {
  if (defined($active_rd)) {
    close($active_rd);
    $active_rd = undef;
  }
  if ($active_pid && $active_pid > 0) {
    kill(9, $active_pid);
    waitpid($active_pid, 0);
    $active_pid = 0;
  }
  if (defined($active_sock)) {
    close($active_sock);
    $active_sock = undef;
  }
};

my $cleanup_and_exit = sub {
  my ($code) = @_;
  $reap_child->();
  close($out_fh);
  exit($code);
};
$SIG{INT} = $SIG{TERM} = $SIG{HUP} = sub { $cleanup_and_exit->(130); };

sub parse_direct_http {
  my ($u) = @_;
  return () unless defined($u) && $u =~ /^http:\/\/([^\/:?#\[\]]+)(?::([0-9]+))?(\/[^\s#]*)?$/i;
  my $raw_host = $1;
  my $port = defined($2) ? int($2) : 80;
  return () if $port < 1 || $port > 65535;
  my $path = (defined($3) && $3 ne "") ? $3 : "/";
  my $host_hdr = ($port == 80) ? $raw_host : "${raw_host}:${port}";
  my $px = $ENV{http_proxy} || $ENV{HTTP_PROXY} || $ENV{all_proxy} || $ENV{ALL_PROXY} || "";
  if ($px ne "") {
    my $lc_h = lc($raw_host);
    my $bypass = ($lc_h eq "127.0.0.1" || $lc_h eq "localhost") ? 1 : 0;
    if (!$bypass) {
      my $np = $ENV{no_proxy} || $ENV{NO_PROXY} || "";
      for my $tok (split(/\s*,\s*/, lc($np))) {
        next if $tok eq "";
        $tok =~ s/^\.//;
        if ($tok eq "*" || $lc_h eq $tok || (length($lc_h) > length($tok) && substr($lc_h, -(length($tok) + 1)) eq ("." . $tok))) {
          $bypass = 1;
          last;
        }
      }
    }
    return () unless $bypass;
  }
  return ($raw_host, $port, $path, $host_hdr);
}

sub open_tcp_ipv4 {
  my ($h, $p, $to, $t_ref, $cur_ttfb) = @_;
  my $iaddr = inet_aton($h);
  return undef unless defined($iaddr);
  socket(my $s, AF_INET, SOCK_STREAM, 0) or return undef;
  binmode($s);
  my $fl = fcntl($s, F_GETFL, 0);
  if (!defined($fl) || !fcntl($s, F_SETFL, $fl | O_NONBLOCK)) {
    close($s);
    return undef;
  }
  my $sin = pack_sockaddr_in($p, $iaddr);
  if (!connect($s, $sin)) {
    if (!($! == EINPROGRESS || $! == EWOULDBLOCK || $! == EAGAIN)) {
      close($s);
      return undef;
    }
    my $fn = fileno($s);
    my $conn_start = mono_now();
    while (1) {
      my $rem1 = $to - (mono_now() - $conn_start);
      my $rem2 = $cur_ttfb - (mono_now() - $t_ref);
      my $rem = ($rem1 < $rem2) ? $rem1 : $rem2;
      if ($rem <= 0) {
        close($s);
        return undef;
      }
      my $wvec = "";
      vec($wvec, $fn, 1) = 1;
      my $nf = select(undef, my $wout = $wvec, my $eout = $wvec, deadline_wait($rem));
      if ($nf && $nf > 0 && (vec($wout, $fn, 1) || vec($eout, $fn, 1))) {
        my $so_err = getsockopt($s, SOL_SOCKET, SO_ERROR);
        if (!defined($so_err) || unpack("i", $so_err) != 0) {
          close($s);
          return undef;
        }
        last;
      }
    }
  }
  fcntl($s, F_SETFL, $fl) or do { close($s); return undef; };
  return $s;
}

sub resolve_redirect_url {
  my ($base_u, $loc) = @_;
  return $loc if $loc =~ /^https?:\/\//i;
  if ($base_u =~ /^(https?:\/\/[^\/?#]+)(\/[^?#]*)?/i) {
    my $origin = $1;
    my $bpath = defined($2) ? $2 : "/";
    return "${origin}${loc}" if substr($loc, 0, 1) eq "/";
    $bpath =~ s/[^\/]*$//;
    return "${origin}${bpath}${loc}";
  }
  return $loc;
}

sub precompute_local_meta {
  my ($app_p, $ipc_p) = @_;
  my $meta_out = "";
  my $ipc_out = "";
  if (defined($ipc_p) && $ipc_p ne "" && !-l $ipc_p && -d $ipc_p) {
    my @st = lstat($ipc_p);
    if (@st) {
      $ipc_out = sprintf("%d:%o", $st[4], $st[2] & 07777);
    }
  }
  if (defined($app_p) && $app_p ne "" && -e $app_p && !-l $app_p) {
    my $pl_p = "${app_p}/Contents/Info.plist";
    my $bin_p = "${app_p}/Contents/MacOS/ARMuxSafe";
    if (-f $pl_p && !-l $pl_p) {
      my $parsed = eval {
        open(my $fh, "<", $pl_p) or die "open";
        binmode($fh);
        local $/ = undef;
        my $raw = <$fh>;
        close($fh);
        die "len" unless defined($raw) && length($raw) >= 8;
        my %top = ();
        if (substr($raw, 0, 8) eq "bplist00") {
          my $len = length($raw);
          die "blen" if $len < 40;
          my $tr = substr($raw, $len - 32, 32);
          my $off_sz = ord(substr($tr, 6, 1));
          my $ref_sz = ord(substr($tr, 7, 1));
          die "sz" unless ($off_sz == 1 || $off_sz == 2 || $off_sz == 4 || $off_sz == 8);
          die "rsz" unless ($ref_sz == 1 || $ref_sz == 2 || $ref_sz == 4 || $ref_sz == 8);
          my $rd_be_fn = sub {
            my ($buf, $pos, $n) = @_;
            die "oob" if $pos < 0 || $n < 1 || ($pos + $n) > length($buf);
            my $v = 0;
            for (my $i = 0; $i < $n; $i++) { $v = ($v * 256) + ord(substr($buf, $pos + $i, 1)); }
            return $v;
          };
          my $num_objs = $rd_be_fn->($tr, 8, 8);
          my $top_obj  = $rd_be_fn->($tr, 16, 8);
          my $off_tbl  = $rd_be_fn->($tr, 24, 8);
          die "hdr" if $num_objs < 1 || $num_objs > 65536 || $top_obj >= $num_objs;
          die "tbl" if $off_tbl < 8 || ($off_tbl + ($num_objs * $off_sz)) != ($len - 32);
          my @offs = ();
          for (my $i = 0; $i < $num_objs; $i++) {
            my $o = $rd_be_fn->($raw, $off_tbl + ($i * $off_sz), $off_sz);
            die "off" if $o < 8 || $o >= $off_tbl;
            push @offs, $o;
          }
          my $rd_cnt = sub {
            my ($p, $lo) = @_;
            return ($lo, $p) if $lo != 15;
            die "cnt" if $p >= $off_tbl;
            my $ib = ord(substr($raw, $p, 1));
            die "cntm" if (($ib >> 4) & 0x0f) != 1;
            my $isz = 1 << ($ib & 0x0f);
            die "cnts" if $isz < 1 || $isz > 8 || ($p + 1 + $isz) > $off_tbl;
            return ($rd_be_fn->($raw, $p + 1, $isz), $p + 1 + $isz);
          };
          my $dec_sc = sub {
            my ($idx) = @_;
            die "idx" if $idx < 0 || $idx >= $num_objs;
            my $p = $offs[$idx];
            my $m = ord(substr($raw, $p, 1));
            my $hi = ($m >> 4) & 0x0f;
            my $lo = $m & 0x0f;
            $p++;
            if ($hi == 0) {
              return ["bool", "false"] if $lo == 8;
              return ["bool", "true"]  if $lo == 9;
              return ["null", ""];
            } elsif ($hi == 1) {
              my $isz = 1 << $lo;
              die "int" if $isz < 1 || $isz > 8 || ($p + $isz) > $off_tbl;
              return ["integer", "-1"] if ($isz == 8 && (ord(substr($raw, $p, 1)) & 0x80));
              return ["integer", sprintf("%.0f", $rd_be_fn->($raw, $p, $isz))];
            } elsif ($hi == 5) {
              my ($cnt, $np) = $rd_cnt->($p, $lo);
              die "str" if ($np + $cnt) > $off_tbl;
              return ["string", substr($raw, $np, $cnt)];
            } elsif ($hi == 6) {
              my ($cnt, $np) = $rd_cnt->($p, $lo);
              my $blen = $cnt * 2;
              die "ustr" if ($np + $blen) > $off_tbl;
              require Encode;
              return ["string", Encode::encode("UTF-8", Encode::decode("UTF-16BE", substr($raw, $np, $blen)))];
            }
            return ["other", ""];
          };
          my $tp = $offs[$top_obj];
          my $tm = ord(substr($raw, $tp, 1));
          die "top" if (($tm >> 4) & 0x0f) != 13;
          my ($dcnt, $dp) = $rd_cnt->($tp + 1, $tm & 0x0f);
          die "dlen" if ($dp + ($dcnt * 2 * $ref_sz)) > $off_tbl;
          for (my $i = 0; $i < $dcnt; $i++) {
            my $kv = $dec_sc->($rd_be_fn->($raw, $dp + ($i * $ref_sz), $ref_sz));
            die "k" unless $kv->[0] eq "string";
            $top{$kv->[1]} = $dec_sc->($rd_be_fn->($raw, $dp + (($dcnt + $i) * $ref_sz), $ref_sz));
          }
        } else {
          if (substr($raw, 0, 2) eq "\xFE\xFF") {
            die "u16" if (length($raw) % 2) != 0;
            require Encode;
            $raw = Encode::encode("UTF-8", Encode::decode("UTF-16BE", substr($raw, 2)));
          } elsif (substr($raw, 0, 2) eq "\xFF\xFE") {
            die "u16" if (length($raw) % 2) != 0;
            require Encode;
            $raw = Encode::encode("UTF-8", Encode::decode("UTF-16LE", substr($raw, 2)));
          } elsif ($raw =~ /^\x00</) {
            die "u16" if (length($raw) % 2) != 0;
            require Encode;
            $raw = Encode::encode("UTF-8", Encode::decode("UTF-16BE", $raw));
          } elsif ($raw =~ /^<\x00/) {
            die "u16" if (length($raw) % 2) != 0;
            require Encode;
            $raw = Encode::encode("UTF-8", Encode::decode("UTF-16LE", $raw));
          }
          my $unesc_fn = sub {
            my ($s) = @_;
            $s =~ s/&#x([0-9A-Fa-f]+);/chr(hex($1))/ge;
            $s =~ s/&#([0-9]+);/chr(int($1))/ge;
            $s =~ s/&quot;/"/g;
            $s =~ s/&apos;/\x27/g;
            $s =~ s/&lt;/</g;
            $s =~ s/&gt;/>/g;
            $s =~ s/&amp;/&/g;
            return $s;
          };
          $raw =~ s/^\xEF\xBB\xBF//;
          $raw =~ s/<!--.*?-->//gs;
          $raw =~ s/<\?.*?\?>//gs;
          $raw =~ s/<!DOCTYPE\b[^>\[]*(?:\[[^\]]*\])?\s*>//gis;
          $raw =~ s/<!\[CDATA\[(.*?)\]\]>/my $c=$1; $c=~s,&,&amp;,g; $c=~s,<,&lt;,g; $c=~s,>,&gt;,g; $c/gse;
          pos($raw) = 0;
          $raw =~ /\G\s*<plist(?:\s[^>]*)?>\s*/gc or die "pl";
          die "ed" if $raw =~ /\G<dict\s*\/>/gc;
          $raw =~ /\G<dict(?:\s[^>]*)?>/gc or die "d";
          my $skip_n = sub {
            my ($ot, $rr) = @_;
            my @st = ($ot);
            while (@st) {
              next if $$rr =~ /\G[^<]+/gc;
              next if $$rr =~ /\G<([A-Za-z0-9_:-]+)(?:\s[^>]*)?\/>/gc;
              if ($$rr =~ /\G<\/([A-Za-z0-9_:-]+)\s*>/gc) {
                my $ct = $1; my $ex = pop @st;
                die "mm" if !defined($ex) || $ct ne $ex;
                next;
              }
              if ($$rr =~ /\G<([A-Za-z0-9_:-]+)(?:\s[^>]*)?>/gc) { push @st, $1; next; }
              die "badx";
            }
          };
          while (1) {
            $raw =~ /\G\s*/gc;
            last if $raw =~ /\G<\/dict\s*>/gc;
            $raw =~ /\G<key(?:\s[^>]*)?>([^<]*)<\/key\s*>\s*/gc or die "k";
            my $k = $unesc_fn->($1);
            if ($raw =~ /\G<([A-Za-z0-9_:-]+)\s*(?:\s[^>]*)?\/>/gc) {
              my $st = $1;
              if ($st eq "string") { $top{$k} = ["string", ""]; }
              elsif ($st eq "true" || $st eq "false") { $top{$k} = ["bool", $st]; }
              elsif ($st =~ /^(?:dict|array|data)$/) { $top{$k} = [$st, ""]; }
              else { die "st"; }
            } elsif ($raw =~ /\G<([A-Za-z0-9_:-]+)(?:\s[^>]*)?>/gc) {
              my $vt = $1;
              if ($vt eq "dict" || $vt eq "array") { $skip_n->($vt, \$raw); $top{$k} = [$vt, ""]; }
              elsif ($vt eq "true" || $vt eq "false") { $raw =~ /\G\s*<\/\Q$vt\E\s*>/gc or die "bc"; $top{$k} = ["bool", $vt]; }
              elsif ($vt =~ /^(?:string|integer|real|data|date)$/) { $raw =~ /\G([^<]*)<\/\Q$vt\E\s*>/gc or die "vc"; $top{$k} = [$vt, $unesc_fn->($1)]; }
              else { die "vt"; }
            } else { die "el"; }
          }
          $raw =~ /\G\s*<\/plist\s*>\s*\z/gc or die "end";
        }
        die "miss" unless exists($top{"CFBundleIdentifier"}) && exists($top{"CFBundleVersion"});
        my ($id_t, $id_v) = @{$top{"CFBundleIdentifier"}};
        my ($ver_t, $ver_v) = @{$top{"CFBundleVersion"}};
        die "typ" unless $id_t eq "string" && ($ver_t eq "string" || $ver_t eq "integer");
        $id_v =~ s/^\s+|\s+$//g;
        $ver_v =~ s/^\s+|\s+$//g;
        die "val" if $id_v eq "" || $id_v =~ /[\n|]/ || $ver_v !~ /^[0-9]+$/;
        my $has_st = 0;
        if (!-l $bin_p && -f $bin_p && open(my $bfh, "<", $bin_p)) {
          binmode($bfh);
          my $bd = <$bfh>;
          close($bfh);
          $has_st = 1 if defined($bd) && index($bd, "--status-json") >= 0;
        }
        "${id_v}|${ver_v}|${has_st}";
      };
      $meta_out = defined($parsed) ? $parsed : "__INVALID__";
    }
  }
  return ($meta_out, $ipc_out);
}

my $compute_file_sha256 = sub {
  $preload_sha->();
  defined(sysseek($out_fh, 0, 0)) or $cleanup_and_exit->(1);
  my $sha = Digest::SHA->new(256);
  while (1) {
    my $rn = sysread($out_fh, my $hchunk, 262144);
    if (!defined($rn)) {
      next if ($! == EINTR);
      $cleanup_and_exit->(1);
    }
    last if $rn == 0;
    $sha->add($hchunk);
  }
  return $sha->hexdigest;
};

my $write_sha_and_finish = sub {
  my ($hex, $switched_reason, $t_dec) = @_;
  close($out_fh) or $cleanup_and_exit->(1);
  my $t_dl_done = mono_now() - $t_start;
  my ($meta_line, $ipc_line) = ("", "");
  if (defined($expected_sha) && lc($hex) eq lc($expected_sha)) {
    ($meta_line, $ipc_line) = precompute_local_meta($app_bundle_arg, $ipc_dir_arg);
  }
  my $t_meta_done = mono_now() - $t_start;
  if (($ENV{ARMUX_INSTALL_TIMING_STDERR} || "") eq "1") {
    if (defined($switched_reason)) {
      printf STDERR "ARMUX_SWITCH_TIMING reason=%s decision_s=%.6f mirror_ttfb_s=%.6f mirror_done_s=%.6f meta_done_s=%.6f compile_s=%.6f pkg_open_s=%.6f primary_req_s=%.6f spawn_lag_s=%.6f burst_end_s=%.6f\n",
        $switched_reason, $t_dec, $last_ttfb_obs, $t_dl_done, $t_meta_done, $t_compiled, $t_pkg_open, $primary_req_obs, $spawn_lag, $burst_end_obs;
    } else {
      printf STDERR "ARMUX_PRIMARY_TIMING compile_s=%.6f pkg_open_s=%.6f primary_req_s=%.6f primary_ttfb_s=%.6f primary_done_s=%.6f meta_done_s=%.6f spawn_lag_s=%.6f\n",
        $t_compiled, $t_pkg_open, $primary_req_obs, $last_ttfb_obs, $t_dl_done, $t_meta_done, $spawn_lag;
    }
  }
  if (defined($meta_fh)) {
    my $payload = "${hex}\n${meta_line}\n${ipc_line}\nEND";
    my $len = length($payload);
    my $w = syswrite($meta_fh, $payload, $len);
    close($meta_fh) or $cleanup_and_exit->(1);
    $meta_fh = undef;
    $cleanup_and_exit->(1) if !defined($w) || $w != $len;
  }
  $creator_pid = undef;
  exit(0);
};

my $stream_via_curl = sub {
  my ($u, $is_mirror, $t_ref) = @_;
  defined(sysseek($out_fh, 0, 0)) or $cleanup_and_exit->(1);
  truncate($out_fh, 0) or $cleanup_and_exit->(1);
  my $cur_ttfb = $is_mirror ? 15.0 : $ttfb_limit;
  my $cur_win  = $is_mirror ? 10.0 : $win_sec;
  my $cur_bps  = $is_mirror ? 16384 : $min_bps;
  my $conn_to  = $is_mirror ? "8" : "3";

  pipe(my $rd, my $wr) or return (0, "pipe_err", "");
  my $pid = fork();
  if (!defined($pid)) {
    close($rd);
    close($wr);
    return (0, "fork_err", "");
  }
  if ($pid == 0) {
    close($rd);
    if (defined($meta_fh)) { close($meta_fh); }
    open(STDOUT, ">&", $wr) or CORE::exit(127);
    close($wr);
    $ENV{LC_ALL} = "C";
    $ENV{LANG} = "C";
    my @c_args = ($curl_bin, "-fL", "-N", "--noproxy", "127.0.0.1,localhost", "--connect-timeout", $conn_to, "--max-time", "600");
    if ($is_mirror && -t STDERR) {
      push @c_args, "--progress-bar";
    } else {
      push @c_args, "-sS";
    }
    push @c_args, $u;
    exec(@c_args);
    CORE::exit(127);
  }
  close($wr);
  $active_pid = $pid;
  $active_rd = $rd;
  my $fork_mono = mono_now();
  if (!$is_mirror && $primary_req_obs < 0) {
    $primary_req_obs = $fork_mono - $T_BOOT;
  }

  my $sz = 0;
  my $first_body_t = undef;
  my @hist = ();
  my $last_hist_t = 0.0;
  my $eof = 0;
  my $fn = fileno($rd);
  my $curl_dl_nom = $t_ref + $cur_ttfb;
  my $curl_dl_floor = $fork_mono + 2.555;
  my $curl_ttfb_dl = (!$is_mirror && $cur_ttfb >= 2.555 && $curl_dl_floor > $curl_dl_nom) ? $curl_dl_floor : $curl_dl_nom;

  while (!$eof) {
    my $wait_s = 0.025;
    if (!defined($first_body_t)) {
      my $left = $curl_ttfb_dl - mono_now();
      if ($left <= 0) {
        $reap_child->();
        return (0, "ttfb_timeout", "");
      }
      if (!$sha_loaded && (mono_now() - $fork_mono) < 0.060 && $left > 0.50) {
        $wait_s = 0.060;
      } else {
        $wait_s = deadline_wait($left);
      }
    } elsif (@hist == 1 && $sz > $hist[0][1]) {
      $wait_s = 0.0;
    } elsif (@hist) {
      my $anc = (@hist > 1 && ($sz - $hist[1][1]) < ($cur_bps * $cur_win)) ? $hist[1] : $hist[0];
      my $wrem = $cur_win - (mono_now() - $anc->[0]);
      if ($wrem <= 0.220 && ($sz - $anc->[1]) < ($cur_bps * $cur_win)) {
        $wait_s = deadline_wait($wrem > 0.001 ? $wrem : 0.001);
      } elsif (!$sha_loaded && @hist > 1 && $wrem > 0.60) {
        $wait_s = 0.002;
      }
    }
    my $rin = "";
    vec($rin, $fn, 1) = 1;
    my $nfound = select(my $rout = $rin, undef, undef, $wait_s);
    if ($nfound && $nfound > 0 && vec($rout, $fn, 1)) {
      for (my $drain_i = 0; $drain_i < 16; $drain_i++) {
        my $n = sysread($rd, my $buf, 524288);
        if (defined($n) && $n > 0) {
          my $off = 0;
          while ($off < $n) {
            my $w = syswrite($out_fh, $buf, $n - $off, $off);
            if (!defined($w) || $w <= 0) { $cleanup_and_exit->(1); }
            $off += $w;
          }
          $sz += $n;
          my $now = mono_now();
          if (!defined($first_body_t)) {
            if ($now <= $curl_ttfb_dl) {
              $first_body_t = $now;
              $last_ttfb_obs = $now - $t_start;
              @hist = ([$now, $sz]);
              $last_hist_t = $now;
            } else {
              $reap_child->();
              return (0, "ttfb_late", "");
            }
          }
          my $rpeek = select(my $rp = $rin, undef, undef, 0);
          last unless ($rpeek && $rpeek > 0 && vec($rp, $fn, 1));
        } elsif (defined($n) && $n == 0) {
          $eof = 1;
          last;
        } elsif ($! == EINTR) {
          next;
        } elsif ($! == EAGAIN || $! == EWOULDBLOCK) {
          last;
        } else {
          $reap_child->();
          return (0, "read_err", "");
        }
      }
    } elsif (!$sha_loaded) {
      if (!defined($first_body_t)) {
        if ((mono_now() - $fork_mono) >= 0.055 && ($curl_ttfb_dl - mono_now()) > 0.45) {
          $preload_sha->();
        }
      } elsif (@hist > 1 && ($cur_win - (mono_now() - $hist[0][0])) > 0.55) {
        $preload_sha->();
      }
    }
    last if $eof;
    my $now = mono_now();
    if (!defined($first_body_t)) {
      if ($now >= $curl_ttfb_dl) {
        $reap_child->();
        return (0, "ttfb_timeout", "");
      }
    } elsif (($now - $last_hist_t) >= 0.010 || (@hist == 1 && $sz > $hist[0][1])) {
      $last_hist_t = $now;
      if (@hist == 1 && $sz > $hist[0][1] && !$is_mirror && $burst_end_obs < 0) {
        $burst_end_obs = $now - $T_BOOT;
      }
      push @hist, [$now, $sz];
      while (@hist > 1 && ($now - $hist[1][0]) >= $cur_win) {
        shift @hist;
      }
      my $dt = $now - $hist[0][0];
      if ($dt >= $cur_win && ($sz - $hist[0][1]) < ($cur_bps * $dt)) {
        $reap_child->();
        return (0, "slow_window", "");
      }
    }
  }

  close($rd);
  $active_rd = undef;
  my $reaped = waitpid($pid, 0);
  my $ok_exit = ($reaped == $pid && $? == 0);
  $active_pid = 0;
  if ($ok_exit && defined($first_body_t) && $sz > 0) {
    my $hex = $compute_file_sha256->();
    $last_done_obs = mono_now() - $t_start;
    return (1, "ok", $hex);
  }
  return (0, "curl_exit", "");
};

my $transfer_url;
$transfer_url = sub {
  my ($u, $is_mirror, $t_ref) = @_;
  my $cur_u = $u;
  my $cur_ttfb = $is_mirror ? 15.0 : $ttfb_limit;
  my $cur_win  = $is_mirror ? 10.0 : $win_sec;
  my $cur_bps  = $is_mirror ? 16384 : $min_bps;
  my $conn_cap = $is_mirror ? 8.0 : 3.0;

  for (my $redir = 0; $redir <= 5; $redir++) {
    my ($chost, $cport, $cpath, $hhdr) = parse_direct_http($cur_u);
    if (!defined($chost)) {
      return $stream_via_curl->($cur_u, $is_mirror, $t_ref);
    }

    defined(sysseek($out_fh, 0, 0)) or $cleanup_and_exit->(1);
    truncate($out_fh, 0) or $cleanup_and_exit->(1);

    my $rem_budget = $cur_ttfb - (mono_now() - $t_ref);
    return (0, "ttfb_timeout", "") if $rem_budget <= 0;
    my $eff_to = ($rem_budget < $conn_cap) ? $rem_budget : $conn_cap;

    my $sock = open_tcp_ipv4($chost, $cport, $eff_to, $t_ref, $cur_ttfb);
    return (0, "connect_err", "") unless defined($sock);
    $active_sock = $sock;

    my $req = "GET ${cpath} HTTP/1.1\r\nHost: ${hhdr}\r\nUser-Agent: ARMux-Safe-Installer\r\nAccept: */*\r\nConnection: close\r\n\r\n";
    my $rlen = length($req);
    my $roff = 0;
    while ($roff < $rlen) {
      my $w = syswrite($sock, $req, $rlen - $roff, $roff);
      if (!defined($w) || $w <= 0) {
        next if defined($!) && ($! == EINTR);
        $reap_child->();
        return (0, "write_req_err", "");
      }
      $roff += $w;
    }
    my $t_req_done = mono_now();
    if (!$is_mirror && $primary_req_obs < 0) {
      $primary_req_obs = $t_req_done - $T_BOOT;
    }
    my $dl_nominal = $t_ref + $cur_ttfb;
    my $dl_net_floor = $t_req_done + 2.555;
    my $ttfb_deadline = (!$is_mirror && $cur_ttfb >= 2.555 && $dl_net_floor > $dl_nominal) ? $dl_net_floor : $dl_nominal;

    my $fn = fileno($sock);
    my $hbuf = "";
    my $hend = -1;
    my $hsep_len = 4;
    my $peeked_hdr = 0;
    while ($hend < 0) {
      my $left = $ttfb_deadline - mono_now();
      if ($left <= 0) {
        $reap_child->();
        return (0, "ttfb_timeout", "");
      }
      my $rin = "";
      vec($rin, $fn, 1) = 1;
      my $hwait = (!$sha_loaded && !$peeked_hdr && $left > 0.50) ? 0.015 : deadline_wait($left);
      $peeked_hdr = 1;
      my $nf = select(my $rout = $rin, undef, undef, $hwait);
      if (!$nf || $nf <= 0 || !vec($rout, $fn, 1)) {
        if (!$sha_loaded && ($ttfb_deadline - mono_now()) > 0.45) {
          $preload_sha->();
        }
        if (mono_now() >= $ttfb_deadline) {
          $reap_child->();
          return (0, "ttfb_timeout", "");
        }
        next;
      }
      my $n = sysread($sock, my $chunk, 65536);
      if (defined($n) && $n > 0) {
        $hbuf .= $chunk;
        $hend = index($hbuf, "\r\n\r\n");
        if ($hend >= 0) {
          $hsep_len = 4;
          last;
        }
        my $alt = index($hbuf, "\n\n");
        if ($alt >= 0) {
          $hend = $alt;
          $hsep_len = 2;
          last;
        }
        if (length($hbuf) > 65536) {
          $reap_child->();
          return (0, "hdr_overflow", "");
        }
      } elsif (!defined($n) && ($! == EINTR || $! == EAGAIN || $! == EWOULDBLOCK)) {
        next;
      } else {
        $reap_child->();
        return (0, "hdr_eof", "");
      }
    }

    my $hdr_raw = substr($hbuf, 0, $hend);
    my $body_init = substr($hbuf, $hend + $hsep_len);
    if ($hdr_raw !~ /^HTTP\/1\.[01]\s+([0-9]{3})\b/m) {
      $reap_child->();
      return (0, "bad_status", "");
    }
    my $status = int($1);
    if ($status == 301 || $status == 302 || $status == 303 || $status == 307 || $status == 308) {
      if ($hdr_raw =~ /^Location:[ \t]*([^\r\n]+)/mi) {
        my $loc = $1;
        $loc =~ s/[ \t]+$//;
        $reap_child->();
        $cur_u = resolve_redirect_url($cur_u, $loc);
        next;
      }
      $reap_child->();
      return (0, "redir_no_loc", "");
    }
    if ($status != 200) {
      $reap_child->();
      return (0, "http_${status}", "");
    }

    my $exp_len = undef;
    if ($hdr_raw =~ /^Content-Length:[ \t]*([0-9]+)[ \t]*\r?$/mi) {
      $exp_len = int($1);
    }
    my $is_chunked = ($hdr_raw =~ /^Transfer-Encoding:[^\r\n]*\bchunked\b/mi) ? 1 : 0;

    my $sz = 0;
    my $first_body_t = undef;
    my @hist = ();
    my $last_hist_t = 0.0;
    my $fail_reason = "";

    my $emit_body = sub {
      my ($b) = @_;
      my $bl = length($b);
      return 1 if $bl == 0;
      if (!$is_chunked && defined($exp_len) && ($sz + $bl) > $exp_len) {
        $bl = $exp_len - $sz;
        $b = substr($b, 0, $bl);
        return 1 if $bl <= 0;
      }
      my $off = 0;
      while ($off < $bl) {
        my $w = syswrite($out_fh, $b, $bl - $off, $off);
        if (!defined($w) || $w <= 0) { $cleanup_and_exit->(1); }
        $off += $w;
      }
      $sz += $bl;
      my $now = mono_now();
      if (!defined($first_body_t)) {
        if ($now <= $ttfb_deadline) {
          $first_body_t = $now;
          $last_ttfb_obs = $now - $t_start;
          @hist = ([$now, $sz]);
          $last_hist_t = $now;
        } else {
          $fail_reason = "ttfb_late";
          return 0;
        }
      }
      return 1;
    };

    my $cbuf = "";
    my $chunk_done = 0;
    my $chunk_state = "size";
    my $chunk_left = 0;
    my $feed_wire = sub {
      my ($wire) = @_;
      return 1 if length($wire) == 0;
      if (!$is_chunked) {
        return $emit_body->($wire);
      }
      $cbuf .= $wire;
      while (!$chunk_done) {
        if ($chunk_state eq "data") {
          last unless length($cbuf);
          my $take = length($cbuf) < $chunk_left ? length($cbuf) : $chunk_left;
          my $payload = substr($cbuf, 0, $take, "");
          return 0 unless $emit_body->($payload);
          $chunk_left -= $take;
          $chunk_state = "crlf" if $chunk_left == 0;
          next;
        }
        if ($chunk_state eq "crlf") {
          last if length($cbuf) < 2;
          if (substr($cbuf, 0, 2, "") ne "\r\n") {
            $fail_reason = "bad_chunk_crlf";
            return 0;
          }
          $chunk_state = "size";
          next;
        }
        my $le = index($cbuf, "\r\n");
        last if $le < 0;
        my $line = substr($cbuf, 0, $le + 2, "");
        substr($line, -2, 2, "");
        if ($chunk_state eq "trailers") {
          $chunk_done = 1 if $line eq "";
          next;
        }
        $line =~ s/;.*$//;
        $line =~ s/^\s+|\s+$//g;
        if ($line !~ /^[0-9A-Fa-f]+$/) {
          $fail_reason = "bad_chunk_hdr";
          return 0;
        }
        $chunk_left = hex($line);
        $chunk_state = $chunk_left == 0 ? "trailers" : "data";
      }
      return 1;
    };

    if (length($body_init) > 0) {
      if (!$feed_wire->($body_init)) {
        $reap_child->();
        return (0, $fail_reason || "init_body_err", "");
      }
    }

    my $eof = 0;
    while (!$eof && !$chunk_done && !(defined($exp_len) && !$is_chunked && $sz >= $exp_len)) {
      my $wait_s = 0.025;
      if (!defined($first_body_t)) {
        my $left = $ttfb_deadline - mono_now();
        if ($left <= 0) {
          $reap_child->();
          return (0, "ttfb_timeout", "");
        }
        $wait_s = deadline_wait($left);
      } elsif (@hist == 1 && $sz > $hist[0][1]) {
        $wait_s = 0.0;
      } elsif (@hist) {
        my $anc = (@hist > 1 && ($sz - $hist[1][1]) < ($cur_bps * $cur_win)) ? $hist[1] : $hist[0];
        my $wrem = $cur_win - (mono_now() - $anc->[0]);
        if ($wrem <= 0.220 && ($sz - $anc->[1]) < ($cur_bps * $cur_win)) {
          $wait_s = deadline_wait($wrem > 0.001 ? $wrem : 0.001);
        } elsif (!$sha_loaded && @hist > 1 && $wrem > 0.60) {
          $wait_s = 0.002;
        }
      }
      my $rin = "";
      vec($rin, $fn, 1) = 1;
      my $nf = select(my $rout = $rin, undef, undef, $wait_s);
      if ($nf && $nf > 0 && vec($rout, $fn, 1)) {
        for (my $drain_i = 0; $drain_i < 16; $drain_i++) {
          my $n = sysread($sock, my $rbuf, 524288);
          if (defined($n) && $n > 0) {
            if (!$feed_wire->($rbuf)) {
              $reap_child->();
              return (0, $fail_reason || "body_err", "");
            }
            last if $chunk_done || (defined($exp_len) && !$is_chunked && $sz >= $exp_len);
            my $rpeek = select(my $rp = $rin, undef, undef, 0);
            last unless ($rpeek && $rpeek > 0 && vec($rp, $fn, 1));
          } elsif (defined($n) && $n == 0) {
            $eof = 1;
            last;
          } elsif ($! == EINTR) {
            next;
          } elsif ($! == EAGAIN || $! == EWOULDBLOCK) {
            last;
          } else {
            $reap_child->();
            return (0, "sock_read_err", "");
          }
        }
      } elsif (!$sha_loaded && defined($first_body_t) && @hist > 1 && ($cur_win - (mono_now() - $hist[0][0])) > 0.55) {
        $preload_sha->();
      }
      last if $eof || $chunk_done || (defined($exp_len) && !$is_chunked && $sz >= $exp_len);
      my $now = mono_now();
      if (!defined($first_body_t)) {
        if ($now >= $ttfb_deadline) {
          $reap_child->();
          return (0, "ttfb_timeout", "");
        }
      } elsif (($now - $last_hist_t) >= 0.010 || (@hist == 1 && $sz > $hist[0][1])) {
        $last_hist_t = $now;
        if (@hist == 1 && $sz > $hist[0][1] && !$is_mirror && $burst_end_obs < 0) {
          $burst_end_obs = $now - $T_BOOT;
        }
        push @hist, [$now, $sz];
        while (@hist > 1 && ($now - $hist[1][0]) >= $cur_win) {
          shift @hist;
        }
        my $dt = $now - $hist[0][0];
        if ($dt >= $cur_win && ($sz - $hist[0][1]) < ($cur_bps * $dt)) {
          $reap_child->();
          return (0, "slow_window", "");
        }
      }
    }

    $reap_child->();
    if ($is_chunked && !$chunk_done) {
      return (0, "incomplete_chunked", "");
    }
    if (!$is_chunked && defined($exp_len) && $sz != $exp_len) {
      return (0, "incomplete_len", "");
    }
    if (defined($first_body_t) && $sz > 0) {
      my $hex = $compute_file_sha256->();
      $last_done_obs = mono_now() - $t_start;
      return (1, "ok", $hex);
    }
    return (0, "empty_body", "");
  }
  return (0, "too_many_redirects", "");
};

my ($ok1, $why1, $hex1) = $transfer_url->($primary_url, 0, $t_start);
if ($ok1) {
  $write_sha_and_finish->($hex1, undef, 0.0);
}

my $t_decision = mono_now() - $t_start;
print STDOUT "⚠️  GitHub 官方源连接受限或响应过慢，自动切换至 CNB 国内镜像源继续下载...\n";
STDOUT->flush();

my ($ok2, $why2, $hex2) = $transfer_url->($mirror_url, 1, mono_now());
if ($ok2) {
  $write_sha_and_finish->($hex2, $why1, $t_decision);
}
$cleanup_and_exit->(1);
' -- "${primary_url}" "${mirror_url}" "${out_file}" "${expected_sha}" "${app_bundle_arg}" "${ipc_dir_arg}" "${ttfb_limit_sec}" "${window_sec}" "${min_bps}"
    )" || dl_rc="${?}"
    exec 4>&-
    if [[ "${dl_rc}" -eq 0 ]]; then
      OWNED_TMP_PKG="${out_file}"
    fi
    if [[ "${dl_rc}" -eq 0 && -n "${dl_meta_out}" ]]; then
      local _nl="
"
      DOWNLOADED_PKG_SHA256="${dl_meta_out%%"${_nl}"*}"
      local _dl_rest="${dl_meta_out#*"${_nl}"}"
      PRECOMPUTED_BUNDLE_META_PAIR="${_dl_rest%%"${_nl}"*}"
      _dl_rest="${_dl_rest#*"${_nl}"}"
      PRECOMPUTED_IPC_DIR_STAT="${_dl_rest%%"${_nl}"*}"
    fi
    return "${dl_rc}"
  fi

  ensure_exclusive_tmp_pkg
  out_file="${TMP_PKG}"
  if ! LC_ALL=C curl -fL -sS --noproxy "127.0.0.1,localhost" --connect-timeout 3 --speed-time 2 --speed-limit 102400 --max-time 600 "${primary_url}" -o "${out_file}"; then
    echo "⚠️  GitHub 官方源连接受限或响应过慢，自动切换至 CNB 国内镜像源继续下载..."
    : > "${out_file}"
    LC_ALL=C curl -fL -sS --noproxy "127.0.0.1,localhost" --connect-timeout 8 --speed-time 10 --speed-limit 16384 --max-time 600 "${mirror_url}" -o "${out_file}"
  fi
}

echo "⬇️  正在下载 ARMUX-Safe-__DISPLAY_VER__ ..."
if [[ -n "${ARMUX_INSTALL_PKG_URL_OVERRIDE:-}" && -z "${ARMUX_INSTALL_MIRROR_PKG_URL_OVERRIDE:-}" ]]; then
  ensure_exclusive_tmp_pkg
  curl -fL -sS "${PKG_URL}" -o "${TMP_PKG}"
else
  download_with_speed_guarded_mirror "${PKG_URL}" "${MIRROR_PKG_URL}" "${TMP_PKG}" "${EXPECTED_PKG_SHA256}" "${APP_BUNDLE}" "${EARLY_IPC_DIR}"
fi

if [[ -x "/usr/bin/openssl" ]]; then
  if [[ -n "${DOWNLOADED_PKG_SHA256:-}" ]]; then
    ACTUAL_PKG_SHA256="${DOWNLOADED_PKG_SHA256}"
  else
    RAW_PKG_DGST="$(LC_ALL=C /usr/bin/openssl dgst -sha256 "${TMP_PKG}")"
    ACTUAL_PKG_SHA256="${RAW_PKG_DGST##*= }"
    ACTUAL_PKG_SHA256="${ACTUAL_PKG_SHA256//[[:space:]]/}"
  fi
elif command -v sha256sum >/dev/null 2>&1; then
  RAW_PKG_SHA256SUM="$(LC_ALL=C sha256sum "${TMP_PKG}")"
  ACTUAL_PKG_SHA256="${RAW_PKG_SHA256SUM%% *}"
elif command -v shasum >/dev/null 2>&1; then
  RAW_PKG_SHASUM="$(LC_ALL=C shasum -a 256 "${TMP_PKG}")"
  ACTUAL_PKG_SHA256="${RAW_PKG_SHASUM%% *}"
else
  RAW_PKG_OPENSSL="$(LC_ALL=C openssl dgst -sha256 "${TMP_PKG}")"
  ACTUAL_PKG_SHA256="${RAW_PKG_OPENSSL##*= }"
  ACTUAL_PKG_SHA256="${ACTUAL_PKG_SHA256//[[:space:]]/}"
fi
if [[ "${ACTUAL_PKG_SHA256}" =~ [A-F] ]]; then
  ACTUAL_PKG_SHA256="$(printf '%s' "${ACTUAL_PKG_SHA256}" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
fi
if [[ "${ACTUAL_PKG_SHA256}" != "${EXPECTED_PKG_SHA256}" ]]; then
  echo "❌ 安装包 SHA-256 校验未通过（实际: ${ACTUAL_PKG_SHA256}，预期: ${EXPECTED_PKG_SHA256}），已拒绝触碰本机进程！" >&2
  exit 1
fi

if [[ "${ARMUX_SKIP_PKGUTIL_CHECK:-0}" != "1" ]] && command -v pkgutil >/dev/null 2>&1; then
  LC_ALL=C pkgutil --payload-files "${TMP_PKG}" >/dev/null
fi
if command -v xattr >/dev/null 2>&1 && [[ "${ARMUX_INSTALL_DRY_RUN:-0}" != "1" ]]; then
  LC_ALL=C xattr -d com.apple.quarantine "${TMP_PKG}" 2>/dev/null || true
fi

HOST_OS="Linux"
if [[ -d "/System/Library/Frameworks" ]]; then
  HOST_OS="Darwin"
fi
FAST_PYTHON3=""
resolve_fast_python3() {
  [[ -n "${FAST_PYTHON3}" ]] && return 0
  local _py_cand=""
  for _py_cand in \
    "/Library/Developer/CommandLineTools/usr/bin/python3" \
    "/Applications/Xcode.app/Contents/Developer/usr/bin/python3" \
    "/usr/bin/python3"; do
    if [[ -x "${_py_cand}" ]]; then
      FAST_PYTHON3="${_py_cand}"
      return 0
    fi
  done
  FAST_PYTHON3="$(command -v python3 2>/dev/null || true)"
}
if [[ ! -x "/usr/bin/perl" && ! -x "/usr/bin/plutil" ]]; then
  resolve_fast_python3
fi

CUR_UID="${EUID:-$(id -u)}"
if [[ "${CUR_UID}" == "0" ]]; then
  if [[ "${HOST_OS}" == "Darwin" ]]; then
    TARGET_UID="$(LC_ALL=C stat -f '%u' /dev/console 2>/dev/null || true)"
  else
    TARGET_UID="${SUDO_UID:-0}"
  fi
  if [[ -z "${TARGET_UID}" || "${TARGET_UID}" == "0" ]]; then
    echo "❌ 未检测到已登录的桌面用户会话（UID=0），已拒绝盲装！" >&2
    exit 1
  fi
  if [[ "${HOST_OS}" == "Darwin" ]]; then
    TARGET_USER="$(id -un "${TARGET_UID}")"
    TARGET_HOME="$(LC_ALL=C dscl . -read "/Users/${TARGET_USER}" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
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
BUNDLE_HAS_STATUS_JSON="0"
if [[ -e "${APP_BUNDLE}" ]]; then
  if [[ -L "${APP_BUNDLE}" ]]; then
    echo "❌ 检测到异常符号链接应用包: ${APP_BUNDLE}，已中止安装！" >&2
    exit 1
  fi
  INFO_PLIST="${APP_BUNDLE}/Contents/Info.plist"
  if [[ ! -f "${INFO_PLIST}" || -L "${INFO_PLIST}" ]]; then
    echo "❌ 现有应用缺少有效 Info.plist: ${INFO_PLIST}，已中止安装！" >&2
    exit 1
  fi
  for bin_rel in "Contents/MacOS/ARMuxSafe" "Contents/MacOS/pockethud-voice-bridge"; do
    if [[ -L "${APP_BUNDLE}/${bin_rel}" ]]; then
      echo "❌ 检测到异常符号链接可执行文件: ${APP_BUNDLE}/${bin_rel}，已中止安装！" >&2
      exit 1
    fi
  done
  BUNDLE_ID=""
  BUNDLE_META_PAIR=""
  APP_MAIN_BIN="${APP_BUNDLE}/Contents/MacOS/ARMuxSafe"
  run_python_plist_meta() {
    "${1}" -c '
import os, plistlib, re, sys
with open(sys.argv[1], "rb") as f:
    pl = plistlib.load(f)
if not isinstance(pl, dict):
    sys.exit(1)
bid = pl.get("CFBundleIdentifier", "")
bver = pl.get("CFBundleVersion", "")
if not isinstance(bid, str) or isinstance(bver, bool) or not isinstance(bver, (str, int)):
    sys.exit(1)
bid_s = bid.strip()
bver_s = str(bver).strip()
if not bid_s or "\n" in bid or "|" in bid or not re.fullmatch(r"[0-9]+", bver_s):
    sys.exit(1)
has_st = "0"
bp = sys.argv[2]
if os.path.isfile(bp) and not os.path.islink(bp):
    with open(bp, "rb") as bf:
        if b"--status-json" in bf.read():
            has_st = "1"
sys.stdout.write(f"{bid_s}|{bver_s}|{has_st}")
' "${INFO_PLIST}" "${APP_MAIN_BIN}" 2>/dev/null || true
  }
  if [[ -n "${FAST_PYTHON3:-}" ]]; then
    BUNDLE_META_PAIR="$(run_python_plist_meta "${FAST_PYTHON3}")"
  elif [[ -n "${PRECOMPUTED_BUNDLE_META_PAIR:-}" ]]; then
    BUNDLE_META_PAIR="${PRECOMPUTED_BUNDLE_META_PAIR}"
  else
    PERL_META_BIN=""
    for _pm_cand in "/usr/bin/perl5.34" "/usr/bin/perl5.30" "/usr/bin/perl"; do
      if [[ -x "${_pm_cand}" ]]; then
        PERL_META_BIN="${_pm_cand}"
        break
      fi
    done
    if [[ -z "${PERL_META_BIN}" ]]; then
      PERL_META_BIN="$(command -v perl 2>/dev/null || true)"
    fi
    if [[ -n "${PERL_META_BIN}" ]]; then
      BUNDLE_META_PAIR="$(LC_ALL=C LANG=C "${PERL_META_BIN}" -e '
my ($pl_path, $bin_path) = @ARGV;
open(my $fh, "<", $pl_path) or exit(1);
binmode($fh);
local $/ = undef;
my $raw = <$fh>;
close($fh);
exit(1) unless defined($raw) && length($raw) >= 8;

my %top = ();

if (substr($raw, 0, 8) eq "bplist00") {
  my $len = length($raw);
  exit(1) if $len < 40;
  my $tr = substr($raw, $len - 32, 32);
  my $off_sz = ord(substr($tr, 6, 1));
  my $ref_sz = ord(substr($tr, 7, 1));
  exit(1) unless ($off_sz == 1 || $off_sz == 2 || $off_sz == 4 || $off_sz == 8);
  exit(1) unless ($ref_sz == 1 || $ref_sz == 2 || $ref_sz == 4 || $ref_sz == 8);
  sub rd_be {
    my ($buf, $pos, $n) = @_;
    exit(1) if $pos < 0 || $n < 1 || ($pos + $n) > length($buf);
    my $v = 0;
    for (my $i = 0; $i < $n; $i++) {
      $v = ($v * 256) + ord(substr($buf, $pos + $i, 1));
    }
    return $v;
  }
  my $num_objs = rd_be($tr, 8, 8);
  my $top_obj  = rd_be($tr, 16, 8);
  my $off_tbl  = rd_be($tr, 24, 8);
  exit(1) if $num_objs < 1 || $num_objs > 65536 || $top_obj >= $num_objs;
  exit(1) if $off_tbl < 8 || ($off_tbl + ($num_objs * $off_sz)) != ($len - 32);
  my @offs = ();
  for (my $i = 0; $i < $num_objs; $i++) {
    my $o = rd_be($raw, $off_tbl + ($i * $off_sz), $off_sz);
    exit(1) if $o < 8 || $o >= $off_tbl;
    push @offs, $o;
  }
  my $rd_cnt = sub {
    my ($p, $lo) = @_;
    return ($lo, $p) if $lo != 15;
    exit(1) if $p >= $off_tbl;
    my $ib = ord(substr($raw, $p, 1));
    exit(1) if (($ib >> 4) & 0x0f) != 1;
    my $isz = 1 << ($ib & 0x0f);
    exit(1) if $isz < 1 || $isz > 8 || ($p + 1 + $isz) > $off_tbl;
    return (rd_be($raw, $p + 1, $isz), $p + 1 + $isz);
  };
  my $dec_scalar = sub {
    my ($idx) = @_;
    exit(1) if $idx < 0 || $idx >= $num_objs;
    my $p = $offs[$idx];
    my $m = ord(substr($raw, $p, 1));
    my $hi = ($m >> 4) & 0x0f;
    my $lo = $m & 0x0f;
    $p++;
    if ($hi == 0) {
      return ["bool", "false"] if $lo == 8;
      return ["bool", "true"]  if $lo == 9;
      return ["null", ""];
    } elsif ($hi == 1) {
      my $isz = 1 << $lo;
      exit(1) if $isz < 1 || $isz > 8 || ($p + $isz) > $off_tbl;
      if ($isz == 8 && (ord(substr($raw, $p, 1)) & 0x80)) {
        return ["integer", "-1"];
      }
      my $iv = rd_be($raw, $p, $isz);
      return ["integer", sprintf("%.0f", $iv)];
    } elsif ($hi == 5) {
      my ($cnt, $np) = $rd_cnt->($p, $lo);
      exit(1) if ($np + $cnt) > $off_tbl;
      return ["string", substr($raw, $np, $cnt)];
    } elsif ($hi == 6) {
      my ($cnt, $np) = $rd_cnt->($p, $lo);
      my $blen = $cnt * 2;
      exit(1) if ($np + $blen) > $off_tbl;
      require Encode;
      my $u = Encode::decode("UTF-16BE", substr($raw, $np, $blen));
      return ["string", Encode::encode("UTF-8", $u)];
    }
    return ["other", ""];
  };
  my $tp = $offs[$top_obj];
  my $tm = ord(substr($raw, $tp, 1));
  exit(1) if (($tm >> 4) & 0x0f) != 13;
  my ($dcnt, $dp) = $rd_cnt->($tp + 1, $tm & 0x0f);
  exit(1) if ($dp + ($dcnt * 2 * $ref_sz)) > $off_tbl;
  for (my $i = 0; $i < $dcnt; $i++) {
    my $kref = rd_be($raw, $dp + ($i * $ref_sz), $ref_sz);
    my $vref = rd_be($raw, $dp + (($dcnt + $i) * $ref_sz), $ref_sz);
    my $kv = $dec_scalar->($kref);
    exit(1) unless $kv->[0] eq "string";
    $top{$kv->[1]} = $dec_scalar->($vref);
  }
} else {
  if (substr($raw, 0, 2) eq "\xFE\xFF") {
    exit(1) if (length($raw) % 2) != 0;
    require Encode;
    $raw = Encode::encode("UTF-8", Encode::decode("UTF-16BE", substr($raw, 2)));
  } elsif (substr($raw, 0, 2) eq "\xFF\xFE") {
    exit(1) if (length($raw) % 2) != 0;
    require Encode;
    $raw = Encode::encode("UTF-8", Encode::decode("UTF-16LE", substr($raw, 2)));
  } elsif ($raw =~ /^\x00</) {
    exit(1) if (length($raw) % 2) != 0;
    require Encode;
    $raw = Encode::encode("UTF-8", Encode::decode("UTF-16BE", $raw));
  } elsif ($raw =~ /^<\x00/) {
    exit(1) if (length($raw) % 2) != 0;
    require Encode;
    $raw = Encode::encode("UTF-8", Encode::decode("UTF-16LE", $raw));
  }

  sub unesc {
    my ($s) = @_;
    $s =~ s/&#x([0-9A-Fa-f]+);/chr(hex($1))/ge;
    $s =~ s/&#([0-9]+);/chr(int($1))/ge;
    $s =~ s/&quot;/"/g;
    $s =~ s/&apos;/\x27/g;
    $s =~ s/&lt;/</g;
    $s =~ s/&gt;/>/g;
    $s =~ s/&amp;/&/g;
    return $s;
  }

  $raw =~ s/^\xEF\xBB\xBF//;
  $raw =~ s/<!--.*?-->//gs;
  $raw =~ s/<\?.*?\?>//gs;
  $raw =~ s/<!DOCTYPE\b[^>\[]*(?:\[[^\]]*\])?\s*>//gis;
  $raw =~ s/<!\[CDATA\[(.*?)\]\]>/
    my $c = $1;
    $c =~ s,&,&amp;,g;
    $c =~ s,<,&lt;,g;
    $c =~ s,>,&gt;,g;
    $c
  /gse;

  pos($raw) = 0;
  $raw =~ /\G\s*<plist(?:\s[^>]*)?>\s*/gc or exit(1);
  if ($raw =~ /\G<dict\s*\/>/gc) {
    exit(1);
  }
  $raw =~ /\G<dict(?:\s[^>]*)?>/gc or exit(1);

  sub skip_nested {
    my ($open_tag, $rref) = @_;
    my @st = ($open_tag);
    while (@st) {
      if ($$rref =~ /\G[^<]+/gc) {
        next;
      }
      if ($$rref =~ /\G<([A-Za-z0-9_:-]+)(?:\s[^>]*)?\/>/gc) {
        next;
      }
      if ($$rref =~ /\G<\/([A-Za-z0-9_:-]+)\s*>/gc) {
        my $ct = $1;
        my $exp = pop @st;
        exit(1) if !defined($exp) || $ct ne $exp;
        next;
      }
      if ($$rref =~ /\G<([A-Za-z0-9_:-]+)(?:\s[^>]*)?>/gc) {
        push @st, $1;
        next;
      }
      exit(1);
    }
  }

  while (1) {
    $raw =~ /\G\s*/gc;
    last if $raw =~ /\G<\/dict\s*>/gc;
    $raw =~ /\G<key(?:\s[^>]*)?>([^<]*)<\/key\s*>\s*/gc or exit(1);
    my $k = unesc($1);
    if ($raw =~ /\G<([A-Za-z0-9_:-]+)\s*(?:\s[^>]*)?\/>/gc) {
      my $st = $1;
      if ($st eq "string") {
        $top{$k} = ["string", ""];
      } elsif ($st eq "true" || $st eq "false") {
        $top{$k} = ["bool", $st];
      } elsif ($st =~ /^(?:dict|array|data)$/) {
        $top{$k} = [$st, ""];
      } else {
        exit(1);
      }
    } elsif ($raw =~ /\G<([A-Za-z0-9_:-]+)(?:\s[^>]*)?>/gc) {
      my $vt = $1;
      if ($vt eq "dict" || $vt eq "array") {
        skip_nested($vt, \$raw);
        $top{$k} = [$vt, ""];
      } elsif ($vt eq "true" || $vt eq "false") {
        $raw =~ /\G\s*<\/\Q$vt\E\s*>/gc or exit(1);
        $top{$k} = ["bool", $vt];
      } elsif ($vt =~ /^(?:string|integer|real|data|date)$/) {
        $raw =~ /\G([^<]*)<\/\Q$vt\E\s*>/gc or exit(1);
        $top{$k} = [$vt, unesc($1)];
      } else {
        exit(1);
      }
    } else {
      exit(1);
    }
  }
  $raw =~ /\G\s*<\/plist\s*>\s*\z/gc or exit(1);
}

exit(1) unless exists($top{"CFBundleIdentifier"}) && exists($top{"CFBundleVersion"});
my ($id_t, $id_v) = @{$top{"CFBundleIdentifier"}};
my ($ver_t, $ver_v) = @{$top{"CFBundleVersion"}};
exit(1) unless $id_t eq "string" && ($ver_t eq "string" || $ver_t eq "integer");
$id_v =~ s/^\s+|\s+$//g;
$ver_v =~ s/^\s+|\s+$//g;
exit(1) if $id_v eq "" || $id_v =~ /[\n|]/ || $ver_v !~ /^[0-9]+$/;

my $has_st = 0;
if (defined($bin_path) && !-l $bin_path && -f $bin_path) {
  if (open(my $bfh, "<", $bin_path)) {
    binmode($bfh);
    my $bdata = <$bfh>;
    close($bfh);
    if (defined($bdata) && index($bdata, "--status-json") >= 0) {
      $has_st = 1;
    }
  }
}
print STDOUT "${id_v}|${ver_v}|${has_st}";
' "${INFO_PLIST}" "${APP_MAIN_BIN}" 2>/dev/null || true)"
    fi
    if [[ -z "${BUNDLE_META_PAIR}" ]] && declare -F resolve_fast_python3 >/dev/null 2>&1; then
      resolve_fast_python3
      if [[ -n "${FAST_PYTHON3:-}" ]]; then
        BUNDLE_META_PAIR="$(run_python_plist_meta "${FAST_PYTHON3}")"
      fi
    fi
  fi
  # Match the entire record before consuming the numeric build and status flag.
  BUNDLE_META_PATTERN='^([^|]+)[|]([0-9]+)[|]([01])$'
  if [[ "${BUNDLE_META_PAIR}" =~ ${BUNDLE_META_PATTERN} ]]; then
    BUNDLE_ID="${BASH_REMATCH[1]}"
    BUNDLE_VERSION_RAW="${BASH_REMATCH[2]}"
    BUNDLE_HAS_STATUS_JSON="${BASH_REMATCH[3]}"
  else
    echo "❌ 无法结构化解析现有应用 Info.plist 的 CFBundleIdentifier 或纯数字 CFBundleVersion（${INFO_PLIST}），已中止安装！" >&2
    exit 1
  fi
  if [[ "${BUNDLE_ID}" != "com.pockethud.voice.macos" && "${BUNDLE_ID}" != "com.pockethud.voice" && "${BUNDLE_ID}" != "com.pockethud.voice.mac" ]]; then
    echo "❌ 现有应用 CFBundleIdentifier 校验不匹配（${BUNDLE_ID:-unknown}），已拒绝停止未知进程！" >&2
    exit 1
  fi
fi

STATE_ROOT_DIR="${ARMUX_STATE_DIR_OVERRIDE:-${TARGET_HOME}/.pockethud-voice}"
IPC_RUN_DIR="${ARMUX_IPC_RUN_DIR_OVERRIDE:-${STATE_ROOT_DIR}/run}"
SAW_IPC_STATUS_JSON=0

if [[ -e "${APP_BUNDLE}" && -x "${APP_BUNDLE}/Contents/MacOS/ARMuxSafe" && "${BUNDLE_VERSION_RAW}" =~ ^[0-9]+$ && "${BUNDLE_VERSION_RAW}" -ge 10704902 ]]; then
  if [[ "${BUNDLE_HAS_STATUS_JSON}" == "1" ]]; then
    # The status query may span a restart or a change in the run directory.
    PRECOMPUTED_IPC_DIR_STAT=""
    resolve_fast_python3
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
  if [[ -n "${PRECOMPUTED_IPC_DIR_STAT:-}" && "${IPC_RUN_DIR}" == "${EARLY_IPC_DIR:-}" ]]; then
    DIR_STAT="${PRECOMPUTED_IPC_DIR_STAT}"
  elif [[ "${HOST_OS}" == "Darwin" ]]; then
    DIR_STAT="$(LC_ALL=C stat -f '%u:%Lp' "${IPC_RUN_DIR}")"
  else
    DIR_STAT="$(LC_ALL=C stat -c '%u:%a' "${IPC_RUN_DIR}")"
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
    RAW_STATUS_JSON=""
    IFS= read -r -d '' RAW_STATUS_JSON < "${status_json}" || true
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
