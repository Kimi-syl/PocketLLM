#!/usr/bin/env bash
# Fetches the compiled Phonon runtime (PhononCore.xcframework) that the vendored
# PhononTTS sources link against.
#
# It is not committed for the same reason llama.cpp and stable-diffusion.cpp are
# not: it is a ~50 MB prebuilt static library per platform slice, and this
# repository already keeps its native dependencies out of git. The checksum is
# the exact one the upstream Swift package pins for this release, so a downloaded
# archive is byte-identical to what SwiftPM would have resolved.
#
# Run from anywhere; writes ios-app/PhononCore/{lib,include}. Safe to re-run.
set -euo pipefail

VERSION="v0.10.2"
URL="https://github.com/gradium-ai/xn-ptts/releases/download/${VERSION}/PhononCore.xcframework.zip"
# From SHA256SUMS of gradium-ai/xn-ptts v0.10.2 (iOS 27 Core ML fixes + zero-copy driver).
SHA256="92a4c1c154f311deed11eb7c4c4d6e58ccb6e72c122da10d1c6e3f8c5a2ac648"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST="${HERE}/PhononCore"
LIB="${DEST}/lib/libptts_ffi.a"
MODEL_URL="https://github.com/gradium-ai/xn-ptts/releases/download/${VERSION}/phonon-31m-en-coreml.zip"
MODEL_DEST="${HERE}/PhononModels/phonon-31m-en"

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

if [[ -f "${LIB}" ]]; then
    echo "fetch-phonon-core: runtime already present at ${LIB}"
else
    echo "fetch-phonon-core: downloading runtime ${VERSION}…"
    curl -sSL --fail -o "${TMP}/core.zip" "${URL}"

    ACTUAL="$(shasum -a 256 "${TMP}/core.zip" 2>/dev/null || sha256sum "${TMP}/core.zip")"
    ACTUAL="${ACTUAL%% *}"
    if [[ "${ACTUAL}" != "${SHA256}" ]]; then
        echo "fetch-phonon-core: checksum mismatch" >&2
        echo "  expected ${SHA256}" >&2
        echo "  actual   ${ACTUAL}" >&2
        exit 1
    fi

    unzip -q "${TMP}/core.zip" -d "${TMP}/x"
    SLICE="${TMP}/x/PhononCore.xcframework/ios-arm64"
    if [[ ! -f "${SLICE}/libptts_ffi.a" ]]; then
        echo "fetch-phonon-core: archive has no ios-arm64 slice" >&2
        exit 1
    fi

    mkdir -p "${DEST}/lib" "${DEST}/include"
    cp "${SLICE}/libptts_ffi.a" "${LIB}"
    cp "${SLICE}/Headers/"* "${DEST}/include/"
    echo "fetch-phonon-core: installed $(du -h "${LIB}" | cut -f1) runtime into ${DEST}"
fi

# Prebundle the Apache-2.0 Phonon 31M English Core ML model so speech works out
# of the box on first launch without requiring a separate manual download.
if [[ -f "${MODEL_DEST}/bundle.json" ]]; then
    echo "fetch-phonon-core: 31M model bundle already present at ${MODEL_DEST}"
else
    echo "fetch-phonon-core: downloading prebundled phonon-31m-en Core ML bundle (${VERSION})…"
    curl -sSL --fail -o "${TMP}/phonon-31m-en-coreml.zip" "${MODEL_URL}"
    unzip -q "${TMP}/phonon-31m-en-coreml.zip" -d "${TMP}/m"
    MANIFEST="$(find "${TMP}/m" -name "bundle.json" -print -quit)"
    if [[ -z "${MANIFEST}" ]]; then
        echo "fetch-phonon-core: phonon-31m-en-coreml.zip has no bundle.json" >&2
        exit 1
    fi
    SRC_DIR="$(dirname "${MANIFEST}")"
    rm -rf "${MODEL_DEST}"
    mkdir -p "$(dirname "${MODEL_DEST}")"
    mv "${SRC_DIR}" "${MODEL_DEST}"
    echo "fetch-phonon-core: prebundled $(du -sh "${MODEL_DEST}" | cut -f1) model into ${MODEL_DEST}"
fi
