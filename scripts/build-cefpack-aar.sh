#!/usr/bin/env bash
# Build the standalone multi-ABI Android content engine AAR (cefpack-android.aar)
# and bundle (cef-bundle.tar.gz) from pinned Chromium 156 sources inside a
# 16 GiB Limrun build sandbox.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/.." && pwd)"
cd "${ROOT}"

TOOLCHAIN="${CEF_TOOLCHAIN_DIR:-${HOME}/trap-toolchain}"
export CEF_SOURCE_ROOT="${CEF_SOURCE_ROOT:-${ROOT}/cef-source}"
export CEF_BUNDLE_DIR="${CEF_BUNDLE_DIR:-${ROOT}/cef-bundle}"
export CARGO_INCREMENTAL=0
export DEPOT_TOOLS_UPDATE=0

SRC="${CEF_SOURCE_ROOT}/src"
OUT_ARM64="${SRC}/out/arm64"
OUT_X64="${SRC}/out/x64"

echo "== [1/8] Bootstrapping minimal host tools (Rust + depot_tools + pkgconf) =="
mkdir -p "${TOOLCHAIN}"

# 1a. Rust (skip downloading NDK/SDK zips because Chromium's DEPS ships pinned NDK r30 + SDK 37).
RUST_DIR="${TOOLCHAIN}/rust"
if ! command -v cargo >/dev/null 2>&1 && [ ! -x "${RUST_DIR}/bin/cargo" ]; then
  curl -fsSL -o "${TOOLCHAIN}/rustup-init" \
    https://static.rust-lang.org/rustup/dist/x86_64-unknown-linux-gnu/rustup-init
  chmod +x "${TOOLCHAIN}/rustup-init"
  RUSTUP_HOME="${RUST_DIR}" CARGO_HOME="${RUST_DIR}" "${TOOLCHAIN}/rustup-init" \
    -y --profile minimal --default-toolchain stable --no-modify-path
  rm -f "${TOOLCHAIN}/rustup-init"
fi
if [ -x "${RUST_DIR}/bin/cargo" ]; then
  export CARGO_HOME="${RUST_DIR}"
  export RUSTUP_HOME="${RUST_DIR}"
  export PATH="${RUST_DIR}/bin:${PATH}"
fi

# 1b. depot_tools
DEPOT="${TOOLCHAIN}/depot_tools"
if [ ! -x "${DEPOT}/gclient" ]; then
  git clone --depth 1 https://chromium.googlesource.com/chromium/tools/depot_tools.git "${DEPOT}"
fi
if [ ! -f "${DEPOT}/python3_bin_reldir.txt" ]; then
  ( unset DEPOT_TOOLS_UPDATE; "${DEPOT}/ensure_bootstrap" )
fi
export CEF_DEPOT_TOOLS="${DEPOT}"

# 1c. Pinned Debian pkgconf (required by Chromium host toolchain GN pkg-config lookups)
HOST_TOOLS="${TOOLCHAIN}/host-tools"
if [ ! -x "${HOST_TOOLS}/usr/bin/pkg-config" ]; then
  mkdir -p "${HOST_TOOLS}"
  DEB_BASE="https://deb.debian.org/debian/pool/main/p/pkgconf"
  for PKG_SPEC in \
    "pkgconf_1.8.1-1_amd64.deb 4e3ce982b5fedc6c6119268435504a64f5ffcc6d93aaecaea902d816eba1215f" \
    "pkgconf-bin_1.8.1-1_amd64.deb 8fb5a8f83e46ad04b4cf02651ceec56c0611a335cf0d30780d859a95d0400174" \
    "libpkgconf3_1.8.1-1_amd64.deb da01fb901123ae498c36387a32240e09e1f2866810146c5a574273f7eaf31093"; do
    set -- ${PKG_SPEC}
    DEB_FILE="$1"
    DEB_SHA="$2"
    DEB_PATH="${HOST_TOOLS}/${DEB_FILE}"
    if [ ! -f "${DEB_PATH}" ]; then
      curl -fsSL --retry 3 -o "${DEB_PATH}" "${DEB_BASE}/${DEB_FILE}"
    fi
    GOT_SHA="$(sha256sum "${DEB_PATH}" | cut -d' ' -f1)"
    if [ "${GOT_SHA}" != "${DEB_SHA}" ]; then
      echo "Checksum mismatch for ${DEB_FILE}: expected ${DEB_SHA}, got ${GOT_SHA}" >&2
      exit 1
    fi
    dpkg-deb -x "${DEB_PATH}" "${HOST_TOOLS}"
  done
  ln -sf pkgconf "${HOST_TOOLS}/usr/bin/pkg-config"
