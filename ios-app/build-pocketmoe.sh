#!/bin/bash
# Build the independent iOS library from a local checkout or a CI-pinned sibling.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
engine="$(cd "$1" && pwd)"
rustup target add aarch64-apple-ios
cd "$engine"
export IPHONEOS_DEPLOYMENT_TARGET=17.0
cargo build --locked --release -p pmoe-ffi --features metal --target aarch64-apple-ios
mkdir -p "$here/PocketMoECore/include" "$here/PocketMoECore/lib"
cp include/pocketmoe.h "$here/PocketMoECore/include/"
cp target/aarch64-apple-ios/release/libpocketmoe.a "$here/PocketMoECore/lib/"
