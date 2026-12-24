#!/bin/bash
# build-mesa-wayland-egl.sh — Termux's Mesa libEGL_mesa.so.0 and Turnip rebuilt with four patches, packed as a
# small overlay for tlstore's mesa-wayland-egl item (an archive item), on a Linux host with Docker.
#
# Under Termux Launcher's Wayland Display there is no DRM render node, so stock Mesa's Wayland EGL
# falls back to llvmpipe. 0001-mesa-egl-wayland-kopper-dri2-without-render-node.patch (the patch
# Termux's packages/mesa would carry as 0021) makes the Wayland platform take the wl_shm + kopper
# path with the GPU's Vulkan device when LIBGL_KOPPER_DRI2=1 is set, the way X11 already does. It
# touches src/egl/drivers/dri2/platform_wayland.c only.
#
# The overlay carries its own libgallium-<version>.so, the driver library libEGL_mesa.so.0 names by
# version, so it keeps working when Termux moves its mesa package. LLVM is linked
# into it: Termux's build loads libLLVM.so, whose next major version would break a copy the same
# way, and without LLVM there is no llvmpipe, which Mesa falls back to on a GPU Turnip does not
# drive. Libraries not in the overlay stay the stock ones.
#
# 0002-mesa-vulkan-wsi-wayland-acquire-fence.patch (0022 in packages/mesa) lets the Vulkan
# Wayland WSI hand each frame's "GPU finished" sync_file to the compositor over
# zwp_linux_explicit_synchronization_v1, and stay on dma-bufs under MESA_VK_WSI_DEBUG=sw when the
# compositor takes those fences. Turnip on KGSL has no DRM syncobj and pong-class kernels have no
# dma-buf sync_file ioctls, so stock Mesa sends a frame with no fence at all. The WSI is linked
# into each Vulkan driver, so the overlay also carries Turnip (libvulkan_freedreno.so) and an ICD
# file naming it; Zink presents through the same WSI.
#
# 0003-mesa-vulkan-wsi-wayland-host-buffers.patch (0023 in packages/mesa) makes a Vulkan swapchain
# draw into buffers the compositor lends over its private tl_buffer_pool_v1 protocol, so the
# compositor shows each frame without copying it: the WSI asks for one buffer per image, blits
# each frame (a BGRA one converted to RGBA) into it with the GPU, and follows the row length the
# compositor picked. A compositor without the protocol, a refusal, or TL_NO_HOST_BUFFERS=1 in the
# app's environment leaves the stock swapchain. GL apps on Zink present through the same WSI.
#
# 0004-mesa-egl-wayland-swrast-host-buffers.patch (0024 in packages/mesa) does the same for the
# EGL Wayland software-presenting path (virgl: GALLIUM_DRIVER=virpipe, LIBGL_DRI3_DISABLE=1,
# LIBGL_KOPPER_DISABLE=1): with tl_buffer_pool_v1 version 2 (allocate_cpu) each back buffer is a
# CPU-writable dma-buf the compositor lends, written with DMA_BUF_IOCTL_SYNC brackets and wrapped
# through zwp_linux_dmabuf_v1, so the compositor shows each frame without copying it. The lent bytes
# are R,G,B,A (XBGR8888/ABGR8888); the driver's BGRA frames are swizzled on the copy into them.
# Anything else keeps wl_shm, as does TL_NO_HOST_BUFFERS=1. It also moves the protocol XML 0003
# adds to version 2 (0003 keeps binding version 1). It touches libEGL_mesa.so.0 only.
#
# The build is Termux's own: termux-packages at the pinned commit, the patch added to
# packages/mesa, then `./scripts/run-docker.sh ./build-package.sh -I -a <arch> mesa` in Termux's
# package-builder image (about 15 minutes, a 10 GB image). The EGL library comes out of the
# resulting mesa .deb, Turnip out of the mesa-vulkan-icd-freedreno .deb (aarch64 only).
#
# Output: $TL_OUT/mesa-wayland-egl, a .tar.gz with, at its top level,
#   lib/libEGL_mesa.so.0   the patched library
#   lib/libgallium-<version>.so                     its driver library, LLVM linked in
#   lib/libvulkan_freedreno.so                      Turnip with the patched WSI (aarch64 only)
#   share/vulkan/icd.d/freedreno_icd.<arch>.json    its ICD file, naming it by absolute path
#   MESA_VERSION           one line, the Termux mesa package version (as dpkg reports it) built from
#   bin/tl-mesa-wayland    the program the item's wrapper runs; prints the lib directory
#   bin/tl-gl-check        a Wayland + EGL/GLES2 program (mesa-wayland-egl/tl-gl-check.c) that draws a fixed
#                          four-colour pattern; the launcher's GPU benchmark reads a shown frame of it to
#                          check lent frames. Built against the same Termux prefix as Mesa, needing only
#                          libEGL, libGLESv2, libwayland-client and libwayland-egl.
#
# A TERMUX MESA BUMP needs no rebuild. To move to a newer Mesa, change the two pins below together
# (TERMUX_PACKAGES_COMMIT to a termux-packages commit that has it; MESA_VERSION to that package's
# version), check the patches still apply, and rebuild the item. bins-record.sh raises only the last
# number of the version in scripts/items.tsv: put the new Mesa version in by hand once the build is
# recorded, never before it, and before the store release. The launcher takes 26.3.3 and later to
# mean the overlay has its own libgallium; launchers from before that read MESA_VERSION and use the
# overlay only beside that same Mesa.
#
# The library has the com.termux prefix baked in (its tmp directory, its search path), so this is
# the com.termux edition's build only. Env: TL_ARCH (aarch64 default, or x86_64), TL_OUT,
# TL_BUILD_DIR. 32-bit arm is not built: tlstore serves aarch64 and x86_64 only.
set -euo pipefail

