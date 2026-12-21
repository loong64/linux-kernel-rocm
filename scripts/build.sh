#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KERNEL_ROOT="${KERNEL_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
KERNEL_VERSION="${KERNEL_VERSION:-6.18.15}"
IMAGE=""
PKG_TYPE="auto"
CONFIG_FILE="${KERNEL_ROOT}/configs/default-6.18-loong64.config"
LOCALVERSION="-rocm-loong64"
PKG_RELEASE="1"
JOBS="$(nproc)"
WITH_DBG=0
CLEAN_BUILD=0
USE_CCACHE=1
USE_LLVM=0
LLVM_DIR=""
CUSTOM_CCACHE_DIR=""
SKIP_DEPS=0
PULL_IMAGE=0
FORCE_PREPARE=0
RUNTIME=""
CUSTOM_SLUG=""
CCACHE_MAXSIZE="1G"

usage() {
    cat <<EOF
Usage: $(basename "$0") [options] <container-image>
       $(basename "$0") --image <container-image> [options]

Build Linux ${KERNEL_VERSION} deb or rpm kernel packages inside any container image,
with persistent caching (ccache, apt/dnf/yum pkg cache, incremental O= build tree)
and standardized output layout.

Options:
  -i, --image <IMAGE>         Target container image (e.g. debian:trixie, ubuntu:26.04, fedora:41)
  -v, --version <VER>         Kernel version (default: ${KERNEL_VERSION})
  -t, --type <auto|deb|rpm>   Package type (default: auto-detect from container)
  -c, --config <FILE>         Kernel .config file (default: ${CONFIG_FILE})
  -l, --localversion <STR>    Kernel LOCALVERSION suffix (default: ${LOCALVERSION})
  -r, --release <N>           Package release number (default: ${PKG_RELEASE})
  -j, --jobs <N>              Parallel build jobs (default: ${JOBS})
  --name <SLUG>               Custom slug for cache/output subdir (default: derived from image)
  --with-dbg                  Also build debuginfo / -dbg packages (default: off)
  --clean                     Clean persistent build tree (O=) for this image before building
  --no-ccache                 Disable ccache
  --ccache-dir <DIR>          Custom host ccache directory (e.g. shared across images with LLVM)
  --ccache-maxsize <SIZE>     ccache max size per image (default: ${CCACHE_MAXSIZE})
  --llvm                      Build kernel with LLVM=1 (clang + lld)
  --llvm-dir <DIR>            Mount host static LLVM toolchain dir to /opt/llvm (implies --llvm)
  --skip-deps                 Skip installing build dependencies inside container
  --pull                      Pull container image before building
  --force-prepare             Force re-extract and re-apply patches to source tree
  --runtime <docker|podman>   Container runtime (default: auto-detect)
  -h, --help                  Show this help message

Examples:
  $(basename "$0") debian:trixie
  $(basename "$0") ghcr.io/loong64/ubuntu:26.04 --localversion -rocm-loong64
  $(basename "$0") ghcr.io/loong64/manylinux_2_38_loongarch64:latest --name anolis-23.5
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -i|--image) IMAGE="$2"; shift 2 ;;
        -v|--version) KERNEL_VERSION="$2"; shift 2 ;;
        -t|--type) PKG_TYPE="$2"; shift 2 ;;
        -c|--config) CONFIG_FILE="$2"; shift 2 ;;
        -l|--localversion) LOCALVERSION="$2"; shift 2 ;;
        -r|--release) PKG_RELEASE="$2"; shift 2 ;;
        -j|--jobs) JOBS="$2"; shift 2 ;;
        --name) CUSTOM_SLUG="$2"; shift 2 ;;
        --with-dbg) WITH_DBG=1; shift ;;
        --clean) CLEAN_BUILD=1; shift ;;
        --no-ccache) USE_CCACHE=0; shift ;;
        --ccache-dir) CUSTOM_CCACHE_DIR="$2"; shift 2 ;;
        --ccache-maxsize) CCACHE_MAXSIZE="$2"; shift 2 ;;
        --llvm) USE_LLVM=1; shift ;;
        --llvm-dir) USE_LLVM=1; LLVM_DIR="$2"; shift 2 ;;
        --skip-deps) SKIP_DEPS=1; shift ;;
        --pull) PULL_IMAGE=1; shift ;;
        --force-prepare) FORCE_PREPARE=1; shift ;;
        --runtime) RUNTIME="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        -*)
            echo "[ERROR] Unknown option: $1" >&2
            usage
            exit 1
            ;;
        *)
            if [[ -z "$IMAGE" ]]; then
                IMAGE="$1"
                shift
            else
                echo "[ERROR] Unexpected argument: $1" >&2
                usage
                exit 1
            fi
            ;;
    esac