fi
export LD_LIBRARY_PATH="${HOST_TOOLS}/usr/lib/x86_64-linux-gnu:${LD_LIBRARY_PATH:-}"
export PATH="${DEPOT}:${HOST_TOOLS}/usr/bin:${PATH}"

PINNED_CHROMIUM_VERSION="158.0.8127.108"
PINNED_CHROMIUM="5ff9b21a37fbc784561076fb23670ae4694bb605"
python3 - "${ROOT}/crates/cefpack/manifest/cef-android.toml" "${PINNED_CHROMIUM_VERSION}" "${PINNED_CHROMIUM}" <<'PY'
import sys, tomllib
with open(sys.argv[1], "rb") as f:
    m = tomllib.load(f)
want_ver, want_sha = m["engine"]["chromium_version"], m["chromium"]["commit"]
if sys.argv[2] != want_ver or sys.argv[3] != want_sha:
    raise SystemExit(
        f"build-cefpack-aar.sh pin ({sys.argv[2]} @ {sys.argv[3]}) != "
        f"cef-android.toml ({want_ver} @ {want_sha})"
    )
PY
if [ "$(git -C "${SRC}" rev-parse HEAD 2>/dev/null || true)" = "${PINNED_CHROMIUM}" ] && \
   [ -d "${SRC}/third_party/jdk/current" ] && \
   [ -d "${SRC}/build/linux/debian_bullseye_amd64-sysroot" ]; then
  echo "== [2/8] Warm Chromium ${PINNED_CHROMIUM_VERSION} checkout + sysroot detected; resetting modified files =="
  git -C "${SRC}" checkout -- .
else
  cargo build --release -j 4
  CEFPACK="${ROOT}/target/release/cefpack"
  if [ -d "${SRC}/.git" ]; then
    git -C "${SRC}" checkout -- . || true
  fi
  echo "== [2/8] Fetching & syncing pinned Chromium 156 sources + sysroot =="
  "${CEFPACK}" fetch
fi

# Prefer Chromium's hermetic JDK 25 once synced.
if [ -x "${SRC}/third_party/jdk/current/bin/javac" ]; then
  export JAVA_HOME="${SRC}/third_party/jdk/current"
  export PATH="${JAVA_HOME}/bin:${PATH}"
fi

echo "== [3/8] Starting pressure-driven cgroup page-cache keeper & telemetry =="
python3 - "${CEF_SOURCE_ROOT}" <<'PY' &
import ctypes
import os
import sys
import time

root = sys.argv[1]
git_root = os.path.join(root, "src", ".git")
out_root = os.path.join(root, "src", "out")
libc = ctypes.CDLL("libc.so.6")
POSIX_FADV_DONTNEED = 4
SYNC_FILE_RANGE_WRITE = 2

BINARY_EXTS = (
    ".o", ".a", ".so", ".rlib", ".rmeta", ".dex",
    ".jar", ".pak", ".dat", ".toc", ".pack", ".idx",
)

def cgroup_usage_ratio() -> float:
    try:
        cur = int(open("/sys/fs/cgroup/memory.current", "r", encoding="utf-8").read().strip())
        mraw = open("/sys/fs/cgroup/memory.max", "r", encoding="utf-8").read().strip()
        if mraw == "max":
            return 0.0
        lim = int(mraw)
        return (cur / lim) if lim > 0 else 0.0
    except Exception:
        return 0.0

