#!/bin/bash
# build-terminal-browser.sh — terminal-browser for Termux (aarch64, or x86_64 with TL_ARCH=x86_64),
# as one .tar.gz of its app tree, from a Linux host.
#
# terminal-browser (zenbu-labs/terminal-browser) is a JavaScript app run by Electron, plus two
# native pieces. It is built from our fork, PickleHik3/terminal-browser (branch tl: an upstream
# release plus our changes, committed in-tree), so whatever the fork changes ships. The
# JavaScript, skills and assets are built the way upstream's scripts/release.sh builds them
# (release.sh itself also wants upstream's Electron and macOS tools), into the same tree its
# Linux tarball has; the rest of that tarball is glibc, and is replaced:
#
#   electron/pixel        upstream's patched glibc Electron 44 (285 MB) is dropped; a two-line
#                         script execs Termux's own `electron43` package (x11 repo) instead
#   pixel.node            the pixel engine's napi addon, from the fork for <arch>-linux-android
#                         (no clipboard images: arboard has no Android backend; no POSIX shm:
#                         the frame transport probe falls back to file frames)
#   agent-browser         vercel-labs/agent-browser, rebuilt for <arch>-linux-android with
#                         0002-terminal-browser-agent-browser-android.patch: Rust calls
#                         Android "android", not "linux", so it takes upstream's other-OS
#                         fallbacks, and one of them (a Playwright cache path) is missing.
#                         The patch also makes it forget a question that was answered
#                         while it was on another tab, and not wait for a frame or a new
#                         page that does not answer (a question can stop it), nor in
#                         goto for a picture that never comes, nor again and again for a
#                         server that never answers, and not send a slow command twice
#   bin/terminal-browser  upstream's launcher, plus: `upgrade` is refused (tlstore updates this
#                         copy) and telemetry is off unless the user opts back in
#
# The fork knows Termux Launcher as a terminal of its own (pixel's terminals/termux-launcher.ts,
# over the launcher's pane API), so `open --split`, `ls` and `action` see the launcher's panes and
# windows without a terminal socket.
#
# Upstream's JavaScript runs on Electron unchanged: process.platform is "linux" there too, so
# the addon keeps its pixel-native-linux-<arm64|x64> path. Device-verified on Pong (A065,
# Android 16, aarch64), 2026-10-12, on Termux's electron42 (42.7.1) with v0.13.4: a pixel.node built with
# the fork's Android changes renders pages in the launcher's terminal; taps, typing, scrolling
# and Ctrl+Q all work. Not yet device-checked on electron43 (43.8.12), which this recipe now targets.
#
# Both native pieces need nothing but Bionic: libc++ is linked statically (a phone has no
# libc++_shared.so), and the only undefined symbols pixel.node may keep are napi_*, which the
# Electron process provides when it loads the addon. Both are checked below.
#
# The archive's top level is the app root (bin/, cli/, browser/, ...; no leading directory),
# with sorted names, one fixed mtime (the pinned commit's), numeric owner 0 and gzip -n, so the
# same inputs give the same bytes. The bundles are built where release.sh builds them
# (dist-release/terminal-browser/ in the source); their source maps are left out.
#
# Requires: rustup with the <arch>-linux-android target on the stable toolchain, the Android
# NDK, Node 22 or later, pnpm 10.13.1 (the fork's packageManager), git, curl, GNU tar, gzip.
set -euo pipefail

TB_UPSTREAM=v0.19.0                 # the upstream release the fork's tl branch is built on
TB_VERSION=$TB_UPSTREAM+08f53a2     # ... plus the fork's commit
TB_URL="https://github.com/PickleHik3/terminal-browser.git"
TB_COMMIT="08f53a2a57afd4613d546ceefd230278efb276b1"   # tl: upstream dd6204bb (v0.19.0 and what followed it up to --headless and attach; the next commits need a newer Electron than Termux has) + Android, the launcher as a terminal, site mode, touch, daemon stamp fix, EPERM/EACCES is alive, the launcher recognised by its XTVERSION (patches only on its Fast engine), no browser import without its addon, page focus back on pane focus, text fields raise the launcher keyboard, ssh pacing, pages drawn at the size Chromium paints them, start-up answers waited for in the launcher, pop-ups that fit the pane, 256 MB of web cache a session, patches in one reused file, recordings in Termux's own temporary folder, a failed browser start repeated (CLI and daemon stamp the same binary), no sound from a page without a pane, action finds its tab by target and stays on it, a tab whose page closes itself gives way to the one that opened it, an open question answered by the browser when the agent cannot, and named when it stops another page (by the process of the frame that asks), a killed browser's frame files removed at the next start, and a shutdown that answers once the daemon is gone
TB_PNPM=10.13.1
AB_VERSION=v0.38.1
AB_URL="https://github.com/vercel-labs/agent-browser.git"
AB_COMMIT="aff6125c023b810ea3f2e5deec5379e9a4270bdc"   # v0.38.1, the version upstream ships

