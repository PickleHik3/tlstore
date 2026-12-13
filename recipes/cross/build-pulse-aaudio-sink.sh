#!/bin/bash
# build-pulse-aaudio-sink.sh — Termux's PulseAudio module-aaudio-sink.so rebuilt with one patch,
# packed as a small overlay for tlstore's pulse-aaudio-sink item (an archive item), on a Linux
# host with Docker.
#
# Termux's AAudio sink stops and closes its stream on the sink's own thread, while the stream's
# data callback waits for that thread: whenever a callback is in flight the server deadlocks and
# stops answering. module-suspend-on-idle suspends the sink 5 s after the last sound, so sound
# stops for good after a pause (measured on a phone 2026-12-13: play, pause 5 s, play hung within
# 2-21 cycles, in every AAudio performance mode). 0001-pulseaudio-aaudio-sink-no-deadlock.patch
# stops and closes the stream on a thread of its own. It touches module-aaudio-sink.c only, so the
# overlay is that one module; the launcher's sound server loads it by path in place of Termux's
# when the overlay's PULSEAUDIO_VERSION names the installed PulseAudio release, and falls back to
# Termux's module when it does not load.
#
# The build is Termux's own: termux-packages at the pinned commit, the patch applied to
# packages/pulseaudio, then `./scripts/run-docker.sh ./build-package.sh -I -a <arch> pulseaudio`
# in Termux's package-builder image. The module comes out of the resulting pulseaudio .deb.
#
# Output: $TL_OUT/pulse-aaudio-sink, a .tar.gz with, at its top level,
#   lib/module-aaudio-sink.so  the patched module (the file name is how PulseAudio finds its
#                              entry points, so it keeps Termux's)
#   PULSEAUDIO_VERSION         one line, the Termux pulseaudio package version it was built from
#   bin/tl-pulse-aaudio        the program the item's wrapper runs; prints the module's path
#
# EVERY TERMUX PULSEAUDIO BUMP: a module loads only into the PulseAudio it was built with (it
# links libpulsecore-<version>.so). When Termux moves its pulseaudio package, move the two pins
# below together, check the patch still applies, and rebuild the item. The launcher reads
# PULSEAUDIO_VERSION to know when the overlay is stale.
#
# com.termux edition only, like mesa-wayland-egl. Env: TL_ARCH (aarch64 default, or x86_64),
# TL_OUT, TL_BUILD_DIR.
set -euo pipefail

# The one pin: the Termux pulseaudio package version this overlay targets. The commit below must
# have exactly that version; the script stops if the package it builds reports another.
PULSEAUDIO_VERSION=${PULSEAUDIO_VERSION:-17.0-5}
TERMUX_PACKAGES_URL="https://github.com/termux/termux-packages.git"
TERMUX_PACKAGES_COMMIT=${TERMUX_PACKAGES_COMMIT:-a7e14ba66fae1c2f54149fa633dba8988e987d98}   # pulseaudio 17.0-5, 2026-12-09

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
PATCH="$SCRIPT_DIR/0001-pulseaudio-aaudio-sink-no-deadlock.patch"
LAUNCHER_SCRIPT="$SCRIPT_DIR/pulse-aaudio-sink/tl-pulse-aaudio"

TL_OUT=${TL_OUT:-"$PWD/out"}
TL_BUILD_DIR=${TL_BUILD_DIR:-"$PWD/build-pulse-aaudio-sink"}
TL_ARCH=${TL_ARCH:-aarch64}
TL_TERMUX_ARCH=${TL_TERMUX_ARCH:-$TL_ARCH}
case "$TL_TERMUX_ARCH" in aarch64|x86_64) ;; *) echo "error: unsupported architecture $TL_TERMUX_ARCH" >&2; exit 2 ;; esac

for tool in git docker dpkg-deb tar gzip; do
    command -v "$tool" >/dev/null 2>&1 || { echo "error: $tool is required" >&2; exit 1; }
done

mkdir -p "$TL_OUT" "$TL_BUILD_DIR"
src="$TL_BUILD_DIR/termux-packages"
if [ ! -d "$src/.git" ]; then
    rm -rf "$src"
    git init -q "$src"
    git -C "$src" remote add origin "$TERMUX_PACKAGES_URL"
