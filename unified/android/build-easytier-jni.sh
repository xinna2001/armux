#!/usr/bin/env bash
set -euo pipefail

# Build self-contained libeasytier_android_jni.so (arm64-v8a, API 24+, 16KB page-aligned)
# directly using Android NDK LLVM toolchain (zero cargo-ndk external binary dependency)
# from official EasyTier v2.6.4 source and verify JNI exports.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_SO="${1:?Usage: build-easytier-jni.sh <output-path/libeasytier_android_jni.so>}"
EASYTIER_TAG="${EASYTIER_TAG:-v2.6.4}"
WORK_DIR="${EASYTIER_WORK_DIR:-$(mktemp -d)}"
NDK_DIR="${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}"

if [[ -z "${NDK_DIR}" || ! -d "${NDK_DIR}" ]]; then
  echo "[ERROR] ANDROID_NDK_HOME is not set or directory does not exist: '${NDK_DIR}'" >&2
  exit 1
fi

HOST_TAG="linux-x86_64"
if [[ "$(uname -s)" == "Darwin" ]]; then
  HOST_TAG="darwin-x86_64"
fi
TOOLCHAIN="${NDK_DIR}/toolchains/llvm/prebuilt/${HOST_TAG}/bin"
if [[ ! -x "${TOOLCHAIN}/aarch64-linux-android24-clang" ]]; then
  echo "[ERROR] Missing NDK clang wrapper at ${TOOLCHAIN}/aarch64-linux-android24-clang" >&2
  ls -la "${TOOLCHAIN}" || true
  exit 1
fi

echo "[PocketHUD] Building self-contained libeasytier_android_jni.so from EasyTier ${EASYTIER_TAG}..."

if [[ ! -d "${WORK_DIR}/EasyTier/.git" ]]; then
  if [[ -d "${WORK_DIR}/EasyTier/target" ]]; then
    mv "${WORK_DIR}/EasyTier/target" "${WORK_DIR}/cached_target"
  fi
  rm -rf "${WORK_DIR}/EasyTier"
  git clone --depth 1 --branch "${EASYTIER_TAG}" https://github.com/EasyTier/EasyTier.git "${WORK_DIR}/EasyTier"
  if [[ -d "${WORK_DIR}/cached_target" ]]; then
    mv "${WORK_DIR}/cached_target" "${WORK_DIR}/EasyTier/target"
  fi
fi

cp "${SCRIPT_DIR}/easytier-jni/Cargo.toml" "${WORK_DIR}/EasyTier/easytier-contrib/easytier-android-jni/Cargo.toml"
cp "${SCRIPT_DIR}/easytier-jni/lib.rs" "${WORK_DIR}/EasyTier/easytier-contrib/easytier-android-jni/src/lib.rs"

export PATH="${TOOLCHAIN}:${PATH}"
export CC_aarch64_linux_android="${TOOLCHAIN}/aarch64-linux-android24-clang"
export CXX_aarch64_linux_android="${TOOLCHAIN}/aarch64-linux-android24-clang++"
export AR_aarch64_linux_android="${TOOLCHAIN}/llvm-ar"
export RANLIB_aarch64_linux_android="${TOOLCHAIN}/llvm-ranlib"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="${TOOLCHAIN}/aarch64-linux-android24-clang"

# NDK r23+ replaced libgcc.a with libunwind.a; provide linker shim for Rust cdylib
LIBGCC_SHIM_DIR="${WORK_DIR}/ndk-libgcc-shim"
mkdir -p "${LIBGCC_SHIM_DIR}"
echo "INPUT(-lunwind)" > "${LIBGCC_SHIM_DIR}/libgcc.a"

# Ensure 16KB page-size alignment required by Android 15+ (compileSdk 37)
export CARGO_TERM_COLOR=never
export RUSTFLAGS="${RUSTFLAGS:-} -L ${LIBGCC_SHIM_DIR} -C link-arg=-Wl,-z,max-page-size=16384"

pushd "${WORK_DIR}/EasyTier" >/dev/null
rustup target add aarch64-linux-android
cargo build --target aarch64-linux-android -p easytier-android-jni --release
popd >/dev/null

BUILT_SO="${WORK_DIR}/EasyTier/target/aarch64-linux-android/release/libeasytier_android_jni.so"
if [[ ! -f "${BUILT_SO}" ]]; then
  echo "[ERROR] Expected ${BUILT_SO} was not produced!" >&2
  exit 1
fi

echo "[PocketHUD] Verifying exported JNI symbols in libeasytier_android_jni.so..."
DYN_SYMS="$(readelf --dyn-syms --wide "${BUILT_SO}")"
for sym in \
  Java_com_easytier_jni_EasyTierJNI_setTunFd \
  Java_com_easytier_jni_EasyTierJNI_parseConfig \
  Java_com_easytier_jni_EasyTierJNI_runNetworkInstance \
  Java_com_easytier_jni_EasyTierJNI_retainNetworkInstance \
  Java_com_easytier_jni_EasyTierJNI_collectNetworkInfos \
  Java_com_easytier_jni_EasyTierJNI_getLastError; do
  if ! grep -Fq "${sym}" <<< "${DYN_SYMS}"; then
    echo "[ERROR] Missing JNI symbol: ${sym}" >&2
    echo "${DYN_SYMS}" | grep -i "Java_" || true
    exit 1
  fi
  echo "  ✓ ${sym}"
done

mkdir -p "$(dirname "${OUT_SO}")"
cp "${BUILT_SO}" "${OUT_SO}"
ls -lh "${OUT_SO}"