done

if [[ -z "$IMAGE" ]]; then
    echo "[ERROR] Container image is required." >&2
    usage
    exit 1
fi

if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "[ERROR] Kernel config file not found: $CONFIG_FILE" >&2
    exit 1
fi
CONFIG_FILE="$(realpath "$CONFIG_FILE")"

# Auto-detect container runtime
if [[ -z "$RUNTIME" ]]; then
    if command -v docker >/dev/null 2>&1; then
        RUNTIME="docker"
    elif command -v podman >/dev/null 2>&1; then
        RUNTIME="podman"
    else
        echo "[ERROR] Neither docker nor podman found in PATH" >&2
        exit 1
    fi
fi

# Sanitize image name into a clean directory slug
derive_slug() {
    local img="$1"
    # Drop digest if present
    img="${img%%@*}"
    # Drop common registry prefix if there are >= 2 slashes
    if [[ "$img" == */*/* ]]; then
        img="${img#*/}"
    fi
    # Replace / and : with -
    img="${img//\//-}"
    img="${img//:/-}"
    # Keep only safe chars
    img="$(echo "$img" | tr -cs 'A-Za-z0-9._-' '-' | sed 's/^-//; s/-$//')"
    echo "$img"
}

IMAGE_SLUG="${CUSTOM_SLUG:-$(derive_slug "$IMAGE")}"
BUILD_ID="$(date '+%Y%m%d-%H%M%S')"

# 1. Ensure prepared, patched source tree is ready
PREPARE_ARGS=(--version "$KERNEL_VERSION")
[[ "$FORCE_PREPARE" -eq 1 ]] && PREPARE_ARGS+=(--force)
"${KERNEL_ROOT}/scripts/prepare-source.sh" "${PREPARE_ARGS[@]}"

SOURCE_DIR="${KERNEL_ROOT}/sources/linux-${KERNEL_VERSION}"

PLATFORM_ARGS=()
if [[ "$(uname -m)" != "loongarch64" ]]; then
    PLATFORM_ARGS=(--platform linux/loong64)
fi

# 2. Optionally pull image
if [[ "$PULL_IMAGE" -eq 1 ]]; then
    echo "[build] Pulling image ${IMAGE} ..."
    "$RUNTIME" pull "${PLATFORM_ARGS[@]}" "$IMAGE"
fi

# 3. Prepare persistent cache & standardized output directories
CACHE_CCACHE="${CUSTOM_CCACHE_DIR:-${KERNEL_ROOT}/cache/ccache/${IMAGE_SLUG}}"
CACHE_PKG="${KERNEL_ROOT}/cache/pkg/${IMAGE_SLUG}"
CACHE_BUILD="${KERNEL_ROOT}/cache/build/${IMAGE_SLUG}"
OUT_BASE="${KERNEL_ROOT}/output/${KERNEL_VERSION}/${IMAGE_SLUG}"
OUT_DIR="${OUT_BASE}/${BUILD_ID}"

mkdir -p "$CACHE_CCACHE" "$CACHE_PKG" "$CACHE_BUILD" "$OUT_DIR"

EXTRA_MOUNTS=()
LLVM_BIN=""
if [[ -n "$LLVM_DIR" ]]; then
    LLVM_DIR="$(realpath "$LLVM_DIR")"
    if [[ ! -x "${LLVM_DIR}/bin/clang" ]]; then
        echo "[ERROR] clang executable not found at ${LLVM_DIR}/bin/clang" >&2
        exit 1
    fi
    EXTRA_MOUNTS+=(-v "${LLVM_DIR}:/opt/llvm:ro")
    LLVM_BIN="/opt/llvm/bin/"
fi

# Stage config file in a temporary read-only mount directory
CFG_STAGE="${OUT_DIR}/.config-stage"
mkdir -p "$CFG_STAGE"
cp "$CONFIG_FILE" "${CFG_STAGE}/kernel.config"
trap 'rm -rf "$CFG_STAGE"' EXIT

echo "=================================================================="
echo " Linux Kernel Container Build"
echo "------------------------------------------------------------------"
echo " Image        : ${IMAGE} (slug: ${IMAGE_SLUG})"
echo " Package Type : ${PKG_TYPE}"
echo " Source       : ${SOURCE_DIR} (mounted :ro)"
echo " Config       : ${CONFIG_FILE}"
echo " LocalVersion : ${LOCALVERSION}"
echo " Release      : ${PKG_RELEASE}"
echo " Toolchain    : $( [[ "$USE_LLVM" -eq 1 ]] && echo "LLVM (${LLVM_DIR:-container})" || echo "GCC (container)" )"
echo " Jobs         : ${JOBS}"
echo " Caches       : ccache=${CACHE_CCACHE}"
echo "                pkg=${CACHE_PKG}"
echo "                build=${CACHE_BUILD}"
echo " Output       : ${OUT_DIR}"
echo "=================================================================="

# 4. Run build inside container, logging stdout+stderr to build.log
set +e
"$RUNTIME" run --rm "${PLATFORM_ARGS[@]}" \
    -v "${SOURCE_DIR}:/src:ro" \
    -v "${CFG_STAGE}:/config:ro" \
    -v "${KERNEL_ROOT}/scripts/container-build.sh:/usr/local/bin/container-build.sh:ro" \
    -v "${CACHE_BUILD}:/work" \
    -v "${CACHE_CCACHE}:/cache/ccache" \
    -v "${CACHE_PKG}:/cache/pkg" \
    -v "${OUT_DIR}:/out" \
    "${EXTRA_MOUNTS[@]}" \
    -e "IMAGE_NAME=${IMAGE}" \
    -e "PKG_TYPE=${PKG_TYPE}" \
    -e "KERNEL_LOCALVERSION=${LOCALVERSION}" \
    -e "PKG_RELEASE=${PKG_RELEASE}" \
    -e "JOBS=${JOBS}" \
    -e "WITH_DBG=${WITH_DBG}" \
    -e "CLEAN_BUILD=${CLEAN_BUILD}" \
    -e "USE_CCACHE=${USE_CCACHE}" \
    -e "USE_LLVM=${USE_LLVM}" \
    -e "LLVM_BIN=${LLVM_BIN}" \
    -e "SKIP_DEPS=${SKIP_DEPS}" \
    -e "CCACHE_MAXSIZE=${CCACHE_MAXSIZE}" \
    "$IMAGE" \
    /usr/local/bin/container-build.sh 2>&1 | tee "${OUT_DIR}/build.log"
BUILD_RC="${PIPESTATUS[0]}"
set -e

if [[ "$BUILD_RC" -ne 0 ]]; then
    echo "[ERROR] Build failed with exit code ${BUILD_RC}. See log: ${OUT_DIR}/build.log" >&2
    exit "$BUILD_RC"
fi

# 5. Update latest symlink on success
ln -sfn "$BUILD_ID" "${OUT_BASE}/latest"

echo "=================================================================="
echo " Build Complete!"
echo " Output Dir   : ${OUT_DIR}"
echo " Latest Link  : ${OUT_BASE}/latest"
echo "=================================================================="
ls -lh "${OUT_DIR}"/*.deb "${OUT_DIR}"/*.rpm 2>/dev/null || true