TL_ARCH=${TL_ARCH:-aarch64}
# Upstream's name for the processor: its pixel-native-<platform> package, which the JavaScript
# loads pixel.node from (process.platform is "linux" in Termux's Electron too).
case "$TL_ARCH" in
    aarch64) TB_PLATFORM=linux-arm64 ;;
    x86_64)  TB_PLATFORM=linux-x64 ;;
    *) echo "error: no terminal-browser build for $TL_ARCH" >&2; exit 2 ;;
esac

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
AB_PATCH="$SCRIPT_DIR/0002-terminal-browser-agent-browser-android.patch"

TL_NDK=${TL_NDK:-"$HOME/Android/Sdk/ndk/29.0.14206865"}
TL_OUT=${TL_OUT:-"$PWD/out"}
TL_BUILD_DIR=${TL_BUILD_DIR:-"$PWD/build-terminal-browser"}
TL_ANDROID_API=${TL_ANDROID_API:-26}
TL_TRIPLE=${TL_TRIPLE:-$TL_ARCH-linux-android}
# The names cargo and the cc crate read their per-target settings under.
triple_env=${TL_TRIPLE//-/_}
triple_env_upper=${triple_env^^}

NDK_BIN="$TL_NDK/toolchains/llvm/prebuilt/linux-x86_64/bin"
NDK_LIB="$TL_NDK/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/lib/$TL_TRIPLE"
[ -d "$NDK_BIN" ] || { echo "error: NDK not found at $TL_NDK (set TL_NDK)" >&2; exit 1; }

# pixel/engine pins 1.93.1 in rust-toolchain.toml; both builds use stable instead, the toolchain
# build.yml installs the Android target for (a native Termux build, which is what was verified,
# ignores the file as well).
export RUSTUP_TOOLCHAIN=${TL_RUST_TOOLCHAIN:-stable}
rustup target list --installed 2>/dev/null | grep -qx "$TL_TRIPLE" || {
    echo "error: rust target missing — run: rustup target add --toolchain $RUSTUP_TOOLCHAIN $TL_TRIPLE" >&2
    exit 1
}
node_major=$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
[ "$node_major" -ge 22 ] || {
    echo "error: Node 22 or later is needed (found: $(node --version 2>/dev/null || echo none))" >&2
    exit 1
}
[ "$(pnpm --version 2>/dev/null)" = "$TB_PNPM" ] || {
    echo "error: pnpm $TB_PNPM is needed (found: $(pnpm --version 2>/dev/null || echo none)) — npm i -g pnpm@$TB_PNPM" >&2
    exit 1
}

mkdir -p "$TL_OUT" "$TL_BUILD_DIR"

# fetch <url> <commit> <dir> — a shallow checkout of one pinned commit.
fetch() {
    if [ ! -d "$3/.git" ]; then
        echo "Fetching $1 at $2..."
        git init -q "$3"
        git -C "$3" remote add origin "$1"
        git -C "$3" fetch -q --depth 1 origin "$2"
        git -C "$3" checkout -q --detach FETCH_HEAD
        return 0
    fi
    return 1
}

# --- 1. the sources -----------------------------------------------------------------------------
tb_src="$TL_BUILD_DIR/terminal-browser"
ab_src="$TL_BUILD_DIR/agent-browser"
fetch "$TB_URL" "$TB_COMMIT" "$tb_src" || true
# A build directory left by an older pin (upstream's checkout plus a patch) would build the wrong
# tree.
if [ "$(git -C "$tb_src" rev-parse HEAD)" != "$TB_COMMIT" ] ||
    [ -n "$(git -C "$tb_src" status --porcelain --untracked-files=no)" ]; then
    echo "error: $tb_src is not a clean checkout of $TB_COMMIT; delete it" >&2
    exit 1
fi
if fetch "$AB_URL" "$AB_COMMIT" "$ab_src"; then
    echo "Applying the agent-browser Android patch..."
    git -C "$ab_src" apply "$AB_PATCH"
fi

# --- 2. the JavaScript, skills and assets -------------------------------------------------------
# What upstream's scripts/release.sh and its CI run before it, minus Electron: the workspace's
# packages from the lockfile, pixel's TypeScript, the two esbuild bundles (with their source
# maps, as upstream ships them), the skills and the react-grab bundle. Install scripts are skipped:
# pixel's would download upstream's Electron (it is run below with PIXEL_SKIP_DOWNLOAD=1, for the
# electron.d.ts its TypeScript build needs), the root's runs `claude` to write plugin types when
# that is on PATH, and better-sqlite3 (the monitor app's) and esbuild's are not needed for a bundle.
echo "Building the JavaScript..."
rel="$tb_src/dist-release/terminal-browser"
(
    cd "$tb_src"
    pnpm install --frozen-lockfile --ignore-scripts --reporter=silent
    (cd pixel/packages/pixel && PIXEL_SKIP_DOWNLOAD=1 node scripts/postinstall.mjs)
    pnpm --filter @zenbu-labs/pixel build >/dev/null
    rm -rf dist-release
    mkdir -p "$rel/cli/dist" "$rel/browser/dist"
    scripts/bundle.sh "$tb_src/cli/src/main.ts" "$rel/cli/dist/main.js"
    scripts/bundle.sh "$tb_src/browser/src/main.tsx" "$rel/browser/dist/main.js"
    scripts/generate-skill.sh >/dev/null
    scripts/copy-react-grab.sh
)

# --- 3. the two native pieces -------------------------------------------------------------------
cc="$NDK_BIN/$TL_TRIPLE$TL_ANDROID_API-clang"
export "CARGO_TARGET_${triple_env_upper}_LINKER=$cc"
export "CC_${triple_env}=$cc"
export "CXX_${triple_env}=$cc++"
export "AR_${triple_env}=$NDK_BIN/llvm-ar"
# The cc crate would link C++ code (openh264) against c++_shared; take the static libc++ and its
# ABI library instead. The path remaps keep the build machine's directories out of the binaries
# (Rust's panic locations, and the C asserts in tree-sitter and openh264).
export "CXXSTDLIB_${triple_env}=c++_static"
cargo_home=${CARGO_HOME:-$HOME/.cargo}
export "CARGO_TARGET_${triple_env_upper}_RUSTFLAGS=-C link-arg=-lc++abi --remap-path-prefix=$TL_BUILD_DIR=/build --remap-path-prefix=$cargo_home=/cargo"
export "CFLAGS_${triple_env}=-ffile-prefix-map=$TL_BUILD_DIR=/build -ffile-prefix-map=$cargo_home=/cargo"
export "CXXFLAGS_${triple_env}=-ffile-prefix-map=$TL_BUILD_DIR=/build -ffile-prefix-map=$cargo_home=/cargo"

# openh264 (page recording) assembles its x86 code with nasm when the host happens to have it and
# silently falls back to C when not; pin the C path so the x86_64 build does not depend on the
# host, and so no hand-written assembly with text relocations reaches Android's linker.
[ "$TL_ARCH" != x86_64 ] || export OPENH264_NO_ASM=1

echo "Building pixel-node..."
(cd "$tb_src/pixel/engine" && cargo build --release --locked --target "$TL_TRIPLE" -p pixel-node)
echo "Building agent-browser..."
(cd "$ab_src/cli" && cargo build --release --locked --target "$TL_TRIPLE" --bin agent-browser)

pixel_node="$TL_BUILD_DIR/pixel.node"
agent_browser="$TL_BUILD_DIR/agent-browser.bin"
"$NDK_BIN/llvm-strip" -o "$pixel_node" "$tb_src/pixel/engine/target/$TL_TRIPLE/release/libpixel_node.so"
"$NDK_BIN/llvm-strip" -o "$agent_browser" "$ab_src/cli/target/$TL_TRIPLE/release/agent-browser"

# check_bionic_only <file> <allowed undefined pattern> — every NEEDED entry is a system library
# and every undefined symbol either matches the pattern or is defined by one of those libraries
# (the NDK's stubs for API $TL_ANDROID_API stand in for the phone's).
check_bionic_only() {
    local file="$1" allow="$2" lib needed defined missing
    needed=$("$NDK_BIN/llvm-readelf" -d "$file" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p')
    echo "$(basename "$file") NEEDED: $(echo "$needed" | paste -sd' ' -)"
    defined=$(mktemp)
    for lib in $needed; do
        case "$lib" in
            libc.so|libm.so|libdl.so|liblog.so) ;;
            *) echo "error: $file needs $lib, which a phone does not have" >&2; exit 1 ;;
        esac
        "$NDK_BIN/llvm-nm" -D --defined-only "$NDK_LIB/$TL_ANDROID_API/$lib" | awk '{ print $NF }' | sed 's/@.*//' >> "$defined"
    done
    missing=$("$NDK_BIN/llvm-nm" -D --undefined-only "$file" | awk '$1 == "U" { print $2 }' \
        | sed 's/@.*//' | grep -Ev "$allow" | grep -vxFf "$defined" || true)
    rm -f "$defined"
    if [ -n "$missing" ]; then
        echo "error: $file leaves symbols nothing on a phone defines:" >&2
        echo "$missing" | head -20 >&2
        exit 1
    fi
}
check_bionic_only "$pixel_node" '^napi_'
check_bionic_only "$agent_browser" '^$'

