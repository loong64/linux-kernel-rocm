#!/usr/bin/env bash
set -euo pipefail

# Runs inside the build container.
# Expected mounts:
#   /src          (ro) Prepared, patched Linux kernel source tree
#   /config       (ro) Directory containing kernel.config
#   /work         (rw) Persistent build workspace (O=/work/obj)
#   /cache/ccache (rw) Persistent ccache directory
#   /cache/pkg    (rw) Persistent apt/dnf/yum package cache directory
#   /out          (rw) Output directory for this build's artifacts

PKG_TYPE="${PKG_TYPE:-auto}"
export ARCH="${ARCH:-loongarch}"
KERNEL_LOCALVERSION="${KERNEL_LOCALVERSION:--rocm-loong64}"
unset LOCALVERSION
PKG_RELEASE="${PKG_RELEASE:-1}"
JOBS="${JOBS:-$(nproc)}"
WITH_DBG="${WITH_DBG:-0}"
CLEAN_BUILD="${CLEAN_BUILD:-0}"
USE_CCACHE="${USE_CCACHE:-1}"
USE_LLVM="${USE_LLVM:-0}"
LLVM_BIN="${LLVM_BIN:-}"
SKIP_DEPS="${SKIP_DEPS:-0}"
IMAGE_NAME="${IMAGE_NAME:-unknown}"
CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-1G}"

START_TS="$(date +%s)"

log() {
    echo "[$(date '+%H:%M:%S')] $*"
}

# 1. Identify container OS
OS_ID="unknown"
OS_VERSION_ID="unknown"
OS_PRETTY_NAME="unknown"
if [[ -f /etc/os-release ]]; then
    # shellcheck disable=SC1091
    source /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_VERSION_ID="${VERSION_ID:-unknown}"
    OS_PRETTY_NAME="${PRETTY_NAME:-$OS_ID $OS_VERSION_ID}"
fi
log "Container OS: ${OS_PRETTY_NAME} (arch: $(uname -m))"

# 2. Detect package type
if [[ "$PKG_TYPE" == "auto" ]]; then
    if command -v apt-get >/dev/null 2>&1 || command -v dpkg-buildpackage >/dev/null 2>&1; then
        PKG_TYPE="deb"
    elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1 || command -v microdnf >/dev/null 2>&1 || command -v rpmbuild >/dev/null 2>&1; then
        PKG_TYPE="rpm"
    else
        echo "[ERROR] Could not auto-detect package manager (deb/rpm). Specify --type deb|rpm." >&2
        exit 1
    fi
fi
log "Package format: ${PKG_TYPE}"

# 3. Configure persistent package cache & install build dependencies
install_deb_deps() {
    export DEBIAN_FRONTEND=noninteractive
    mkdir -p /cache/pkg/partial /var/cache/apt/archives
    # Disable Docker image auto-clean hook so downloaded .debs persist in /cache/pkg
    rm -f /etc/apt/apt.conf.d/docker-clean
    cat > /etc/apt/apt.conf.d/99-kernel-cache <<'EOF'
Binary::apt::APT::Keep-Downloaded-Packages "true";
APT::Keep-Downloaded-Packages "true";
Dir::Cache::archives "/cache/pkg";
EOF

    local core_pkgs=(
        build-essential bc bison flex
        libssl-dev libelf-dev libdw-dev libncurses-dev
        kmod cpio rsync python3
        debhelper dpkg-dev
        ccache zstd xz-utils gawk openssl ca-certificates file bsdextrautils
    )
    if [[ "$USE_LLVM" -eq 1 && -z "$LLVM_BIN" ]]; then
        core_pkgs+=(clang lld llvm)
    fi

    log "Updating apt metadata and installing build dependencies (cache: /cache/pkg) ..."
    apt-get update -qq
    apt-get install -y --no-install-recommends "${core_pkgs[@]}"

    # Optional / distro-named packages (pahole/dwarves for BTF, lz4, lsb-release)
    for opt_pkg in pahole dwarves lz4 lsb-release; do
        apt-get install -y --no-install-recommends "$opt_pkg" >/dev/null 2>&1 || true
    done
}