def evict_dir(target: str, writeback: bool, binary_only: bool) -> None:
    if not os.path.isdir(target):
        return
    for dirpath, _, filenames in os.walk(target):
        for fn in filenames:
            if binary_only and not fn.endswith(BINARY_EXTS):
                continue
            p = os.path.join(dirpath, fn)
            try:
                fd = os.open(p, os.O_RDONLY)
            except OSError:
                continue
            try:
                st = os.fstat(fd)
                if st.st_size > 0:
                    if writeback:
                        libc.sync_file_range(
                            ctypes.c_int(fd),
                            ctypes.c_int64(0),
                            ctypes.c_int64(st.st_size),
                            ctypes.c_uint(SYNC_FILE_RANGE_WRITE),
                        )
                    libc.posix_fadvise(
                        ctypes.c_int(fd),
                        ctypes.c_int64(0),
                        ctypes.c_int64(st.st_size),
                        ctypes.c_int(POSIX_FADV_DONTNEED),
                    )
            except OSError:
                pass
            finally:
                os.close(fd)

# Drop .git packfiles once after fetch while keeping C++/Mojo/Blink headers hot in RAM.
evict_dir(git_root, False, False)
while True:
    time.sleep(10)
    ratio = cgroup_usage_ratio()
    if ratio >= 0.72:
        evict_dir(out_root, True, True)
    if ratio >= 0.85:
        evict_dir(git_root, False, False)
PY
KEEPER_PID=$!
trap 'kill "${KEEPER_PID}" 2>/dev/null || true' EXIT

echo "== [4/8] Preparing clean Chromium tree + cefpack_webview embedder =="
git -C "${SRC}" checkout -- .
git -C "${SRC}" apply "${ROOT}/crates/cefpack/patches/chromium-android-lld-workers.patch"

python3 - "${ROOT}/embedder/cefpack_webview" "${SRC}/cefpack_webview" <<'PY'
import shutil
import sys
from pathlib import Path

src_dir, dst_dir = Path(sys.argv[1]), Path(sys.argv[2])
dst_dir.mkdir(parents=True, exist_ok=True)
expected = set()
for item in src_dir.rglob("*"):
    rel = item.relative_to(src_dir)
    expected.add(rel)
    target = dst_dir / rel
    if item.is_dir():
        target.mkdir(parents=True, exist_ok=True)
    elif not target.exists() or target.read_bytes() != item.read_bytes():
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(item, target)
for existing in sorted(dst_dir.rglob("*"), reverse=True):
    rel = existing.relative_to(dst_dir)
    if rel not in expected:
        if existing.is_file() or existing.is_symlink():
            existing.unlink()
        elif existing.is_dir():
            existing.rmdir()
PY

python3 - "${SRC}/BUILD.gn" <<'PY'
import sys
from pathlib import Path

build_gn = Path(sys.argv[1])
orig = build_gn.read_text(encoding="utf-8")
wrapped = """declare_args() {
  cefpack_standalone_aar = false
}

if (cefpack_standalone_aar) {
  import("//build/gn_logs.gni")

  group("gn_all") {
    deps = [ "//cefpack_webview:cefpack_webview_all" ]
  }

  copy("layout_test_data_mojo_bindings") {
    testonly = true
    sources = [ "$root_gen_dir/mojo/public/js/mojo_bindings.js" ]
    outputs = [ "$root_gen_dir/layout_test_data/mojo/public/js/mojo_bindings.js" ]
    deps = [ "//mojo/public/js:bindings" ]
  }

  copy("layout_test_data_mojo_bindings_lite") {
    testonly = true
    sources = [ "$root_gen_dir/mojo/public/js/mojo_bindings_lite.js" ]
    outputs = [ "$root_gen_dir/layout_test_data/mojo/public/js/mojo_bindings_lite.js" ]
    deps = [ "//mojo/public/js:bindings_lite" ]
  }

  assert(current_toolchain == default_toolchain)
  _cefpack_lines = [
                     "Generated during 'gn gen' by //BUILD.gn (cefpack_standalone_aar).",
                     "",
                   ] + build_gn_logs
  write_file("$root_build_dir/gn_logs.txt", _cefpack_lines)
} else {
""" + orig + "\n}\n"
build_gn.write_text(wrapped, encoding="utf-8")
PY