# --- 4. the app tree ----------------------------------------------------------------------------
stage="$TL_BUILD_DIR/stage"
rm -rf "$stage"
native_dir="$stage/browser/node_modules/@zenbu-labs/pixel-native-$TB_PLATFORM"
mkdir -p "$stage"/{bin,browser,electron,agent-browser/bin,assets/fonts,scripts} "$native_dir"
# Staged as release.sh stages upstream's tarball, but for electron/, agent-browser and
# pixel.node. Its pixel-native package is the workspace's own, which release.sh resolves
# through node: pixel/packages/native/<platform>.
cp -a "$rel/cli" "$stage/cli"
cp -a "$rel/browser/dist" "$stage/browser/dist"
# Nothing on the phone reads the source maps, and they were a fifth of the installed size.
find "$stage/cli" "$stage/browser/dist" -name '*.map' -delete
cp -p "$tb_src/scripts/apparmor.sh" "$stage/scripts/apparmor.sh"
cp -R "$tb_src/skill/build" "$stage/skills"
cp "$tb_src/assets/fonts/JetBrainsMono-Regular.ttf" "$stage/assets/fonts/"
for dir in react-grab search; do
    mkdir -p "$stage/assets/$dir"
    cp "$tb_src/assets/$dir/"* "$stage/assets/$dir/"
