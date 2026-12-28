#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Stages KRuntime_6_18_4K.framework and its required @rpath companion frameworks
# (KosmicKrisp, MesaEGL, MesaGallium) from Kimi-syl/Kernarium into
# ios-app/Frameworks/ so PocketLLM can boot a real Linux 6.18 UML guest
# in-process via KernariumLinuxEngine.
#
# Usage:
#   # Default: download pinned release archive from Kimi-syl/Kernarium
#   ./ios-app/scripts/fetch-kernarium-runtime.sh
#
#   # Option A: Copy from a local Kimi-syl/Kernarium build output
#   ./ios-app/scripts/fetch-kernarium-runtime.sh --from-dir /path/to/Kernarium/.build/kernarium-xcframeworks
#
#   # Option B: Download the latest runtime-xcframeworks artifact via GitHub CLI
#   ./ios-app/scripts/fetch-kernarium-runtime.sh --from-gh Kimi-syl/Kernarium
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DEST_DIR="$IOS_DIR/Frameworks"
mkdir -p "$DEST_DIR"

RELEASE_TAG="kernarium-runtime-v65"
RELEASE_URL="https://github.com/Kimi-syl/Kernarium/releases/download/${RELEASE_TAG}/kernarium-linux-runtime-ios-arm64.zip"
RELEASE_SHA256="c87e25dddf1ee40a8eebb68af97ba9e668a8d9576f74910ebcb0bc54496c1098"

REQUIRED_FRAMEWORKS=(
    "KRuntime_6_18_4K.framework"
    "KosmicKrisp.framework"
    "MesaEGL.framework"
    "MesaGallium.framework"
)

MODE="${1:---from-release}"
ARG="${2:-}"

copy_frameworks() {
    local src_root="$1"
    for name in "${REQUIRED_FRAMEWORKS[@]}"; do
        local base="${name%.framework}"
        local fw
        fw="$(find "$src_root" -path "*${base}.xcframework/ios-arm64/${name}" -type d | head -1 || true)"
        if [ -z "$fw" ]; then
            fw="$(find "$src_root" -name "${name}" -type d | head -1 || true)"
        fi
        if [ -z "$fw" ]; then
            echo "error: ${name} not found under $src_root" >&2
            exit 1
        fi
        rm -rf "$DEST_DIR/${name}"
        cp -R "$fw" "$DEST_DIR/${name}"
        echo "Staged $DEST_DIR/${name}"
    done
}

all_present() {
    for name in "${REQUIRED_FRAMEWORKS[@]}"; do
        [ -d "$DEST_DIR/${name}" ] || return 1
    done
    return 0
}

case "$MODE" in
    --from-release)
        if all_present; then
            echo "fetch-kernarium-runtime: all 4 runtime frameworks already present in $DEST_DIR"
            exit 0
        fi
        TMP="$(mktemp -d)"
        trap 'rm -rf "$TMP"' EXIT
        echo "fetch-kernarium-runtime: downloading ${RELEASE_TAG}..."
        curl -sSL --fail -o "$TMP/runtime.zip" "$RELEASE_URL"
        ACTUAL="$(shasum -a 256 "$TMP/runtime.zip" 2>/dev/null || sha256sum "$TMP/runtime.zip")"
        ACTUAL="${ACTUAL%% *}"
        if [ "$ACTUAL" != "$RELEASE_SHA256" ]; then
            echo "fetch-kernarium-runtime: checksum mismatch" >&2
            echo "  expected $RELEASE_SHA256" >&2
            echo "  actual   $ACTUAL" >&2
            exit 1
        fi
        unzip -q "$TMP/runtime.zip" -d "$TMP/x"
        copy_frameworks "$TMP/x"
        ;;
    --from-dir)
        [ -n "$ARG" ] || { echo "error: --from-dir requires a path" >&2; exit 1; }
        copy_frameworks "$ARG"
        ;;
    --from-gh)
        REPO="${ARG:-Kimi-syl/Kernarium}"
        command -v gh >/dev/null || { echo "error: gh CLI is required for --from-gh" >&2; exit 1; }
        TMP="$(mktemp -d)"
        trap 'rm -rf "$TMP"' EXIT
        RUN_ID="$(gh api "repos/$REPO/actions/runs?status=success&per_page=10" --jq '[.workflow_runs[] | select(.name | contains("Kernarium")) | .id][0] // empty')"
        [ -n "$RUN_ID" ] || { echo "error: no successful Kernarium CI run found in $REPO" >&2; exit 1; }
        echo "Downloading runtime-xcframeworks from $REPO run #$RUN_ID..."
        gh run download "$RUN_ID" -R "$REPO" -n runtime-xcframeworks -D "$TMP"
        copy_frameworks "$TMP"
        ;;
    *)
        echo "Usage: $0 [--from-release | --from-dir PATH | --from-gh Kimi-syl/Kernarium]" >&2
        exit 1
        ;;
esac
