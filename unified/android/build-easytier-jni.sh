#!/usr/bin/env bash
set -euo pipefail

# Build self-contained libeasytier_android_jni.so (arm64-v8a, 16KB page-aligned)
# from official EasyTier v2.6.4 source and verify JNI exports.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_SO="${1:?Usage: build-easytier-jni.sh <output-path/libeasytier_android_jni.so>}"
EASYTIER_TAG="${EASYTIER_TAG:-v2.6.4}"
WORK_DIR="${EASYTIER_WORK_DIR:-$(mktemp -d)}"

echo "[PocketHUD] Checking EasyTier ${EASYTIER_TAG} official APK first..."
APK_TMP="$(mktemp -d)"
if curl -fsSL -L "https://github.com/EasyTier/EasyTier/releases/download/${EASYTIER_TAG}/app-arm64-release.apk" -o "${APK_TMP}/et.apk" 2>/dev/null; then
  echo "[PocketHUD] Inspecting .so entries inside EasyTier ${EASYTIER_TAG} app-arm64-release.apk:"
  unzip -l "${APK_TMP}/et.apk" | grep -E '\.so$' || true
  if unzip -l "${APK_TMP}/et.apk" | grep -q "lib/arm64-v8a/libeasytier_android_jni.so"; then
    unzip -o "${APK_TMP}/et.apk" "lib/arm64-v8a/libeasytier_android_jni.so" -d "${APK_TMP}" >/dev/null
    if readelf -Ws "${APK_TMP}/lib/arm64-v8a/libeasytier_android_jni.so" | grep -q "Java_com_easytier_jni_EasyTierJNI_setTunFd"; then
      mkdir -p "$(dirname "${OUT_SO}")"
      cp "${APK_TMP}/lib/arm64-v8a/libeasytier_android_jni.so" "${OUT_SO}"
      echo "[PocketHUD] Extracted verified libeasytier_android_jni.so from official APK."
      rm -rf "${APK_TMP}"
      exit 0
    fi
  fi
fi
rm -rf "${APK_TMP}"

echo "[PocketHUD] Official APK uses Tauri IPC (libapp_lib.so); building self-contained libeasytier_android_jni.so from EasyTier ${EASYTIER_TAG}..."

if [[ ! -d "${WORK_DIR}/EasyTier/.git" ]]; then
  git clone --depth 1 --branch "${EASYTIER_TAG}" https://github.com/EasyTier/EasyTier.git "${WORK_DIR}/EasyTier"
fi

cp "${SCRIPT_DIR}/easytier-jni/Cargo.toml" "${WORK_DIR}/EasyTier/easytier-contrib/easytier-android-jni/Cargo.toml"
cp "${SCRIPT_DIR}/easytier-jni/lib.rs" "${WORK_DIR}/EasyTier/easytier-contrib/easytier-android-jni/src/lib.rs"

if ! command -v cargo-ndk >/dev/null 2>&1; then
  echo "[PocketHUD] Installing prebuilt cargo-ndk..."
  CARGO_BIN="${HOME}/.cargo/bin"
  mkdir -p "${CARGO_BIN}"
  curl -fsSL -L "https://github.com/bbqsrc/cargo-ndk/releases/download/v3.5.4/cargo-ndk-x86_64-unknown-linux-musl.tar.gz" \
    | tar -xz -C "${CARGO_BIN}" cargo-ndk
  chmod +x "${CARGO_BIN}/cargo-ndk"
  export PATH="${CARGO_BIN}:${PATH}"
fi

# Ensure 16KB page-size alignment required by Android 15+ (compileSdk 37)
export RUSTFLAGS="${RUSTFLAGS:-} -C link-arg=-Wl,-z,max-page-size=16384"

pushd "${WORK_DIR}/EasyTier" >/dev/null
cargo ndk -t arm64-v8a -p easytier-android-jni build --release
popd >/dev/null

BUILT_SO="${WORK_DIR}/EasyTier/target/aarch64-linux-android/release/libeasytier_android_jni.so"
if [[ ! -f "${BUILT_SO}" ]]; then
  echo "[ERROR] Expected ${BUILT_SO} was not produced!" >&2
  exit 1
fi

echo "[PocketHUD] Verifying exported JNI symbols in libeasytier_android_jni.so..."
for sym in \
  Java_com_easytier_jni_EasyTierJNI_setTunFd \
  Java_com_easytier_jni_EasyTierJNI_parseConfig \
  Java_com_easytier_jni_EasyTierJNI_runNetworkInstance \
  Java_com_easytier_jni_EasyTierJNI_retainNetworkInstance \
  Java_com_easytier_jni_EasyTierJNI_collectNetworkInfos \
  Java_com_easytier_jni_EasyTierJNI_getLastError; do
  if ! readelf -Ws "${BUILT_SO}" | grep -q "${sym}"; then
    echo "[ERROR] Missing JNI symbol: ${sym}" >&2
    exit 1
  fi
  echo "  ✓ ${sym}"
done

mkdir -p "$(dirname "${OUT_SO}")"
cp "${BUILT_SO}" "${OUT_SO}"
ls -lh "${OUT_SO}"