# The one pin: the Termux mesa package version this overlay targets. The commit below must have
# exactly that version; the script stops if the package it builds reports another.
MESA_VERSION=${MESA_VERSION:-26.3.3}
TERMUX_PACKAGES_URL="https://github.com/termux/termux-packages.git"
TERMUX_PACKAGES_COMMIT=${TERMUX_PACKAGES_COMMIT:-737ee7771f3e85983cd8a5c04c594841955f842c}   # mesa 26.3.3, 2026-12-24
# The LLVM linked into libgallium: whatever libllvm-static Termux has on the day. The script stops if
# it is another release, so README.md's licence list names the one shipped.
LLVM_VERSION=${LLVM_VERSION:-21.1.8}

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
PATCH="$SCRIPT_DIR/0001-mesa-egl-wayland-kopper-dri2-without-render-node.patch"
WSI_PATCH="$SCRIPT_DIR/0002-mesa-vulkan-wsi-wayland-acquire-fence.patch"
HOST_BUFFERS_PATCH="$SCRIPT_DIR/0003-mesa-vulkan-wsi-wayland-host-buffers.patch"
SWRAST_BUFFERS_PATCH="$SCRIPT_DIR/0004-mesa-egl-wayland-swrast-host-buffers.patch"
# Where the item installs (items.tsv's install directory); the ICD file names Turnip by it.
OVERLAY_DIR=/data/data/com.termux/files/usr/opt/tl-mesa-wayland
LAUNCHER_SCRIPT="$SCRIPT_DIR/mesa-wayland-egl/tl-mesa-wayland"

TL_OUT=${TL_OUT:-"$PWD/out"}
TL_BUILD_DIR=${TL_BUILD_DIR:-"$PWD/build-mesa-wayland-egl"}
TL_ARCH=${TL_ARCH:-aarch64}
TL_TERMUX_ARCH=${TL_TERMUX_ARCH:-$TL_ARCH}
case "$TL_TERMUX_ARCH" in aarch64|x86_64) ;; *) echo "error: unsupported architecture $TL_TERMUX_ARCH" >&2; exit 2 ;; esac

for tool in git docker dpkg-deb readelf tar gzip; do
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
# A rerun starts from the pinned mesa directory, without a patch an earlier run left there.
git -C "$src" clean -fdq packages/mesa
git -C "$src" checkout -q -- packages/mesa

# The commit must carry the mesa version this overlay says it targets (a revision, if any, is
# checked against the built .deb below).
pkg_version=$(sed -n 's/^TERMUX_PKG_VERSION=["'\'']\{0,1\}\([^"'\'']*\)["'\'']\{0,1\}$/\1/p' "$src/packages/mesa/build.sh" | head -1)
case "$MESA_VERSION" in
    "$pkg_version"|"$pkg_version"-*) ;;
    *) echo "error: termux-packages $TERMUX_PACKAGES_COMMIT has mesa $pkg_version, not $MESA_VERSION" >&2; exit 1 ;;
esac