fi
if [ "$(git -C "$src" rev-parse -q --verify HEAD 2>/dev/null || true)" != "$TERMUX_PACKAGES_COMMIT" ]; then
    git -C "$src" fetch -q --depth 1 origin "$TERMUX_PACKAGES_COMMIT"
    git -C "$src" checkout -q --detach FETCH_HEAD
fi
[ "$(git -C "$src" rev-parse HEAD)" = "$TERMUX_PACKAGES_COMMIT" ] || {
    echo "error: the termux-packages checkout is not at $TERMUX_PACKAGES_COMMIT" >&2
    exit 1
}
# A rerun starts from the pinned pulseaudio directory, without the patch an earlier run applied.
git -C "$src" clean -fdq packages/pulseaudio
git -C "$src" checkout -q -- packages/pulseaudio

# The commit must carry the pulseaudio version this overlay says it targets.
build_sh="$src/packages/pulseaudio/build.sh"
pkg_version=$(sed -n 's/^TERMUX_PKG_VERSION=["'\'']\{0,1\}\([^"'\'']*\)["'\'']\{0,1\}$/\1/p' "$build_sh" | head -1)
pkg_revision=$(sed -n 's/^TERMUX_PKG_REVISION=["'\'']\{0,1\}\([^"'\'']*\)["'\'']\{0,1\}$/\1/p' "$build_sh" | head -1)
[ "$pkg_version${pkg_revision:+-$pkg_revision}" = "$PULSEAUDIO_VERSION" ] || {
    echo "error: termux-packages $TERMUX_PACKAGES_COMMIT has pulseaudio $pkg_version${pkg_revision:+-$pkg_revision}, not $PULSEAUDIO_VERSION" >&2
    exit 1
}

git -C "$src" apply "$PATCH"

echo "Building pulseaudio $PULSEAUDIO_VERSION for $TL_TERMUX_ARCH in Termux's package-builder image..."
(
    cd "$src"
    mkdir -p output
    rm -f output/pulseaudio_*.deb
    ./scripts/run-docker.sh ./build-package.sh -I -a "$TL_TERMUX_ARCH" pulseaudio
)

deb=$(find "$src/output" -name "pulseaudio_*_$TL_TERMUX_ARCH.deb" | head -1)
[ -n "$deb" ] || { echo "error: the build left no pulseaudio .deb under $src/output" >&2; exit 1; }
built_version=$(dpkg-deb -f "$deb" Version)
[ "$built_version" = "$PULSEAUDIO_VERSION" ] || {
    echo "error: the build made pulseaudio $built_version, but PULSEAUDIO_VERSION is $PULSEAUDIO_VERSION" >&2
    exit 1
}

stage="$TL_BUILD_DIR/stage"
rm -rf "$stage" "$TL_BUILD_DIR/deb-x"
mkdir -p "$stage/lib" "$stage/bin" "$TL_BUILD_DIR/deb-x"
dpkg-deb -x "$deb" "$TL_BUILD_DIR/deb-x"
module=$(find "$TL_BUILD_DIR/deb-x" -path '*/usr/lib/pulseaudio/modules/module-aaudio-sink.so' -type f | head -1)
[ -n "$module" ] || { echo "error: no module-aaudio-sink.so in $deb" >&2; exit 1; }
cp "$module" "$stage/lib/module-aaudio-sink.so"
printf '%s\n' "$PULSEAUDIO_VERSION" > "$stage/PULSEAUDIO_VERSION"
cp "$LAUNCHER_SCRIPT" "$stage/bin/tl-pulse-aaudio"
chmod 755 "$stage/bin/tl-pulse-aaudio"
chmod 644 "$stage/lib/module-aaudio-sink.so" "$stage/PULSEAUDIO_VERSION"

# Reproducible: sorted names, root ownership, no times, no name in the gzip header.
(cd "$stage" && tar --sort=name --owner=0 --group=0 --numeric-owner --mtime='UTC 2020-01-01' \
    -cf - . | gzip -n -9 > "$TL_OUT/pulse-aaudio-sink")

echo
echo "Built: $TL_OUT/pulse-aaudio-sink (pulseaudio $PULSEAUDIO_VERSION, $TL_TERMUX_ARCH)"
tar tzf "$TL_OUT/pulse-aaudio-sink"