install_rpm_deps() {
    local pm=""
    if command -v dnf >/dev/null 2>&1; then
        pm="dnf"
    elif command -v yum >/dev/null 2>&1; then
        pm="yum"
    elif command -v microdnf >/dev/null 2>&1; then
        pm="microdnf"
    else
        echo "[ERROR] No dnf/yum/microdnf found in RPM container" >&2
        exit 1
    fi

    mkdir -p /cache/pkg
    log "Installing RPM build dependencies via ${pm} (cache: /cache/pkg) ..."

    local pm_opts=(-y --setopt=keepcache=1 --setopt=cachedir=/cache/pkg)
    if [[ "$pm" == "microdnf" ]]; then
        pm_opts=(-y)
    fi

    local core_pkgs=(
        gcc gcc-c++ make bc bison flex
        openssl openssl-devel
        elfutils-libelf-devel elfutils-devel
        ncurses-devel kmod cpio rsync python3
        rpm-build tar zstd xz diffutils findutils gawk perl util-linux
    )
    if [[ "$USE_LLVM" -eq 1 && -z "$LLVM_BIN" ]]; then
        core_pkgs+=(clang lld llvm)
    fi
    "$pm" "${pm_opts[@]}" install "${core_pkgs[@]}"

    # Optional packages (ccache, dwarves for BTF, lz4, perl modules for scripts)
    local opt_pkgs=(
        ccache dwarves lz4
        perl-FindBin perl-File-Compare perl-File-Copy perl-IPC-Cmd perl-Time-HiRes
        hostname which
    )
    for opt_pkg in "${opt_pkgs[@]}"; do
        "$pm" "${pm_opts[@]}" install "$opt_pkg" >/dev/null 2>&1 || true
    done
}

if [[ "$SKIP_DEPS" -eq 0 ]]; then
    if [[ "$PKG_TYPE" == "deb" ]]; then
        install_deb_deps
    else
        install_rpm_deps
    fi
else
    log "Skipping dependency installation (--skip-deps)"
fi

# 4. Configure persistent ccache (prefer host static ccache in LLVM_BIN to avoid QEMU overhead)
CCACHE_BIN=""
if [[ "$USE_CCACHE" -eq 1 ]]; then
    if [[ -n "$LLVM_BIN" && -x "${LLVM_BIN}ccache" ]]; then
        CCACHE_BIN="${LLVM_BIN}ccache"
    elif command -v ccache >/dev/null 2>&1; then
        CCACHE_BIN="$(command -v ccache)"
    fi
fi

if [[ -n "$CCACHE_BIN" ]]; then
    mkdir -p /cache/ccache /tmp/ccache-bin
    export CCACHE_DIR="/cache/ccache"
    export CCACHE_MAXSIZE="${CCACHE_MAXSIZE}"
    export CCACHE_COMPRESS=1
    export CCACHE_SLOPPINESS="file_macro,time_macros,include_file_mtime,include_file_ctime"

    if [[ -z "$LLVM_BIN" ]]; then
        for compiler in gcc cc g++ c++ clang clang++ "$(uname -m)-linux-gnu-gcc" "$(uname -m)-linux-gnu-g++"; do
            if command -v "$compiler" >/dev/null 2>&1; then
                ln -sf "$CCACHE_BIN" "/tmp/ccache-bin/${compiler}"
            fi
        done
        export PATH="/tmp/ccache-bin:${PATH}"
    fi
    "$CCACHE_BIN" -z >/dev/null 2>&1 || true
    log "ccache enabled: bin=${CCACHE_BIN}, dir=${CCACHE_DIR}, maxsize=${CCACHE_MAXSIZE}"
else
    log "ccache disabled or unavailable"
fi

# 4b. Configure LLVM/Clang toolchain if enabled
MAKE_TOOLCHAIN_ARGS=()
TOOLCHAIN_NAME="gcc"
if [[ "$USE_LLVM" -eq 1 ]]; then
    TOOLCHAIN_NAME="llvm"
    if [[ -n "$LLVM_BIN" ]]; then
        if [[ ! -x "${LLVM_BIN}clang" ]]; then
            echo "[ERROR] Mounted LLVM clang not executable: ${LLVM_BIN}clang" >&2
            exit 1
        fi
        EFFECTIVE_LLVM_BIN="${LLVM_BIN}"
        if [[ -n "$CCACHE_BIN" ]]; then
            rm -rf /tmp/llvm-ccache-bin
            mkdir -p /tmp/llvm-ccache-bin
            for tool in "${LLVM_BIN}"*; do
                tbase="$(basename "$tool")"
                if [[ "$tbase" == "clang" || "$tbase" == "clang++" ]]; then
                    cat > "/tmp/llvm-ccache-bin/${tbase}" <<EOF
#!/bin/sh
exec "${CCACHE_BIN}" "${tool}" "\$@"
EOF
                    chmod +x "/tmp/llvm-ccache-bin/${tbase}"
                else
                    ln -sf "$tool" "/tmp/llvm-ccache-bin/${tbase}"
                fi
            done
            EFFECTIVE_LLVM_BIN="/tmp/llvm-ccache-bin/"
        fi
        # Use mounted static LLVM for kernel target compilation, container gcc for native HOSTCC.
        # Keep already-built native hostprogs in linux-headers/kernel-devel instead of rebuilding with freestanding CC.
        export KBUILD_SKIP_EXTMOD_HOSTPROGS_REBUILD=1
        MAKE_TOOLCHAIN_ARGS=(LLVM="${EFFECTIVE_LLVM_BIN}" HOSTCC=gcc HOSTCXX=g++ HOSTLDFLAGS=-fuse-ld=bfd)
        COMPILER_VER="$("${LLVM_BIN}clang" --version | head -n 1)"
    else
        MAKE_TOOLCHAIN_ARGS=(LLVM=1)
        COMPILER_VER="$(clang --version | head -n 1)"
    fi