echo "== [5/8] Running Chromium lastchange & GPU/Skia/Dawn version hooks + cgroup CPU shim =="
if [ ! -f "${SRC}/build/util/LASTCHANGE" ] || \
   [ ! -f "${SRC}/gpu/config/gpu_lists_version.h" ] || \
   [ ! -f "${SRC}/skia/ext/skia_commit_hash.h" ] || \
   [ ! -f "${SRC}/gpu/webgpu/dawn_commit_hash.h" ]; then
  (
    cd "${CEF_SOURCE_ROOT}"
    python3 src/build/util/lastchange.py -o src/build/util/LASTCHANGE
    python3 src/build/util/lastchange.py -m GPU_LISTS_VERSION --revision-id-only \
      --header src/gpu/config/gpu_lists_version.h
    python3 src/build/util/lastchange.py -m SKIA_COMMIT_HASH -s src/third_party/skia \
      --header src/skia/ext/skia_commit_hash.h
    python3 src/build/util/lastchange.py -m DAWN_COMMIT_HASH -s src/third_party/dawn \
      --revision src/gpu/webgpu/DAWN_VERSION \
      --header src/gpu/webgpu/dawn_commit_hash.h
  )
fi

# Cap reported host CPUs/RAM via LD_PRELOAD so vpython3 (e.g. Blink generate_bindings.py)
# never spawns 96 workers inside a 16 GiB Kubernetes container on a 96-core host.
CAP_SHIM="${TOOLCHAIN}/libcap_cpus.so"
CLANG_HOST="${SRC}/third_party/llvm-build/Release+Asserts/bin/clang"
if [ -x "${CLANG_HOST}" ]; then
  cat > "${TOOLCHAIN}/cap_cpus.c" <<'CEOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <sched.h>
#include <string.h>
#include <unistd.h>

long sysconf(int name) {
  static long (*real_sysconf)(int) = 0;
  if (!real_sysconf) {
    real_sysconf = (long (*)(int))dlsym(RTLD_NEXT, "sysconf");
  }
  if (name == _SC_NPROCESSORS_ONLN || name == _SC_NPROCESSORS_CONF) {
    return 2;
  }
  if (name == _SC_PHYS_PAGES) {
    long ps = real_sysconf(_SC_PAGESIZE);
    if (ps > 0) {
      return (10L * 1024L * 1024L * 1024L) / ps;
    }
  }
  return real_sysconf(name);
}

int sched_getaffinity(pid_t pid, size_t cpusetsize, cpu_set_t *mask) {
  static int (*real_sga)(pid_t, size_t, cpu_set_t *) = 0;
  if (!real_sga) {
    real_sga = (int (*)(pid_t, size_t, cpu_set_t *))dlsym(RTLD_NEXT, "sched_getaffinity");
  }
  int rc = real_sga(pid, cpusetsize, mask);
  if (rc == 0 && mask && cpusetsize >= sizeof(cpu_set_t)) {
    cpu_set_t capped;
    CPU_ZERO(&capped);
    int count = 0;
    for (int i = 0; i < CPU_SETSIZE; ++i) {
      if (CPU_ISSET(i, mask)) {
        CPU_SET(i, &capped);
        if (++count >= 2) {
          break;
        }
      }
    }
    if (count > 0) {
      memcpy(mask, &capped, sizeof(cpu_set_t));
    }
  }
  return rc;
}
CEOF
  "${CLANG_HOST}" --sysroot="${SRC}/build/linux/debian_bullseye_amd64-sysroot" \
    -shared -fPIC -O2 "${TOOLCHAIN}/cap_cpus.c" -o "${CAP_SHIM}" -ldl
fi
DETECTED_JOBS="$(python3 - <<'PY'
import os

