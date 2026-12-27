#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Optional helper to stage KRuntime_6_18_4K.framework from a build of
# Kimi-syl/Kernarium into ios-app/Frameworks/ so PocketLLM can boot a real
# Linux 6.18 UML guest in-process via KernariumLinuxEngine.
#
# Usage:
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

MODE="${1:-}"
ARG="${2:-}"

copy_framework() {
    local src_root="$1"
    local fw
    fw="$(find "$src_root" -path "*KRuntime_6_18_4K.xcframework/ios-arm64/KRuntime_6_18_4K.framework" -type d | head -1 || true)"
    if [ -z "$fw" ]; then
        fw="$(find "$src_root" -name "KRuntime_6_18_4K.framework" -type d | head -1 || true)"
    fi
    if [ -z "$fw" ]; then
        echo "error: KRuntime_6_18_4K.framework not found under $src_root" >&2
        exit 1
    fi
    rm -rf "$DEST_DIR/KRuntime_6_18_4K.framework"
    cp -R "$fw" "$DEST_DIR/KRuntime_6_18_4K.framework"
    echo "Staged $DEST_DIR/KRuntime_6_18_4K.framework"
}

case "$MODE" in
    --from-dir)
        [ -n "$ARG" ] || { echo "error: --from-dir requires a path" >&2; exit 1; }
        copy_framework "$ARG"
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
        copy_framework "$TMP"
        ;;
    *)
        echo "Usage: $0 [--from-dir PATH | --from-gh Kimi-syl/Kernarium]" >&2
        exit 1
        ;;
esac
