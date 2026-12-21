#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KERNEL_ROOT="${KERNEL_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
KERNEL_VERSION="${KERNEL_VERSION:-6.18.15}"
TARBALL="${TARBALL:-${KERNEL_ROOT}/sources/tarballs/linux_${KERNEL_VERSION}.orig.tar.xz}"
PATCH_DIR="${PATCH_DIR:-${KERNEL_ROOT}/patches}"
SERIES_FILE="${SERIES_FILE:-${PATCH_DIR}/series}"
SOURCE_DIR="${SOURCE_DIR:-${KERNEL_ROOT}/sources/linux-${KERNEL_VERSION}}"
FORCE=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Extract upstream Linux kernel tarball and apply all patches in patches/series.
Idempotent: skips work if tarball + series + patches checksum matches existing tree.

Options:
  --version <VER>     Kernel version (default: ${KERNEL_VERSION})
  --tarball <PATH>    Path to kernel tarball (default: ${TARBALL})
  --patch-dir <DIR>   Path to patches directory (default: ${PATCH_DIR})
  --series <FILE>     Path to patch series file (default: ${SERIES_FILE})
  --source-dir <DIR>  Target prepared source directory (default: ${SOURCE_DIR})
  --force             Force clean re-extraction and re-patching
  -h, --help          Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) KERNEL_VERSION="$2"; shift 2 ;;
        --tarball) TARBALL="$2"; shift 2 ;;
        --patch-dir) PATCH_DIR="$2"; shift 2 ;;
        --series) SERIES_FILE="$2"; shift 2 ;;
        --source-dir) SOURCE_DIR="$2"; shift 2 ;;
        --force) FORCE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
    esac
done

if [[ ! -f "$TARBALL" ]]; then
    mkdir -p "$(dirname "$TARBALL")"
    MAJOR="${KERNEL_VERSION%%.*}"
    REPO="${GITHUB_REPOSITORY:-loong64/linux-kernel-rocm}"
    TMP_TARBALL="${TARBALL}.part.$$"
    trap 'rm -f "$TMP_TARBALL"' EXIT
    echo "[prepare-source] Tarball not found locally, downloading linux ${KERNEL_VERSION} ..."
    if ! curl -fL --retry 3 -o "$TMP_TARBALL" \
        "https://github.com/${REPO}/releases/download/${KERNEL_VERSION}/linux_${KERNEL_VERSION}.orig.tar.xz"; then
        echo "[prepare-source] Release tarball not found, falling back to kernel.org ..."
        curl -fL --retry 3 -o "$TMP_TARBALL" \
            "https://cdn.kernel.org/pub/linux/kernel/v${MAJOR}.x/linux-${KERNEL_VERSION}.tar.xz"
    fi
    mv "$TMP_TARBALL" "$TARBALL"
    trap - EXIT
fi

if [[ ! -f "$SERIES_FILE" ]]; then
    echo "[ERROR] Patch series file not found: $SERIES_FILE" >&2
    exit 1
fi

# Collect active patch entries from series
PATCH_LIST=()
while IFS= read -r line; do
    # Trim leading/trailing whitespace
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    patch_rel="${line%% *}"
    if [[ ! -f "${PATCH_DIR}/${patch_rel}" ]]; then
        echo "[ERROR] Patch listed in series not found: ${PATCH_DIR}/${patch_rel}" >&2
        exit 1
    fi
    PATCH_LIST+=("$patch_rel")
done < "$SERIES_FILE"

# Compute deterministic fingerprint of tarball metadata + series + all patch contents
compute_fingerprint() {
    {
        stat -c '%n %s %Y' "$TARBALL"
        sha256sum "$SERIES_FILE"
        for p in "${PATCH_LIST[@]}"; do
            sha256sum "${PATCH_DIR}/${p}"
        done
    } | sha256sum | awk '{print $1}'
}

FINGERPRINT="$(compute_fingerprint)"
STAMP_FILE="${SOURCE_DIR}/.prepared.sha256"

if [[ "$FORCE" -eq 0 && -d "$SOURCE_DIR" && -f "$STAMP_FILE" ]]; then
    EXISTING="$(cat "$STAMP_FILE" 2>/dev/null || true)"
    if [[ "$EXISTING" == "$FINGERPRINT" ]]; then
        echo "[prepare-source] Source tree is up-to-date (${SOURCE_DIR}, ${#PATCH_LIST[@]} patches, sha=${FINGERPRINT:0:12})"
        exit 0
    fi
fi

TMP_BASE="$(dirname "$SOURCE_DIR")/.prepare-tmp.$$"
trap 'rm -rf "$TMP_BASE"' EXIT
mkdir -p "$TMP_BASE"

echo "[prepare-source] Extracting $(basename "$TARBALL") ..."
tar -xf "$TARBALL" -C "$TMP_BASE"

# Locate extracted top-level directory
EXTRACTED_DIR="$(find "$TMP_BASE" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
if [[ -z "$EXTRACTED_DIR" || ! -f "${EXTRACTED_DIR}/Makefile" ]]; then
    echo "[ERROR] Could not find kernel Makefile inside extracted tarball" >&2
    exit 1
fi

echo "[prepare-source] Applying ${#PATCH_LIST[@]} patches from ${SERIES_FILE} ..."
APPLIED_LOG="${EXTRACTED_DIR}/.patches.applied"
: > "$APPLIED_LOG"

idx=0
for p in "${PATCH_LIST[@]}"; do
    idx=$((idx + 1))
    patch_file="${PATCH_DIR}/${p}"
    if ! patch -p1 --batch --forward -d "$EXTRACTED_DIR" -i "$patch_file" >/dev/null 2>&1; then
        echo "[ERROR] Failed to apply patch [${idx}/${#PATCH_LIST[@]}]: ${p}" >&2
        # Re-run with verbose output so the user sees the exact conflict
        patch -p1 --batch --forward --dry-run -d "$EXTRACTED_DIR" -i "$patch_file" || true
        exit 1
    fi
    echo "$p" >> "$APPLIED_LOG"
done

echo "$FINGERPRINT" > "${EXTRACTED_DIR}/.prepared.sha256"

# Atomic-ish swap into place
if [[ -d "$SOURCE_DIR" ]]; then
    OLD_DIR="${SOURCE_DIR}.old.$$"
    mv "$SOURCE_DIR" "$OLD_DIR"
    mv "$EXTRACTED_DIR" "$SOURCE_DIR"
    rm -rf "$OLD_DIR"
else
    mv "$EXTRACTED_DIR" "$SOURCE_DIR"
fi

echo "[prepare-source] Done: ${SOURCE_DIR} (${#PATCH_LIST[@]} patches applied, sha=${FINGERPRINT:0:12})"