# 0021 is free in Termux's mesa directory, and sorts after 0012, whose context the patch carries.
patch_name=0021-egl-wayland-kopper-dri2-without-render-node.patch
[ ! -e "$src/packages/mesa/$patch_name" ] || { echo "error: packages/mesa already has $patch_name" >&2; exit 1; }
cp "$PATCH" "$src/packages/mesa/$patch_name"
wsi_patch_name=0022-vulkan-wsi-wayland-acquire-fence.patch
[ ! -e "$src/packages/mesa/$wsi_patch_name" ] || { echo "error: packages/mesa already has $wsi_patch_name" >&2; exit 1; }
cp "$WSI_PATCH" "$src/packages/mesa/$wsi_patch_name"
hb_patch_name=0023-vulkan-wsi-wayland-host-buffers.patch
[ ! -e "$src/packages/mesa/$hb_patch_name" ] || { echo "error: packages/mesa already has $hb_patch_name" >&2; exit 1; }
cp "$HOST_BUFFERS_PATCH" "$src/packages/mesa/$hb_patch_name"
swb_patch_name=0024-egl-wayland-swrast-host-buffers.patch
[ ! -e "$src/packages/mesa/$swb_patch_name" ] || { echo "error: packages/mesa already has $swb_patch_name" >&2; exit 1; }
cp "$SWRAST_BUFFERS_PATCH" "$src/packages/mesa/$swb_patch_name"

# LLVM linked in, and nothing built that the overlay does not carry (lavapipe, rusticl). Each edit
# must land, so a changed build.sh stops here rather than building something else.
build_sh="$src/packages/mesa/build.sh"
edit() {
    grep -q -- "$1" "$build_sh" || { echo "error: packages/mesa/build.sh has no '$1'" >&2; exit 1; }
    sed -i "s|$1|$2|" "$build_sh"
}
edit 'TERMUX_PKG_BUILD_DEPENDS="' 'TERMUX_PKG_BUILD_DEPENDS="libllvm-static, '
edit '-Dshared-llvm=enabled' '-Dshared-llvm=disabled'
# Termux's llvm-config obeys --link-static only before --libs, and Meson passes it after.
edit 'export LLVM_CONFIG=' "sed -i 's/^libs=.shared_libs/libs=\$static_libs/' \"\$TERMUX_PREFIX/bin/llvm-config\"; export LLVM_CONFIG="
edit '-Dgallium-rusticl=true' '-Dgallium-rusticl=false'
edit '_vk_drivers="swrast,virtio"' '_vk_drivers="virtio"'
edit 'ln -sf libRusticlOpenCL.so ' 'true ln -sf libRusticlOpenCL.so '

echo "Building mesa $MESA_VERSION for $TL_TERMUX_ARCH in Termux's package-builder image..."
(
    cd "$src"
    mkdir -p output
    rm -f output/mesa_*.deb output/mesa-vulkan-icd-freedreno_*.deb
    ./scripts/run-docker.sh ./build-package.sh -I -a "$TL_TERMUX_ARCH" mesa
)

deb=$(find "$src/output" -name "mesa_*_$TL_TERMUX_ARCH.deb" | head -1)
[ -n "$deb" ] || { echo "error: the build left no mesa .deb under $src/output" >&2; exit 1; }
built_version=$(dpkg-deb -f "$deb" Version)
[ "$built_version" = "$MESA_VERSION" ] || {
    echo "error: the build made mesa $built_version, but MESA_VERSION is $MESA_VERSION" >&2
    exit 1
}

stage="$TL_BUILD_DIR/stage"
rm -rf "$stage" "$TL_BUILD_DIR/deb-x" "$TL_BUILD_DIR/icd-x"
mkdir -p "$stage/lib" "$stage/bin" "$TL_BUILD_DIR/deb-x"
dpkg-deb -x "$deb" "$TL_BUILD_DIR/deb-x"
lib=$(find "$TL_BUILD_DIR/deb-x" -path '*/usr/lib/libEGL_mesa.so' -type f | head -1)
[ -n "$lib" ] || { echo "error: no libEGL_mesa.so in $deb" >&2; exit 1; }
cp "$lib" "$stage/lib/libEGL_mesa.so.0"
gallium=$(find "$TL_BUILD_DIR/deb-x" -path '*/usr/lib/libgallium-*.so' -type f | head -1)
[ -n "$gallium" ] || { echo "error: no libgallium in $deb" >&2; exit 1; }
grep -qF "[$(basename "$gallium")]" <<<"$(readelf -d "$lib")" || {
    echo "error: libEGL_mesa.so does not load $(basename "$gallium")" >&2; exit 1; }
for f in "$lib" "$gallium"; do
    if grep -qi 'NEEDED.*llvm' <<<"$(readelf -d "$f")"; then
        echo "error: $(basename "$f") loads LLVM from the prefix" >&2; exit 1
    fi