done
# VERSION is upstream's release, not the fork's: the browser compares it with upstream's latest
# release to offer an update, and setup keys its done-marker on it.
echo "$TB_UPSTREAM" > "$stage/VERSION"
echo stable > "$stage/CHANNEL"

install -m 644 "$tb_src/pixel/packages/native/$TB_PLATFORM/package.json" "$native_dir/package.json"
install -m 644 "$pixel_node" "$native_dir/pixel.node"
install -m 755 "$agent_browser" "$stage/agent-browser/bin/agent-browser"
install -m 644 "$ab_src/LICENSE" "$stage/agent-browser/LICENSE"
install -m 644 "$tb_src/LICENSE" "$stage/LICENSE"

mkdir -p "$stage/electron"
cat > "$stage/electron/pixel" <<'EOF'
#!/bin/sh
# Termux's Electron (pkg install electron43, from the x11 repository) in place of upstream's own.
# Chromium finds its resources (icudtl.dat, the .pak files) and starts its helpers through
# /proc/self/exe. Where termux-exec runs programs through the system linker (over an sshd that
# run-as started: no app environment, so no target SDK), /proc/self/exe is the linker and Chromium stops with
# "Invalid file descriptor to ICU data". If running a program directly works here (a target SDK of
# 28 or lower), Electron and everything it starts are run directly. termux-exec reads the mode from
# the environment of the process that execs, so `env` sets it and execs.
PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
ELECTRON="$PREFIX/lib/electron43/electron"
# As Node, Electron lets V8 reserve the largest block of address space it can get before Chromium's
# allocator looks for its own. A phone's process has 512 GB: when V8 got 260 of them, about one
# start in a hundred, nothing large enough was left and Electron stopped with "Trap" before any of
# our code ran. Under this limit (in KB) V8 is refused the 260 GB block and takes 132 GB; a start
# then uses 206 to 221 GB. Measured on an HTC (Android 15), 2026-12-30: 0 of 1238 starts failed with
# limits from 225 to 265 GB, 7 of 812 without one; 200 GB and 290 GB are both worse than none.
# The browser runs without the limit, as its pages would inherit it; the CLI starts it again if it
# stops this way.
if [ -n "${ELECTRON_RUN_AS_NODE:-}" ]; then
  ulimit -S -v 256901120 2>/dev/null
