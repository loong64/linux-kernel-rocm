#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KERNEL_ROOT="${KERNEL_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
IMAGES_FILE="${KERNEL_ROOT}/configs/images.list"
EXTRA_ARGS=()
FILTER=""
CONTINUE_ON_ERROR=1

usage() {
    cat <<EOF
Usage: $(basename "$0") [options] [-- <extra args passed to build.sh>]

Batch-build Linux 6.18.15 kernel packages across all images in ${IMAGES_FILE}.

Options:
  -f, --file <PATH>     Path to images list file (default: ${IMAGES_FILE})
  --filter <PATTERN>    Only build images matching regex pattern (e.g. 'anolis|openeuler')
  --fail-fast           Stop immediately on first failed image (default: continue all)
  -h, --help            Show this help message

Examples:
  $(basename "$0")
  $(basename "$0") --filter 'anolis|openeuler|kylin' -- --pull
  $(basename "$0") -- --localversion -rocm-loong64 --release 2
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -f|--file) IMAGES_FILE="$2"; shift 2 ;;
        --filter) FILTER="$2"; shift 2 ;;
        --fail-fast) CONTINUE_ON_ERROR=0; shift ;;
        --) shift; EXTRA_ARGS+=("$@"); break ;;
        -h|--help) usage; exit 0 ;;
        *) EXTRA_ARGS+=("$1"); shift ;;
    esac
done

if [[ ! -f "$IMAGES_FILE" ]]; then
    echo "[ERROR] Images file not found: $IMAGES_FILE" >&2
    exit 1
fi

PASSED=()
FAILED=()

while IFS= read -r line; do
    line="${line%%#*}"
    line="$(echo "$line" | xargs)"
    [[ -z "$line" ]] && continue

    read -r img slug <<< "$line"
    if [[ -n "$FILTER" && ! "$img $slug" =~ $FILTER ]]; then
        continue
    fi

    cmd=("${KERNEL_ROOT}/scripts/build.sh" --image "$img")
    [[ -n "${slug:-}" ]] && cmd+=(--name "$slug")
    if [[ ${#EXTRA_ARGS[@]} -gt 0 ]]; then
        cmd+=("${EXTRA_ARGS[@]}")
    fi

    echo ""
    echo ">>> [build-all] Building: ${img} (${slug:-auto})"
    if "${cmd[@]}"; then
        PASSED+=("${img}")
    else
        FAILED+=("${img}")
        if [[ "$CONTINUE_ON_ERROR" -eq 0 ]]; then
            echo "[ERROR] Stopping on failure (--fail-fast): ${img}" >&2
            exit 1
        fi
    fi
done < "$IMAGES_FILE"

echo ""
echo "=================================================================="
echo " Batch Build Summary"
echo "------------------------------------------------------------------"
echo " Succeeded (${#PASSED[@]}): ${PASSED[*]:-none}"
echo " Failed    (${#FAILED[@]}): ${FAILED[*]:-none}"
echo "=================================================================="

[[ ${#FAILED[@]} -eq 0 ]]