done
grep -aqF "LLVM $LLVM_VERSION" "$gallium" || {
    echo "error: $(basename "$gallium") has no LLVM $LLVM_VERSION in it; if Termux moved, change LLVM_VERSION and README.md" >&2
    exit 1
}
cp "$gallium" "$stage/lib/"
printf '%s\n' "$MESA_VERSION" > "$stage/MESA_VERSION"
# Turnip, where Termux builds it (its freedreno ICD package is aarch64 and arm only).
icd_deb=$(find "$src/output" -name "mesa-vulkan-icd-freedreno_*_$TL_TERMUX_ARCH.deb" | head -1)
if [ -n "$icd_deb" ]; then
    mkdir -p "$TL_BUILD_DIR/icd-x" "$stage/share/vulkan/icd.d"
    dpkg-deb -x "$icd_deb" "$TL_BUILD_DIR/icd-x"
    turnip=$(find "$TL_BUILD_DIR/icd-x" -path '*/usr/lib/libvulkan_freedreno.so' -type f | head -1)
    stock_icd=$(find "$TL_BUILD_DIR/icd-x" -name "freedreno_icd.*.json" -type f | head -1)
    [ -n "$turnip" ] && [ -n "$stock_icd" ] || { echo "error: no Turnip library or ICD file in $icd_deb" >&2; exit 1; }
    cp "$turnip" "$stage/lib/libvulkan_freedreno.so"
    api=$(sed -n 's/.*"api_version": *"\([^"]*\)".*/\1/p' "$stock_icd" | head -1)
    [ -n "$api" ] || { echo "error: no api_version in $stock_icd" >&2; exit 1; }
    icd="$stage/share/vulkan/icd.d/$(basename "$stock_icd")"
    printf '{\n    "ICD": {\n        "api_version": "%s",\n        "library_arch": "64",\n        "library_path": "%s/lib/libvulkan_freedreno.so"\n    },\n    "file_format_version": "1.0.1"\n}\n' \
        "$api" "$OVERLAY_DIR" > "$icd"
    chmod 644 "$stage/lib/libvulkan_freedreno.so" "$icd"
elif [ "$TL_TERMUX_ARCH" = aarch64 ]; then
    echo "error: the build left no mesa-vulkan-icd-freedreno .deb for aarch64" >&2
    exit 1
fi
cp "$LAUNCHER_SCRIPT" "$stage/bin/tl-mesa-wayland"

# tl-gl-check: compiled with the NDK clang inside the package-builder image, against the prefix the
# mesa build above just populated (Mesa, libwayland and their headers). The xdg-shell glue is
# committed beside the source, so no wayland-scanner runs.
gl_src="$src/output/tl-gl-check-src"
rm -rf "$gl_src"
mkdir -p "$gl_src"
cp "$SCRIPT_DIR"/mesa-wayland-egl/tl-gl-check.c "$SCRIPT_DIR"/mesa-wayland-egl/xdg-shell-client-protocol.h \
   "$SCRIPT_DIR"/mesa-wayland-egl/xdg-shell-protocol.c "$gl_src/"
(
    cd "$src"
    ./scripts/run-docker.sh bash -c '
        set -e
        arch=$1
        prefix=/data/data/com.termux/files/usr
        ndk=$(ls -d /home/builder/lib/android-ndk-r* | head -1)
        cc=$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/$arch-linux-android24-clang
        cd output/tl-gl-check-src
        $cc -O2 -Wall -Wextra -I"$prefix/include" -o tl-gl-check tl-gl-check.c xdg-shell-protocol.c \
            -L"$prefix/lib" -Wl,-rpath,"$prefix/lib" -Wl,--gc-sections -Wl,-s \
            -lEGL -lGLESv2 -lwayland-client -lwayland-egl
    ' bash "$TL_TERMUX_ARCH"
)
[ -s "$gl_src/tl-gl-check" ] || { echo "error: tl-gl-check did not build" >&2; exit 1; }
cp "$gl_src/tl-gl-check" "$stage/bin/tl-gl-check"
chmod 755 "$stage/bin/tl-gl-check"
chmod 755 "$stage/bin/tl-mesa-wayland"
chmod 644 "$stage"/lib/*.so* "$stage/MESA_VERSION"

# Reproducible: sorted names, root ownership, no times, no name in the gzip header.
(cd "$stage" && tar --sort=name --owner=0 --group=0 --numeric-owner --mtime='UTC 2020-01-01' \
    -cf - . | gzip -n -9 > "$TL_OUT/mesa-wayland-egl")

echo
echo "Built: $TL_OUT/mesa-wayland-egl (mesa $MESA_VERSION, $TL_TERMUX_ARCH)"
tar tzf "$TL_OUT/mesa-wayland-egl"