else
    COMPILER_VER="$(gcc --version | head -n 1)"
fi

# 5. Prepare persistent out-of-tree build workspace
OBJ_DIR="/work/obj"
if [[ "$CLEAN_BUILD" -eq 1 ]]; then
    log "Cleaning persistent build directory ${OBJ_DIR} ..."
    rm -rf "$OBJ_DIR"
fi
mkdir -p "$OBJ_DIR"

# 6. Prepare .config cleanly (preserving incremental timestamps if unchanged)
if [[ ! -f /config/kernel.config ]]; then
    echo "[ERROR] Missing /config/kernel.config" >&2
    exit 1
fi

HAS_PAHOLE=0
if command -v pahole >/dev/null 2>&1; then
    HAS_PAHOLE=1
    log "Found pahole: $(pahole --version 2>&1 | head -n 1)"
else
    log "WARNING: pahole not found in container; CONFIG_DEBUG_INFO_BTF will be disabled"
fi

CFG_SIG="$(
    {
        sha256sum /config/kernel.config
        echo "KERNEL_LOCALVERSION=${KERNEL_LOCALVERSION}"
        echo "HAS_PAHOLE=${HAS_PAHOLE}"
        echo "USE_LLVM=${USE_LLVM}"
        echo "LLVM_BIN=${LLVM_BIN}"
    } | sha256sum | awk '{print $1}'
)"

CFG_STAMP="${OBJ_DIR}/.config.input.sha256"
NEED_CFG_SYNC=1
if [[ -f "${OBJ_DIR}/.config" && -f "$CFG_STAMP" && "$(cat "$CFG_STAMP")" == "$CFG_SIG" ]]; then
    NEED_CFG_SYNC=0
    log "Reusing existing ${OBJ_DIR}/.config (input config unchanged, incremental build enabled)"
fi

if [[ "$NEED_CFG_SYNC" -eq 1 ]]; then
    log "Syncing kernel config -> ${OBJ_DIR}/.config ..."
    cp /config/kernel.config "${OBJ_DIR}/.config"

    /src/scripts/config --file "${OBJ_DIR}/.config" \
        --set-str LOCALVERSION "${KERNEL_LOCALVERSION}" \
        --disable LOCALVERSION_AUTO \
        --set-str MODULE_SIG_KEY "certs/signing_key.pem" \
        --set-str SYSTEM_TRUSTED_KEYS "" \
        --set-str SYSTEM_REVOCATION_KEYS ""

    if [[ "$HAS_PAHOLE" -eq 0 ]]; then
        /src/scripts/config --file "${OBJ_DIR}/.config" \
            --disable DEBUG_INFO_BTF \
            --disable DEBUG_INFO_BTF_MODULES
    fi

    make -C /src O="${OBJ_DIR}" "${MAKE_TOOLCHAIN_ARGS[@]}" olddefconfig
    echo "$CFG_SIG" > "$CFG_STAMP"
fi

KERNEL_RELEASE="$(make -C /src O="${OBJ_DIR}" "${MAKE_TOOLCHAIN_ARGS[@]}" -s kernelrelease)"
log "Target KERNELRELEASE: ${KERNEL_RELEASE}"
log "Toolchain: ${TOOLCHAIN_NAME} (${COMPILER_VER})"
log "Parallel jobs: ${JOBS}"