else
  ulimit -S -v unlimited 2>/dev/null
fi
case "$(readlink /proc/$$/exe 2>/dev/null)" in
  */linker|*/linker64)
    if env TERMUX_EXEC__SYSTEM_LINKER_EXEC__MODE=disable "$PREFIX/bin/true" 2>/dev/null; then
      exec env TERMUX_EXEC__SYSTEM_LINKER_EXEC__MODE=disable "$ELECTRON" "$@"
    fi
    ;;
esac
exec "$ELECTRON" "$@"
EOF
chmod 755 "$stage/electron/pixel"

cat > "$stage/bin/terminal-browser" <<'EOF'
#!/bin/sh
# terminal-browser as tlstore ships it: upstream's launcher, run on Termux's Electron.
case "$0" in
  /*) export TERMINAL_BROWSER_LAUNCHER="$0" ;;
  */*) export TERMINAL_BROWSER_LAUNCHER="$PWD/$0" ;;
esac
SELF="$0"
while [ -L "$SELF" ]; do
  LINK="$(readlink "$SELF")"
  case "$LINK" in
    /*) SELF="$LINK" ;;
    *) SELF="$(dirname -- "$SELF")/$LINK" ;;
  esac
done
ROOT="$(CDPATH= cd -- "$(dirname -- "$SELF")/.." && pwd -P)"

# Upstream's upgrade would install its glibc build over this one.
if [ "${1:-}" = upgrade ]; then
  echo "terminal-browser: this copy comes from tlstore; update it with: tlstore upgrade" >&2
  exit 1
fi

# No usage reports or crash reports unless the user asks for them (set either variable,
# e.g. TERMINAL_BROWSER_NO_TELEMETRY=0, and this leaves the choice to upstream's settings).
if [ -z "${TERMINAL_BROWSER_NO_TELEMETRY+set}" ] && [ -z "${DO_NOT_TRACK+set}" ]; then
  export TERMINAL_BROWSER_NO_TELEMETRY=1
fi

PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"

# Chromium plays sound through PulseAudio, which electron43 depends on but nothing starts. Only a
# browser somebody sees needs a server. One without a pane is silent, but may get a pane later, so it
# is told where the server will be; the other commands talk to a browser that already runs.
SOUND=start
case "${1:-}" in
  ls|action|close|clear-browsing-data|shutdown|setup|config|site|capabilities) SOUND= ;;
  help|-h|--help|-v|--version) SOUND= ;;
esac
for arg in "$@"; do
  case "$arg" in
    --headless) SOUND="${SOUND:+find}" ;;
    -h|--help) SOUND= ;;
    --) break ;;
  esac
done

# The launcher runs its own sound server and gives its shells PULSE_SERVER for it. A PULSE_SERVER
# that does not answer (the launcher's sound was off when the shell started, or it stopped since)
# is dropped, and the running servers are tried before anything is started: the launcher's, ours,
# and the user's own. A second daemon would fight the first for the speaker.
#
# Each is asked at its socket. `pulseaudio --check` goes by the name of the process, which is the
# linker's where Android has programs started through it (over adb), so it never sees one running.
#
# Ours has a fixed directory: libpulse's default hangs on $XDG_RUNTIME_DIR, which changes below. It
# exits after 15 minutes without a browser connected to it. Chromium connects when a page first plays,
# so a shorter time would leave it silent for somebody who reads first.
sound_answers() { PULSE_SERVER="$1" pactl info >/dev/null 2>&1; }
if [ -n "$SOUND" ] && command -v pactl >/dev/null 2>&1; then
  if [ -n "${PULSE_SERVER:-}" ] && ! sound_answers "$PULSE_SERVER"; then
    unset PULSE_SERVER
  fi
  OUR_PULSE="$PREFIX/var/run/terminal-browser-pulse"
  if [ -z "${PULSE_SERVER:-}" ]; then
    for socket in "$PREFIX/var/run/termux-launcher/sound/native" "$OUR_PULSE/native" \
                  "${XDG_RUNTIME_DIR:-$PREFIX/tmp}/pulse/native" "$HOME"/.config/pulse/*-runtime/native; do
      if [ -S "$socket" ] && sound_answers "unix:$socket"; then
        export PULSE_SERVER="unix:$socket"
        break
      fi
    done
  fi
  if [ -z "${PULSE_SERVER:-}" ]; then
    export PULSE_RUNTIME_PATH="$OUR_PULSE"
    if [ "$SOUND" = start ] && command -v pulseaudio >/dev/null 2>&1; then
      mkdir -p "$PREFIX/var/run"
      pulseaudio --start --exit-idle-time=900 >/dev/null 2>&1
    fi
  fi
fi

# Every terminal has to reach the same browser, and the CLI finds it by a socket under
# $XDG_RUNTIME_DIR, which is not the same everywhere: the launcher and termux-x11 setups give $TMPDIR,
# a program started another way has none. So it is always the app's own cache directory
# (/data/data/<package>/cache), or $PREFIX/tmp if that cannot be written.
#
# A browser with a profile folder of its own ($TERMINAL_BROWSER_APPDATA) is a separate one, and is
# found by that folder. In a shared directory it would reach the user's browser, and their sign-ins.
if [ -n "${TERMINAL_BROWSER_APPDATA:-}" ]; then
  XDG_RUNTIME_DIR="$TERMINAL_BROWSER_APPDATA"
else
  XDG_RUNTIME_DIR="${PREFIX%/files/usr}/cache"
  if [ ! -d "$XDG_RUNTIME_DIR" ] || [ ! -w "$XDG_RUNTIME_DIR" ]; then
    XDG_RUNTIME_DIR="$PREFIX/tmp"
  fi
fi
export XDG_RUNTIME_DIR

# With neither set, the CLI starts Chromium with the headless ozone platform, the only one that
# works here; a termux-x11 DISPLAY would make Electron try X11.
unset DISPLAY WAYLAND_DISPLAY

export TERMINAL_BROWSER_DIST_ROOT="$ROOT"
export ELECTRON_RUN_AS_NODE=1

exec "$ROOT/electron/pixel" "$ROOT/cli/dist/main.js" "$@"
EOF
chmod 755 "$stage/bin/terminal-browser"

# The launcher's side of upstream's terminal socket, which the launcher script above starts.

cat > "$stage/TLSTORE-BUILD" <<EOF
terminal-browser $TB_VERSION for $TL_TRIPLE, built by tlstore's recipes/cross/build-terminal-browser.sh
source            PickleHik3/terminal-browser@$TB_COMMIT (tl: zenbu-labs' $TB_UPSTREAM + our changes)
cli/ browser/ skills/ assets/ scripts/
                  built from that source as upstream's scripts/release.sh builds them
pixel.node        the same source, built for $TL_TRIPLE
agent-browser     vercel-labs/agent-browser@$AB_COMMIT ($AB_VERSION) + 0002-terminal-browser-agent-browser-android.patch
electron          Termux's electron43 package, \$PREFIX/lib/electron43/electron
EOF

# --- 5. the archive -----------------------------------------------------------------------------
mtime=$(git -C "$tb_src" log -1 --format=%ct)
(
    cd "$stage"
    find . -mindepth 1 -printf '%P\n' | LC_ALL=C sort \
        | tar --no-recursion -T - -cf - --format=gnu --mtime="@$mtime" \
            --owner=0 --group=0 --numeric-owner --mode='u+rwX,go+rX,go-w'
) | gzip -9n > "$TL_OUT/terminal-browser"

echo
echo "Built: $TL_OUT/terminal-browser (terminal-browser $TB_VERSION for $TL_TRIPLE)"
ls -l "$TL_OUT/terminal-browser"
sha256sum "$TL_OUT/terminal-browser"