cpus = os.cpu_count() or 4
try:
    raw = open("/sys/fs/cgroup/cpu.max", "r", encoding="utf-8").read().strip().split()
    if len(raw) == 2 and raw[0] != "max":
        quota, period = int(raw[0]), int(raw[1])
        if quota > 0 and period > 0:
            cpus = max(1, min(cpus, (quota + period - 1) // period))
except Exception:
    pass

mem_gib = 16
try:
    mraw = open("/sys/fs/cgroup/memory.max", "r", encoding="utf-8").read().strip()
    if mraw != "max":
        mem_gib = max(1, int(mraw) // (1024 ** 3))
except Exception:
    pass

max_by_mem = max(2, mem_gib - 6)
print(max(2, min(cpus, max_by_mem, 8)))
PY
)"
COMPILE_JOBS="${CEF_AAR_JOBS:-${DETECTED_JOBS}}"
echo "cgroup concurrency: detected_jobs=${DETECTED_JOBS}, compile_jobs=${COMPILE_JOBS}"

if [ -f "${CAP_SHIM}" ]; then
  export LD_PRELOAD="${CAP_SHIM}${LD_PRELOAD:+:${LD_PRELOAD}}"
fi

GN_BIN="${SRC}/buildtools/linux64/gn"
[ -x "${GN_BIN}" ] || GN_BIN="$(command -v gn)"
NINJA_BIN="${SRC}/third_party/ninja/ninja"
[ -x "${NINJA_BIN}" ] || NINJA_BIN="$(command -v ninja)"

export CHROMIUM_LLD_WORKERS="${CHROMIUM_LLD_WORKERS:-2}"

write_args_gn() {
  local out_dir="$1"
  local cpu="$2"
  mkdir -p "${out_dir}"
  cat > "${out_dir}/args.gn" <<EOF
target_os = "android"
target_cpu = "${cpu}"
cefpack_standalone_aar = true
android_static_analysis = "off"

is_debug = false
is_official_build = false
is_component_build = false
dcheck_always_on = false
symbol_level = 0
blink_symbol_level = 0
v8_symbol_level = 0
use_thin_lto = false

is_clang = true
use_lld = true
use_mold = false
use_siso = false
use_sysroot = true
use_remoteexec = false
concurrent_links = 1
clang_use_chrome_plugins = false
treat_warnings_as_errors = false

v8_use_external_startup_data = false
icu_use_data_file = true
enable_jni_multiplexing = false
use_hashed_jni_names = false
enable_openxr = false
enable_arcore = false
enable_cardboard = false
enable_vr = false
enable_remoting = false
enable_reporting = false
enable_printing = false
enable_pdf = false
enable_plugins = false
enable_screen_ai_service = false
proprietary_codecs = false
ffmpeg_branding = "Chromium"
EOF
}

run_ninja_resilient() {
  local out_dir="$1"
  shift
  if "${NINJA_BIN}" -C "${out_dir}" -j "${COMPILE_JOBS}" "$@"; then
    return 0
  fi
  for fallback_j in 6 4 2 1; do
    if [ "${fallback_j}" -ge "${COMPILE_JOBS}" ]; then
      continue
    fi
    echo "ninja -C ${out_dir} interrupted/spiked; retrying cleanly at -j${fallback_j}..."
    if "${NINJA_BIN}" -C "${out_dir}" -j "${fallback_j}" "$@"; then
      return 0
    fi
  done
  return 1
}

echo "== [6/8] Configuring & compiling arm64-v8a cefpack_webview_all (jobs=${COMPILE_JOBS}, lld_workers=${CHROMIUM_LLD_WORKERS}) =="
write_args_gn "${OUT_ARM64}" "arm64"
(
  cd "${SRC}"
  "${GN_BIN}" gen "out/arm64" --root-target=//cefpack_webview:cefpack_webview_all
)
echo "== [6a/8] Pre-verifying cefpack_webview C++, Java, and JNI targets =="
run_ninja_resilient "${OUT_ARM64}" \
  cefpack_webview:cefpack_webview_java \
  cefpack_webview:cefpack_jni_registration_java \
  obj/cefpack_webview/cefpack_webview_native/cefpack_browser_context.o \
  obj/cefpack_webview/cefpack_webview_native/cefpack_content_browser_client.o \
  obj/cefpack_webview/cefpack_webview_native/cefpack_content_client.o \
  obj/cefpack_webview/cefpack_webview_native/cefpack_devtools_bridge.o \
  obj/cefpack_webview/cefpack_webview_native/cefpack_engine.o \
  obj/cefpack_webview/cefpack_webview_native/cefpack_main_delegate.o \
  obj/cefpack_webview/cefpack_webview_native/cefpack_session.o \
  obj/cefpack_webview/cefpack_webview_native/cefpack_throttles.o \
  obj/cefpack_webview/libcefpack_content/cefpack_library_loader.o
run_ninja_resilient "${OUT_ARM64}" cefpack_webview:cefpack_webview_all
rm -rf "${OUT_ARM64}/lib.unstripped"

echo "== [7/8] Configuring & compiling x86_64 libcefpack_content.so =="
write_args_gn "${OUT_X64}" "x64"
(
  cd "${SRC}"
  "${GN_BIN}" gen "out/x64" --root-target=//cefpack_webview:libcefpack_content
)
run_ninja_resilient "${OUT_X64}" cefpack_webview:libcefpack_content
rm -rf "${OUT_X64}/lib.unstripped"

echo "== [8/8] Packaging & auditing multi-ABI cefpack-android.aar + cef-bundle.tar.gz =="
JAVAC_BIN="${SRC}/third_party/jdk/current/bin/javac"
[ -x "${JAVAC_BIN}" ] || JAVAC_BIN="$(command -v javac)"

python3 "${ROOT}/embedder/assemble_aar.py" \
  --base-aar "${OUT_ARM64}/cefpack_base.aar" \
  --arm64-so "${OUT_ARM64}/libcefpack_content.so" \
  --x64-so "${OUT_X64}/libcefpack_content.so" \
  --pak "${OUT_ARM64}/cefpack_resources.pak" \
  --icudtl "${OUT_ARM64}/icudtl.dat" \
  --native-libs-srcjar "${OUT_ARM64}/gen/cefpack_webview/cefpack_native_libraries_srcjar.srcjar" \
  --jni-registration-srcjar "${OUT_ARM64}/gen/cefpack_webview/libcefpack_content__jni_registration.srcjar" \
  --javac "${JAVAC_BIN}" \
  --chromium-version "${PINNED_CHROMIUM_VERSION}" \
  --chromium-commit "${PINNED_CHROMIUM}" \
  --output "${ROOT}/cefpack-android.aar" \
  --bundle-dir "${CEF_BUNDLE_DIR}"

sha256sum "${ROOT}/cefpack-android.aar" > "${ROOT}/cefpack-android.aar.sha256"
tar -czf "${ROOT}/cef-bundle.tar.gz" -C "${CEF_BUNDLE_DIR}" .
sha256sum "${ROOT}/cef-bundle.tar.gz" > "${ROOT}/cef-bundle.tar.gz.sha256"
rm -rf "${CEF_BUNDLE_DIR}"

# Evict artifact page cache so Limrun pull-file has maximal RAM headroom on 16 GiB pods.
python3 - "${ROOT}" <<'PY'
import os, sys
for root, _, files in os.walk(sys.argv[1]):
    for fn in files:
        if fn.endswith((".aar", ".tar.gz", ".so", ".o", ".a", ".rlib", ".pak", ".dat")):
            p = os.path.join(root, fn)
            try:
                fd = os.open(p, os.O_RDONLY)
                os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
                os.close(fd)
            except OSError:
                pass
PY

ls -lh "${ROOT}/cefpack-android.aar" "${ROOT}/cef-bundle.tar.gz"
cat "${ROOT}/cefpack-android.aar.sha256" "${ROOT}/cef-bundle.tar.gz.sha256"
echo "the cefpack-android.aar and cef-bundle.tar.gz artifacts are ready"
