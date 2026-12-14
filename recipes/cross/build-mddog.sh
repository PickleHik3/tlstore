#!/bin/bash
# build-mddog.sh — cross-compile mddog (`mdd`), the Markdown reader that draws the page as
# pictures, for Android (aarch64, or x86_64 with TL_ARCH=x86_64) from a Linux host.
#
# Upstream builds for macOS and Linux only. 0001-mddog-android.patch is what Android needs:
#   - the platform guard lets Android through (it takes the Linux code everywhere else);
#   - mddog keeps every page tile in POSIX shared memory, which Android does not have: an
#     anonymous memory file (memfd_create, by raw syscall, since bionic exports it only from
#     API 30) gives the same mapping, and a terminal is never offered t=s;
#   - fontdb reads no system fonts on Android, so the phone's (/system/fonts), the prefix's
#     ($PREFIX/share/fonts) and the user's (~/.fonts, ~/.local/share/fonts, ~/.termux/fonts) are
#     loaded by hand, with Roboto and Droid Sans Mono as last fallbacks;
#   - pictures from the web are checked against the bundled roots: Android's platform verifier
#     needs a Java VM, which a terminal program has none of.
#
# mddog links against nothing outside Bionic and reads its prefix from the environment, so no
# Termux sysroot is needed and one build serves every edition.
#
# Requires: rustup with the <arch>-linux-android target, the Android NDK, and git.
set -euo pipefail

MDDOG_URL="https://github.com/qu8n/mddog.git"
MDDOG_COMMIT="4f3b2c6dd4cb13b4ecab91cbe76f3c688c2b4f55"   # v1.15.1
MDDOG_VERSION="1.15.1"
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PATCH="$SCRIPT_DIR/0001-mddog-android.patch"

TL_NDK=${TL_NDK:-"$HOME/android-sdk/ndk/27.2.12479018"}
TL_OUT=${TL_OUT:-"$PWD/out"}
TL_BUILD_DIR=${TL_BUILD_DIR:-"$PWD/build-mddog"}
TL_ANDROID_API=${TL_ANDROID_API:-26}
TL_ARCH=${TL_ARCH:-aarch64}
TL_TRIPLE=${TL_TRIPLE:-$TL_ARCH-linux-android}
# The names cargo and the cc crate read their per-target settings under.
triple_env=${TL_TRIPLE//-/_}
triple_env_upper=${triple_env^^}

NDK_BIN="$TL_NDK/toolchains/llvm/prebuilt/linux-x86_64/bin"
[ -d "$NDK_BIN" ] || { echo "error: NDK not found at $TL_NDK (set TL_NDK)" >&2; exit 1; }

rustup target list --installed 2>/dev/null | grep -qx "$TL_TRIPLE" || {
    echo "error: rust target missing — run: rustup target add $TL_TRIPLE" >&2
    exit 1
}

mkdir -p "$TL_OUT" "$TL_BUILD_DIR"
source_dir="$TL_BUILD_DIR/source"

if [ ! -d "$source_dir/.git" ]; then
    echo "Fetching mddog v$MDDOG_VERSION ($MDDOG_COMMIT)..."
    git init -q "$source_dir"
    git -C "$source_dir" remote add origin "$MDDOG_URL"
    git -C "$source_dir" fetch -q --depth 1 origin "$MDDOG_COMMIT"
    git -C "$source_dir" checkout -q --detach FETCH_HEAD
    echo "Applying the Android patch..."
    git -C "$source_dir" apply "$PATCH"
fi

echo "Building..."
(
    cd "$source_dir"
    # The tree-sitter grammars are C, some with C++ scanners; the cc crate compiles them.
    export "CARGO_TARGET_${triple_env_upper}_LINKER=$NDK_BIN/$TL_TRIPLE$TL_ANDROID_API-clang"
    export "CC_${triple_env}=$NDK_BIN/$TL_TRIPLE$TL_ANDROID_API-clang"
    export "CXX_${triple_env}=$NDK_BIN/$TL_TRIPLE$TL_ANDROID_API-clang++"
    export "AR_${triple_env}=$NDK_BIN/llvm-ar"
    cargo build --release --locked --target "$TL_TRIPLE"
)

# The release profile already strips; llvm-strip only copies the result under its installed name.
"$NDK_BIN/llvm-strip" -o "$TL_OUT/mdd" \
    "$source_dir/target/$TL_TRIPLE/release/mdd"

echo
echo "Built: $TL_OUT/mdd"
"$NDK_BIN/llvm-readelf" -d "$TL_OUT/mdd" | grep -E "NEEDED|RUNPATH" || true