# 7. Build packages
if [[ "$PKG_TYPE" == "deb" ]]; then
    # Clean stale top-level deb artifacts in /work from previous builds
    rm -f /work/*.deb /work/*.changes /work/*.buildinfo /work/*.dsc /work/*.tar.*

    # Determine changelog dist name
    CHANGELOG_DIST="${OS_ID}"
    if [[ -n "${VERSION_CODENAME:-}" ]]; then
        CHANGELOG_DIST="${VERSION_CODENAME}"
    fi

    # Version string: e.g. 6.18.15-rocm-loong64-1
    KDEB_PKGVERSION="${KERNEL_RELEASE}-${PKG_RELEASE}"
    DPKG_FLAGS=""
    if [[ "$WITH_DBG" -eq 0 ]]; then
        DPKG_FLAGS="-Ppkg.linux-upstream.nokerneldbg"
        log "Skipping -dbg package (pass --with-dbg to enable)"
    fi

    log "Starting make bindeb-pkg (KDEB_PKGVERSION=${KDEB_PKGVERSION}) ..."
    make -C /src O="${OBJ_DIR}" -j"${JOBS}" \
        "${MAKE_TOOLCHAIN_ARGS[@]}" \
        KDEB_PKGVERSION="${KDEB_PKGVERSION}" \
        KDEB_CHANGELOG_DIST="${CHANGELOG_DIST}" \
        DPKG_FLAGS="${DPKG_FLAGS}" \
        bindeb-pkg

    # Collect artifacts
    shopt -s nullglob
    PKGS=(/work/*.deb)
    if [[ ${#PKGS[@]} -eq 0 ]]; then
        echo "[ERROR] No .deb packages produced in /work" >&2
        exit 1
    fi
    cp -a /work/*.deb /out/
    for extra in /work/*.buildinfo /work/*.changes; do
        [[ -f "$extra" ]] && cp -a "$extra" /out/
    done
    shopt -u nullglob

elif [[ "$PKG_TYPE" == "rpm" ]]; then
    # Clean stale rpm outputs from previous builds
    rm -rf "${OBJ_DIR}/rpmbuild/RPMS" "${OBJ_DIR}/rpmbuild/SRPMS"

    RPMOPTS=""
    RPM_MAKE_ARGS=()
    if [[ "$WITH_DBG" -eq 0 ]]; then
        RPMOPTS="--without debuginfo"
        RPM_MAKE_ARGS=(INSTALL_MOD_STRIP=1)
        log "Skipping debuginfo RPM and stripping modules (pass --with-dbg to enable)"
    fi

    # Set package release counter via .version in OBJ_DIR
    echo "$((PKG_RELEASE - 1))" > "${OBJ_DIR}/.version"

    log "Starting make binrpm-pkg (release=${PKG_RELEASE}) ..."
    make -C /src O="${OBJ_DIR}" -j"${JOBS}" \
        "${MAKE_TOOLCHAIN_ARGS[@]}" \
        "${RPM_MAKE_ARGS[@]}" \
        rpm-no-devel= \
        RPMOPTS="${RPMOPTS}" \
        binrpm-pkg

    mapfile -t PKGS < <(find "${OBJ_DIR}/rpmbuild/RPMS" -type f -name '*.rpm' | sort)
    if [[ ${#PKGS[@]} -eq 0 ]]; then
        echo "[ERROR] No .rpm packages produced in ${OBJ_DIR}/rpmbuild/RPMS" >&2
        exit 1
    fi
    for p in "${PKGS[@]}"; do
        cp -a "$p" /out/
    done
fi

# 8. Collect metadata, config, applied patches, and checksums
cp "${OBJ_DIR}/.config" /out/kernel.config
[[ -f /src/.patches.applied ]] && cp /src/.patches.applied /out/patches.applied

(
    cd /out
    shopt -s nullglob
    files=(*.deb *.rpm)
    if [[ ${#files[@]} -gt 0 ]]; then
        sha256sum "${files[@]}" > SHA256SUMS
    fi
)

END_TS="$(date +%s)"
DURATION="$((END_TS - START_TS))"

CCACHE_SUMMARY="disabled"
if [[ -n "$CCACHE_BIN" ]]; then
    CCACHE_SUMMARY="$("$CCACHE_BIN" -s 2>&1 | tr '\n' ' ' | sed 's/"/\\"/g')"
    log "ccache stats:"
    "$CCACHE_BIN" -s || true
fi

# Write build-info.json using python3 (guaranteed installed as kernel build dep)
python3 - <<PYEOF
import json, glob, os, platform, datetime

pkgs = sorted(
    [os.path.basename(p) for p in glob.glob("/out/*.deb") + glob.glob("/out/*.rpm")]
)
info = {
    "image": "${IMAGE_NAME}",
    "os_id": "${OS_ID}",
    "os_version": "${OS_VERSION_ID}",
    "os_pretty_name": "${OS_PRETTY_NAME}",
    "arch": platform.machine(),
    "pkg_type": "${PKG_TYPE}",
    "kernel_release": "${KERNEL_RELEASE}",
    "localversion": "${KERNEL_LOCALVERSION}",
    "pkg_release": "${PKG_RELEASE}",
    "with_dbg": bool(${WITH_DBG}),
    "toolchain": "${TOOLCHAIN_NAME}",
    "compiler": "${COMPILER_VER}",
    "jobs": int(${JOBS}),
    "duration_seconds": int(${DURATION}),
    "built_at_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "packages": pkgs,
}
with open("/out/build-info.json", "w", encoding="utf-8") as f:
    json.dump(info, f, indent=2, ensure_ascii=False)
    f.write("\n")
PYEOF

log "Build succeeded in ${DURATION}s! Output packages:"
ls -lh /out/*.deb /out/*.rpm 2>/dev/null || true
