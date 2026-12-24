#!/usr/bin/env bash
# Host tests for dist/tlstore (source engine/tlstore). No framework: a sandbox
# HOME, a fake prefix, a catalog whose sources are file:// URLs, and a list of
# assertions. Nothing here touches the network, a device or the real HOME.
#
#   scripts/test.sh [shell...]
#
# With no arguments it runs the whole suite under every POSIX shell it can find
# (sh, dash, busybox sh, mksh, bash --posix) — tlstore has to work under all of
# them: dash is what Termux's sh is, and mksh is Android's /system/bin/sh, which
# tlstore's shebang names. Name shells to run only those, e.g.
#   scripts/test.sh /bin/dash "/path/to/busybox sh"
#
# Two knobs let the suite exercise phone-only code paths on a Linux host, and
# tlstore reads both by design:
#   TLSTORE_ARCH=aarch64   — binary and npm-musl items are hidden on other
#                            processors; the fixture sets this so they show up.
#                            ARCH_KNOB=x86_64 (or any other name) runs one
#                            call as that processor, for the x86_64 rows.
#   TLSTORE_PATCHELF=true  — the npm-musl install runs patchelf on the
#                            downloaded executable. The fixture payload is a
#                            shell script, so patchelf would (rightly) refuse
#                            it; `true` stands in and the rest of the path —
#                            registry document, sha512, extraction, loader,
#                            wrapper — is exercised for real. Nothing else is
#                            stubbed: curl, sha256sum, sha512sum, tar, base64,
#                            od and minisign are the real tools. The npm-android
#                            item must never reach patchelf, so its tests set
#                            it to `false`, which would fail the install.
#   TLSTORE_ASSUME_TTY=1   — the questions tlstore only asks a person (replace
#                            this config file? remove the build tools?) are
#                            skipped when stdin is not a terminal. The suite has
#                            no pty, so it sets this knob and pipes the answers
#                            in; without it the "nobody is there" paths are what
#                            get tested, and both are.
#   TLSTORE_HOST=launcher  — which app the store is running in. The suite also
#                            drives the detection itself, through TERM_PROGRAM,
#                            TERM_PROGRAM_VERSION and the marker file the app
#                            writes, and checks all three.
#   TLSTORE_UI=no-such-ui  — the tlstore-ui binary bare `tlstore` execs inside
#                            the launcher. There is no pty here, so the suite
#                            never actually execs one; it points this at a
#                            fake executable to prove the routing decision, and
#                            at a name that is not there for the fallback.
#   TLSTORE_GITHUB         — where GitHub is: the suite points it at a file://
#                            tree laid out <host>/<path>, so `tlstore readme`
#                            and `readme-asset` fetch real files through real
#                            curl and never reach the network.
#   TLSTORE_RELEASE_BASE   — where the newest store release is (tlstore, its
#                            signature, tlstore-ui-<abi>). Every run points it
#                            at a file:// directory: one that is not there, so
#                            no ordinary test ever fetches a release, or one of
#                            the fixture releases the self-update tests lay out.
#   TLSTORE_BINARIES_RELEASES, TLSTORE_BINARIES_RAW — where a bare
#                            `binaries:<asset>@<tag>` source (a release asset)
#                            and a `binaries:<path>@<tag>` source (a file in
#                            the repository) resolve; file:// trees laid out
#                            <tag>/<asset>-<arch> and <tag>/<path>.
#   TLSTORE_STYLE=1|0      — styled output (colour, icons, the status line) is
#                            only drawn on a terminal, and the suite captures
#                            stdout through a pipe, so every run is plain text
#                            unless a test sets STYLE_KNOB=1 to see the styled
#                            bytes (ICONS_KNOB picks nerd or plain icons).
#   TLSTORE_UPDATED_FROM   — what an update that took a newer tlstore hands
#                            it; FROM_KNOB sets it, to run as that newer one.
# The catalog signature tests need minisign. Without it they are skipped, and
# the suite says so instead of passing quietly.

set -u

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TLSTORE="$repo/engine/tlstore"
[ -f "$TLSTORE" ] || { echo "missing $TLSTORE" >&2; exit 1; }

PASS=0
FAIL=0
SKIP=0
FAILED_NAMES=()

pass() { PASS=$((PASS + 1)); }
fail() {
    FAIL=$((FAIL + 1))
    FAILED_NAMES+=("[$SHELL_LABEL] $1")
    echo "  FAIL  $1"
    [ $# -lt 2 ] || printf '        %s\n' "$2"
    [ -z "${OUT:-}" ] || printf '        output: %s\n' "$(printf '%s' "$OUT" | head -5 | tr '\n' '|')"
}
skip() { SKIP=$((SKIP + 1)); echo "  SKIP  $1${2:+ — $2}"; }

# ---------------------------------------------------------------------------
# Fixture
# ---------------------------------------------------------------------------

sha() { sha256sum "$1" | cut -d' ' -f1; }

# npm's dist.integrity is base64 of the raw sha512.
sha512_b64() {
    if command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha512 -binary "$1" | base64 | tr -d '\n'
    elif command -v python3 >/dev/null 2>&1; then
        python3 -c 'import base64,hashlib,sys;print(base64.b64encode(hashlib.sha512(open(sys.argv[1],"rb").read()).digest()).decode())' "$1"
    else
        echo "need openssl or python3 to build the npm fixture" >&2
        return 1
    fi
}

# The Revision 5 columns (category upstream setup standfirst does1..3 try
# notes author licence size picture picture-digest demo featured), the
# Revision 6 one (readme-skip) and the pinned-content addendum's three
# (readme readme-digest demo-digest), appended after summary. Every fixture
# row carries one of these two so the catalog stays 30 columns wide;
# R5_HELLO gives "hello" a category, makes it the featured item and names two
# README sections to skip, so list/search/info --tsv have something real to
# read back.
R5_NONE="-	-	0	-	-	-	-	-	-	-	-	-	-	-	-	0	-	-	-	-"
R5_HELLO="Tools	-	0	a greeting from the item list	Shows a greeting	Keeps it plain text	Does nothing else	hello	one note|another note	Test Author	MIT	~1 KB	file://example/hello.jpg	deadbeef	-	1	Portability|Star history	-	-	-"

# write_catalog <file> <serial> <version> <fakebin payload> [retire] — the
# version is the one hello and fakebin carry, so a newer catalog moves a
# config item on too. [retire]=1 marks "retiree" and "retiree-pkg" (a file and
# a pkg item, otherwise ordinary) hidden=1;retired=1 — everything else about
# their rows (kind, source, target, digest) stays exactly as it was.
write_catalog() {
    local out="$1" serial="$2" fbver="$3" fbfile="$4" retire="${5:-0}"
    local retire_opts="-"
    [ "$retire" = 1 ] && retire_opts="hidden=1;retired=1"
    {
        printf '# tlstore catalog\tserial=%s\n' "$serial"
        printf '# name\tkind\tversion\tprefixes\tsource\tdigest\ttarget\trequires\toptions\tsummary\tcategory\tupstream\tsetup\tstandfirst\tdoes1\tdoes2\tdoes3\ttry\tnotes\tauthor\tlicence\tsize\tpicture\tpicture-digest\tdemo\tfeatured\treadme-skip\treadme\treadme-digest\tdemo-digest\n'
        printf 'hello\tfile\t%s\t*\tfile://%s/hello.conf\t%s\t~/.config/hello.conf\t-\t-\tA greeting you can read.\t%s\n' "$fbver" "$FX" "$(sha "$FX/hello.conf")" "$R5_HELLO"
        printf 'mine\tfile-once\t1\t*\tfile://%s/mine.conf\t%s\t~/.config/mine.conf\t-\t-\tYours to edit, installed once.\t%s\n' "$FX" "$(sha "$FX/mine.conf")" "$R5_NONE"
        printf 'fakebin\tbinary\t%s\t*\tfile://%s/%s\t%s\t-\t-\t-\tA small tool for the terminal.\t%s\n' "$fbver" "$FX" "$fbfile" "$(sha "$FX/$fbfile")" "$R5_NONE"
        printf 'badsum\tbinary\t1\t*\tfile://%s/hello.conf\t%s\t~/.local/bin/badsum\t-\t-\tNever installs, on purpose.\t%s\n' "$FX" "0000000000000000000000000000000000000000000000000000000000000000" "$R5_NONE"
        printf 'twin\tbinary\t1\tio.vaj.tl\tfile://%s/other.bin\t%s\t~/.local/bin/twin\t-\t-\tThe other edition build.\t%s\n' "$FX" "$(sha "$FX/other.bin")" "$R5_NONE"
        printf 'twin\tbinary\t1\tcom.termux\tfile://%s/twin.bin\t%s\t~/.local/bin/twin\t-\t-\tThis edition build.\t%s\n' "$FX" "$(sha "$FX/twin.bin")" "$R5_NONE"
        printf 'ghost\tbinary\t1\tio.vaj.tl\tfile://%s/other.bin\t%s\t-\t-\t-\tOnly for another edition.\t%s\n' "$FX" "$(sha "$FX/other.bin")" "$R5_NONE"
        # A priv=shizuku binary and the hidden tl-priv it requires. The fixture
        # tl-priv only echoes what it was asked to run, so the wrapper's exec
        # line is what gets exercised, not a launcher.
        printf 'tl-priv\tbinary\t1\t*\tfile://%s/tl-priv.bin\t%s\t-\t-\thidden=1\tThe client that runs a privileged item through the launcher.\t%s\n' "$FX" "$(sha "$FX/tl-priv.bin")" "$R5_NONE"
        printf 'privbin\tbinary\t1\t*\tfile://%s/fakebin-1\t%s\t-\ttl-priv\tpriv=shizuku\tRuns as the shell user through the lane.\t%s\n' "$FX" "$(sha "$FX/fakebin-1")" "$R5_NONE"
        printf 'demo-pkg\tpkg\t-\t*\tdemo-one demo-two\t-\t-\t-\t-\tTwo packages from the package manager.\t%s\n' "$R5_NONE"
        printf 'musl-loader\tbinary\t1\tcom.termux\tfile://%s/loader.bin\t%s\t~/.local/lib/musl/ld-musl-aarch64.so.1\t-\t-\tWhat tools from other systems need to start.\t%s\n' "$FX" "$(sha "$FX/loader.bin")" "$R5_NONE"
        printf 'claude-code\tnpm-musl\tlatest\t*\tnpm:demo-cli#claude\t-\t-\tmusl-loader,demo-pkg\tenv=DEMO_FLAG=1;tz=1;build=demo-build\tA tool that comes from npm.\t%s\n' "$R5_NONE"
        printf 'musl-cxx\tbinary\t1\t*\tfile://%s/musllib.bin\t%s\t~/.local/lib/musl/libdemo++.so.6\t-\thidden=1\tA library tools from other systems need.\t%s\n' "$FX" "$(sha "$FX/musllib.bin")" "$R5_NONE"
        printf 'agent\tnpm-musl\tlatest\t*\tnpm:demo-agent#bin/agent\t-\t-\tmusl-loader,musl-cxx\tmusl-libs=musl-cxx\tAn agent that comes from npm.\t%s\n' "$R5_NONE"
        printf 'droid\tnpm-android\tlatest\t*\tnpm:demo-droid#bin/droid.bin\t-\t-\t-\textra=bin/droid-helper;command=droid;args=-c demo=1\tA program built for Android that comes from npm.\t%s\n' "$R5_NONE"
        printf 'kit\tbundle\t-\t*\t-\t-\t-\thello,fakebin,demo-pkg,secret\t-\tA few things at once.\t%s\n' "$R5_NONE"
        # conflicts=: a bundle and its part that refuse to install while the package termux-api is
        # (the marker file the fake pacman looks for), the way the termux-api-shims item does.
        printf 'shimset\tbundle\t-\t*\t-\t-\t-\tshimpart\tconflicts=termux-api\tA bundle that owns commands a package owns.\t%s\n' "$R5_NONE"
        printf 'shimpart\tfile\t1\t*\tfile://%s/hello.conf\t%s\t~/.config/shimpart.conf\t-\thidden=1;conflicts=termux-api\tA part that owns a command a package owns.\t%s\n' "$FX" "$(sha "$FX/hello.conf")" "$R5_NONE"
        # conflicts-app=api: the same shape, refused only while the launcher's .api companion app is.
        printf 'termux-api-shims\tbundle\t-\t*\t-\t-\t-\tapipart\tconflicts-app=api\tA bundle the Termux:API app makes needless.\t%s\n' "$R5_NONE"
        printf 'apipart\tfile\t1\t*\tfile://%s/hello.conf\t%s\t~/.config/apipart.conf\t-\thidden=1;conflicts-app=api\tA part the Termux:API app makes needless.\t%s\n' "$FX" "$(sha "$FX/hello.conf")" "$R5_NONE"
        printf 'plug\tfisher\t-\t*\tdemo/one demo/two\t-\t-\t-\t-\tPlugins for the shell.\t%s\n' "$R5_NONE"
        # The fish-shell shape: plugins that need the fisher file, in a bundle that lists the file first.
        printf 'fishkit\tbundle\t-\t*\t-\t-\t-\tfishfn,fishplugs\t-\tA shell plugin manager and its plugins.\t%s\n' "$R5_NONE"
        printf 'fishfn\tfile\t1\t*\tfile://%s/mine.conf\t%s\t~/.config/fish/functions/fisher.fish\t-\thidden=1\tThe plugin manager.\t%s\n' "$FX" "$(sha "$FX/mine.conf")" "$R5_NONE"
        printf 'fishplugs\tfisher\t-\t*\tdemo/three\t-\t-\tfishfn\thidden=1\tPlugins the manager fetches.\t%s\n' "$R5_NONE"
        # login-shell=: a bundle that makes its shell the one new sessions start in, the way
        # fish-shell does, and takes that back on remove.
        printf 'shellkit\tbundle\t-\t*\t-\t-\t-\tsecret\tlogin-shell=fish\tA shell and its setup.\t%s\n' "$R5_NONE"
        printf 'pkgkit\tbundle\t-\t*\t-\t-\t-\tdemo-pkg\t-\tA bundle of one package.\t%s\n' "$R5_NONE"
        printf 'phantomshell\tbundle\t-\t*\t-\t-\t-\tsecret\tlogin-shell=nosuchsh\tA shell that is not there.\t%s\n' "$R5_NONE"
        printf 'secret\tfile\t1\t*\tfile://%s/mine.conf\t%s\t~/.config/secret.conf\t-\thidden=1\tA part of something else.\t%s\n' "$FX" "$(sha "$FX/mine.conf")" "$R5_NONE"
        # A part only another edition has (no row here), an item that needs it, and a bundle with
        # both in it: the bundle installs without them, the item cannot be installed at all.
        printf 'elsewhere\tfile\t1\tio.vaj.tl\tfile://%s/mine.conf\t%s\t~/.config/elsewhere.conf\t-\thidden=1\tA part only another edition has.\t%s\n' "$FX" "$(sha "$FX/mine.conf")" "$R5_NONE"
        printf 'reacher\tfile\t1\t*\tfile://%s/mine.conf\t%s\t~/.config/reacher.conf\telsewhere\t-\tNeeds what this edition does not have.\t%s\n' "$FX" "$(sha "$FX/mine.conf")" "$R5_NONE"
        printf 'farkit\tbundle\t-\t*\t-\t-\t-\thello,elsewhere,reacher\t-\tA bundle with parts from another edition.\t%s\n' "$R5_NONE"
        printf 'launcheronly\tbinary\t1\t*\tfile://%s/twin.bin\t%s\t~/.local/bin/launcheronly\t-\thost=launcher\tOnly where the launcher runs it.\t%s\n' "$FX" "$(sha "$FX/twin.bin")" "$R5_NONE"
        printf 'termuxonly\tbinary\t1\t*\tfile://%s/other.bin\t%s\t~/.local/bin/termuxonly\t-\thost=termux\tOnly in the plain app.\t%s\n' "$FX" "$(sha "$FX/other.bin")" "$R5_NONE"
        printf 'recentonly\tbinary\t2\t*\tfile://%s/twin.bin\t%s\t~/.local/bin/recentonly\t-\tmin-launcher=2.0.0-pre.13\tWants a recent app.\t%s\n' "$FX" "$(sha "$FX/twin.bin")" "$R5_NONE"
        printf 'recentonly\tbinary\t1\t*\tfile://%s/twin.bin\t%s\t~/.local/bin/recentonly\t-\tmin-launcher=0.3.0;kept=1\tWants a recent app.\t%s\n' "$FX" "$(sha "$FX/twin.bin")" "$R5_NONE"
        printf 'fromprerelease\tbinary\t1\t*\tfile://%s/twin.bin\t%s\t~/.local/bin/fromprerelease\t-\tmin-launcher=2.0.0-pre.13\tWants a pre-release.\t%s\n' "$FX" "$(sha "$FX/twin.bin")" "$R5_NONE"
        # The newest build, and the one kept for the launchers before it.
        printf 'twobuilds\tbinary\t2\t*\tfile://%s/twin.bin\t%s\t~/.local/bin/twobuilds\t-\tmin-launcher=2.0.0-pre.13\tHas a build for older apps.\t%s\n' "$FX" "$(sha "$FX/twin.bin")" "$R5_NONE"
        printf 'twobuilds\tbinary\t1\t*\tfile://%s/other.bin\t%s\t~/.local/bin/twobuilds\t-\tkept=1\tHas a build for older apps.\t%s\n' "$FX" "$(sha "$FX/other.bin")" "$R5_NONE"
        # A file and a pkg item, retired (hidden=1;retired=1) when this
        # function is asked to, everything else about their rows unchanged —
        # the retirement tests install one, retire it, and check what update
        # does with it.
        printf 'retiree\tfile\t1\t*\tfile://%s/retiree.conf\t%s\t~/.config/retiree/nested/retiree.conf\t-\t%s\tA fixture item, retired when the catalog says so.\t%s\n' \
            "$FX" "$(sha "$FX/retiree.conf")" "$retire_opts" "$R5_NONE"
        printf 'retiree-pkg\tpkg\t-\t*\tdemo-retiree\t-\t-\t-\t%s\tA fixture package, retired when the catalog says so.\t%s\n' \
            "$retire_opts" "$R5_NONE"
        # A real, fetchable picture and demo, so `tlstore picture` has
        # something genuine to verify and cache. Digests are computed here,
        # not folded into R5_HELLO/R5_NONE, since they depend on the fixture
        # files this function's caller already made. The demo's own digest is
        # real too now (demo-digest), so `tlstore picture pictured demo` is
        # digest-checked the same way the cover picture is.
        printf 'pictured\tfile\t1\t*\tfile://%s/hello.conf\t%s\t~/.config/pictured.conf\t-\t-\tHas a real picture and demo, for the picture command tests.\tTools\t-\t0\tan item with a picture\tShows a picture\tKeeps it simple\tHas a demo too\tpictured\t-\tTest Author\tMIT\t~1 KB\tfile://%s/pictured.jpg\t%s\tfile://%s/pictured-demo.jpg\t0\t-\t-\t-\t%s\n' \
            "$FX" "$(sha "$FX/hello.conf")" "$FX" "$(sha "$FX/pictured.jpg")" "$FX" "$(sha "$FX/pictured-demo.jpg")"
        # Same picture file, but the catalog's own digest for it is wrong —
        # `tlstore picture` must refuse it the way any other digest mismatch is.
        printf 'badpic\tfile\t1\t*\tfile://%s/hello.conf\t%s\t~/.config/badpic.conf\t-\t-\tHas a picture whose digest never matches, on purpose.\tTools\t-\t0\t-\t-\t-\t-\t-\t-\tTest Author\tMIT\t-\tfile://%s/pictured.jpg\t0000000000000000000000000000000000000000000000000000000000000000\t-\t0\t-\t-\t-\t-\n' \
            "$FX" "$(sha "$FX/hello.conf")" "$FX"
        # A demo whose digest never matches, on purpose — the demo-digest
        # side of the same rule, kept separate from badpic's picture-digest.
        printf 'baddemo\tfile\t1\t*\tfile://%s/hello.conf\t%s\t~/.config/baddemo.conf\t-\t-\tHas a demo whose digest never matches, on purpose.\tTools\t-\t0\t-\t-\t-\t-\t-\t-\tTest Author\tMIT\t-\t-\t-\tfile://%s/pictured-demo.jpg\t0\t-\t-\t-\t0000000000000000000000000000000000000000000000000000000000000000\n' \
            "$FX" "$(sha "$FX/hello.conf")" "$FX"
        # A binary whose source is a FIFO: curl blocks reading it until this
        # test writes to the other end, so a --progress install can be
        # cancelled reliably while it is still in flight.
        printf 'slow\tbinary\t1\t*\tfile://%s/slow.pipe\t-\t-\t-\t-\tA slow item, so a --progress cancel can land mid-download.\t%s\n' "$FX" "$R5_NONE"
        # Items with an upstream, one per way `tlstore readme` picks the
        # revision to read: a +<hash> version, an x.y.z version whose tag is
        # there, one whose tag is not, a rolling version, and one whose
        # upstream has nothing at all (the offline case).
        printf 'pinned\tfile\t1.0.0+abc1234.5\t*\tfile://%s/hello.conf\t%s\t~/.config/pinned.conf\t-\t-\tRead at the commit in its version.\t%s\n' "$FX" "$(sha "$FX/hello.conf")" "$(r6_upstream demo/pinned)"
        printf 'tagged\tfile\t2.3.4\t*\tfile://%s/hello.conf\t%s\t~/.config/tagged.conf\t-\t-\tRead at its v tag.\t%s\n' "$FX" "$(sha "$FX/hello.conf")" "$(r6_upstream demo/tagged)"
        printf 'untagged\tfile\t3.0.0\t*\tfile://%s/hello.conf\t%s\t~/.config/untagged.conf\t-\t-\tHas no v tag, so HEAD it is.\t%s\n' "$FX" "$(sha "$FX/hello.conf")" "$(r6_upstream demo/untagged)"
        printf 'rolling\tfile\tlatest\t*\tfile://%s/hello.conf\t%s\t~/.config/rolling.conf\t-\t-\tNo version to speak of.\t%s\n' "$FX" "$(sha "$FX/hello.conf")" "$(r6_upstream demo/rolling)"
        printf 'nowhere\tfile\t1.0.0\t*\tfile://%s/hello.conf\t%s\t~/.config/nowhere.conf\t-\t-\tIts upstream cannot be reached.\t%s\n' "$FX" "$(sha "$FX/hello.conf")" "$(r6_upstream demo/nowhere)"
        # Pinned content (Revision 6 addendum): an item whose readme column
        # points at a pinned copy instead of an upstream one. "readmepinned"
        # verifies against the real digest and must never touch GitHub at
        # all (its upstream, demo/readmepinned, has no fixture tree under
        # $GH); "readmepinnedbad" carries a digest that never matches, so the
        # fetch must fail — no silent fall back to upstream.
        printf 'readmepinned\tfile\t1\t*\tfile://%s/hello.conf\t%s\t~/.config/readmepinned.conf\t-\t-\tRead from a pinned copy, not upstream.\t%s\n' \
            "$FX" "$(sha "$FX/hello.conf")" "$(r6_upstream_pinned demo/readmepinned "file://$FX/pinned-hero.md" "$(sha "$FX/pinned-hero.md")")"
        printf 'readmepinnedbad\tfile\t1\t*\tfile://%s/hello.conf\t%s\t~/.config/readmepinnedbad.conf\t-\t-\tA pinned readme whose digest never matches, on purpose.\t%s\n' \
            "$FX" "$(sha "$FX/hello.conf")" "$(r6_upstream_pinned demo/readmepinnedbad "file://$FX/pinned-hero.md" 0000000000000000000000000000000000000000000000000000000000000000)"
    } > "$out"
}

# The same shape with an upstream, for the readme tests: <version> and
# <upstream> are the two things `tlstore readme` reads.
r6_upstream() { printf 'Tools\t%s\t0\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t0\t-\t-\t-\t-' "$1"; }

# r6_upstream_pinned <upstream> <readme url> <readme digest> — like
# r6_upstream, but with a pinned readme (readme, readme-digest) instead of
# "-", for the pinned-readme tests.
r6_upstream_pinned() { printf 'Tools\t%s\t0\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t0\t-\t%s\t%s\t-' "$1" "$2" "$3"; }

build_fixture() {
    ROOT="$(mktemp -d)"
    FX="$ROOT/fixtures"
    TESTHOME="$ROOT/home"
    TPREFIX="$ROOT/data/data/com.termux/files/usr"
    FIXBIN="$ROOT/bin"
    mkdir -p "$FX" "$TESTHOME" "$TPREFIX/bin" "$TPREFIX/libexec/termux-launcher/tlstore" "$FIXBIN"

    # A shell for the generated wrapper's shebang, which names $PREFIX/bin/sh.
    ln -sf /bin/sh "$TPREFIX/bin/sh"

    printf 'greeting from the catalog\n' > "$FX/hello.conf"
    printf 'your own settings go here\n' > "$FX/mine.conf"
    printf 'retire me if I am never edited\n' > "$FX/retiree.conf"
    printf '#!/bin/sh\necho fakebin 1\n' > "$FX/fakebin-1"
    printf '#!/bin/sh\necho fakebin 2\n' > "$FX/fakebin-2"
    printf '#!/bin/sh\necho fakebin 3\n' > "$FX/fakebin-3"
    printf '#!/bin/sh\necho twin here\n' > "$FX/twin.bin"
    printf '#!/bin/sh\necho other edition\n' > "$FX/other.bin"
    printf 'not really a loader\n' > "$FX/loader.bin"
    printf '#!/bin/sh\necho "tl-priv $*"\n' > "$FX/tl-priv.bin"
    printf 'a picture worth caching\n' > "$FX/pictured.jpg"
    printf 'a demo worth caching\n' > "$FX/pictured-demo.jpg"
    printf '<!-- tlstore: pinned from demo/pinnedsrc@abcdef1 -->\n# pinned\n\nread from the pinned copy, never from upstream\n' > "$FX/pinned-hero.md"
    rm -f "$FX/slow.pipe"
    mkfifo "$FX/slow.pipe"

    # A release asset and a repository file, where a binaries: source of each
    # form resolves: <releases>/<tag>/<asset>-aarch64 and <raw>/<tag>/<path>.
    mkdir -p "$FX/rel/1.0" "$FX/raw/1.0/readme"
    printf '#!/bin/sh\necho relbin from a release\n' > "$FX/rel/1.0/relbin-aarch64"
    # The same release's x86_64 build, and an x86_64 musl loader (Revision 12).
    printf '#!/bin/sh\necho relbin built for x86_64\n' > "$FX/rel/1.0/relbin-x86_64"
    printf 'not really an x86_64 loader\n' > "$FX/loader-x86.bin"
    printf '<!-- tlstore: pinned from demo/relpinned@abcdef1 -->\n# relpinned\n\nread from the repository at the tag\n' > "$FX/raw/1.0/readme/relpinned.md"

    # GitHub, as a directory: <host>/<path> under $FX/gh, which TLSTORE_GITHUB
    # points tlstore at. One README per revision the readme tests expect to be
    # read, pictures beside two of them, and one picture over the 5 MB cap.
    GH="$FX/gh"
    RAWGH="$GH/raw.githubusercontent.com"
    mkdir -p "$RAWGH/demo/pinned/abc1234" "$RAWGH/demo/tagged/v2.3.4/docs" \
        "$RAWGH/demo/untagged/HEAD/docs" "$RAWGH/demo/rolling/HEAD" \
        "$GH/user-images.githubusercontent.com/123" "$GH/demo.github.io" "$GH/github.com/demo/tagged/raw/HEAD"
    printf '# pinned\n\nread at abc1234\n' > "$RAWGH/demo/pinned/abc1234/README.md"
    printf '# tagged\n\nread at v2.3.4\n\n![shot](docs/shot.png)\n' > "$RAWGH/demo/tagged/v2.3.4/README.md"
    printf '# untagged\n\nread at HEAD\n' > "$RAWGH/demo/untagged/HEAD/README.md"
    printf '# rolling\n\nread at HEAD\n' > "$RAWGH/demo/rolling/HEAD/README.md"
    printf 'the tagged shot\n' > "$RAWGH/demo/tagged/v2.3.4/docs/shot.png"
    printf 'the untagged shot\n' > "$RAWGH/demo/untagged/HEAD/docs/shot.png"
    truncate -s 5242881 "$RAWGH/demo/tagged/v2.3.4/big.png"
    printf 'a user image\n' > "$GH/user-images.githubusercontent.com/123/abc.png"
    printf 'a pages picture\n' > "$GH/demo.github.io/pic.png"
    printf 'a github.com raw picture\n' > "$GH/github.com/demo/tagged/raw/HEAD/x.png"
    mkdir -p "$RAWGH/demo/pinnedsrc/abcdef1/docs"
    printf 'the pinned-commit shot\n' > "$RAWGH/demo/pinnedsrc/abcdef1/docs/shot.png"

    # Fake package managers: they record what they were asked for. Both names
    # are needed — tlstore prefers pacman, and a host may have a real one.
    cat > "$FIXBIN/pkg" <<EOF
#!/bin/sh
echo "\$@" >> "$ROOT/pkg.log"
exit 0
EOF
    chmod +x "$FIXBIN/pkg"
    cp "$FIXBIN/pkg" "$FIXBIN/apt"
    # pacman is the one tlstore prefers, and the only one it asks whether a
    # package is already there: -Q says no for the build tool, yes for the rest.
    cat > "$FIXBIN/pacman" <<EOF
#!/bin/sh
echo "\$@" >> "$ROOT/pkg.log"
# A failed install, while the test has dropped this marker: packages it cannot find, which are
# then not there either.
if [ "\${1:-}" = -Sy ] && [ -e "$ROOT/pacman-fails" ]; then echo "error: target not found"; exit 1; fi
# Or one that says what the test put in this file, whatever that is, and stops.
if { [ "\${1:-}" = -Sy ] || [ "\${1:-}" = -S ]; } && [ -e "$ROOT/pacman-says" ]; then cat "$ROOT/pacman-says"; exit 1; fi
if [ "\${1:-}" = -Q ] && { [ -e "$ROOT/pacman-fails" ] || [ -e "$ROOT/pacman-says" ]; }; then
    case "\${2:-}" in demo-one|demo-two) exit 1 ;; esac
fi
if [ "\${1:-}" = -S ] || [ "\${1:-}" = -Sy ]; then
    # What the real one prints with no terminal, so --progress has lines to read.
    echo ":: Synchronizing package databases..."
    echo " demo-one-1-1-aarch64 downloading..."
    echo "(1/1) checking package integrity"
    echo "(1/1) installing demo-one"
    echo ":: Running post-transaction hooks..."
fi
[ "\${1:-}" = -Q ] || exit 0
[ "\${2:-}" = demo-build ] && exit 1
# termux-api is "installed" only while the test has dropped this marker (the conflicts= tests).
if [ "\${2:-}" = termux-api ] && [ ! -e "$ROOT/have-termux-api" ]; then exit 1; fi
# demo-two is "gone" while this marker is there: removed behind tlstore's back (pkg uninstall).
if [ "\${2:-}" = demo-two ] && [ -e "$ROOT/gone-demo-two" ]; then exit 1; fi
exit 0
EOF
    chmod +x "$FIXBIN/pacman"

    # A fake fish, so the plugin manager's install and remove can be seen: each call is logged
    # with whether fisher.fish was there to run it, and fails while the test drops fish-fails.
    cat > "$FIXBIN/fish" <<EOF
#!/bin/sh
if [ -e "\$HOME/.config/fish/functions/fisher.fish" ]; then fn=yes; else fn=no; fi
echo "\$@ fisher=\$fn" >> "$ROOT/fish.log"
[ -e "$ROOT/fish-fails" ] && exit 1
exit 0
EOF
    chmod +x "$FIXBIN/fish"

    # A fake chsh, the way Termux's works: it links ~/.termux/shell at the
    # shell it was given, and every call is logged so a test can see the ask.
    cat > "$FIXBIN/chsh" <<EOF
#!/bin/sh
echo "\$@" >> "$ROOT/chsh.log"
mkdir -p "\$HOME/.termux"
ln -sf "$FIXBIN/\$2" "\$HOME/.termux/shell"
exit 0
EOF
    chmod +x "$FIXBIN/chsh"

    # curl itself, counted: every call is written to curl.log before the real
    # curl runs it, so a test can prove a prefetch fetched nothing.
    REAL_CURL="$(command -v curl)"
    cat > "$FIXBIN/curl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$ROOT/curl.log"
exec "$REAL_CURL" "\$@"
EOF
    chmod +x "$FIXBIN/curl"

    # A fake npm registry: two package documents and their tarballs.
    mkdir -p "$FX/registry/demo-cli" "$FX/pkgsrc/package"
    cat > "$FX/pkgsrc/package/claude" <<'EOF'
#!/bin/sh
echo "demo-cli 1.0.0"
echo "DEMO_FLAG=${DEMO_FLAG:-unset}"
EOF
    chmod +x "$FX/pkgsrc/package/claude"
    printf 'MIT\n' > "$FX/pkgsrc/package/LICENSE.md"
    tar czf "$FX/demo-cli-1.0.0.tgz" -C "$FX/pkgsrc" package
    printf '{"name":"demo-cli","version":"1.0.0","dist":{"tarball":"file://%s/demo-cli-1.0.0.tgz","integrity":"sha512-%s"}}\n' \
        "$FX" "$(sha512_b64 "$FX/demo-cli-1.0.0.tgz")" > "$FX/registry/demo-cli/latest"

    # The x86_64 package of the first, which an x86_64:source names.
    mkdir -p "$FX/registry/demo-cli-x64" "$FX/pkgsrc-x64/package"
    printf '#!/bin/sh\necho "demo-cli x64 1.0.0"\n' > "$FX/pkgsrc-x64/package/claude"
    chmod +x "$FX/pkgsrc-x64/package/claude"
    tar czf "$FX/demo-cli-x64-1.0.0.tgz" -C "$FX/pkgsrc-x64" package
    printf '{"name":"demo-cli-x64","version":"1.0.0","dist":{"tarball":"file://%s/demo-cli-x64-1.0.0.tgz","integrity":"sha512-%s"}}\n' \
        "$FX" "$(sha512_b64 "$FX/demo-cli-x64-1.0.0.tgz")" > "$FX/registry/demo-cli-x64/latest"

    # The second keeps its executable in a subdirectory and needs a library the
    # loader alone does not provide — opencode's shape.
    mkdir -p "$FX/registry/demo-agent" "$FX/agentsrc/package/bin"
    cat > "$FX/agentsrc/package/bin/agent" <<'EOF'
#!/bin/sh
echo "demo-agent 2.0.0"
EOF
    chmod +x "$FX/agentsrc/package/bin/agent"
    tar czf "$FX/demo-agent-2.0.0.tgz" -C "$FX/agentsrc" package
    printf '{"name":"demo-agent","version":"2.0.0","dist":{"tarball":"file://%s/demo-agent-2.0.0.tgz","integrity":"sha512-%s"}}\n' \
        "$FX" "$(sha512_b64 "$FX/demo-agent-2.0.0.tgz")" > "$FX/registry/demo-agent/latest"
    printf 'the musl C++ library\n' > "$FX/musllib.bin"

    # The third is an Android build (codex-termux's shape): the executable is
    # not named like the command, and it needs a helper beside it.
    mkdir -p "$FX/registry/demo-droid" "$FX/droidsrc/package/bin"
    cat > "$FX/droidsrc/package/bin/droid.bin" <<'EOF'
#!/bin/sh
echo "demo-droid 3.0.0"
echo "args: $*"
"$(dirname "$0")/droid-helper"
EOF
    cat > "$FX/droidsrc/package/bin/droid-helper" <<'EOF'
#!/bin/sh
echo "helper beside the executable"
EOF
    chmod +x "$FX/droidsrc/package/bin/droid.bin" "$FX/droidsrc/package/bin/droid-helper"
    printf 'Apache-2.0\n' > "$FX/droidsrc/package/LICENSE"
    printf 'notice\n' > "$FX/droidsrc/package/NOTICE"
    tar czf "$FX/demo-droid-3.0.0.tgz" -C "$FX/droidsrc" package
    printf '{"name":"demo-droid","version":"3.0.0","dist":{"tarball":"file://%s/demo-droid-3.0.0.tgz","integrity":"sha512-%s"}}\n' \
        "$FX" "$(sha512_b64 "$FX/demo-droid-3.0.0.tgz")" > "$FX/registry/demo-droid/latest"

    # The catalog the app ships, plus the ones the refresh can be pointed at:
    # same.tsv is the shipped one again, the same serial.
    write_catalog "$TPREFIX/libexec/termux-launcher/tlstore/catalog.tsv" 2026090601 1 fakebin-1
    cp "$TPREFIX/libexec/termux-launcher/tlstore/catalog.tsv" "$FX/same.tsv"
    write_catalog "$FX/newer.tsv" 2026090602 2 fakebin-2
    write_catalog "$FX/older.tsv" 2026090600 1 fakebin-1
    write_catalog "$FX/newest.tsv" 2026090603 2 fakebin-2
    write_catalog "$FX/tampered.tsv" 2026090604 2 fakebin-2

    HAVE_MINISIGN=0
    if command -v minisign >/dev/null 2>&1; then
        HAVE_MINISIGN=1
        minisign -G -W -f -p "$ROOT/key.pub" -s "$ROOT/key.sec" >/dev/null 2>&1 || HAVE_MINISIGN=0
    fi
    if [ "$HAVE_MINISIGN" = 1 ]; then
        cp "$ROOT/key.pub" "$TPREFIX/libexec/termux-launcher/tlstore/trusted.pub"
        for c in same newer older newest tampered; do
            minisign -S -s "$ROOT/key.sec" -x "$FX/$c.tsv.minisig" -m "$FX/$c.tsv" >/dev/null 2>&1
        done
        # Signed, then changed: the signature no longer covers the file.
        printf '# nudged after signing\n' >> "$FX/tampered.tsv"
    fi

    RUNPATH="$FIXBIN"
    if command -v minisign >/dev/null 2>&1; then
        RUNPATH="$RUNPATH:$(dirname "$(command -v minisign)")"
    fi
    RUNPATH="$RUNPATH:/usr/bin:/bin"

    # The same tools with minisign left out, for the "cannot verify" tests:
    # a phone without it never moves the item list or tlstore, and says so.
    # (A duplicate name from a merged /bin is refused and the first one kept.)
    NOMINI="$ROOT/nomini"
    mkdir -p "$NOMINI"
    ln -s /usr/bin/* /bin/* "$NOMINI/" 2>/dev/null
    rm -f "$NOMINI/minisign"
    NOMINI_PATH="$FIXBIN:$NOMINI"
}

# ---------------------------------------------------------------------------
# Running tlstore
# ---------------------------------------------------------------------------

# tl [args...] — stdin comes from $STDIN_TEXT when set.
tl() {
    local input="${STDIN_TEXT:-}"
    if [ -n "$input" ]; then
        OUT="$(printf '%s' "$input" | env -i \
            HOME="$TESTHOME" PATH="$RUNPATH" \
            TLSTORE_PREFIX="$TPREFIX" \
            TLSTORE_CATALOG_URL="$CATALOG_URL" \
            TLSTORE_NPM_REGISTRY="file://$FX/registry" \
            TLSTORE_ARCH="${ARCH_KNOB:-aarch64}" \
            TLSTORE_PATCHELF="${PATCHELF_KNOB:-true}" \
            TLSTORE_ASSUME_TTY="${TTY_KNOB:-0}" \
            TLSTORE_HOST="${HOST_KNOB:-}" \
            TLSTORE_UI="${UI_KNOB:-}" \
            TLSTORE_GITHUB="file://$FX/gh" \
            TLSTORE_RELEASE_BASE="${RELEASE_KNOB:-file://$FX/release-none}" \
            TLSTORE_BINARIES_RELEASES="file://$FX/rel" \
            TLSTORE_BINARIES_RAW="file://$FX/raw" \
            TERM_PROGRAM="${TP_KNOB:-}" \
            TERM_PROGRAM_VERSION="${TPV_KNOB:-}" \
            TLSTORE_STYLE="${STYLE_KNOB:-}" \
            TLSTORE_ICONS="${ICONS_KNOB:-}" \
            TLSTORE_UPDATED_FROM="${FROM_KNOB:-}" \
            TLSTORE_APP_DATA="$ROOT/data/data" \
            ${API_ENV_KNOB:+TERMUX_API_APP__VERSION_NAME=$API_ENV_KNOB} \
            "${SHCMD[@]}" "$TLSTORE" "$@" 2>&1)"
    else
        OUT="$(env -i \
            HOME="$TESTHOME" PATH="$RUNPATH" \
            TLSTORE_PREFIX="$TPREFIX" \
            TLSTORE_CATALOG_URL="$CATALOG_URL" \
            TLSTORE_NPM_REGISTRY="file://$FX/registry" \
            TLSTORE_ARCH="${ARCH_KNOB:-aarch64}" \
            TLSTORE_PATCHELF="${PATCHELF_KNOB:-true}" \
            TLSTORE_ASSUME_TTY="${TTY_KNOB:-0}" \
            TLSTORE_HOST="${HOST_KNOB:-}" \
            TLSTORE_UI="${UI_KNOB:-}" \
            TLSTORE_GITHUB="file://$FX/gh" \
            TLSTORE_RELEASE_BASE="${RELEASE_KNOB:-file://$FX/release-none}" \
            TLSTORE_BINARIES_RELEASES="file://$FX/rel" \
            TLSTORE_BINARIES_RAW="file://$FX/raw" \
            TERM_PROGRAM="${TP_KNOB:-}" \
            TERM_PROGRAM_VERSION="${TPV_KNOB:-}" \
            TLSTORE_STYLE="${STYLE_KNOB:-}" \
            TLSTORE_ICONS="${ICONS_KNOB:-}" \
            TLSTORE_UPDATED_FROM="${FROM_KNOB:-}" \
            TLSTORE_APP_DATA="$ROOT/data/data" \
            ${API_ENV_KNOB:+TERMUX_API_APP__VERSION_NAME=$API_ENV_KNOB} \
            "${SHCMD[@]}" "$TLSTORE" "$@" < /dev/null 2>&1)"
    fi
    ST=$?
    STDIN_TEXT=""
    TTY_KNOB=0
    ARCH_KNOB=""
    HOST_KNOB=""
    PATCHELF_KNOB=""
    UI_KNOB=""
    RELEASE_KNOB=""
    TP_KNOB=""
    TPV_KNOB=""
    STYLE_KNOB=""
    ICONS_KNOB=""
    FROM_KNOB=""
    return 0
}

# tl_stdout [args...] — like tl, but OUT is stdout alone (stderr discarded),
# to prove --progress keeps its machine lines clean of the human narration
# say() sends to stderr in that mode; no test besides that one needs it.
tl_stdout() {
    OUT="$(env -i \
        HOME="$TESTHOME" PATH="$RUNPATH" \
        TLSTORE_PREFIX="$TPREFIX" \
        TLSTORE_CATALOG_URL="$CATALOG_URL" \
        TLSTORE_NPM_REGISTRY="file://$FX/registry" \
        TLSTORE_ARCH=aarch64 \
        TLSTORE_PATCHELF=true \
        TLSTORE_ASSUME_TTY="${TTY_KNOB:-0}" \
        TLSTORE_HOST="${HOST_KNOB:-}" \
        TLSTORE_UI="${UI_KNOB:-}" \
        TLSTORE_GITHUB="file://$FX/gh" \
        TLSTORE_RELEASE_BASE="${RELEASE_KNOB:-file://$FX/release-none}" \
        TLSTORE_BINARIES_RELEASES="file://$FX/rel" \
        TLSTORE_BINARIES_RAW="file://$FX/raw" \
        TERM_PROGRAM="${TP_KNOB:-}" \
        TERM_PROGRAM_VERSION="${TPV_KNOB:-}" \
        "${SHCMD[@]}" "$TLSTORE" "$@" < /dev/null 2>/dev/null)"
    ST=$?
    HOST_KNOB=""
    PATCHELF_KNOB=""
    UI_KNOB=""
    RELEASE_KNOB=""
    TP_KNOB=""
    TPV_KNOB=""
    return 0
}

# tl_fn <shell code> — the engine sourced with TLSTORE_SOURCE_ONLY=1, in the
# environment tl gives it, then the code run against its functions directly.
tl_fn() {
    OUT="$(env -i \
        HOME="$TESTHOME" PATH="$RUNPATH" \
        TLSTORE_SOURCE_ONLY=1 \
        TLSTORE_PREFIX="$TPREFIX" \
        TLSTORE_CATALOG_URL="$CATALOG_URL" \
        TLSTORE_NPM_REGISTRY="file://$FX/registry" \
        TLSTORE_ARCH="${ARCH_KNOB:-aarch64}" \
        TLSTORE_PATCHELF="${PATCHELF_KNOB:-true}" \
        TLSTORE_ASSUME_TTY=0 \
        TLSTORE_HOST="${HOST_KNOB:-}" \
        TLSTORE_UI="${UI_KNOB:-}" \
        TLSTORE_GITHUB="file://$FX/gh" \
        TLSTORE_RELEASE_BASE="${RELEASE_KNOB:-file://$FX/release-none}" \
        TLSTORE_BINARIES_RELEASES="file://$FX/rel" \
        TLSTORE_BINARIES_RAW="file://$FX/raw" \
        TERM_PROGRAM="${TP_KNOB:-}" \
        TERM_PROGRAM_VERSION="${TPV_KNOB:-}" \
        "${SHCMD[@]}" -c '. "$0"; '"$1" "$TLSTORE" < /dev/null 2>&1)"
    ST=$?
    ARCH_KNOB=""
    HOST_KNOB=""
    PATCHELF_KNOB=""
    UI_KNOB=""
    RELEASE_KNOB=""
    TP_KNOB=""
    TPV_KNOB=""
    return 0
}

# ch_fetch catalog|self — channel_fetch called directly (tl_fn): what it
# returned and set, which verified file it left in the cache, and the
# channel.tsv it kept.
ch_fetch() {
    tl_fn 'pick_catalog; channel_fetch '"$1"'; r=$?
        printf "rc=%s\noutcome=%s\nreason=%s\nversion=%s\n" "$r" "$CH_OUTCOME" "$CH_REASON" "$CH_VERSION"
        for f in "$CACHE_DIR/catalog.tsv" "$CACHE_DIR/tlstore.new"; do
            [ ! -f "$f" ] || echo "left=${f##*/}"
        done
        cat "$CHANNEL_FILE"'
}

expect_status() {
    if [ "$ST" = "$2" ]; then pass; else fail "$1" "expected exit $2, got $ST"; fi
}
expect_out() {
    if printf '%s' "$OUT" | grep -q -- "$2"; then pass; else fail "$1" "expected output matching: $2"; fi
}
expect_no_out() {
    if printf '%s' "$OUT" | grep -q -- "$2"; then fail "$1" "did not expect: $2"; else pass; fi
}
expect_file() {
    if [ -e "$2" ]; then pass; else fail "$1" "expected file $2"; fi
}
expect_no_file() {
    if [ -e "$2" ]; then fail "$1" "$2 should be gone"; else pass; fi
}
expect_content() {
    local got
    got="$(cat "$2" 2>/dev/null)"
    if [ "$got" = "$3" ]; then pass; else fail "$1" "$2 holds '$got', expected '$3'"; fi
}

# ---------------------------------------------------------------------------
# The suite
# ---------------------------------------------------------------------------

run_suite() {
    build_fixture
    # install refreshes the item list first (Revision 19). Until the update
    # tests below move it on, the refresh offers the list already in use, so
    # every install takes the list it is given; those tests point it further.
    CATALOG_URL="file://$FX/same.tsv"
    STDIN_TEXT=""
    ARCH_KNOB=""
    HOST_KNOB=""
    PATCHELF_KNOB=""
    UI_KNOB=""
    RELEASE_KNOB=""
    TP_KNOB=""
    TPV_KNOB=""

    # --- help, version, usage ---
    # --- sourced: the functions, and nothing run ---
    tl_fn 'need_catalog; printf "plan=%s\n" "$(plan_for fishkit)"'
    expect_status "sourcing the engine runs nothing" 0
    expect_out "a sourced engine answers a function call" "^plan=fishfn fishplugs fishkit$"
    expect_no_out "a sourced engine prints no list" "Run 'tlstore install'"

    # --- the signed channel: channel_fetch, called directly, once per outcome ---
    T=$'\t'
    PUB="$TPREFIX/libexec/termux-launcher/tlstore/trusted.pub"
    if [ "$HAVE_MINISIGN" = 1 ]; then
        # same.tsv (build_fixture) is a signed copy of the list the app ships.
        CATALOG_URL="file://$FX/newer.tsv"
        ch_fetch catalog
        expect_out "channel_fetch catalog: a newer signed list returns 0" "^rc=0$"
        expect_out "channel_fetch catalog: and is newer" "^outcome=newer$"
        expect_out "channel_fetch catalog: with no reason" "^reason=$"
        expect_out "channel_fetch catalog: and its serial" "^version=2026090602$"
        expect_out "channel_fetch catalog: the verified list waits in the cache" "^left=catalog.tsv$"
        expect_out "channel_fetch catalog: the answer is kept, with when" "^catalog${T}newer${T}[0-9-]*T[0-9:]*Z${T}-$"
        expect_no_out "channel_fetch catalog: and nothing is put in place" "^Updated the list"

        CATALOG_URL="file://$FX/same.tsv"
        ch_fetch catalog
        expect_out "channel_fetch catalog: the same serial returns 1" "^rc=1$"
        expect_out "channel_fetch catalog: and is current" "^outcome=current$"
        expect_out "channel_fetch catalog: with no reason" "^reason=$"
        expect_no_out "channel_fetch catalog: and nothing is left in the cache" "^left="
        expect_out "channel_fetch catalog: the kept answer is replaced" "^catalog${T}current${T}"
        expect_no_out "channel_fetch catalog: not added to" "^catalog${T}newer${T}"

        CATALOG_URL="file://$FX/no-such.tsv"
        ch_fetch catalog
        expect_out "channel_fetch catalog: an unreachable release returns 1" "^rc=1$"
        expect_out "channel_fetch catalog: and is offline" "^outcome=offline$"
        expect_out "channel_fetch catalog: and says so" "^reason=the release could not be reached$"
        expect_no_out "channel_fetch catalog: offline leaves nothing" "^left="

        CATALOG_URL="file://$FX/older.tsv"
        ch_fetch catalog
        expect_out "channel_fetch catalog: an older list returns 1" "^rc=1$"
        expect_out "channel_fetch catalog: and is refused" "^outcome=refused$"
        expect_out "channel_fetch catalog: as older" "^reason=the item list that was offered is older than the one you have$"
        expect_no_out "channel_fetch catalog: a refused list is not kept" "^left="

        CATALOG_URL="file://$FX/tampered.tsv"
        ch_fetch catalog
        expect_out "channel_fetch catalog: a broken signature is refused" "^outcome=refused$"
        expect_out "channel_fetch catalog: as not signed" "^reason=the item list that was offered is not signed by the launcher$"
        expect_out "channel_fetch catalog: and the kept answer says why" "^catalog${T}refused${T}[^${T}]*${T}the item list that was offered is not signed by the launcher$"

        CATALOG_URL="file://$FX/newer.tsv"
        mv "$PUB" "$PUB.away"
        ch_fetch catalog
        mv "$PUB.away" "$PUB"
        expect_out "channel_fetch catalog: no trusted key returns 1" "^rc=1$"
        expect_out "channel_fetch catalog: and cannot verify" "^outcome=cannot-verify$"
        expect_out "channel_fetch catalog: and names the fix" "^reason=the trusted key is missing — reopen the app to put it back$"
        expect_no_out "channel_fetch catalog: nothing unchecked is left" "^left="

        RUNPATH_SAVED="$RUNPATH"; RUNPATH="$NOMINI_PATH"
        ch_fetch catalog
        RUNPATH="$RUNPATH_SAVED"
        expect_out "channel_fetch catalog: no minisign cannot verify" "^outcome=cannot-verify$"
        expect_out "channel_fetch catalog: and names the fix" "^reason=minisign is not installed (pkg install minisign)$"
        if [ "$(printf '%s\n' "$OUT" | grep -c "^catalog${T}")" = 1 ]; then pass; else fail "channel.tsv keeps one line per channel" "$OUT"; fi
        CATALOG_URL="file://$FX/same.tsv"
    else
        skip "channel_fetch catalog tests" "minisign is not installed"
    fi

    tl help; expect_status "help" 0; expect_out "help lists commands" "install \[name"
    expect_out "help has a usage line" "Usage: tlstore"
    expect_no_out "help does not list the store app's own commands" "readme-asset"
    expect_no_out "help does not list shell" "tlstore shell"
    tl_stdout help; expect_status "help on stdout" 0; expect_out "help goes to stdout" "Usage: tlstore"
    tl_stdout --help; expect_status "--help" 0; expect_out "--help goes to stdout" "Exit status"
    tl -h; expect_status "-h" 0
    tl install --help; expect_status "install --help" 0; expect_out "install --help names --dry-run" "dry-run"
    tl_stdout install --help; expect_out "install --help is on stdout" "Usage: tlstore .*install"
    tl help install; expect_status "help install" 0; expect_out "help install names --configs" "configs"
    tl update -h; expect_out "update -h documents --check" "check"
    expect_out "update -h documents --offline" "offline"
    expect_out "update -h says it installs nothing" "It installs$"
    expect_out "and that upgrade does" "'tlstore upgrade' does that"
    expect_no_out "update -h no longer documents --configs" "^  --configs"
    tl upgrade --help; expect_status "upgrade has a page of its own" 0
    expect_out "upgrade --help is upgrade's page" "Usage: tlstore \[-y\] upgrade"
    expect_out "upgrade --help documents --configs" "^  --configs"
    expect_out "upgrade --help documents --progress" "^  --progress"
    tl help; expect_out "help lists update as the list" "^  update  .*say what can be upgraded"
    expect_out "help lists upgrade" "^  upgrade \[name"
    tl help nope; expect_status "help for an unknown command is a usage error" 2
    tl -y list; expect_status "-y before the command works" 0
    expect_out "and the command still runs" "hello"
    tl -z list; expect_status "an unknown option before the command is a usage error" 2
    tl --version; expect_status "--version" 0; expect_out "--version prints the version" "^tlstore "
    tl doctor extra; expect_status "doctor takes no arguments" 2
    expect_out "and says which one" "doctor: unexpected argument: extra"
    expect_out "and where to look" "tlstore help doctor"
    tl version extra; expect_status "version takes no arguments" 2
    tl refresh extra; expect_status "refresh takes no names" 2
    tl self-update extra; expect_status "self-update takes no names" 2
    tl list -x; expect_out "an unknown option points at the help page" "tlstore help list"
    tl shell; expect_status "shell is gone" 2
    expect_out "and says what to run instead" "install fish-shell"
    expect_no_out "help no longer mentions browse" "browse"
    tl version; expect_status "version" 0; expect_out "version names the item list" "2026090601"
    tl nonsense; expect_status "unknown command is a usage error" 2
    tl browse; expect_status "browse is no longer a command" 2
    tl list -x; expect_status "unknown option is a usage error" 2
    tl search; expect_status "search with no term is a usage error" 2
    tl remove; expect_status "remove with no name is a usage error" 2
    tl info nosuch; expect_status "info on an unknown item fails" 1

    # --- bare command: tlstore-ui inside the launcher, the list everywhere else ---
    # This harness has no pty, so on_terminal is always false here — every one
    # of these falls back to the list; the exec itself is proved below with a
    # real pty, when one is available.
    tl
    expect_status "no arguments, not the launcher" 0
    expect_out "prints the item list" "hello"
    expect_out "and one line on how to install" "Run 'tlstore install' to add what you want."
    expect_no_out "not the old full usage text" "tlstore info <name>"
    HOST_KNOB=launcher
    tl
    expect_status "no arguments, the launcher, but no terminal here" 0
    expect_out "still prints the item list" "hello"
    HOST_KNOB=launcher
    UI_KNOB="$ROOT/no-such-tlstore-ui"
    tl
    expect_status "no arguments, the launcher, a ui path that is not there" 0
    expect_out "falls back to the item list" "hello"
    if command -v script >/dev/null 2>&1; then
        ui_fake="$FIXBIN/fake-tlstore-ui"
        printf '#!/bin/sh\necho TLSTORE_UI_RAN\n' > "$ui_fake"
        chmod +x "$ui_fake"
        ui_log="$ROOT/ui.typescript"
        script -qc "env -i HOME='$TESTHOME' PATH='$RUNPATH' TLSTORE_PREFIX='$TPREFIX' \
            TLSTORE_CATALOG_URL='$CATALOG_URL' TLSTORE_HOST=launcher TLSTORE_UI='$ui_fake' \
            ${SHCMD[*]} '$TLSTORE'" "$ui_log" >/dev/null 2>&1
        if grep -q TLSTORE_UI_RAN "$ui_log" 2>/dev/null; then
            pass
        else
            fail "no arguments execs tlstore-ui inside the launcher, with a real terminal"
        fi
        rm -f "$ui_log" "$ui_fake"
    else
        skip "bare-command exec routing" "script is not installed"
    fi

    # --- list, search, info, per-prefix and per-arch selection ---
    tl list
    expect_status "list" 0
    expect_out "list shows a file item" "hello"
    expect_out "list shows a bundle" "kit"
    expect_no_out "list hides another edition's item" "ghost"
    expect_no_out "list hides the parts of other items" "secret"
    expect_out "list leaves room for the installed mark" "^  hello"
    expect_out "list hints at what an item builds with" "needs while installing: demo-build"
    tl search part
    expect_no_out "search hides them too" "secret"
    tl info secret
    expect_status "info still explains a part" 0
    expect_out "info names the part" "part of something else"
    tl install secret -y
    expect_status "installing a part by name is refused" 1
    expect_out "and says why" "part of another item"
    tl info twin
    expect_out "the row for this prefix wins" "twin.bin"
    expect_no_out "the other edition's row is not used" "other.bin"
    tl search greeting
    expect_status "search" 0
    expect_out "search matches the summary" "hello"
    tl info hello
    expect_status "info" 0
    expect_out "info names where the file goes" ".config/hello.conf"
    expect_out "info names the checksum" "$(sha "$FX/hello.conf")"

    # --- which app the store is running in ---
    # Nothing in the environment and no marker file: the plain app.
    tl list
    expect_no_out "an item for the launcher is hidden in the plain app" "launcheronly"
    expect_out "an item for the plain app shows there" "termuxonly"
    HOST_KNOB=launcher
    tl list
    expect_out "TLSTORE_HOST=launcher shows the launcher's items" "launcheronly"
    expect_no_out "and hides the plain app's" "termuxonly"
    TP_KNOB=termux-launcher
    tl list
    expect_out "the launcher names itself in the environment" "launcheronly"
    TP_KNOB=something-else
    tl list
    expect_no_out "any other app in the environment is not the launcher" "launcheronly"
    # Over ssh nothing names the app; the file it writes on every start does.
    touch "$TPREFIX/libexec/termux-launcher/tlstore/.installed"
    tl list
    expect_out "with nothing else to go on, the app's own file answers" "launcheronly"
    # And it says which version the app is, which an item for a newer one goes by.
    printf '# written by termux-launcher v1 com.termux 2.0.0-pre.12/1766600000000/en\n' > "$TPREFIX/libexec/termux-launcher/tlstore/.installed"
    tl info fromprerelease
    expect_status "over ssh an older app does not get an item for a newer one" 1
    expect_out "and is told so" "fromprerelease needs launcher version 2.0.0-pre.13 or newer"
    # tmux puts its own name and version there.
    TP_KNOB=tmux
    TPV_KNOB=3.5
    tl info fromprerelease
    expect_status "nor in tmux" 1
    printf '# written by termux-launcher v1 com.termux 2.0.0-pre.13/1766600000000/en\n' > "$TPREFIX/libexec/termux-launcher/tlstore/.installed"
    tl info fromprerelease
    expect_status "and the newer one does" 0
    rm -f "$TPREFIX/libexec/termux-launcher/tlstore/.installed"
    tl list
    expect_no_out "and without it this is the plain app" "launcheronly"
    tl info launcheronly
    expect_status "info on an item for the other app fails" 1
    expect_out "and says it is not in the list" "not in the list"
    HOST_KNOB=launcher
    tl info launcheronly
    expect_status "info on it in the launcher works" 0
    tl install launcheronly -y
    expect_status "installing an item for the other app is refused" 1

    # --- an item that wants a recent launcher ---
    TP_KNOB=termux-launcher
    TPV_KNOB=0.2.39
    tl list
    expect_no_out "an older launcher does not see it" "recentonly"
    TP_KNOB=termux-launcher
    TPV_KNOB=0.3.1
    tl list
    expect_out "a newer launcher sees it" "recentonly"
    TP_KNOB=termux-launcher
    tl list
    expect_out "a launcher that does not say its version sees it" "recentonly"
    tl list
    expect_out "and so does the plain app" "recentonly"

    # The launcher's versions are semantic: a pre-release comes before its release, and a build from
    # source (+dev, +rel) has the source's old number, so only its first number counts.
    for lv in 1.3.0:no 2.0.0-pre.2:no 2.0.0-pre.12:no 2.0.0-beta.99:no 2.0.0-pre.13:yes \
        2.0.0-pre.13.dns:yes 2.0.0-pre.14:yes 2.0.0-rc.1:yes 2.0.0:yes 2.0.1:yes 2.1.0-pre.1:yes \
        2.0.0-pre.1+dev.08eaf5741:yes 2.0.0-pre.1+rel.08eaf5741:yes 2.0.0-pre.1+hotfix1:no \
        1.0.6+dev.08eaf5741:no; do
        TP_KNOB=termux-launcher
        TPV_KNOB="${lv%:*}"
        tl list
        case "$lv" in
            *:yes) expect_out "launcher ${lv%:*} sees an item for 2.0.0-pre.13" "fromprerelease" ;;
            *) expect_no_out "launcher ${lv%:*} does not see an item for 2.0.0-pre.13" "fromprerelease" ;;
        esac
    done
    # An item for a release is not for the pre-releases before it.
    TP_KNOB=termux-launcher
    TPV_KNOB=0.3.0-pre.4
    tl list
    expect_no_out "a pre-release does not see an item for its release" "recentonly"
    # Asked for by name, it says what is needed rather than that there is no such item.
    TP_KNOB=termux-launcher
    TPV_KNOB=0.2.39
    tl info recentonly
    expect_status "info on an item for a newer launcher fails" 1
    expect_out "and says which launcher it needs" "recentonly needs launcher version 0.3.0 or newer"
    TP_KNOB=termux-launcher
    TPV_KNOB=0.2.39
    tl install recentonly -y
    expect_status "installing it is refused" 1
    expect_out "for the same reason" "recentonly needs launcher version 0.3.0 or newer"
    # An item with a build kept for older launchers: each gets its own, and a newer launcher
    # moves on to the newer build.
    TP_KNOB=termux-launcher
    TPV_KNOB=2.0.0-pre.12
    tl install twobuilds -y
    expect_status "an older launcher installs the kept build" 0
    if cmp -s "$FX/other.bin" "$TESTHOME/.local/bin/twobuilds"; then pass; else fail "it is the kept one"; fi
    TP_KNOB=termux-launcher
    TPV_KNOB=2.0.0-pre.12
    tl update --check
    expect_no_out "and has no update waiting" "twobuilds"
    TP_KNOB=termux-launcher
    TPV_KNOB=2.0.0-pre.13
    tl update twobuilds -y
    expect_status "a newer launcher updates it" 0
    if cmp -s "$FX/twin.bin" "$TESTHOME/.local/bin/twobuilds"; then pass; else fail "to the newest build"; fi
    tl remove twobuilds -y

    # --- the plan (Revision 13): plan_build called directly, PLAN read back ---
    T=$'\t'
    PSTATE="$TESTHOME/.local/share/tlstore/installed.tsv"
    # plan_rows <code> — PLAN after <code> (a plan_build call), with its status first as rc=.
    plan_rows() { tl_fn 'need_catalog; '"$1"'; printf "rc=%s\n%s\n" "$?" "$PLAN"'; }
    # The names in PLAN, in its order.
    plan_seq() { printf '%s\n' "$OUT" | awk -F "$T" 'NF == 6 { printf "%s ", $1 }'; }
    # st_put <name> <kind> <version> [by] — an installed.tsv row; without by, a row from before
    # column 11.
    st_put() {
        mkdir -p "$(dirname "$PSTATE")"
        if [ $# -ge 4 ]; then
            printf '%s\t%s\t%s\t20260101-000000\t\t\t\t\t\t\t%s\n' "$1" "$2" "$3" "$4" >> "$PSTATE"
        else
            printf '%s\t%s\t%s\t20260101-000000\t\n' "$1" "$2" "$3" >> "$PSTATE"
        fi
    }
    rm -f "$PSTATE"

    # The plan reads the catalog once however many items are here: a phone starts programs slowly,
    # and a lookup per item made the store's check take most of a minute.
    for kn in hello fakebin claude-code musl-loader droid kit fishkit twin; do st_put "$kn" file 1 auto; done
    tl_fn 'need_catalog; n=0; rows() { echo x >> "$HOME/rows.log"; command awk 1 "$CATALOG"; }
        PLAN_CHECK=1; PLAN_OFFLINE=1; plan_build update'
    got="$(wc -l < "$TESTHOME/rows.log")"
    if [ "$got" -le 4 ]; then pass; else fail "plan: update does not read the catalog again for every item" "$got reads"; fi
    rm -f "$PSTATE" "$TESTHOME/rows.log"

    plan_rows 'plan_build install fishkit'
    expect_out "plan: an install plan builds" "^rc=0$"
    expect_out "plan: a part comes in for its bundle" "^fishfn${T}install${T}file${T}1${T}auto${T}part of fishkit$"
    expect_out "plan: the part that needs it, after it" "^fishplugs${T}install${T}fisher${T}-${T}auto${T}part of fishkit$"
    expect_out "plan: the named bundle is requested" "^fishkit${T}install${T}bundle${T}-${T}requested${T}-$"
    if [ "$(plan_seq)" = "fishfn fishplugs fishkit " ]; then pass; else fail "plan: in install order" "$(plan_seq)"; fi
    plan_rows 'plan_build install claude-code'
    expect_out "plan: what an item requires is needed by it" "^musl-loader${T}install${T}binary${T}1${T}auto${T}needed by claude-code$"
    expect_out "plan: a package item too" "^demo-pkg${T}install${T}pkg${T}-${T}auto${T}needed by claude-code$"
    expect_out "plan: the named item" "^claude-code${T}install${T}npm-musl${T}latest${T}requested${T}-$"
    if [ "$(plan_seq)" = "musl-loader demo-pkg claude-code " ]; then pass; else fail "plan: what is needed goes first" "$(plan_seq)"; fi

    st_put fishfn file 1 auto
    plan_rows 'plan_build install fishkit'
    expect_out "plan: what is already here is skipped" "^fishfn${T}skip${T}file${T}1${T}auto${T}part of fishkit$"
    expect_out "plan: and the rest still installs" "^fishplugs${T}install${T}"
    rm -f "$PSTATE"

    plan_rows 'plan_build install farkit'
    expect_out "plan: a bundle with a part from another edition still plans" "^rc=0$"
    expect_out "plan: that part is unavailable" "^elsewhere${T}unavailable${T}-${T}-${T}auto${T}not available on this device$"
    expect_out "plan: so is what needs it" "^reacher${T}unavailable${T}file${T}-${T}auto${T}needs elsewhere, which is not available on this device$"
    expect_out "plan: the rest of the bundle installs" "^hello${T}install${T}file${T}1${T}auto${T}part of farkit$"
    expect_out "plan: and the bundle itself" "^farkit${T}install${T}bundle${T}-${T}requested${T}-$"
    plan_rows 'plan_build install reacher'
    expect_out "plan: a named item that needs what is not here is refused" "^rc=1$"
    expect_out "plan: and says why" "reacher needs elsewhere, which is not available on this device"
    expect_no_out "plan: with nothing planned" "^reacher${T}"
    tl install reacher -y
    expect_status "install refuses an item that needs what is not here" 1
    expect_no_file "and puts nothing in place" "$TESTHOME/.config/reacher.conf"
    tl install farkit -n
    expect_out "the dry run says the part is passed by" "elsewhere  (not available on this device, skipped)"
    expect_out "and why each part comes in" "hello  1  (part of farkit)"
    tl install farkit -y
    expect_status "the bundle installs without them" 0
    expect_out "and says what it passed by" "reacher needs elsewhere, which is not available on this device"
    expect_file "with the rest of it in place" "$TESTHOME/.config/hello.conf"
    tl remove farkit -y
    expect_status "remove takes the bundle" 0
    expect_out "and the part it brought in" "removed hello"
    expect_no_file "with its file" "$TESTHOME/.config/hello.conf"

    st_put fishkit bundle - requested
    st_put fishfn file 1 requested
    st_put fishplugs fisher - auto
    plan_rows 'plan_build remove fishkit'
    expect_out "plan: remove takes a member the bundle brought in" "^fishplugs${T}remove${T}fisher${T}-${T}auto${T}part of fishkit$"
    expect_no_out "plan: but not one you asked for yourself" "^fishfn${T}"
    if [ "$(plan_seq)" = "fishkit fishplugs " ]; then pass; else fail "plan: remove runs in the reverse install order" "$(plan_seq)"; fi
    rm -f "$PSTATE"
    st_put claude-code npm-musl 1.0.0 requested
    st_put musl-loader binary 1 auto
    st_put demo-pkg pkg - auto
    plan_rows 'plan_build remove musl-loader'
    expect_out "plan: remove takes what needs the item" "^claude-code${T}remove${T}npm-musl${T}1.0.0${T}auto${T}needs musl-loader$"
    expect_out "plan: and what only that one needed" "^demo-pkg${T}forget${T}pkg${T}-${T}auto${T}only claude-code needed it$"
    expect_out "plan: and the item itself" "^musl-loader${T}remove${T}binary${T}1${T}requested${T}-$"
    if [ "$(plan_seq)" = "claude-code demo-pkg musl-loader " ]; then pass; else fail "plan: what needs another goes first" "$(plan_seq)"; fi
    rm -f "$PSTATE"
    st_put claude-code npm-musl 1.0.0 requested
    st_put musl-loader binary 1
    st_put demo-pkg pkg - auto
    st_put kit bundle - requested
    st_put secret file 1
    plan_rows 'plan_build remove claude-code'
    expect_out "plan: remove of one item" "^claude-code${T}remove${T}"
    expect_no_out "plan: a row from before column 11 is never taken as a leftover" "^musl-loader${T}"
    expect_no_out "plan: nor a part something staying still needs" "^demo-pkg${T}"
    plan_rows 'plan_build remove kit'
    expect_out "plan: a member from before column 11 goes with its bundle" "^secret${T}remove${T}file${T}1${T}auto${T}part of kit$"
    expect_no_out "plan: a member something staying needs stays" "^demo-pkg${T}"
    rm -f "$PSTATE"

    st_put claude-code npm-musl 1.0.0 requested
    st_put musl-loader binary 1 auto
    plan_rows 'PLAN_CHECK=1; PLAN_OFFLINE=1; plan_build update'
    expect_out "plan: update plans a part the list now asks for" "^demo-pkg${T}install${T}pkg${T}-${T}auto${T}needed by claude-code$"
    expect_out "plan: an item pinned to latest waits for its source" "^claude-code${T}skip${T}npm-musl${T}latest${T}requested${T}follows latest$"
    expect_out "plan: what is current is skipped" "^musl-loader${T}skip${T}binary${T}1${T}auto${T}-$"
    if [ "$(plan_seq)" = "musl-loader demo-pkg claude-code " ]; then pass; else fail "plan: the new part before what needs it" "$(plan_seq)"; fi
    tl update --check --offline
    expect_out "update --check names the new part" "demo-pkg is needed by claude-code; upgrade will install it"
    tl update --check --tsv --offline
    expect_no_out "update --check --tsv has no line for it" "^demo-pkg${T}"
    rm -f "$PSTATE"

    # --- the plan applied: one call to the package manager, and a failure stops what needs it ---
    : > "$ROOT/pkg.log"
    tl install demo-pkg retiree-pkg claude-code -y
    expect_status "a plan with several package items installs" 0
    if [ "$(grep -c -- '^-Sy' "$ROOT/pkg.log")" = 1 ]; then pass; else fail "the package manager is called once for the whole plan" "$(cat "$ROOT/pkg.log")"; fi
    if grep -qx -- "-Sy --needed --noconfirm demo-build demo-one demo-two demo-retiree" "$ROOT/pkg.log"; then pass; else fail "with the build tool and every package in it" "$(cat "$ROOT/pkg.log")"; fi
    if head -1 "$PSTATE" | grep -q "${T}prev_digest${T}by$"; then pass; else fail "installed.tsv names column 11" "$(head -1 "$PSTATE")"; fi
    if awk -F "$T" '$1 == "claude-code" && $11 == "requested"' "$PSTATE" | grep -q .; then pass; else fail "column 11: a named item is requested" "$(cat "$PSTATE")"; fi
    if awk -F "$T" '$1 == "musl-loader" && $11 == "auto"' "$PSTATE" | grep -q .; then pass; else fail "column 11: a part it pulled in is auto" "$(cat "$PSTATE")"; fi
    tl install musl-loader -y
    expect_out "naming a part that is here" "musl-loader is already installed"
    if awk -F "$T" '$1 == "musl-loader" && $11 == "requested"' "$PSTATE" | grep -q .; then pass; else fail "makes it requested" "$(cat "$PSTATE")"; fi
    tl remove claude-code demo-pkg musl-loader retiree-pkg -y
    expect_status "and they all go again" 0

    touch "$ROOT/pacman-fails"
    tl_stdout install claude-code --progress
    rm -f "$ROOT/pacman-fails"
    expect_status "a part that failed fails the install" 1
    expect_out "its done line carries the real reason" $'^done\tdemo-pkg\tfailed\tthe package manager could not install demo-one, demo-two$'
    expect_out "what needs it is skipped, and says why" $'^done\tclaude-code\tfailed\tneeds demo-pkg, which did not install$'
    expect_no_out "and never starts" $'^step\tclaude-code\t'
    expect_out "a part that does not need it still installs" $'^done\tmusl-loader\tok\tinstalled$'
    if grep -q "^claude-code${T}" "$PSTATE"; then fail "the skipped item is not recorded"; else pass; fi
    expect_no_file "nor put in place" "$TESTHOME/.local/bin/claude"
    rm -rf "$PSTATE" "$TESTHOME/.local/bin" "$TESTHOME/.local/lib" "$TESTHOME/.config"
    : > "$ROOT/pkg.log"

    # --- a failed job says why (Revision 20): the stream's error line, the transcript, the sentences ---
    JOBLOG="$TESTHOME/.cache/tlstore/last-job.log"
    pj_clean() { rm -rf "$PSTATE" "$TESTHOME/.local/bin" "$TESTHOME/.local/lib" "$TESTHOME/.config"; : > "$ROOT/pkg.log"; }
    # pj_says <lines...> — a failing run under --progress whose package manager says these.
    pj_says() {
        printf '%s\n' "$@" > "$ROOT/pacman-says"
        tl_stdout install claude-code --progress
        rm -f "$ROOT/pacman-says"
        pj_clean
    }
    pj_says "error: failed to commit transaction (conflicting files)" \
        "ripgrep: /data/data/com.termux/files/usr/bin/rg exists in filesystem" \
        "pcre2: /data/data/com.termux/files/usr/lib/libpcre2-posix.so exists in filesystem" \
        "Errors occurred, no packages were upgraded."
    expect_status "a conflict fails the install" 1
    expect_out "the stream carries the root cause" $'^error\tpacman found files it does not own (rg, libpcre2-posix.so)$'
    expect_out "and then the build tools error" $'^error\tcould not install what is needed to build: demo-build$'
    expect_out "the row lines are as before" $'^done\tdemo-pkg\tfailed\tthe package manager could not install demo-one, demo-two$'
    expect_no_out "a row's own reason is not repeated as an error line" $'^error\tthe package manager could not install'
    expect_no_out "nor a skipped row's" $'^error\tskipped '
    expect_no_out "an error line has exactly two fields" $'^error\t[^\t]*\t'
    expect_no_out "nothing but the machine stream is on stdout" "Installing"
    if [ "$(sed -n 1,3p "$JOBLOG")" = "To fix:"$'\n'"pacman -S --overwrite '*' ripgrep pcre2" ] && [ -z "$(sed -n 3p "$JOBLOG")" ] && [ -n "$(sed -n 4p "$JOBLOG")" ]; then pass; else fail "the transcript starts with the fix" "$(sed -n 1,4p "$JOBLOG")"; fi
    pj_a=$(grep -n 'libpcre2-posix.so exists' "$JOBLOG" | head -1 | cut -d: -f1)
    pj_b=$(grep -n '^tlstore: pacman found files' "$JOBLOG" | head -1 | cut -d: -f1)
    pj_c=$(grep -n '^tlstore: could not install what is needed to build' "$JOBLOG" | head -1 | cut -d: -f1)
    if [ -n "$pj_a" ] && [ -n "$pj_b" ] && [ -n "$pj_c" ] && [ "$pj_a" -lt "$pj_b" ] && [ "$pj_b" -lt "$pj_c" ]; then pass; else fail "the transcript has the package manager's lines, then both errors" "$pj_a $pj_b $pj_c: $(cat "$JOBLOG")"; fi
    if grep -q '^Installing packages: ' "$JOBLOG"; then pass; else fail "the transcript has what the engine said"; fi
    pj_says "error: failed to init transaction (unable to lock database)"
    expect_out "a locked database" $'^error\tthe package database is locked: another install is running, or one was interrupted$'
    if grep -q '^To fix:' "$JOBLOG"; then fail "a lock has no fix command"; else pass; fi
    pj_says "error: failed retrieving file 'x.pkg.tar.zst' from mirror"
    expect_out "an unreachable mirror" $'^error\tthe package mirror could not be reached, or has no such package$'
    pj_says "error: could not write: No space left on device"
    expect_out "no space" $'^error\tthe phone is out of storage space$'
    pj_says "curl: Could not resolve host: mirror" "error: failed retrieving file 'x'"
    expect_out "no network wins over the mirror" $'^error\tno network$'
    pj_says "error: unable to lock database" "No space left on device"
    expect_out "a lock wins over space" $'^error\tthe package database is locked'
    pj_says "error: something nobody has seen"
    expect_out "an unknown failure" $'^error\tthe package manager stopped$'
    if grep -q '^To fix:' "$JOBLOG"; then fail "an unknown failure has no fix command"; else pass; fi
    pj_says "a: /usr/bin/a exists in filesystem" "b: /usr/bin/b exists in filesystem" "c: /usr/bin/c exists in filesystem" \
        "d: /usr/bin/d exists in filesystem" "e: /usr/bin/e exists in filesystem"
    expect_out "five conflicts: three names and a count" $'^error\tpacman found files it does not own (a, b, c and 2 more)$'
    tl_stdout install claude-code --progress
    expect_status "a clean run installs" 0
    expect_no_out "no error line in a run that succeeds" $'^error\t'
    if grep -q '^error\|^To fix:\|^tlstore: ' "$JOBLOG"; then fail "the transcript starts afresh" "$(cat "$JOBLOG")"; else pass; fi
    tl remove claude-code demo-pkg musl-loader -y
    pj_clean
    awk 'BEGIN { for (i = 0; i < 6000; i++) printf "line %05d of what the package manager said, long enough to pad\n", i }' > "$ROOT/pj-big"
    cp "$ROOT/pj-big" "$ROOT/pacman-says"
    tl_stdout install claude-code --progress
    rm -f "$ROOT/pacman-says" "$ROOT/pj-big"
    pj_clean
    if [ "$(head -1 "$JOBLOG")" = "… earlier lines dropped" ]; then pass; else fail "a long transcript is cut at the front" "$(head -1 "$JOBLOG")"; fi
    if [ "$(wc -c < "$JOBLOG")" -le $((262144 + 40)) ]; then pass; else fail "and stays within the cap" "$(wc -c < "$JOBLOG")"; fi
    if grep -q 'line 05999 of' "$JOBLOG"; then pass; else fail "keeping the end"; fi
    rm -f "$JOBLOG"
    touch "$ROOT/pacman-fails"
    tl install claude-code -y
    rm -f "$ROOT/pacman-fails"
    pj_clean
    expect_no_file "a run on the terminal writes no transcript" "$JOBLOG"
    tl_stdout install secret --progress
    expect_status "a refused plan under --progress fails" 1
    expect_out "and its reason is an error line" $'^error\t.*part of another item'
    expect_file "and leaves a transcript" "$JOBLOG"

    # --- fetch first (Revision 13, step 3): every payload is fetched and checked before any row
    # is applied ---
    # Each run stages under stage.<pid>; none may be left behind.
    no_stage() {
        if compgen -G "$TESTHOME/.cache/tlstore/stage*" >/dev/null; then fail "$1" "a staging directory is still there"; else pass; fi
    }
    JOURNAL="$TESTHOME/.local/share/tlstore/journal"
    UCAT="$TESTHOME/.local/share/tlstore/catalog.tsv"
    rm -f "$ROOT/ucat.keep"
    [ ! -f "$UCAT" ] || cp "$UCAT" "$ROOT/ucat.keep"
    # The list as shipped, plus an item that needs badsum (whose digest never matches).
    write_catalog "$UCAT" 2026099990 1 fakebin-1
    printf 'needsbad\tbinary\t1\t*\tfile://%s/twin.bin\t%s\t~/.local/bin/needsbad\tbadsum\t-\tNeeds the one that never installs.\t%s\n' \
        "$FX" "$(sha "$FX/twin.bin")" "$R5_NONE" >> "$UCAT"
    : > "$ROOT/curl.log"
    tl_stdout install fakebin needsbad --progress
    expect_status "fetch first: a payload that does not match fails the install" 1
    expect_out "fetch first: it fails with the download's own reason" $'^done\tbadsum\tfailed\tbadsum does not match what the list expects — nothing was installed$'
    expect_out "fetch first: what needs it is skipped" $'^done\tneedsbad\tfailed\tneeds badsum, which did not install$'
    expect_out "fetch first: the row around it carries on" $'^done\tfakebin\tok\tinstalled$'
    expect_out "every row is announced, the pulled-in one with its reason" $'^row\tbadsum\tinstall\tbinary\t[^\t]*\tauto\tneeded by needsbad$'
    expect_out "and the one named on the command line as requested" $'^row\tneedsbad\tinstall\tbinary\t[^\t]*\trequested\t'
    expect_file "fetch first: and is in place" "$TESTHOME/.local/bin/fakebin"
    fb_bad=$(printf '%s\n' "$OUT" | grep -n $'^done\tbadsum\t' | cut -d: -f1)
    fb_placed=$(printf '%s\n' "$OUT" | grep -n $'^step\tfakebin\t90\t' | cut -d: -f1)
    if [ -n "$fb_bad" ] && [ -n "$fb_placed" ] && [ "$fb_bad" -lt "$fb_placed" ]; then
        pass
    else
        fail "fetch first: the bad payload fails before any row is put in place" "$(printf '%s' "$OUT" | tr '\n' '|')"
    fi
    got=$(printf '%s\n' "$OUT" | awk -F '\t' '$1 == "step" && $2 == "fakebin" { print $3 }' | tr '\n' ' ')
    case "$got" in
        "10 "*"55 60 90 100 ") pass ;;
        *) fail "fetch first: the apply carries on from where the fetch left off" "$got" ;;
    esac
    if ls -A "$TESTHOME/.local/bin" | grep -q badsum; then
        fail "fetch first: nothing of the bad one ever reached its target, not even a part file" "$(ls -A "$TESTHOME/.local/bin" | tr '\n' ' ')"
    else
        pass
    fi
    expect_no_file "fetch first: the bad one's target never appeared" "$TESTHOME/.local/bin/badsum"
    if grep -q "twin.bin" "$ROOT/curl.log"; then fail "fetch first: what will be skipped is never fetched" "$(tr '\n' '|' < "$ROOT/curl.log")"; else pass; fi
    no_stage "fetch first: the staging directory is gone afterwards"
    expect_no_file "fetch first: and so is the journal" "$JOURNAL"
    if grep -q "^needsbad${T}\|^badsum${T}" "$PSTATE"; then fail "fetch first: neither is recorded" "$(cat "$PSTATE")"; else pass; fi

    # A config file you changed, updated: the staged copy is the one shown and put in place,
    # so the payload is fetched once.
    tl install hello -y
    expect_status "fetch first: a config file installs" 0
    printf 'the users own greeting\n' > "$TESTHOME/.config/hello.conf"
    write_catalog "$UCAT" 2026099991 2 fakebin-2
    : > "$ROOT/curl.log"
    tl upgrade hello --offline --configs -y
    expect_status "fetch first: a changed config file updates" 0
    expect_content "fetch first: from the staged copy" "$TESTHOME/.config/hello.conf" "greeting from the catalog"
    if [ "$(grep -c "hello.conf" "$ROOT/curl.log")" = 1 ]; then pass; else fail "fetch first: one fetch for the payload" "$(tr '\n' '|' < "$ROOT/curl.log")"; fi
    no_stage "fetch first: and no staging directory after it"
    # The same file as yours: recorded, from the one fetch too.
    write_catalog "$UCAT" 2026099992 3 fakebin-3
    : > "$ROOT/curl.log"
    tl upgrade hello --offline -y
    expect_status "fetch first: a config file that is the same as yours" 0
    if [ "$(grep -c "hello.conf" "$ROOT/curl.log")" = 1 ]; then pass; else fail "fetch first: one fetch for it as well" "$(tr '\n' '|' < "$ROOT/curl.log")"; fi
    if awk -F "$T" '$1 == "hello" && $3 == "3"' "$PSTATE" | grep -q .; then pass; else fail "fetch first: and it is recorded" "$(cat "$PSTATE")"; fi
    # A file-once whose file is already there needs nothing fetched.
    printf 'my own settings\n' > "$TESTHOME/.config/mine.conf"
    : > "$ROOT/curl.log"
    tl install mine -y
    expect_out "fetch first: a file-once you have is kept" "kept your mine.conf"
    if grep -q "mine.conf" "$ROOT/curl.log"; then fail "fetch first: and never fetched" "$(tr '\n' '|' < "$ROOT/curl.log")"; else pass; fi

    # --- the journal (Revision 13, step 1): a run that was cut short is said the next time ---
    rm -f "$PSTATE"
    printf 'verb\tinstall\nrow\tsecret\tinstall\tfile\t1\tauto\tpart of kit\nrow\tfakebin\tinstall\tbinary\t1\tauto\tpart of kit\nrow\tkit\tinstall\tbundle\t-\trequested\t-\ndone\tsecret\tok\n' > "$JOURNAL"
    tl doctor
    expect_status "journal: doctor fails while one is left" 1
    expect_out "journal: and names what did not finish" "^Interrupted  *install: fakebin, kit did not finish$"
    tl install hello -y
    expect_status "journal: the next install still runs" 0
    expect_out "journal: and says the last one was interrupted" "^The last install was interrupted; fakebin, kit did not finish\.$"
    expect_no_file "journal: which is gone afterwards" "$JOURNAL"
    tl doctor
    expect_no_out "journal: doctor says nothing of it then" "^Interrupted"
    tl install hello -y
    expect_no_out "journal: a run after a normal one hears nothing" "interrupted"
    expect_no_file "journal: and leaves none" "$JOURNAL"

    if [ -f "$ROOT/ucat.keep" ]; then mv "$ROOT/ucat.keep" "$UCAT"; else rm -f "$UCAT"; fi
    rm -rf "$PSTATE" "$TESTHOME/.local/bin" "$TESTHOME/.local/lib" "$TESTHOME/.config"
    : > "$ROOT/curl.log"

    # --- a file, where there is none yet ---
    mkdir -p "$TESTHOME/.config"
    tl install hello -y
    expect_status "install a file" 0
    expect_content "the file was written" "$TESTHOME/.config/hello.conf" "greeting from the catalog"
    tl list -i
    expect_out "list -i shows what is installed" "hello"
    tl list -a
    expect_no_out "list -a hides what is installed" "hello"

    # --- a config file that already differs: never replaced silently ---
    # Each case starts as a first install over a file tlstore did not put there,
    # which is what a user with their own config.fish actually has.
    forget_state() { rm -f "$TESTHOME/.local/share/tlstore/installed.tsv"; }

    printf 'the users own greeting\n' > "$TESTHOME/.config/hello.conf"

    # nobody there to ask: kept, one line, still recorded
    forget_state
    tl install hello -y
    expect_status "a config that differs, with nobody to ask" 0
    expect_content "the users own config is kept" "$TESTHOME/.config/hello.conf" "the users own greeting"
    expect_out "and it says so" "kept your hello.conf"
    expect_no_out "-y does not answer the config question" "Replace your"

    # asked, and answered no: one line, the change only on d. With no record of
    # what tlstore wrote there, it does not claim the person changed it.
    forget_state
    TTY_KNOB=1
    STDIN_TEXT='n
'
    tl install hello -y
    expect_status "a config that differs, answered no" 0
    expect_out "the question is asked on one line" "^Replace your ~/.config/hello.conf with the new one? \[y/N/d\] kept your hello.conf$"
    expect_no_out "the change is not shown unasked" "^+greeting from the catalog"
    expect_no_out "nor said to be the persons own change" "You changed"
    expect_content "answering no keeps the users file" "$TESTHOME/.config/hello.conf" "the users own greeting"

    forget_state
    TTY_KNOB=1
    STDIN_TEXT=$'d\nn\n'
    tl install hello -y
    expect_status "a config that differs, d then no" 0
    expect_out "d shows the change" "^+greeting from the catalog"
    if [ "$(printf '%s\n' "$OUT" | grep -c 'with the new one? \[y/N/d\]')" = 2 ]; then pass; else fail "and asks again"; fi
    expect_content "then no keeps the users file" "$TESTHOME/.config/hello.conf" "the users own greeting"

    # asked, and answered yes
    forget_state
    TTY_KNOB=1
    STDIN_TEXT='y
'
    tl install hello -y
    expect_status "a config that differs, answered yes" 0
    expect_content "answering yes takes the new file" "$TESTHOME/.config/hello.conf" "greeting from the catalog"
    if ls "$TESTHOME/.config/hello.conf".bak-* >/dev/null 2>&1; then pass; else fail "the old config was kept beside it"; fi

    # identical: nothing to show, nothing to ask
    forget_state
    tl install hello -y
    expect_status "a config that is already identical" 0
    expect_no_out "an identical config asks nothing" "Replace your"
    expect_no_out "an identical config shows nothing" "^---"

    # --configs answers it without a person
    printf 'changed again\n' > "$TESTHOME/.config/hello.conf"
    forget_state
    tl install hello -y --configs
    expect_status "--configs" 0
    expect_content "--configs takes the new config" "$TESTHOME/.config/hello.conf" "greeting from the catalog"
    expect_no_out "--configs does not ask" "Replace your"

    # --- what tlstore wrote: the row's digest (column 7) is the sha256 of the
    # file it put in place, so an update replaces a config nobody edited without
    # a word, and asks about one the person changed ---
    # A newer list whose hello is a different file, read offline as a refreshed one.
    wr_state="$TESTHOME/.local/share/tlstore/installed.tsv"
    wr_cat="$TESTHOME/.local/share/tlstore/catalog.tsv"
    wr_written() { awk -F "$T" '$1 == "hello" { print $7 }' "$wr_state"; }
    wr_version() { awk -F "$T" -v OFS="$T" -v v="$1" '/^#/ { print; next } $1 == "hello" { $3 = v } { print }' "$wr_state" > "$wr_state.new" && mv "$wr_state.new" "$wr_state"; }
    cp "$wr_state" "$ROOT/wr-state-saved"
    mkdir -p "$ROOT/wr-bak"
    mv "$TESTHOME/.config/hello.conf".bak-* "$ROOT/wr-bak/" 2>/dev/null
    rm -f "$TESTHOME/.config/hello.conf"
    forget_state
    tl install hello -y
    expect_status "a fresh config install" 0
    if [ "$(wr_written)" = "$(sha "$TESTHOME/.config/hello.conf")" ]; then pass; else fail "the state records what was written" "$(wr_written)"; fi
    printf 'greeting, second edition\n' > "$FX/hello2.conf"
    write_catalog "$wr_cat" 2026090690 3 fakebin-1
    sed -i "s|file://$FX/hello.conf$T$(sha "$FX/hello.conf")$T~/.config/hello.conf$T|file://$FX/hello2.conf$T$(sha "$FX/hello2.conf")$T~/.config/hello.conf$T|" "$wr_cat"
    rm -f "$FX/hello-held"
    ln "$TESTHOME/.config/hello.conf" "$FX/hello-held"
    TTY_KNOB=1
    STDIN_TEXT=$'y\n'
    tl upgrade hello --offline
    expect_status "an update of a config nobody edited" 0
    expect_content "it is replaced" "$TESTHOME/.config/hello.conf" "greeting, second edition"
    # A running program holds its file busy; the new one is renamed in, never written over.
    if cmp -s "$FX/hello.conf" "$FX/hello-held"; then pass; else fail "the old file is renamed away, not written over"; fi
    rm -f "$FX/hello-held"
    expect_no_out "without a question" "Replace"
    if ls "$TESTHOME/.config/hello.conf".bak-* >/dev/null 2>&1; then fail "and nothing to keep a copy of"; else pass; fi
    if [ "$(wr_written)" = "$(sha "$FX/hello2.conf")" ]; then pass; else fail "the recorded digest moves with it" "$(wr_written)"; fi

    printf 'my own edit\n' >> "$TESTHOME/.config/hello.conf"
    wr_version 1
    TTY_KNOB=1
    STDIN_TEXT=$'d\nn\n'
    tl upgrade hello --offline
    expect_status "an update of a config the person changed" 0
    expect_out "asks on one line, naming the change as theirs" "You changed ~/.config/hello.conf. Replace it with the new one? \[y/N/d\]"
    expect_out "d shows the change" "^-my own edit"
    expect_out "no keeps it" "kept your hello.conf"
    if printf 'greeting, second edition\nmy own edit\n' | cmp -s - "$TESTHOME/.config/hello.conf"; then pass; else fail "the edited file stays"; fi
    if [ "$(wr_written)" = "$(sha "$FX/hello2.conf")" ]; then pass; else fail "the row holds the declined file's digest, so the edit still reads as yours" "$(wr_written)"; fi

    wr_version 1
    tl upgrade hello --offline --configs
    expect_status "--configs on an edited config" 0
    expect_content "--configs replaces it" "$TESTHOME/.config/hello.conf" "greeting, second edition"
    expect_no_out "without asking" "You changed"
    if ls "$TESTHOME/.config/hello.conf".bak-* >/dev/null 2>&1; then pass; else fail "keeping the edited one beside it"; fi

    # A row written by hand the way a pre-0.18 tlstore wrote it (11 columns),
    # with the file on disk still the one its digest names: replaced silently.
    rm -f "$TESTHOME/.config/hello.conf".bak-*
    printf 'greeting from the catalog\n' > "$TESTHOME/.config/hello.conf"
    printf '# tlstore installed\tname\tkind\tversion\twhen\tfiles\tsource\tdigest\tprev_version\tprev_source\tprev_digest\tby\n' > "$wr_state"
    printf 'hello\tfile\t1\t20260101-000000\t%s\tfile://%s/hello.conf\t%s\t\t\t\t\n' \
        "$TESTHOME/.config/hello.conf" "$FX" "$(sha "$FX/hello.conf")" >> "$wr_state"
    TTY_KNOB=1
    STDIN_TEXT=$'y\n'
    tl upgrade hello --offline
    expect_status "an update over a row from an older tlstore" 0
    expect_content "the unedited file is replaced" "$TESTHOME/.config/hello.conf" "greeting, second edition"
    expect_no_out "without a question" "Replace"
    if ls "$TESTHOME/.config/hello.conf".bak-* >/dev/null 2>&1; then fail "and without a copy beside it"; else pass; fi

    # Back to where the tests before left hello.
    rm -f "$wr_cat" "$TESTHOME/.config/hello.conf".bak-*
    mv "$ROOT/wr-bak/"* "$TESTHOME/.config/" 2>/dev/null
    mv "$ROOT/wr-state-saved" "$wr_state"
    printf 'greeting from the catalog\n' > "$TESTHOME/.config/hello.conf"

    # --- a file-once, twice ---
    printf 'already mine\n' > "$TESTHOME/.config/mine.conf"
    tl install mine -y
    expect_status "install a file-once over an existing file" 0
    expect_content "a file-once leaves the users file alone" "$TESTHOME/.config/mine.conf" "already mine"
    tl install mine -y
    expect_status "install a file-once again" 0
    expect_content "the second run keeps it" "$TESTHOME/.config/mine.conf" "already mine"

    # --- a binary, and a digest that does not match ---
    tl install fakebin -y
    expect_status "install a binary" 0
    expect_file "the binary landed in ~/.local/bin" "$TESTHOME/.local/bin/fakebin"
    if [ -x "$TESTHOME/.local/bin/fakebin" ]; then pass; else fail "the binary is executable"; fi
    tl install badsum -y
    expect_status "a payload that does not match its checksum fails" 1
    expect_no_file "nothing is left behind after a checksum failure" "$TESTHOME/.local/bin/badsum"

    # --- a privileged binary: the program off PATH, a wrapper on it ---
    tl install privbin -y
    expect_status "install a priv=shizuku binary" 0
    expect_file "the program lands off PATH" "$TESTHOME/.local/lib/tlstore/priv/privbin"
    expect_file "the wrapper lands on PATH" "$TESTHOME/.local/bin/privbin"
    expect_file "tl-priv comes in with it" "$TESTHOME/.local/bin/tl-priv"
    expect_content "the wrapper hands the program to tl-priv" "$TESTHOME/.local/bin/privbin" "#!$TPREFIX/bin/sh
# written by termux-launcher
exec \"$TESTHOME/.local/bin/tl-priv\" run \"$TESTHOME/.local/lib/tlstore/priv/privbin\" \"\$@\""
    OUT="$("$TESTHOME/.local/bin/privbin" --flag 2>&1)"; ST=$?
    expect_status "the wrapper runs" 0
    expect_out "the wrapper runs the program through tl-priv, arguments and all" "^tl-priv run $TESTHOME/.local/lib/tlstore/priv/privbin --flag$"
    tl info privbin --tsv
    expect_out "info names both files" $'^Files\t'"$TESTHOME/.local/lib/tlstore/priv/privbin $TESTHOME/.local/bin/privbin"'$'
    tl remove privbin -y
    expect_status "remove a priv=shizuku binary" 0
    expect_no_file "the program is gone" "$TESTHOME/.local/lib/tlstore/priv/privbin"
    expect_no_file "the wrapper is gone too" "$TESTHOME/.local/bin/privbin"

    # --- a bundle, with a package item in it ---
    tl install kit -y
    expect_status "install a bundle" 0
    expect_out "the bundle installs its members" "demo-pkg"
    expect_file "a bundle brings its hidden parts in" "$TESTHOME/.config/secret.conf"
    if grep -q demo-one "$ROOT/pkg.log" 2>/dev/null; then pass; else fail "the package manager was asked for the packages"; fi
    tl list -i
    expect_out "the bundle is recorded" "kit"
    expect_out "list marks what you have" "^\* kit"

    # --- fish plugins, which fisher fetches and fisher keeps current ---
    tl install plug -y
    expect_status "install fish plugins" 0
    if grep -q -- "-c fisher install demo/one demo/two" "$ROOT/fish.log" 2>/dev/null; then pass; else fail "fisher was asked to install the plugins"; fi
    tl install plug -y
    expect_out "installing them again says they are there" "already installed"
    tl remove plug -y
    expect_status "remove fish plugins" 0
    if grep -q -- "-c fisher remove demo/one demo/two" "$ROOT/fish.log" 2>/dev/null; then pass; else fail "fisher was asked to remove the plugins"; fi

    # --- a bundle that becomes the login shell (login-shell=) ---
    tl install shellkit -y
    expect_status "install a login-shell bundle" 0
    if grep -q -- "-s fish" "$ROOT/chsh.log" 2>/dev/null; then pass; else fail "chsh was asked for fish"; fi
    expect_out "the install says new sessions start in fish" "fish is now your login shell"
    if [ "$(readlink "$TESTHOME/.termux/shell")" = "$FIXBIN/fish" ]; then pass; else fail "~/.termux/shell points at fish"; fi
    tl remove shellkit -y
    expect_status "remove a login-shell bundle" 0
    if [ ! -e "$TESTHOME/.termux/shell" ] && [ ! -L "$TESTHOME/.termux/shell" ]; then pass; else fail "remove took the ~/.termux/shell link away"; fi
    expect_out "remove says sessions are back to the default shell" "default shell again"
    # A link the person pointed elsewhere themselves is not touched by remove.
    tl install shellkit -y
    ln -sf "$FIXBIN/pacman" "$TESTHOME/.termux/shell"
    tl remove shellkit -y
    if [ "$(readlink "$TESTHOME/.termux/shell")" = "$FIXBIN/pacman" ]; then pass; else fail "a link to another shell is left alone"; fi
    rm -f "$TESTHOME/.termux/shell"
    # A shell that is not installed is said, and the bundle still lands.
    tl install phantomshell -y
    expect_status "a missing shell does not fail the bundle" 0
    expect_out "a missing shell is named" "nosuchsh is not installed"
    tl remove phantomshell -y
    # Installed again, a bundle is not skipped: the shell is set again, since it may have been
    # changed or missing last time.
    tl install shellkit -y
    rm -f "$TESTHOME/.termux/shell"
    tl install shellkit -y
    expect_no_out "an installed bundle is not skipped" "shellkit is already installed"
    if [ "$(readlink "$TESTHOME/.termux/shell")" = "$FIXBIN/fish" ]; then pass; else fail "installing the bundle again sets the login shell again"; fi
    tl remove shellkit -y
    rm -f "$TESTHOME/.termux/shell"
    # A recorded package that is not really there any more is installed again, not skipped.
    tl install demo-pkg -y
    touch "$ROOT/gone-demo-two"
    pk_seen=$(wc -l < "$ROOT/pkg.log")
    tl install demo-pkg -y
    expect_no_out "a package removed behind tlstore's back is not already installed" "already installed"
    if tail -n "+$((pk_seen + 1))" "$ROOT/pkg.log" | grep -q -- "-Sy --needed --noconfirm demo-one demo-two"; then pass; else fail "the package manager was asked for it again"; fi
    rm -f "$ROOT/gone-demo-two"
    tl install demo-pkg -y
    expect_out "with the package back, it is already installed" "demo-pkg is already installed"
    tl remove demo-pkg -y
    # A bundle whose member did not install is not recorded as installed around it.
    touch "$ROOT/pacman-fails"
    tl install pkgkit -y
    rm -f "$ROOT/pacman-fails"
    expect_status "a bundle with a member that failed fails" 1
    expect_out "and is skipped, naming the member" "skipped pkgkit: needs demo-pkg, which did not install"
    if grep -q "^pkgkit$(printf '\t')" "$TESTHOME/.local/share/tlstore/installed.tsv"; then fail "the bundle is not recorded"; else pass; fi
    tl install pkgkit -y
    expect_status "installed again once the package can be found, it lands" 0
    tl remove pkgkit -y

    # --- npm-musl ---
    tl install claude-code -y
    expect_status "install an npm-musl item" 0
    expect_file "the loader is in place" "$TESTHOME/.local/lib/claude-code/ld-musl-aarch64.so.1"
    expect_file "the package executable is in place" "$TESTHOME/.local/lib/claude-code/claude"
    expect_content "the installed version is recorded" "$TESTHOME/.local/lib/claude-code/version" "1.0.0"
    expect_file "the wrapper is named after the command" "$TESTHOME/.local/bin/claude"
    expect_out "the build tool is installed first" "Installing what is needed to build: demo-build"
    expect_out "-y also answers the cleanup question" "Removed them"
    OUT="$("$TESTHOME/.local/bin/claude" 2>&1)"; ST=$?
    expect_status "the wrapper runs" 0
    expect_out "the wrapper runs the package executable" "demo-cli 1.0.0"
    expect_out "the wrapper exports the options" "DEMO_FLAG=1"
    if grep -q -- "-Sy --needed --noconfirm demo-build" "$ROOT/pkg.log"; then pass; else fail "the build tool was installed"; fi
    if grep -q -- "-R --noconfirm demo-build" "$ROOT/pkg.log"; then pass; else fail "the build tool was removed again"; fi
    tl info claude-code
    expect_out "info names the build tools" "Builds with demo-build"
    tl install claude-code -y
    expect_out "installing it again says it is already here" "claude-code 1.0.0 is already here"
    printf 'rebuilt loader\n' > "$TESTHOME/.local/lib/musl/ld-musl-aarch64.so.1"
    tl install claude-code -y
    expect_out "a rebuilt loader reaches the program already here" "updated its copy of ld-musl-aarch64.so.1"
    expect_content "the copy is the rebuilt loader" "$TESTHOME/.local/lib/claude-code/ld-musl-aarch64.so.1" "rebuilt loader"
    expect_no_out "and the program is not fetched again for it" "downloading claude-code"
    tl install claude-code -y
    expect_no_out "a copy that matches is left alone" "updated its copy"
    rm "$TESTHOME/.local/lib/claude-code/rpath-first"
    tl install claude-code -y
    expect_out "a copy patched before rpath-first is fetched and patched again" "downloading claude-code 1.0.0"
    expect_file "and is marked" "$TESTHOME/.local/lib/claude-code/rpath-first"

    # --- npm-musl with extra musl libraries, and an executable in a subdirectory ---
    tl install agent -y
    expect_status "install an npm-musl item that needs more of musl" 0
    expect_file "the extra library is beside the loader" "$TESTHOME/.local/lib/agent/libdemo++.so.6"
    expect_file "the loader is there too" "$TESTHOME/.local/lib/agent/ld-musl-aarch64.so.1"
    expect_file "the executable keeps its own path inside the package" "$TESTHOME/.local/lib/agent/bin/agent"
    expect_file "the wrapper is named after the command, not the path" "$TESTHOME/.local/bin/agent"
    expect_file "the library is also installed on its own" "$TESTHOME/.local/lib/musl/libdemo++.so.6"
    OUT="$("$TESTHOME/.local/bin/agent" 2>&1)"; ST=$?
    expect_status "the wrapper runs" 0
    expect_out "the wrapper runs the package executable" "demo-agent 2.0.0"
    printf 'rebuilt library\n' > "$TESTHOME/.local/lib/musl/libdemo++.so.6"
    tl install agent -y
    expect_content "a rebuilt musl library reaches the program already here" "$TESTHOME/.local/lib/agent/libdemo++.so.6" "rebuilt library"
    tl remove agent -y
    expect_status "remove it again" 0

    # --- npm-android: no loader, no patchelf, an extra member, a command name and args ---
    PATCHELF_KNOB=false
    mkdir -p "$TESTHOME/.local/bin"
    printf 'my own droid\n' > "$TESTHOME/.local/bin/droid"
    tl install droid -y
    expect_status "install an npm-android item" 0
    expect_out "a file of yours where the wrapper goes is kept" "kept a copy of droid beside it"
    expect_file "the executable is in place" "$TESTHOME/.local/lib/droid/bin/droid.bin"
    expect_file "the extra member is beside it" "$TESTHOME/.local/lib/droid/bin/droid-helper"
    expect_file "its licence and notice come along" "$TESTHOME/.local/lib/droid/NOTICE"
    expect_content "the installed version is recorded" "$TESTHOME/.local/lib/droid/version" "3.0.0"
    expect_file "the wrapper is named by command=" "$TESTHOME/.local/bin/droid"
    if [ -e "$TESTHOME/.local/lib/droid/ld-musl-aarch64.so.1" ]; then fail "no musl loader belongs in an Android package"; else pass; fi
    if [ -e "$TESTHOME/.local/bin/droid.bin" ]; then fail "the wrapper is not named after the executable"; else pass; fi
    OUT="$("$TESTHOME/.local/bin/droid" one two 2>&1)"; ST=$?
    expect_status "the wrapper runs" 0
    expect_out "the wrapper runs the package executable" "demo-droid 3.0.0"
    expect_out "args= come before the person's own" "args: -c demo=1 one two"
    expect_out "the extra member is reachable beside the executable" "helper beside the executable"
    # What an older tlstore left: a copy of its own wrapper per update, and
    # more copies of a file of yours than are worth keeping.
    for bk in 20200101-000001 20200101-000002; do
        printf '#!/bin/sh\n# written by termux-launcher\nexec old "$@"\n' > "$TESTHOME/.local/bin/droid.bak-$bk"
    done
    for bk in 20190101-000001 20190101-000002 20190101-000003; do
        printf 'an older one of mine\n' > "$TESTHOME/.local/bin/droid.bak-$bk"
    done
    PATCHELF_KNOB=false
    tl install droid -y
    expect_out "installing it again says it is already here" "droid 3.0.0 is already here"
    if ls "$TESTHOME/.local/bin/droid.bak-2020"* >/dev/null 2>&1; then fail "copies of tlstore's own wrapper are pruned"; else pass; fi
    if [ "$(ls "$TESTHOME/.local/bin/droid.bak-"* 2>/dev/null | wc -l)" -eq 3 ]; then pass; else fail "three copies of your own file are kept" "$(ls "$TESTHOME/.local/bin/")"; fi
    if [ -e "$TESTHOME/.local/bin/droid.bak-20190101-000001" ]; then fail "the oldest copy is the one that goes"; else pass; fi
    tl remove droid -y
    expect_status "remove an npm-android item" 0
    expect_out "remove puts your own file back" "put your own droid back"
    if [ -e "$TESTHOME/.local/lib/droid" ]; then fail "remove deletes the directory"; else pass; fi
    expect_content "what is back is yours, not the wrapper" "$TESTHOME/.local/bin/droid" "my own droid"
    rm -f "$TESTHOME/.local/bin/droid"

    # --- build tools, with nobody to ask and with an answer ---
    : > "$ROOT/pkg.log"
    tl install claude-code
    expect_status "reinstall with nobody to ask" 0
    expect_no_out "nobody there means the build tools stay" "Removed them"
    if grep -q -- "-R --noconfirm demo-build" "$ROOT/pkg.log"; then fail "the build tool should have stayed"; else pass; fi

    : > "$ROOT/pkg.log"
    TTY_KNOB=1
    STDIN_TEXT='y
n
'
    tl install claude-code
    expect_status "reinstall, cleanup declined" 0
    expect_out "the cleanup question names the packages" "only needed for installing (demo-build)"
    if grep -q -- "-R --noconfirm demo-build" "$ROOT/pkg.log"; then fail "answering no should keep them"; else pass; fi

    : > "$ROOT/pkg.log"
    TTY_KNOB=1
    STDIN_TEXT='y
y
'
    tl install claude-code
    expect_status "reinstall, cleanup accepted" 0
    if grep -q -- "-R --noconfirm demo-build" "$ROOT/pkg.log"; then pass; else fail "answering yes should remove them"; fi

    # An item already here asks for nothing to build with.
    : > "$ROOT/pkg.log"
    tl install fakebin -y
    expect_no_out "nothing is built for what is already installed" "needed to build"

    # --- remove, with the backup put back ---
    tl remove hello -y
    expect_status "remove" 0
    expect_content "the file that was there came back" "$TESTHOME/.config/hello.conf" "changed again"
    tl list -i
    expect_no_out "a removed item is no longer installed" "hello"
    tl remove hello -y
    expect_status "removing something twice is not an error" 0
    expect_out "removing something twice says so" "not installed"

    # --- remove sets a changed config aside instead of deleting it ---
    # A file-once you already had was never ours, so remove leaves it where it is.
    tl remove mine -y
    expect_content "remove leaves a file-once you already had" "$TESTHOME/.config/mine.conf" "already mine"
    rm -f "$TESTHOME/.config/mine.conf"
    tl install mine -y
    printf 'my own line\n' >> "$TESTHOME/.config/mine.conf"
    tl remove mine --dry-run
    expect_out "the dry run says the changed file is kept" "changed since it was installed"
    tl remove mine -y
    expect_status "remove an edited file-once" 0
    expect_out "remove says the edited file was kept" "kept your changed mine.conf as mine.conf.bak-"
    expect_no_file "the edited file-once is no longer in place" "$TESTHOME/.config/mine.conf"
    if cat "$TESTHOME/.config/mine.conf".bak-* 2>/dev/null | grep -qx "my own line"; then pass; else fail "the edits are in the copy beside it"; fi
    rm -f "$TESTHOME/.config/mine.conf".bak-*
    # A config kept when the shipped one was declined is the person's own: set aside, not deleted.
    hb_before=$(ls "$TESTHOME/.config/hello.conf".bak-* 2>/dev/null)
    tl install hello -y
    expect_out "the config is kept at install" "kept your hello.conf"
    tl remove hello -y
    expect_out "remove sets the kept config aside" "kept your changed hello.conf as hello.conf.bak-"
    hb_new=""
    for hb_f in "$TESTHOME/.config/hello.conf".bak-*; do
        printf '%s\n' "$hb_before" | grep -qxF "$hb_f" || hb_new="$hb_f"
    done
    expect_content "the copy holds the persons config" "$hb_new" "changed again"
    mv "$hb_new" "$TESTHOME/.config/hello.conf"

    # --- a bundle is removed in the reverse of its install order ---
    tl install fishkit -y
    expect_status "install a plugin bundle" 0
    tl remove fishkit -y
    expect_status "remove a plugin bundle" 0
    if grep -q -- "-c fisher remove demo/three fisher=yes" "$ROOT/fish.log"; then pass; else fail "the plugins were removed while fisher.fish was still there"; fi
    if printf '%s\n' "$OUT" | awk '/removed fishplugs/ { p = NR } /removed fishfn/ { f = NR } END { exit !(p && f && p < f) }'; then
        pass
    else
        fail "the plugins go before the file they need" "$OUT"
    fi
    # fisher failing is said, and the remove still goes through.
    tl install fishkit -y
    touch "$ROOT/fish-fails"
    tl remove fishkit -y
    rm -f "$ROOT/fish-fails"
    expect_status "a failing fisher does not fail the remove" 0
    expect_out "a failing fisher is said" "fisher could not remove demo/three"

    # --- update ---
    # Put a config item back first, from the catalog the app ships, so the
    # refresh below has something whose shipped version has moved on.
    tl install hello -y --configs
    CATALOG_URL="file://$FX/newer.tsv"
    tl update --check
    expect_status "update --check" 0
    expect_out "update --check took the newer item list" "Updated the list of items"
    expect_out "update --check names what is out of date" "fakebin"
    expect_out "a config with a new version says the change will be shown" "hello has a new version"
    tl version
    expect_out "the refreshed item list is in use" "2026090602"
    tl update
    expect_status "a plain update" 0
    expect_out "names what upgrade would install" "^fakebin 2 is available; you have 1$"
    expect_out "and says how to install it" "^Run 'tlstore upgrade' to install them\.$"
    OUT="$("$TESTHOME/.local/bin/fakebin" 2>&1)"; ST=$?
    expect_out "a plain update installs nothing" "fakebin 1"
    tl upgrade -y
    expect_status "upgrade" 0
    OUT="$("$TESTHOME/.local/bin/fakebin" 2>&1)"; ST=$?
    expect_out "upgrade replaced the payload" "fakebin 2"
    tl update --check
    expect_out "nothing is out of date afterwards" "up to date"
    tl update
    expect_out "nor for a plain update" "^Everything is up to date\.$"
    expect_no_out "which then has nothing to point at" "tlstore upgrade"
    tl update --check --offline
    expect_status "update --offline" 0

    # --- refresh ---
    if [ "$HAVE_MINISIGN" = 1 ]; then
        CATALOG_URL="file://$FX/older.tsv"
        tl refresh
        expect_status "an older item list is refused" 1
        expect_out "and says so" "older"
        tl version
        expect_out "the item list did not move" "2026090602"

        CATALOG_URL="file://$FX/tampered.tsv"
        tl refresh
        expect_status "an item list with a broken signature is refused" 1
        expect_out "and says so" "not signed by the launcher"
        tl version
        expect_out "the item list still did not move" "2026090602"

        CATALOG_URL="file://$FX/newest.tsv"
        tl refresh
        expect_status "a newer, signed item list is taken" 0
        tl version
        expect_out "the newer item list is in use" "2026090603"
        tl refresh
        expect_status "refreshing again is fine" 0
        expect_out "and says there is nothing new" "up to date"
        tl update
        expect_no_out "an item list that is up to date is not mentioned by update" "Could not check"

        # Could not check: refresh and update both say so, and why.
        CATALOG_URL="file://$FX/no-such.tsv"
        tl refresh
        expect_status "refresh with the release out of reach" 0
        expect_out "says it could not check, and why" "Could not check for a newer item list: the release could not be reached"
        tl update
        expect_status "update with the release out of reach" 0
        expect_out "update says so in one line" "^Could not check for a newer item list: the release could not be reached\.$"
        tl update --check
        expect_out "and so does update --check" "^Could not check for a newer item list: the release could not be reached\.$"
        tl_stdout update --check --tsv
        expect_status "update --check --tsv with the release out of reach" 0
        expect_no_out "update --check --tsv keeps it out of its rows" "Could not check"
        CATALOG_URL="file://$FX/tampered.tsv"
        tl update
        expect_out "update says a refused list was refused" "^Could not check for a newer item list: the item list that was offered is not signed by the launcher\.$"
        tl update --check --tsv
        expect_out "under --tsv the refusal is still said, on stderr" "not signed by the launcher — ignoring it"
        tl_stdout update --check --tsv
        expect_no_out "and never on stdout" "not signed"

        # No minisign: refresh asks to install it as it always has; update
        # asks only with someone there, -y installs it, and --check, --tsv
        # and --progress never do.
        touch "$ROOT/pkg.log"
        RUNPATH_SAVED="$RUNPATH"; RUNPATH="$NOMINI_PATH"
        CATALOG_URL="file://$FX/newest.tsv"
        pk_seen=$(wc -l < "$ROOT/pkg.log")
        tl refresh
        expect_out "refresh without minisign asks to install it" "needs minisign. Install it?"
        expect_out "and, still without it, names the fix" "Could not check for a newer item list: minisign is not installed (pkg install minisign)"
        if tail -n "+$((pk_seen + 1))" "$ROOT/pkg.log" | grep -q minisign; then pass; else fail "refresh asked the package manager for minisign"; fi
        pk_seen=$(wc -l < "$ROOT/pkg.log")
        tl update
        expect_status "update without minisign" 0
        expect_out "update without minisign says why in one line" "^Could not check for a newer item list: minisign is not installed (pkg install minisign)\.$"
        expect_no_out "with nobody there update does not ask" "Install it?"
        TTY_KNOB=1; STDIN_TEXT=$'n\n'
        tl update
        expect_out "with someone there update asks" "needs minisign. Install it?"
        if tail -n "+$((pk_seen + 1))" "$ROOT/pkg.log" | grep -q minisign; then fail "nobody there, or no: minisign is not installed"; else pass; fi
        tl update -y
        expect_out "update -y still says why when it is still missing" "^Could not check for a newer item list: minisign is not installed"
        if tail -n "+$((pk_seen + 1))" "$ROOT/pkg.log" | grep -q minisign; then pass; else fail "update -y installs minisign"; fi
        pk_seen=$(wc -l < "$ROOT/pkg.log")
        tl update --check -y
        expect_no_out "update --check never asks" "Install it?"
        tl_stdout update --check --tsv -y
        tl_stdout upgrade --progress
        if tail -n "+$((pk_seen + 1))" "$ROOT/pkg.log" | grep -q minisign; then fail "--check, --tsv and --progress never install minisign"; else pass; fi
        RUNPATH="$RUNPATH_SAVED"
        # newest.tsv's list is the one in use now: the refresh offers it
        # again, so an install below neither moves it nor hears it refused.
        CATALOG_URL="file://$FX/newest.tsv"
    else
        skip "catalog signature tests" "minisign is not installed"
    fi

    # --- graphics setup, which the app installs and tlstore only runs ---
    tl display
    expect_status "display without the app's script" 1
    expect_out "and says what to do" "update the app"
    printf '#!/bin/sh\necho "gpu-setup $*"\n' > "$TPREFIX/bin/termux-x11-gpu-setup"
    chmod +x "$TPREFIX/bin/termux-x11-gpu-setup"
    tl display --yes --keep
    expect_status "display runs the app's script" 0
    expect_out "and passes the arguments through" "gpu-setup --yes --keep"

    # --- doctor ---
    tl doctor
    # A missing minisign is a doctor failure (Revision 13): nothing updates.
    if command -v minisign >/dev/null 2>&1; then expect_status "doctor" 0; else expect_status "doctor" 1; fi
    expect_out "doctor names the prefix" "$TPREFIX"
    expect_out "doctor names the item list" "Item list"
    expect_out "doctor has a Channel line for the item list" "^Channel  *item list "
    expect_out "and one for tlstore" "^Channel  *tlstore[ :]"
    if [ "$HAVE_MINISIGN" = 1 ]; then
        expect_out "the item list's says what the last check found, and when" \
            "^Channel  *item list could not check: minisign is not installed (pkg install minisign) (cannot-verify, [0-9-]*T[0-9:]*Z)$"
        RUNPATH_SAVED="$RUNPATH"; RUNPATH="$NOMINI_PATH"
        tl doctor
        RUNPATH="$RUNPATH_SAVED"
        expect_status "doctor fails without minisign" 1
        expect_out "and says why" "^minisign  *not installed — nothing can be updated without it (pkg install minisign)$"
    fi
    expect_out "doctor names the app it is running in" "^App *Termux (com.termux)"
    TP_KNOB=termux-launcher
    TPV_KNOB=0.2.40
    tl doctor
    expect_out "doctor names the launcher and its version" "^App *Termux Launcher 0.2.40 (com.termux)"

    # --- the columns a program reads ---
    tl list --tsv
    expect_status "list --tsv" 0
    expect_out "list --tsv says what is installed, with both versions" \
        $'^hello\tinstalled\t2\t2\tfile\tA greeting'
    expect_out "list --tsv leaves the installed column empty for the rest" \
        $'^twin\tavailable\t1\t\tbinary\t'
    expect_no_out "list --tsv prints no mark column" '^\* '
    expect_no_out "list --tsv hides the parts of other items" "^secret"
    expect_out "list --tsv carries the category and featured columns" \
        $'^hello\tinstalled\t2\t2\tfile\tA greeting you can read.\tTools\t1$'
    expect_out "an item with no category prints -, not featured" \
        $'^twin\tavailable\t1\t\tbinary\t.*\t-\t0$'
    tl list --tsv -a
    expect_no_out "list --tsv -a is only what you do not have" $'^hello\t'
    tl list --tsv -i
    expect_out "list --tsv -i is only what you have" $'^hello\tinstalled\t'
    tl search --tsv greeting
    expect_status "search --tsv" 0
    expect_out "search --tsv has the same columns as list" $'^hello\tinstalled\t2\t2\tfile\t'
    expect_out "search --tsv carries category and featured too" \
        $'^hello\tinstalled\t2\t2\tfile\tA greeting you can read.\tTools\t1$'
    tl info --tsv hello
    expect_status "info --tsv" 0
    expect_out "info --tsv gives one key and value per line" $'^Kind\tfile$'
    expect_out "info --tsv names the version" $'^Version\t2$'
    expect_out "info --tsv names where it came from" $'^From\tfile://'
    expect_out "info --tsv names the checksum" $'^Checksum\t'
    expect_out "info --tsv names what it needs" $'^Needs\t'
    expect_out "info --tsv names where the file goes" $'^Files\t.*hello.conf$'
    expect_out "info --tsv says what is installed" $'^Installed\t2$'
    expect_out "info --tsv ends with the summary" $'^Summary\tA greeting you can read.$'
    expect_no_out "info --tsv is not the form for people" "^hello$"
    # --- the Revision 5 item-spread fields, round-tripped through info --tsv ---
    expect_out "info --tsv names the category" $'^Category\tTools$'
    expect_no_out "info --tsv skips an unknown upstream" $'^Upstream\t'
    expect_out "info --tsv always names setup, 0 being an answer" $'^Setup\t0$'
    expect_out "info --tsv names the standfirst" $'^Standfirst\ta greeting from the item list$'
    expect_out "info --tsv names does1" $'^Does1\tShows a greeting$'
    expect_out "info --tsv names does2" $'^Does2\tKeeps it plain text$'
    expect_out "info --tsv names does3" $'^Does3\tDoes nothing else$'
    expect_out "info --tsv names try" $'^Try\thello$'
    expect_out "info --tsv keeps notes pipe-separated" $'^Notes\tone note|another note$'
    expect_out "info --tsv names the author" $'^Author\tTest Author$'
    expect_out "info --tsv names the licence" $'^Licence\tMIT$'
    expect_out "info --tsv names the size" $'^Size\t~1 KB$'
    expect_out "info --tsv names the picture" $'^Picture\tfile://example/hello.jpg$'
    expect_out "info --tsv names the picture digest alongside it" $'^Picture-digest\tdeadbeef$'
    expect_out "info --tsv always names featured, 0 being an answer" $'^Featured\t1$'
    expect_out "info --tsv names the readme sections to skip, pipe-separated" $'^Readme-skip\tPortability|Star history$'
    tl info --tsv twin
    expect_no_out "an item with no picture prints no Picture line" $'^Picture\t'
    expect_out "and featured still prints as 0" $'^Featured\t0$'
    expect_no_out "and nothing to skip prints no Readme-skip line" $'^Readme-skip\t'
    expect_no_out "and no readme column prints no Readme line" $'^Readme\t'
    tl info --tsv pictured
    expect_out "info --tsv names the demo alongside its digest" $'^Demo\tfile://'
    expect_out "and the demo digest alongside it" $'^Demo-digest\t'"$(sha "$FX/pictured-demo.jpg")"'$'
    tl info --tsv readmepinned
    expect_out "info --tsv names a pinned readme" $'^Readme\tfile://'
    expect_out "and its digest alongside it" $'^Readme-digest\t'"$(sha "$FX/pinned-hero.md")"'$'
    tl info --tsv claude-code
    expect_out "info --tsv names the build tools" $'^Builds with\tdemo-build$'
    tl info --tsv
    expect_status "info --tsv still needs a name" 2
    # --- the same handful, for a person reading the terminal ---
    tl info hello
    expect_out "human info also names the category" "Category *Tools"
    expect_out "human info also names the author" "Author *Test Author"
    expect_out "human info also names the licence" "Licence *MIT"
    expect_out "human info also names the size" "Size *~1 KB"
    expect_no_out "human info does not dump the item-spread copy" "Standfirst"

    # --- tlstore picture: a digest-verified, cached local copy for tlstore-ui ---
    PIC_DIGEST="$(sha "$FX/pictured.jpg")"
    PIC_CACHE="$TESTHOME/.cache/tlstore/pictures/$PIC_DIGEST.jpg"
    rm -rf "$TESTHOME/.cache/tlstore"

    tl_stdout picture pictured
    expect_status "picture prints a path and exits 0" 0
    expect_out "it names the digest-keyed cache copy" "^$PIC_CACHE\$"
    expect_content "the cached copy is really the picture" "$PIC_CACHE" "a picture worth caching"

    # A second call must never touch the source again: move it out of the way
    # and prove the same cached path still comes back, offline.
    mv "$FX/pictured.jpg" "$FX/pictured.jpg.moved"
    tl_stdout picture pictured
    expect_status "a second call is instant and offline" 0
    expect_out "and returns the very same cached path" "^$PIC_CACHE\$"
    mv "$FX/pictured.jpg.moved" "$FX/pictured.jpg"

    DEMO_DIGEST="$(sha "$FX/pictured-demo.jpg")"
    DEMO_CACHE="$TESTHOME/.cache/tlstore/pictures/$DEMO_DIGEST.jpg"
    tl_stdout picture pictured demo
    expect_status "picture demo prints the demo's path" 0
    expect_out "keyed by the demo's own digest, like the cover picture" "^$DEMO_CACHE\$"
    expect_content "and it really is the demo picture" "$OUT" "a demo worth caching"

    tl_stdout picture baddemo demo
    expect_status "a demo whose digest does not match fails" 1
    expect_no_out "and prints nothing on stdout" "."
    expect_no_file "and nothing was cached for it" \
        "$TESTHOME/.cache/tlstore/pictures/0000000000000000000000000000000000000000000000000000000000000000.jpg"

    tl_stdout picture twin
    expect_status "an item with no picture fails" 1
    expect_no_out "and prints nothing on stdout" "."

    tl_stdout picture no-such-item
    expect_status "an unknown item fails" 1
    expect_no_out "and prints nothing on stdout" "."

    tl_stdout picture hello
    expect_status "a picture whose source cannot be fetched fails" 1
    expect_no_out "and prints nothing on stdout" "."
    expect_no_file "and nothing was cached for it" "$TESTHOME/.cache/tlstore/pictures/deadbeef.jpg"

    tl_stdout picture badpic
    expect_status "a picture whose digest does not match fails" 1
    expect_no_out "and prints nothing on stdout" "."
    expect_no_file "and nothing was cached for it either" \
        "$TESTHOME/.cache/tlstore/pictures/0000000000000000000000000000000000000000000000000000000000000000.jpg"

    # --- tlstore readme: the upstream README, cached a day, for the item page ---
    # Every item below (pinned, tagged, untagged, rolling, nowhere) carries
    # "-" in its readme column (r6_upstream), so these all exercise the
    # upstream-fallback path — the same path a catalog from before the
    # pinned-content columns takes for every item.
    RM_CACHE="$TESTHOME/.cache/tlstore/readme"
    rm -rf "$TESTHOME/.cache/tlstore"

    tl_stdout readme pinned
    expect_status "readme prints a path and exits 0" 0
    expect_out "the cache path carries the name and version" "^$RM_CACHE/pinned-1.0.0+abc1234.5.md\$"
    expect_content "a +<hash> version is read at that commit" "$OUT" $'# pinned\n\nread at abc1234'

    tl_stdout readme tagged
    expect_status "an x.y.z version reads its v tag" 0
    expect_content "and gets the tag's README" "$OUT" $'# tagged\n\nread at v2.3.4\n\n![shot](docs/shot.png)'

    tl_stdout readme untagged
    expect_status "an x.y.z version whose tag is not there still succeeds" 0
    expect_content "by falling back to HEAD" "$OUT" $'# untagged\n\nread at HEAD'

    tl_stdout readme rolling
    expect_status "any other version reads HEAD" 0
    expect_content "and gets HEAD's README" "$OUT" $'# rolling\n\nread at HEAD'

    # --- pinned content (Revision 6 addendum): readme, readme-digest ---
    READMEPIN_DIGEST="$(sha "$FX/pinned-hero.md")"
    READMEPIN_CACHE="$TESTHOME/.cache/tlstore/readme/pinned/$READMEPIN_DIGEST.md"

    mv "$FX/gh" "$FX/gh.away"
    tl_stdout readme readmepinned
    expect_status "a pinned readme is served without touching GitHub" 0
    expect_out "from a digest-keyed cache path, like a picture" "^$READMEPIN_CACHE\$"
    expect_content "and it really is the pinned copy" "$OUT" "$(printf '<!-- tlstore: pinned from demo/pinnedsrc@abcdef1 -->\n# pinned\n\nread from the pinned copy, never from upstream')"
    mv "$FX/gh.away" "$FX/gh"

    tl_stdout readme readmepinnedbad
    expect_status "a pinned readme whose digest does not match fails" 1
    expect_no_out "and prints nothing on stdout" "."
    expect_no_file "and nothing was cached for it" \
        "$TESTHOME/.cache/tlstore/readme/pinned/0000000000000000000000000000000000000000000000000000000000000000.md"

    # A second call for the same pinned readme is served from the same
    # digest-keyed cache, offline, the same as a repeated `tlstore picture`.
    mv "$FX/pinned-hero.md" "$FX/pinned-hero.md.moved"
    tl_stdout readme readmepinned
    expect_status "a second call is instant and offline" 0
    expect_out "and returns the very same cached path" "^$READMEPIN_CACHE\$"
    mv "$FX/pinned-hero.md.moved" "$FX/pinned-hero.md"

    # A second call within the day never looks upstream: take GitHub away.
    mv "$FX/gh" "$FX/gh.away"
    tl_stdout readme pinned
    expect_status "a second call is served from the cache, offline" 0
    expect_out "with the same path" "^$RM_CACHE/pinned-1.0.0+abc1234.5.md\$"
    # A day-old copy still answers, offline or not: the open path never waits on
    # GitHub. The prefetch is what looks upstream again, once a day.
    touch -t 200001010000 "$RM_CACHE/pinned-1.0.0+abc1234.5.md"
    tl_stdout readme pinned
    expect_status "a stale copy still answers when GitHub cannot be reached" 0
    expect_content "with what it had" "$OUT" $'# pinned\n\nread at abc1234'
    mv "$FX/gh.away" "$FX/gh"
    printf '# pinned\n\nread again at abc1234\n' > "$RAWGH/demo/pinned/abc1234/README.md"
    tl_stdout readme pinned
    expect_status "with GitHub back, readme still answers from the copy it has" 0
    expect_content "unchanged: the open path never fetches what it has" "$OUT" $'# pinned\n\nread at abc1234'
    tl_stdout prefetch
    expect_status "prefetch revalidates a day-old copy" 0
    expect_content "and the newer README replaces it" "$RM_CACHE/pinned-1.0.0+abc1234.5.md" $'# pinned\n\nread again at abc1234'
    if [ -z "$(find "$RM_CACHE/pinned-1.0.0+abc1234.5.md" -mtime +0)" ]; then pass; else fail "the refreshed copy counts as checked again"; fi
    touch -t 200001010000 "$RM_CACHE/pinned-1.0.0+abc1234.5.md"
    tl_stdout prefetch
    if [ -z "$(find "$RM_CACHE/pinned-1.0.0+abc1234.5.md" -mtime +0)" ]; then pass; else fail "a copy checked again is marked so, newer or not"; fi
    expect_content "and keeps what it had" "$RM_CACHE/pinned-1.0.0+abc1234.5.md" $'# pinned\n\nread again at abc1234'

    tl readme kit
    expect_status "an item with no upstream exits 2" 2
    expect_out "and says so on stderr" "kit has no readme"
    tl_stdout readme kit
    expect_no_out "and prints nothing on stdout" "."

    tl readme nowhere
    expect_status "nothing fetched and nothing cached exits 1" 1
    expect_out "with one line on stderr" "could not fetch the readme for nowhere"
    if [ "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" = 1 ]; then pass; else fail "exactly one line" "$OUT"; fi
    tl_stdout readme nowhere
    expect_no_out "and prints nothing on stdout" "."
    expect_no_file "and nothing was cached for it" "$RM_CACHE/nowhere-1.0.0.md"

    tl readme
    expect_status "readme needs a name" 2
    tl readme no-such-item
    expect_status "readme on an unknown item fails" 1

    # --- tlstore readme-asset: a README's pictures, from GitHub only ---
    tl_stdout readme-asset tagged docs/shot.png
    expect_status "a relative picture resolves against the README's revision" 0
    expect_out "into the item's own cache directory, under the README's revision" "^$RM_CACHE/tagged/v2.3.4/[0-9a-f]*\.png\$"
    expect_content "and is the tag's copy of it" "$OUT" "the tagged shot"
    tl_stdout readme-asset readmepinned docs/shot.png
    expect_status "a relative picture in a pinned readme resolves against the commit it names" 0
    expect_content "and is that commit's copy, not upstream's" "$OUT" "the pinned-commit shot"
    tl_stdout readme-asset untagged ./docs/shot.png
    expect_status "a relative picture follows the fallback to HEAD" 0
    expect_content "and is HEAD's copy of it" "$OUT" "the untagged shot"

    tl_stdout readme-asset tagged https://user-images.githubusercontent.com/123/abc.png
    expect_status "an https picture on user-images.githubusercontent.com is fetched" 0
    expect_content "and cached" "$OUT" "a user image"
    tl_stdout readme-asset tagged https://demo.github.io/pic.png
    expect_status "an https picture on github.io is fetched" 0
    expect_content "and cached too" "$OUT" "a pages picture"
    tl_stdout readme-asset tagged https://github.com/demo/tagged/raw/HEAD/x.png
    expect_status "an https picture on github.com is fetched" 0
    expect_content "and cached as well" "$OUT" "a github.com raw picture"
    RA_ABS="$OUT"

    tl readme-asset tagged https://example.com/x.png
    expect_status "a picture anywhere else exits 1" 1
    expect_out "and says it was left alone" "is not on GitHub"
    tl readme-asset tagged http://raw.githubusercontent.com/demo/tagged/v2.3.4/docs/shot.png
    expect_status "plain http exits 1, even on a GitHub host" 1
    tl readme-asset tagged https://github.com.example.com/x.png
    expect_status "a host that only starts like GitHub exits 1" 1
    tl readme-asset tagged https://evil.example/github.com/x.png
    expect_status "GitHub in the path is not GitHub as the host" 1
    tl readme-asset tagged "data:image/png;base64,AAAA"
    expect_status "a data address exits 1" 1
    tl_stdout readme-asset tagged https://example.com/x.png
    expect_no_out "and a refused picture prints nothing on stdout" "."

    tl readme-asset tagged big.png
    expect_status "a picture over 5 MB exits 1" 1
    expect_out "and says it could not be fetched" "could not fetch big.png"
    if ls "$RM_CACHE/tagged/"*/.*.part "$RM_CACHE/tagged/"*/.*.new >/dev/null 2>&1; then fail "no half-written picture is left behind"; else pass; fi

    tl readme-asset tagged docs/missing.png
    expect_status "a relative picture that is not there exits 1" 1
    tl readme-asset kit docs/shot.png
    expect_status "a relative picture for an item with no upstream exits 2" 2
    tl readme-asset tagged
    expect_status "readme-asset needs a name and an address" 2

    # Cached pictures are served offline and never fetched again on the open
    # path; the prefetch revalidates a README's header picture once a day.
    mv "$FX/gh" "$FX/gh.away"
    tl_stdout readme-asset tagged https://github.com/demo/tagged/raw/HEAD/x.png
    expect_status "a cached picture is served offline" 0
    expect_out "from the same path" "^$RA_ABS\$"
    touch -t 200001010000 "$RA_ABS"
    tl_stdout readme-asset tagged https://github.com/demo/tagged/raw/HEAD/x.png
    expect_status "a stale picture still answers offline" 0
    mv "$FX/gh.away" "$FX/gh"
    printf 'a newer github.com raw picture\n' > "$GH/github.com/demo/tagged/raw/HEAD/x.png"
    tl_stdout readme-asset tagged https://github.com/demo/tagged/raw/HEAD/x.png
    expect_status "with GitHub back, the open path still answers from the copy" 0
    expect_content "unchanged" "$RA_ABS" "a github.com raw picture"
    RA_SHOT="$RM_CACHE/tagged/v2.3.4/$(printf '%s' "https://raw.githubusercontent.com/demo/tagged/v2.3.4/docs/shot.png" | sha256sum | cut -d' ' -f1).png"
    expect_file "the README's header picture is cached under the README's revision" "$RA_SHOT"
    touch -t 200001010000 "$RA_SHOT"
    printf 'the tagged shot, retaken\n' > "$RAWGH/demo/tagged/v2.3.4/docs/shot.png"
    tl_stdout prefetch
    expect_content "prefetch brings the newer header picture" "$RA_SHOT" "the tagged shot, retaken"
    if [ -z "$(find "$RA_SHOT" -mtime +0)" ]; then pass; else fail "and marks it checked"; fi

    # A newer list, put in place without a refresh, so there is something to
    # report as out of date.
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090610 3 fakebin-3
    tl update --check --tsv --offline
    expect_status "update --check --tsv" 0
    expect_out "it names the item, what you have and what there is" $'^fakebin\t2\t3\t$'
    expect_out "a config item is marked as one that asks" $'^hello\t2\t3\tconfig-asks$'
    expect_no_out "offline, an item pinned to the newest is not called out of date" $'^claude-code\t'
    expect_no_out "and nothing a person would read" "up to date"
    expect_no_out "and no packages line" "package manager"
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090603 2 fakebin-2
    tl update --check --tsv --offline
    expect_no_out "with nothing out of date the row is gone" $'^fakebin\t'
    expect_no_out "and the item pinned to the newest is not listed either" $'^claude-code\t'

    # Online, an item pinned to latest is asked about at the registry: the same
    # version is not an update, a newer one is, with its real number.
    tl update --check --tsv
    expect_status "update --check --tsv online" 0
    expect_no_out "latest at the registry is what is installed: no row" $'^claude-code\t'
    cp "$FX/registry/demo-cli/latest" "$FX/registry-demo-cli-latest.bak"
    sed 's/"version":"1.0.0"/"version":"1.1.0"/' "$FX/registry-demo-cli-latest.bak" > "$FX/registry/demo-cli/latest"
    tl update --check --tsv
    expect_out "a newer version at the registry is named with its number" $'^claude-code\t1.0.0\t1.1.0\tlatest$'
    tl update --check
    expect_out "and said in words without --tsv" "claude-code 1.1.0 is available; you have 1.0.0"
    mv "$FX/registry-demo-cli-latest.bak" "$FX/registry/demo-cli/latest"
    # An npm-android item pinned to latest is asked about the same way.
    PATCHELF_KNOB=false
    tl install droid -y
    cp "$FX/registry/demo-droid/latest" "$FX/registry-demo-droid-latest.bak"
    sed 's/"version":"3.0.0"/"version":"3.1.0"/' "$FX/registry-demo-droid-latest.bak" > "$FX/registry/demo-droid/latest"
    tl update --check --tsv
    expect_out "a newer npm-android version is named with its number" $'^droid\t3.0.0\t3.1.0\tlatest$'
    mv "$FX/registry-demo-droid-latest.bak" "$FX/registry/demo-droid/latest"
    tl update --check --tsv
    expect_no_out "and the same version is not an update" $'^droid\t'
    tl remove droid -y
    rm -rf "$FX/registry-gone"
    mv "$FX/registry" "$FX/registry-gone"
    tl update --check --tsv
    expect_no_out "an unreachable registry names nothing" $'^claude-code\t'
    mv "$FX/registry-gone" "$FX/registry"

    # What the registry last said is remembered: the store shows it before the next check is
    # done, and still when it cannot be reached.
    NPM_FILE="$TESTHOME/.cache/tlstore/npm-latest.tsv"
    expect_out_file() { OUT="$(cat "$2" 2>/dev/null)"; expect_out "$1" "$3"; }
    expect_out_file "what the registry said is kept by package" "$NPM_FILE" $'^demo-cli\t1.0.0$'
    cp "$FX/registry/demo-cli/latest" "$FX/registry-demo-cli-latest.bak"
    sed 's/"version":"1.0.0"/"version":"1.1.0"/' "$FX/registry-demo-cli-latest.bak" > "$FX/registry/demo-cli/latest"
    tl_stdout snapshot --tsv
    expect_no_out "a snapshot before the check knows no newer npm version" $'^update\tclaude-code\t'
    tl update --check --tsv
    expect_out_file "a newer answer replaces the older one" "$NPM_FILE" $'^demo-cli\t1.1.0$'
    expect_no_out "and is the only one for it" $'^demo-cli\t1.0.0$'
    tl_stdout snapshot --tsv
    expect_out "a snapshot after it lists the npm update" $'^update\tclaude-code\t1.0.0\t1.1.0\tlatest$'
    mv "$FX/registry" "$FX/registry-gone"
    tl update --check --tsv
    expect_out "an unreachable registry leaves the last answer standing" $'^claude-code\t1.0.0\t1.1.0\tlatest$'
    tl update --check --tsv --offline
    expect_out "so does --offline" $'^claude-code\t1.0.0\t1.1.0\tlatest$'
    mv "$FX/registry-gone" "$FX/registry"
    tl hold claude-code
    tl_stdout snapshot --tsv
    expect_no_out "a held npm item has no update line" $'^update\tclaude-code\t'
    tl unhold claude-code
    # An install learns the version as well: here the registry is back at the one installed.
    mv "$FX/registry-demo-cli-latest.bak" "$FX/registry/demo-cli/latest"
    tl upgrade claude-code -y
    expect_out_file "an upgrade keeps what it was told" "$NPM_FILE" $'^demo-cli\t1.0.0$'
    tl_stdout snapshot --tsv
    expect_no_out "and nothing waits after it" $'^update\tclaude-code\t'
    if ls -d "$TESTHOME/.cache/tlstore"/npm.* >/dev/null 2>&1; then fail "the check leaves no scratch directory"; else pass; fi

    # An item the store installed itself whose row is a Termux package now (codex): offered as an
    # update, and the package takes the place of the store's copy, which would shadow it on PATH.
    MV_CAT="$TESTHOME/.local/share/tlstore/catalog.tsv"
    MV_LIB="$TESTHOME/.local/lib/droid"
    MV_BIN="$TESTHOME/.local/bin/droid"
    PATCHELF_KNOB=false
    tl install droid -y
    expect_file "before the move the store's own command is there" "$MV_BIN"
    cp "$MV_CAT" "$ROOT/catalog.unmoved"
    awk -F'\t' -v OFS='\t' '$1 == "droid" { $2 = "pkg"; $3 = "-"; $5 = "demo-one"; $9 = "-" } { print }' \
        "$ROOT/catalog.unmoved" > "$MV_CAT"
    tl update --check --tsv --offline
    expect_out "an item that became a package is an update" $'^droid\t3.0.0\tpackage\tpackage$'
    tl_stdout snapshot --tsv
    expect_out "and in the snapshot" $'^update\tdroid\t3.0.0\tpackage\tpackage$'
    tl update --check --offline
    expect_out "and said in words" "droid is a Termux package now; upgrade installs that in place of 3.0.0"
    tl rollback droid -y
    expect_status "rollback refuses it" 1
    expect_file "and leaves the store's copy alone" "$MV_BIN"
    touch "$ROOT/pacman-fails"
    tl upgrade droid -y
    expect_file "a package that does not install leaves the old command" "$MV_BIN"
    expect_file "and its directory" "$MV_LIB/bin/droid.bin"
    rm -f "$ROOT/pacman-fails"
    # The package may be there already: installing by name still takes the old copy away.
    cp -r "$TESTHOME/.local/share/tlstore/installed.tsv" "$ROOT/state.unmoved"
    cp -r "$MV_LIB" "$ROOT/lib.unmoved"; cp "$MV_BIN" "$ROOT/bin.unmoved"
    for mv_verb in upgrade install; do
        cp "$ROOT/state.unmoved" "$TESTHOME/.local/share/tlstore/installed.tsv"
        rm -rf "$MV_LIB"; cp -r "$ROOT/lib.unmoved" "$MV_LIB"; cp "$ROOT/bin.unmoved" "$MV_BIN"
        : > "$ROOT/pkg.log"
        tl "$mv_verb" droid -y
        expect_status "$mv_verb moves it to the package" 0
        if grep -q -- '^-Sy .*demo-one' "$ROOT/pkg.log"; then pass; else fail "$mv_verb asks the package manager for it" "$(cat "$ROOT/pkg.log")"; fi
        expect_no_file "$mv_verb: the old command no longer shadows it" "$MV_BIN"
        expect_no_file "$mv_verb: and its directory is gone" "$MV_LIB"
        if awk -F'\t' '$1=="droid" { exit ($2=="pkg" && $5=="" && $8=="" && $9=="") ? 0 : 1 }' "$TESTHOME/.local/share/tlstore/installed.tsv"; then pass; else fail "$mv_verb: the state row is a package's, with nothing to go back to" "$(grep '^droid' "$TESTHOME/.local/share/tlstore/installed.tsv")"; fi
    done
    tl_stdout snapshot --tsv
    expect_no_out "and it is no longer an update" $'^update\tdroid\t'
    # tlstore 0.29 with this list installed the package, recorded the row as one and left its own
    # copy running in front of it: that is found again, by any way in.
    for mv_verb in update snapshot upgrade install remove; do
        awk -F'\t' -v OFS='\t' '$1 == "droid" { $8 = $3; $9 = $6; $2 = "pkg"; $3 = "-"; $5 = ""; $6 = "demo-one"; $7 = "-" } { print }' \
            "$ROOT/state.unmoved" > "$TESTHOME/.local/share/tlstore/installed.tsv"
        rm -rf "$MV_LIB"; cp -r "$ROOT/lib.unmoved" "$MV_LIB"; cp "$ROOT/bin.unmoved" "$MV_BIN"
        case "$mv_verb" in
            update)
                tl update --check --tsv --offline
                expect_out "a copy an older tlstore left in front of the package is an update" $'^droid\t3.0.0\tpackage\tpackage$'
                ;;
            snapshot)
                tl_stdout snapshot --tsv
                expect_out "and one in the snapshot" $'^update\tdroid\t3.0.0\tpackage\tpackage$'
                ;;
            *)
                tl "$mv_verb" droid -y
                expect_status "$mv_verb with such a copy" 0
                # remove puts back a file of yours from before the store's, so it may be there.
                if grep -q 'written by termux-launcher' "$MV_BIN" 2>/dev/null; then fail "$mv_verb takes its command away" "$(cat "$MV_BIN")"; else pass; fi
                [ "$mv_verb" != remove ] || expect_out "remove says the package is still there" "Termux's own droid package stays installed"
                expect_no_file "$mv_verb takes its directory away" "$MV_LIB"
                ;;
        esac
    done
    # A command of the user's own by that name is not tlstore's to take.
    awk -F'\t' -v OFS='\t' '$1 == "droid" { $8 = $3; $9 = $6; $2 = "pkg"; $3 = "-"; $5 = ""; $6 = "demo-one"; $7 = "-" } { print }' \
        "$ROOT/state.unmoved" > "$TESTHOME/.local/share/tlstore/installed.tsv"
    cp -r "$ROOT/lib.unmoved" "$MV_LIB"; printf '#!/bin/sh\necho mine\n' > "$MV_BIN"
    tl upgrade droid -y
    expect_file "your own command by that name stays" "$MV_BIN"
    rm -rf "$MV_LIB" "$MV_BIN"
    tl remove droid -y
    cp "$ROOT/catalog.unmoved" "$MV_CAT"
    rm -rf "$ROOT/lib.unmoved" "$ROOT/bin.unmoved" "$ROOT/state.unmoved" "$ROOT/catalog.unmoved"

    # --- tlstore snapshot: the whole store in one run, kept while nothing moves ---
    T=$'\t'
    SNAP_FILE="$TESTHOME/.cache/tlstore/snapshot.tsv"
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090610 3 fakebin-3
    rm -f "$SNAP_FILE"
    tl_stdout snapshot --tsv
    expect_status "snapshot --tsv" 0
    SNAP="$OUT"
    expect_out "it starts with the key of what it read" "^# tlstore snapshot${T}key=.*serial=2026090610"
    for sn in hello claude-code pictured readmepinned privbin kit plug fakebin; do
        tl_stdout info --tsv "$sn"
        got="$(printf '%s\n' "$SNAP" | grep "^field${T}${sn}${T}" | cut -f3-)"
        if [ "$got" = "$OUT" ]; then pass; else fail "snapshot's field lines for $sn are info --tsv's rows" "$(printf '%s' "$got" | head -3 | tr '\n' '|')"; fi
    done
    tl_stdout list --tsv
    got="$(printf '%s\n' "$SNAP" | grep "^item${T}" | cut -f2-)"
    if [ "$got" = "$OUT" ]; then pass; else fail "snapshot's item lines are list --tsv's rows"; fi
    tl_stdout update --check --tsv --offline
    got="$(printf '%s\n' "$SNAP" | grep "^update${T}" | cut -f2- | sort)"
    if [ "$got" = "$(printf '%s\n' "$OUT" | sort)" ]; then pass; else fail "snapshot's update lines are update --check --tsv --offline's rows" "$got"; fi
    OUT="$SNAP"
    expect_out "a cached picture is named with its path" "^cached${T}pictured${T}picture${T}$PIC_CACHE\$"
    expect_out "a cached demo too" "^cached${T}pictured${T}demo${T}$DEMO_CACHE\$"
    expect_out "a cached pinned readme" "^cached${T}readmepinned${T}readme${T}$READMEPIN_CACHE\$"
    expect_out "a cached upstream readme" "^cached${T}tagged${T}readme${T}$RM_CACHE/tagged-2.3.4.md\$"
    expect_no_out "a picture that was never fetched is not" "^cached${T}hello${T}"
    expect_no_out "nor one whose digest did not match" "^cached${T}badpic${T}"
    expect_no_out "nothing hidden is listed" "^item${T}secret${T}"
    expect_no_out "and no README picture: the UI learns those from the prefetch" "${T}asset${T}"
    expect_file "the answer is kept" "$SNAP_FILE"
    printf 'nudged\n' >> "$SNAP_FILE"
    tl_stdout snapshot --tsv
    expect_out "and served again as it is while nothing it reads has moved" "^nudged\$"
    touch -t 202001010000 "$TESTHOME/.local/share/tlstore/installed.tsv"
    tl_stdout snapshot --tsv
    expect_no_out "a change to the installed list makes a new one" "^nudged\$"
    expect_out "with the same content" "^item${T}hello${T}installed${T}"
    # The channel answers are part of the snapshot, and of its key.
    printf 'nudged\n' >> "$SNAP_FILE"
    printf 'catalog\tcannot-verify\t2026-10-10T00:00:00Z\tminisign is not installed (pkg install minisign)\nself\tcurrent\t2026-10-10T00:00:01Z\t-\n' \
        > "$TESTHOME/.local/share/tlstore/channel.tsv"
    tl_stdout snapshot --tsv
    expect_no_out "a new channel answer makes a new snapshot" "^nudged\$"
    expect_out "a channel line for the item list, with the reason" "^channel${T}catalog${T}cannot-verify${T}minisign is not installed (pkg install minisign)\$"
    expect_out "and one for tlstore" "^channel${T}self${T}current${T}-\$"
    expect_out "the key names the channel answers" "^# tlstore snapshot${T}key=.*;channel=catalog:cannot-verify:"
    # A check that finds the same thing again only moves the time.
    printf 'nudged\n' >> "$SNAP_FILE"
    printf 'catalog\tcannot-verify\t2026-10-11T00:00:00Z\tminisign is not installed (pkg install minisign)\nself\tcurrent\t2026-10-11T00:00:01Z\t-\n' \
        > "$TESTHOME/.local/share/tlstore/channel.tsv"
    tl_stdout snapshot --tsv
    expect_out "the same answer at a later time keeps the snapshot" "^nudged\$"
    tl snapshot
    expect_status "snapshot without --tsv is refused" 2
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090603 2 fakebin-2

    # --- tlstore prefetch: every asset, one line each, and nothing fetched twice ---
    rm -rf "$TESTHOME/.cache/tlstore/pictures" "$TESTHOME/.cache/tlstore/readme"
    : > "$ROOT/curl.log"
    tl_stdout prefetch
    expect_status "prefetch exits 0 once every item has been seen" 0
    expect_out "a picture lands with its path" "^ready${T}pictured${T}picture${T}$PIC_CACHE\$"
    expect_out "a demo too" "^ready${T}pictured${T}demo${T}$DEMO_CACHE\$"
    expect_out "a pinned readme" "^ready${T}readmepinned${T}readme${T}$READMEPIN_CACHE\$"
    expect_out "an upstream readme" "^ready${T}tagged${T}readme${T}$RM_CACHE/tagged-2.3.4.md\$"
    expect_out "and the README's header picture, with the address it was written as" "^ready${T}tagged${T}asset${T}$RM_CACHE/tagged/v2.3.4/[0-9a-f]*\.png${T}docs/shot.png\$"
    expect_out "a picture whose digest does not match is refused" "^failed${T}badpic${T}picture${T}"
    expect_no_file "and nothing is kept for it" "$TESTHOME/.cache/tlstore/pictures/0000000000000000000000000000000000000000000000000000000000000000.jpg"
    expect_out "a demo whose digest does not match is refused" "^failed${T}baddemo${T}demo${T}"
    expect_out "a pinned readme whose digest does not match is refused" "^failed${T}readmepinnedbad${T}readme${T}"
    expect_out "a picture that cannot be fetched fails" "^failed${T}hello${T}picture${T}"
    expect_out "a readme that cannot be fetched, with no copy kept, fails" "^failed${T}nowhere${T}readme${T}"
    expect_no_out "an item with nothing to fetch says nothing" "${T}twin${T}"
    expect_no_out "an item with no upstream says nothing about a readme" "${T}kit${T}readme"
    expect_no_out "nothing but ready and failed lines" "^[^rf]"
    if [ -s "$ROOT/curl.log" ]; then pass; else fail "the first prefetch downloads"; fi
    : > "$ROOT/curl.log"
    tl_stdout prefetch
    expect_status "a second prefetch" 0
    expect_out "answers from the cache" "^ready${T}pictured${T}picture${T}$PIC_CACHE\$"
    expect_out "the readme too" "^ready${T}tagged${T}readme${T}"
    expect_out "and the readme's picture" "^ready${T}tagged${T}asset${T}"
    # badpic, baddemo and readmepinnedbad share their sources with the good
    # items, so it is the destinations (digest-named) that must not appear.
    if grep -q "$PIC_DIGEST\|$DEMO_DIGEST\|$READMEPIN_DIGEST\|demo/tagged\|demo/pinned\|demo/untagged\|demo/rolling" "$ROOT/curl.log"; then
        fail "and fetches nothing that is cached and verified" "$(head -3 "$ROOT/curl.log" | tr '\n' '|')"
    else
        pass
    fi
    # The catalog moves one picture's digest: that picture alone is fetched
    # again, and the copy the old digest named goes.
    printf 'a picture worth caching, retaken\n' > "$FX/pictured.jpg"
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090611 2 fakebin-2
    NEW_PIC_CACHE="$TESTHOME/.cache/tlstore/pictures/$(sha "$FX/pictured.jpg").jpg"
    : > "$ROOT/curl.log"
    tl_stdout prefetch
    expect_out "the moved picture lands under its new digest" "^ready${T}pictured${T}picture${T}$NEW_PIC_CACHE\$"
    expect_content "and it is the new picture" "$NEW_PIC_CACHE" "a picture worth caching, retaken"
    expect_no_file "the copy the old digest named is gone" "$PIC_CACHE"
    expect_file "the demo, unchanged, stays" "$DEMO_CACHE"
    if [ "$(grep -c "$(sha "$FX/pictured.jpg")" "$ROOT/curl.log")" = 1 ]; then pass; else fail "exactly one download, of the moved picture" "$(tr '\n' '|' < "$ROOT/curl.log")"; fi
    if grep -q "$PIC_DIGEST\|$DEMO_DIGEST\|$READMEPIN_DIGEST\|demo/tagged\|demo/pinned" "$ROOT/curl.log"; then fail "nothing else is fetched again"; else pass; fi
    printf 'a picture worth caching\n' > "$FX/pictured.jpg"
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090612 2 fakebin-2
    # Copies no item names at all go too.
    printf 'stray\n' > "$TESTHOME/.cache/tlstore/pictures/feedfacefeedface.jpg"
    mkdir -p "$TESTHOME/.cache/tlstore/readme/gone-item/HEAD"
    printf 'stray\n' > "$TESTHOME/.cache/tlstore/readme/gone-item/HEAD/x.png"
    printf 'stray\n' > "$TESTHOME/.cache/tlstore/readme/gone-item-1.md"
    printf 'stray\n' > "$TESTHOME/.cache/tlstore/readme/tagged/flat.png"
    tl_stdout prefetch
    expect_no_file "a picture no item names is removed" "$TESTHOME/.cache/tlstore/pictures/feedfacefeedface.jpg"
    expect_no_file "a gone item's readme pictures are removed" "$TESTHOME/.cache/tlstore/readme/gone-item"
    expect_no_file "and its readme" "$TESTHOME/.cache/tlstore/readme/gone-item-1.md"
    expect_no_file "a picture from before revisions had directories is removed" "$TESTHOME/.cache/tlstore/readme/tagged/flat.png"
    expect_file "a kept item's readme pictures stay" "$RM_CACHE/tagged/v2.3.4"
    expect_file "the pinned readme stays" "$READMEPIN_CACHE"
    expect_file "and the picture is back under its digest" "$PIC_CACHE"
    expect_no_file "with the retaken copy gone" "$NEW_PIC_CACHE"
    # Every fetch in the script gives up on a dead connection.
    if grep -n 'curl -f' "$TLSTORE" | grep -v -- '--connect-timeout 5' | grep -q .; then
        fail "every curl call names a connect timeout" "$(grep -n 'curl -f' "$TLSTORE" | grep -v -- '--connect-timeout 5' | head -2 | tr '\n' '|')"
    else
        pass
    fi
    if grep -n 'curl -f' "$TLSTORE" | grep -v -- '--max-time\|--speed-time' | grep -q .; then
        fail "and a cap on the whole transfer, or on a stall"
    else
        pass
    fi
    tl prefetch extra
    expect_status "prefetch takes no arguments" 2
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090603 2 fakebin-2

    # --- where a binaries: source resolves: a release asset, or a file in the repository ---
    # A bare asset is <releases>/<tag>/<asset>-aarch64; a path with a slash is
    # <raw>/<tag>/<path>. The items live in a refreshed catalog laid down for
    # this block alone, so the app's list is left as it was.
    user_catalog="$TESTHOME/.local/share/tlstore/catalog.tsv"
    saved_catalog=""
    if [ -f "$user_catalog" ]; then
        saved_catalog="$ROOT/saved-catalog.tsv"
        cp "$user_catalog" "$saved_catalog"
    fi
    mkdir -p "$(dirname "$user_catalog")"
    {
        printf '# tlstore catalog\tserial=2026090650\n'
        printf 'relbin\tbinary\t1\t*\tbinaries:relbin@1.0\t%s\t-\t-\t-\tA tool published as a release asset.\t%s\n' \
            "$(sha "$FX/rel/1.0/relbin-aarch64")" "$R5_NONE"
        printf 'relpinned\tfile\t1\t*\tfile://%s/hello.conf\t%s\t~/.config/relpinned.conf\t-\t-\tIts readme is a file in the repository at a tag.\t%s\n' \
            "$FX" "$(sha "$FX/hello.conf")" "$(r6_upstream_pinned demo/relpinned "binaries:readme/relpinned.md@1.0" "$(sha "$FX/raw/1.0/readme/relpinned.md")")"
    } > "$user_catalog"
    : > "$ROOT/curl.log"
    tl install relbin -y
    expect_status "a bare binaries: source installs from the release asset" 0
    expect_file "the release asset landed" "$TESTHOME/.local/bin/relbin"
    if grep -q "file://$FX/rel/1.0/relbin-aarch64" "$ROOT/curl.log"; then pass; else fail "binaries:relbin@1.0 resolved to <releases>/1.0/relbin-aarch64" "$(cat "$ROOT/curl.log")"; fi
    if grep -q "/bin/relbin-aarch64\|raw/1.0/relbin" "$ROOT/curl.log"; then fail "a bare asset is never read from the repository tree"; else pass; fi
    : > "$ROOT/curl.log"
    tl readme relpinned
    expect_status "a path-style binaries: source reads the file at the tag" 0
    if grep -q "file://$FX/raw/1.0/readme/relpinned.md" "$ROOT/curl.log"; then pass; else fail "binaries:readme/relpinned.md@1.0 resolved to <raw>/1.0/readme/relpinned.md" "$(cat "$ROOT/curl.log")"; fi
    if grep -q "rel/1.0/readme" "$ROOT/curl.log"; then fail "a path is never looked for among the release assets"; else pass; fi
    expect_content "the pinned copy is what was served" "$OUT" "$(cat "$FX/raw/1.0/readme/relpinned.md")"
    tl remove relbin -y
    if [ -n "$saved_catalog" ]; then mv "$saved_catalog" "$user_catalog"; else rm -f "$user_catalog"; fi

    # --- x86_64 (Revision 12): a row's x86_64: options stand in for its own columns there ---
    # The rows' own columns are the aarch64 build. On x86_64 a binary is offered only with an
    # x86_64:digest, an npm item only with an x86_64:source, an npm-musl item only while its
    # loader and libraries are here too, and every other processor sees none of them. The block
    # starts from nothing installed and puts ~/.local back as it found it afterwards (the list,
    # what is installed), so the tests after it see the same phone.
    rm -rf "$ROOT/saved-local"
    cp -a "$TESTHOME/.local" "$ROOT/saved-local"
    rm -rf "$TESTHOME/.local/share/tlstore/installed.tsv" "$TESTHOME/.local/lib" "$TESTHOME/.local/bin"
    {
        printf '# tlstore catalog\tserial=2026090651\n'
        printf 'relbin\tbinary\t1\t*\tbinaries:relbin@1.0\t%s\t-\t-\tx86_64:digest=%s\tA tool built for both processors.\t%s\n' \
            "$(sha "$FX/rel/1.0/relbin-aarch64")" "$(sha "$FX/rel/1.0/relbin-x86_64")" "$R5_NONE"
        printf 'armonly\tbinary\t1\t*\tbinaries:relbin@1.0\t%s\t~/.local/bin/armonly\t-\t-\tA tool with no x86_64 build yet.\t%s\n' \
            "$(sha "$FX/rel/1.0/relbin-aarch64")" "$R5_NONE"
        printf 'relbad\tbinary\t1\t*\tbinaries:relbin@1.0\t%s\t~/.local/bin/relbad\t-\tx86_64:digest=%s\tIts x86_64 digest never matches, on purpose.\t%s\n' \
            "$(sha "$FX/rel/1.0/relbin-aarch64")" 0000000000000000000000000000000000000000000000000000000000000000 "$R5_NONE"
        printf 'musl-loader\tbinary\t1\t*\tfile://%s/loader.bin\t%s\t~/.local/lib/musl/ld-musl-aarch64.so.1\t-\thidden=1;x86_64:source=file://%s/loader-x86.bin;x86_64:digest=%s;x86_64:target=~/.local/lib/musl/ld-musl-x86_64.so.1\tWhat tools from other systems need to start.\t%s\n' \
            "$FX" "$(sha "$FX/loader.bin")" "$FX" "$(sha "$FX/loader-x86.bin")" "$R5_NONE"
        printf 'nolib\tbinary\t1\t*\tfile://%s/musllib.bin\t%s\t~/.local/lib/musl/libnone.so.1\t-\thidden=1\tA library with no x86_64 build.\t%s\n' \
            "$FX" "$(sha "$FX/musllib.bin")" "$R5_NONE"
        printf 'claude-code\tnpm-musl\tlatest\t*\tnpm:demo-cli#claude\t-\t-\tmusl-loader\tx86_64:source=npm:demo-cli-x64#claude\tA tool that comes from npm.\t%s\n' "$R5_NONE"
        printf 'muslonly\tnpm-musl\tlatest\t*\tnpm:demo-cli#claude\t-\t-\tmusl-loader\tcommand=muslonly\tAn npm tool with no x86_64 package.\t%s\n' "$R5_NONE"
        printf 'needslib\tnpm-musl\tlatest\t*\tnpm:demo-cli#claude\t-\t-\tmusl-loader,nolib\tcommand=needslib;musl-libs=nolib;x86_64:source=npm:demo-cli-x64#claude\tNeeds a library x86_64 does not have.\t%s\n' "$R5_NONE"
        printf 'droid\tnpm-android\tlatest\t*\tnpm:demo-droid#bin/droid.bin\t-\t-\t-\tcommand=droid\tAn Android build for arm64 only.\t%s\n' "$R5_NONE"
        printf 'hello\tfile\t1\t*\tfile://%s/hello.conf\t%s\t~/.config/hello.conf\t-\t-\tA greeting you can read.\t%s\n' "$FX" "$(sha "$FX/hello.conf")" "$R5_NONE"
    } > "$user_catalog"

    ARCH_KNOB=x86_64
    tl list --tsv
    expect_status "list on x86_64" 0
    expect_out "a binary with an x86_64 build is offered on x86_64" $'^relbin\t'
    expect_no_out "one without is not" $'^armonly\t'
    expect_out "an npm-musl item with an x86_64 package is offered" $'^claude-code\t'
    expect_no_out "one without is not" $'^muslonly\t'
    expect_no_out "nor one whose musl library has no x86_64 build" $'^needslib\t'
    expect_no_out "an npm-android item without an x86_64 package is not" $'^droid\t'
    expect_out "and a file is offered everywhere" $'^hello\t'
    ARCH_KNOB=amd64
    tl list --tsv
    expect_out "amd64 is read as x86_64" $'^relbin\t'

    : > "$ROOT/curl.log"
    ARCH_KNOB=x86_64
    tl install relbin -y
    expect_status "the x86_64 build installs" 0
    if grep -q "file://$FX/rel/1.0/relbin-x86_64" "$ROOT/curl.log"; then pass; else fail "binaries:relbin@1.0 resolved to <releases>/1.0/relbin-x86_64 on x86_64" "$(cat "$ROOT/curl.log")"; fi
    if grep -q "relbin-aarch64" "$ROOT/curl.log"; then fail "the aarch64 build is never fetched on x86_64"; else pass; fi
    expect_content "it is the x86_64 file that landed" "$TESTHOME/.local/bin/relbin" "$(cat "$FX/rel/1.0/relbin-x86_64")"
    ARCH_KNOB=x86_64
    tl remove relbin -y
    ARCH_KNOB=x86_64
    tl install relbad -y
    if [ "$ST" != 0 ]; then pass; else fail "the x86_64 digest is the one checked: a wrong one refuses the install"; fi
    expect_no_file "and nothing landed" "$TESTHOME/.local/bin/relbad"

    cat > "$ROOT/patchelf-log" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$ROOT/patchelf.log"
EOF
    chmod +x "$ROOT/patchelf-log"
    : > "$ROOT/patchelf.log"
    : > "$ROOT/curl.log"
    ARCH_KNOB=x86_64
    PATCHELF_KNOB="$ROOT/patchelf-log"
    tl install claude-code -y
    expect_status "an npm-musl item installs on x86_64" 0
    if grep -q "registry/demo-cli-x64/latest" "$ROOT/curl.log"; then pass; else fail "from the package its x86_64:source names" "$(cat "$ROOT/curl.log")"; fi
    if grep -q "registry/demo-cli/latest" "$ROOT/curl.log"; then fail "and never from the aarch64 one"; else pass; fi
    expect_content "the x86_64 loader is the musl-loader part" "$TESTHOME/.local/lib/musl/ld-musl-x86_64.so.1" "$(cat "$FX/loader-x86.bin")"
    expect_content "and is copied in as ld-musl-x86_64.so.1" "$TESTHOME/.local/lib/claude-code/ld-musl-x86_64.so.1" "$(cat "$FX/loader-x86.bin")"
    expect_no_file "with no aarch64 loader beside it" "$TESTHOME/.local/lib/claude-code/ld-musl-aarch64.so.1"
    if grep -q -- "--set-interpreter $TESTHOME/.local/lib/claude-code/ld-musl-x86_64.so.1" "$ROOT/patchelf.log"; then pass; else fail "patchelf points the executable at ld-musl-x86_64.so.1" "$(cat "$ROOT/patchelf.log")"; fi
    if [ "$(cut -d' ' -f1 "$ROOT/patchelf.log" | tr '\n' ' ')" = "--set-rpath --set-interpreter " ]; then pass; else fail "the rpath and the interpreter are set in two calls, the rpath first (patchelf 0.19.2 otherwise overlaps LOADs)" "$(cat "$ROOT/patchelf.log")"; fi
    if "$TESTHOME/.local/bin/claude" 2>/dev/null | grep -q 'demo-cli x64'; then pass; else fail "the wrapper runs the x86_64 package"; fi
    ARCH_KNOB=x86_64
    tl remove claude-code musl-loader -y

    ARCH_KNOB=riscv64
    tl list --tsv
    expect_status "list on a processor with no prebuilt tools" 0
    expect_no_out "no binary is offered there" $'^relbin\t'
    expect_no_out "and no npm item, x86_64 package or not" $'^claude-code\t'
    expect_out "files still are" $'^hello\t'

    tl list --tsv
    expect_out "on aarch64 a binary is offered without an x86_64 build" $'^armonly\t'
    expect_out "and so is an npm item without an x86_64 package" $'^muslonly\t'
    expect_out "and an npm-android one" $'^droid\t'
    expect_out "and one whose musl library is aarch64 only" $'^needslib\t'
    : > "$ROOT/curl.log"
    tl install relbin -y
    if grep -q "relbin-x86_64" "$ROOT/curl.log"; then fail "aarch64 never reads the x86_64 options"; else pass; fi
    expect_content "and installs its own build" "$TESTHOME/.local/bin/relbin" "$(cat "$FX/rel/1.0/relbin-aarch64")"
    tl remove relbin -y
    rm -rf "$TESTHOME/.local"
    mv "$ROOT/saved-local" "$TESTHOME/.local"

    # --- archive (Revision 14): an app that is a whole directory, from one pinned .tar.gz ---
    # The archive's top level is the app's root: it unpacks into ~/.local/lib/<name> as it is,
    # its exe= must be there and executable, and a wrapper on PATH execs it. The directory is
    # the store's, replaced whole by an update. Like the x86_64 block, this one starts from
    # nothing installed and puts ~/.local back afterwards.
    rm -rf "$ROOT/saved-local"
    cp -a "$TESTHOME/.local" "$ROOT/saved-local"
    rm -rf "$TESTHOME/.local/share/tlstore/installed.tsv" "$TESTHOME/.local/lib" "$TESTHOME/.local/bin"
    # mk_app <dir> <words> — an app tree: bin/app prints the words, its arguments and a file
    # deeper in the tree, so the wrapper is seen reaching the unpacked directory.
    mk_app() {
        mkdir -p "$1/bin" "$1/lib/deep"
        printf '#!/bin/sh\necho "%s $*"\ncat "$(dirname "$0")/../lib/deep/data"\n' "$2" > "$1/bin/app"
        chmod 755 "$1/bin/app"
        printf 'data of %s\n' "$2" > "$1/lib/deep/data"
    }
    mk_app "$FX/appsrc-1" "app 1"
    printf 'only in the first build\n' > "$FX/appsrc-1/lib/gone-later"
    mk_app "$FX/appsrc-2" "app 2"
    mk_app "$FX/appsrc-x86" "app x86"
    mk_app "$FX/appsrc-nox" "app nox"
    chmod 644 "$FX/appsrc-nox/bin/app"
    mkdir -p "$FX/rel/2.0" "$FX/rel/2.1"
    tar czf "$FX/rel/2.0/app-aarch64" -C "$FX/appsrc-1" .
    tar czf "$FX/rel/2.0/app-x86_64" -C "$FX/appsrc-x86" .
    tar czf "$FX/rel/2.1/app-aarch64" -C "$FX/appsrc-2" .
    # Packed with its folder on top (nothing is stripped, so bin/app is not where exe= says),
    # and packed with a program that is not executable.
    tar czf "$FX/rel/2.0/applead-aarch64" -C "$FX" appsrc-1
    tar czf "$FX/rel/2.0/appnox-aarch64" -C "$FX/appsrc-nox" .
    # write_app_catalog <version> <tag> — the block's own list, with app at that build.
    write_app_catalog() {
        {
            printf '# tlstore catalog\tserial=2026090652\n'
            printf 'app\tarchive\t%s\t*\tbinaries:app@%s\t%s\t-\t-\texe=bin/app;command=appcmd;x86_64:digest=%s\tAn app in a folder of its own.\t%s\n' \
                "$1" "$2" "$(sha "$FX/rel/$2/app-aarch64")" "$(sha "$FX/rel/2.0/app-x86_64")" "$R5_NONE"
            printf 'applead\tarchive\t1\t*\tbinaries:applead@2.0\t%s\t-\t-\texe=bin/app\tPacked with a folder on top, on purpose.\t%s\n' \
                "$(sha "$FX/rel/2.0/applead-aarch64")" "$R5_NONE"
            printf 'appnox\tarchive\t1\t*\tbinaries:appnox@2.0\t%s\t-\t-\texe=bin/app\tIts program is not executable, on purpose.\t%s\n' \
                "$(sha "$FX/rel/2.0/appnox-aarch64")" "$R5_NONE"
            printf 'appbad\tarchive\t1\t*\tbinaries:app@2.0\t%s\t-\t-\texe=bin/app\tIts digest never matches, on purpose.\t%s\n' \
                0000000000000000000000000000000000000000000000000000000000000000 "$R5_NONE"
            printf 'appnoexe\tarchive\t1\t*\tbinaries:app@2.0\t%s\t-\t-\t-\tSays nothing of what to run, on purpose.\t%s\n' \
                "$(sha "$FX/rel/2.0/app-aarch64")" "$R5_NONE"
        } > "$user_catalog"
    }
    write_app_catalog 1.0 2.0
    app_dir="$TESTHOME/.local/lib/app"
    app_cmd="$TESTHOME/.local/bin/appcmd"

    tl list --tsv
    expect_out "an archive is listed with its kind" $'^app\tavailable\t1.0\t\tarchive\t'
    tl info app
    expect_out "info names the directory and the wrapper" "Files *$app_dir $app_cmd"

    : > "$ROOT/curl.log"
    tl install app -y
    expect_status "an archive installs" 0
    expect_out "its payload is fetched and checked before anything is put in place" "fetching app"
    if grep -q "file://$FX/rel/2.0/app-aarch64" "$ROOT/curl.log"; then pass; else fail "binaries:app@2.0 resolved to <releases>/2.0/app-aarch64" "$(cat "$ROOT/curl.log")"; fi
    expect_content "it unpacked into ~/.local/lib/<name>, top level as the root" "$app_dir/lib/deep/data" "data of app 1"
    expect_file "the wrapper is named by command=" "$app_cmd"
    expect_content "the wrapper is the engine's, execing the program inside" "$app_cmd" \
        "$(printf '#!%s/bin/sh\n# written by termux-launcher\nexec "%s/bin/app" "$@"' "$TPREFIX" "$app_dir")"
    if [ "$("$app_cmd" hi there 2>&1 | head -1)" = "app 1 hi there" ]; then pass; else fail "the wrapper runs the program with the person's arguments" "$("$app_cmd" hi there 2>&1)"; fi
    expect_no_file "the downloaded archive is not kept" "$TESTHOME/.cache/tlstore/app.tgz"
    expect_no_file "nor the unpack directory" "$app_dir.new"
    if awk -F'\t' -v d="$app_dir $app_cmd" '$1=="app" { exit ($2=="archive" && $3=="1.0" && $5==d) ? 0 : 1 }' "$TESTHOME/.local/share/tlstore/installed.tsv"; then pass; else fail "the state records the kind, version, directory and wrapper" "$(cat "$TESTHOME/.local/share/tlstore/installed.tsv")"; fi
    if awk -F'\t' -v d="$(sha "$FX/rel/2.0/app-aarch64")" '$1=="app" { exit ($7==d) ? 0 : 1 }' "$TESTHOME/.local/share/tlstore/installed.tsv"; then pass; else fail "and the digest of the archive it came from"; fi
    tl doctor
    expect_no_out "doctor finds the directory and the wrapper" "Missing"

    : > "$ROOT/curl.log"
    tl upgrade --offline -y app
    expect_out "the same build again is not an update" "Everything is up to date."
    if grep -q "app-aarch64" "$ROOT/curl.log"; then fail "and nothing is fetched for it"; else pass; fi

    # A newer build, after the person changed a file inside the directory and added one.
    printf 'my edit\n' > "$app_dir/lib/deep/data"
    printf 'mine\n' > "$app_dir/mine.txt"
    write_app_catalog 1.1 2.1
    tl update --check --offline
    expect_out "update --check names the newer build" "app 1.1 is available; you have 1.0"
    tl upgrade --offline -y app
    expect_status "the newer build installs" 0
    if [ "$("$app_cmd" 2>&1 | head -1)" = "app 2 " ]; then pass; else fail "the wrapper runs the new build" "$("$app_cmd" 2>&1)"; fi
    expect_content "the directory is replaced whole: an edit inside it goes" "$app_dir/lib/deep/data" "data of app 2"
    expect_no_file "a file of yours in it goes too" "$app_dir/mine.txt"
    expect_no_file "and so does one the new build no longer has" "$app_dir/lib/gone-later"
    expect_no_file "nothing is left beside it" "$app_dir.old"
    if awk -F'\t' '$1=="app" { exit ($3=="1.1" && $8=="1.0") ? 0 : 1 }' "$TESTHOME/.local/share/tlstore/installed.tsv"; then pass; else fail "the state has the new version, and the one before it" "$(cat "$TESTHOME/.local/share/tlstore/installed.tsv")"; fi

    tl rollback app -y
    expect_status "an archive rolls back" 0
    if [ "$("$app_cmd" 2>&1 | head -1)" = "app 1 " ]; then pass; else fail "to the build it had before" "$("$app_cmd" 2>&1)"; fi
    expect_content "the whole directory with it" "$app_dir/lib/gone-later" "only in the first build"
    tl unhold app

    tl remove app -y
    expect_status "an archive is removed" 0
    expect_no_file "its directory goes" "$app_dir"
    expect_no_file "and its wrapper" "$app_cmd"
    if grep -q '^app	' "$TESTHOME/.local/share/tlstore/installed.tsv" 2>/dev/null; then fail "and its state row"; else pass; fi

    tl_stdout install app --progress
    if printf '%s\n' "$OUT" | grep -q $'^done\tapp\tok\t'; then pass; else fail "--progress ends an archive with a done ok line" "$OUT"; fi
    tl remove app -y

    tl install applead -y
    if [ "$ST" != 0 ]; then pass; else fail "an archive without its program at exe= is refused"; fi
    expect_out "and says which program is missing" "has no bin/app to run"
    expect_no_file "nothing is put in place" "$TESTHOME/.local/lib/applead"
    expect_no_file "no unpack directory is left" "$TESTHOME/.local/lib/applead.new"
    expect_no_file "and no wrapper is written" "$TESTHOME/.local/bin/applead"
    if grep -q '^applead	' "$TESTHOME/.local/share/tlstore/installed.tsv" 2>/dev/null; then fail "nor is it recorded"; else pass; fi
    tl install appnox -y
    if [ "$ST" != 0 ]; then pass; else fail "an archive whose program is not executable is refused"; fi
    expect_no_file "and nothing is put in place" "$TESTHOME/.local/lib/appnox"
    tl install appnoexe -y
    if [ "$ST" != 0 ]; then pass; else fail "an archive with no exe= is refused"; fi
    expect_no_file "and nothing is put in place" "$TESTHOME/.local/lib/appnoexe"
    tl install appbad -y
    if [ "$ST" != 0 ]; then pass; else fail "an archive whose digest does not match is refused"; fi
    expect_out "with the download's own reason" "does not match what the list expects"
    expect_no_file "and nothing is put in place" "$TESTHOME/.local/lib/appbad"
    expect_no_file "nor a wrapper" "$TESTHOME/.local/bin/appbad"

    write_app_catalog 1.0 2.0
    ARCH_KNOB=x86_64
    tl list --tsv
    expect_out "an archive with an x86_64 build is offered on x86_64" $'^app\t'
    expect_no_out "one without is not" $'^applead\t'
    : > "$ROOT/curl.log"
    ARCH_KNOB=x86_64
    tl install app -y
    expect_status "the x86_64 build of an archive installs" 0
    if grep -q "file://$FX/rel/2.0/app-x86_64" "$ROOT/curl.log"; then pass; else fail "binaries:app@2.0 resolved to <releases>/2.0/app-x86_64 on x86_64" "$(cat "$ROOT/curl.log")"; fi
    if grep -q "app-aarch64" "$ROOT/curl.log"; then fail "the aarch64 build is never fetched on x86_64"; else pass; fi
    if [ "$("$app_cmd" 2>&1 | head -1)" = "app x86 " ]; then pass; else fail "and the wrapper runs the x86_64 build" "$("$app_cmd" 2>&1)"; fi
    ARCH_KNOB=x86_64
    tl remove app -y
    ARCH_KNOB=riscv64
    tl list --tsv
    expect_no_out "no archive is offered on a processor with no prebuilt tools" $'^app\t'

    # --- a binary that becomes an archive: the same name, a new kind, taken by update ---
    # herdr went from one mirrored binary to an archive (the upstream binary plus a launcher
    # script) at 0.9.5+tl.0. The phone has the binary at ~/.local/bin/<name>; the update must
    # put the wrapper there and the tree in ~/.local/lib/<name>, keep no .bak of the old binary
    # (it was the item's own file), and remove must take both away. The old binary is a real
    # ELF, still running while the update writes the wrapper over its path, as a herdr server
    # started from it would be.
    rm -rf "$TESTHOME/.local/share/tlstore/installed.tsv" "$TESTHOME/.local/lib" "$TESTHOME/.local/bin"
    mkdir -p "$FX/rel/4.0" "$FX/rel/4.1" "$FX/kindsrc/bin" "$FX/kindsrc/libexec"
    cp -L "$(command -v sleep)" "$FX/rel/4.0/kindswap-aarch64"
    chmod 755 "$FX/rel/4.0/kindswap-aarch64"
    printf '#!/bin/sh\necho "kindswap archive $*"\n' > "$FX/kindsrc/bin/kindswap"
    chmod 755 "$FX/kindsrc/bin/kindswap"
    cp "$FX/rel/4.0/kindswap-aarch64" "$FX/kindsrc/libexec/kindswap"
    tar czf "$FX/rel/4.1/kindswap-aarch64" -C "$FX/kindsrc" .
    {
        printf '# tlstore catalog\tserial=2026090655\n'
        printf 'kindswap\tbinary\t1.0\t*\tbinaries:kindswap@4.0\t%s\t-\t-\t-\tOne file for now.\t%s\n' \
            "$(sha "$FX/rel/4.0/kindswap-aarch64")" "$R5_NONE"
    } > "$user_catalog"
    ks_bin="$TESTHOME/.local/bin/kindswap"
    ks_dir="$TESTHOME/.local/lib/kindswap"
    tl install kindswap -y
    expect_status "the binary installs first" 0
    if cmp -s "$ks_bin" "$FX/rel/4.0/kindswap-aarch64"; then pass; else fail "as one file at ~/.local/bin/<name>"; fi
    ks_pid=""
    if "$ks_bin" 0 2>/dev/null; then
        "$ks_bin" 300 &
        ks_pid=$!
    fi
    {
        printf '# tlstore catalog\tserial=2026090656\n'
        printf 'kindswap\tarchive\t1.0+tl.0\t*\tbinaries:kindswap@4.1\t%s\t-\t-\texe=bin/kindswap\tA folder now.\t%s\n' \
            "$(sha "$FX/rel/4.1/kindswap-aarch64")" "$R5_NONE"
    } > "$user_catalog"
    tl update --check --offline
    expect_out "update --check offers the archive in its place" "kindswap 1.0+tl.0 is available; you have 1.0"
    tl upgrade --offline -y kindswap
    ks_out="$OUT"
    expect_status "update takes the binary to the archive" 0
    expect_content "the wrapper is where the binary was" "$ks_bin" \
        "$(printf '#!%s/bin/sh\n# written by termux-launcher\nexec "%s/bin/kindswap" "$@"' "$TPREFIX" "$ks_dir")"
    if [ "$("$ks_bin" hi 2>&1)" = "kindswap archive hi" ]; then pass; else fail "and runs the program inside the directory" "$("$ks_bin" hi 2>&1)"; fi
    if cmp -s "$ks_dir/libexec/kindswap" "$FX/rel/4.0/kindswap-aarch64"; then pass; else fail "the tree is unpacked into ~/.local/lib/<name>"; fi
    ks_baks="$(find "$TESTHOME/.local/bin" -name 'kindswap.bak-*' 2>/dev/null)"
    if [ -z "$ks_baks" ]; then pass; else fail "no .bak of the old binary is kept: it was the item's own" "$ks_baks"; fi
    OUT="$ks_out"
    expect_no_out "and none is announced" "kept a copy"
    if awk -F'\t' -v d="$ks_dir $ks_bin" '$1=="kindswap" { exit ($2=="archive" && $3=="1.0+tl.0" && $5==d && $8=="1.0") ? 0 : 1 }' "$TESTHOME/.local/share/tlstore/installed.tsv"; then pass; else fail "the state records the new kind, both paths, and the binary's version before it" "$(cat "$TESTHOME/.local/share/tlstore/installed.tsv")"; fi
    if [ -n "$ks_pid" ]; then
        if kill -0 "$ks_pid" 2>/dev/null; then pass; else fail "the old binary kept running through the update"; fi
        kill "$ks_pid" 2>/dev/null
        wait "$ks_pid" 2>/dev/null
    else
        skip "the update over a running binary" "sleep here does not run under another name"
    fi
    tl remove kindswap -y
    expect_status "the archive that replaced a binary is removed" 0
    expect_no_file "its wrapper goes" "$ks_bin"
    expect_no_file "and its directory" "$ks_dir"
    ks_baks="$(find "$TESTHOME/.local/bin" -name 'kindswap*' 2>/dev/null)"
    if [ -z "$ks_baks" ]; then pass; else fail "nothing of either kind is left in ~/.local/bin" "$ks_baks"; fi
    if grep -q '^kindswap	' "$TESTHOME/.local/share/tlstore/installed.tsv" 2>/dev/null; then fail "and its state row goes"; else pass; fi
    rm -rf "$TESTHOME/.local"
    mv "$ROOT/saved-local" "$TESTHOME/.local"

    # --- skill (Revision 20): an agent skill, one folder from one pinned .tar.gz ---
    # The tarball's one top-level entry is the skill's folder, named like the item. It unpacks
    # into ~/.agents/skills/<name>, replaced whole by an update, and is linked from
    # ~/.claude/skills/<name> (and ~/.codex/skills/<name> while ~/.codex is there). A real folder
    # at a link path is replaced only when it holds nothing but the retired file rows' unchanged
    # files. Like the archive block, this one starts from nothing installed.
    rm -rf "$ROOT/saved-local"
    cp -a "$TESTHOME/.local" "$ROOT/saved-local"
    sk_clean() {
        rm -rf "$TESTHOME/.agents" "$TESTHOME/.claude" "$TESTHOME/.codex" \
            "$TESTHOME/.local/share/tlstore/installed.tsv" "$TESTHOME/.local/lib" "$TESTHOME/.local/bin"
    }
    sk_clean
    # mk_skill <root> <name> <words> — a skill folder <root>/<name>.
    mk_skill() {
        mkdir -p "$1/$2/scripts" "$1/$2/docs"
        printf -- '---\nname: %s\n---\n%s\n' "$2" "$3" > "$1/$2/SKILL.md"
        printf '#!/bin/sh\necho %s\n' "$3" > "$1/$2/scripts/run.sh"
        chmod 755 "$1/$2/scripts/run.sh"
        printf 'guide of %s\n' "$3" > "$1/$2/docs/guide.md"
    }
    mk_skill "$FX/sksrc-1" sk "skill 1"
    printf 'only in the first build\n' > "$FX/sksrc-1/sk/gone-later.md"
    mk_skill "$FX/sksrc-2" sk "skill 2"
    mk_skill "$FX/sksrc-wrong" other "wrong"
    mk_skill "$FX/sksrc-duo" skduo "duo"
    mk_skill "$FX/sksrc-duo" extra "extra"
    mkdir -p "$FX/rel/3.0" "$FX/rel/3.1"
    tar czf "$FX/rel/3.0/sk-aarch64" -C "$FX/sksrc-1" sk
    printf 'x86_64 build\n' > "$FX/sksrc-1/sk/x86.md"
    tar czf "$FX/rel/3.0/sk-x86_64" -C "$FX/sksrc-1" sk
    rm -f "$FX/sksrc-1/sk/x86.md"
    tar czf "$FX/rel/3.1/sk-aarch64" -C "$FX/sksrc-2" sk
    tar czf "$FX/rel/3.0/skwrong-aarch64" -C "$FX/sksrc-wrong" other
    tar czf "$FX/rel/3.0/skduo-aarch64" -C "$FX/sksrc-duo" skduo extra
    # The skill as it was before: loose files under ~/.claude/skills/sk, one file row each.
    printf -- '---\nname: sk\n---\nthe old skill\n' > "$FX/oldsk-SKILL.md"
    printf '#!/bin/sh\necho old\n' > "$FX/oldsk-run.sh"
    # write_skill_catalog <sk version> <sk tag> <old rows retired 0|1> — retired, the bundle skb
    # names sk instead of the old file rows, as launcher-skill does.
    write_skill_catalog() {
        local old_opts="hidden=1" skb_req="oldsk-md,oldsk-run"
        if [ "$3" = 1 ]; then old_opts="hidden=1;retired=1"; skb_req="sk"; fi
        {
            printf '# tlstore catalog\tserial=2026090654\n'
            printf 'sk\tskill\t%s\t*\tbinaries:sk@%s\t%s\t-\t-\tx86_64:digest=%s\tA skill for agents.\t%s\n' \
                "$1" "$2" "$(sha "$FX/rel/$2/sk-aarch64")" "$(sha "$FX/rel/3.0/sk-x86_64")" "$R5_NONE"
            printf 'skwrong\tskill\t1\t*\tbinaries:skwrong@3.0\t%s\t-\t-\t-\tIts folder has another name, on purpose.\t%s\n' \
                "$(sha "$FX/rel/3.0/skwrong-aarch64")" "$R5_NONE"
            printf 'skduo\tskill\t1\t*\tbinaries:skduo@3.0\t%s\t-\t-\t-\tTwo folders on top, on purpose.\t%s\n' \
                "$(sha "$FX/rel/3.0/skduo-aarch64")" "$R5_NONE"
            printf 'oldsk-md\tfile\t1\t*\tfile://%s/oldsk-SKILL.md\t%s\t~/.claude/skills/sk/SKILL.md\t-\t%s;mode=644\tThe old skill.\t%s\n' \
                "$FX" "$(sha "$FX/oldsk-SKILL.md")" "$old_opts" "$R5_NONE"
            printf 'oldsk-run\tfile\t1\t*\tfile://%s/oldsk-run.sh\t%s\t~/.claude/skills/sk/scripts/run.sh\t-\t%s;mode=755\tThe old skill script.\t%s\n' \
                "$FX" "$(sha "$FX/oldsk-run.sh")" "$old_opts" "$R5_NONE"
            printf 'skb\tbundle\t-\t*\t-\t-\t-\t%s\t-\tWhat agents need.\t%s\n' "$skb_req" "$R5_NONE"
        } > "$user_catalog"
    }
    sk_state() { cat "$TESTHOME/.local/share/tlstore/installed.tsv" 2>/dev/null; }
    sk_dir="$TESTHOME/.agents/skills/sk"
    sk_claude="$TESTHOME/.claude/skills/sk"
    sk_codex="$TESTHOME/.codex/skills/sk"
    write_skill_catalog 1.0 3.0 0

    tl list --tsv
    expect_out "a skill is listed with its kind" $'^sk\tavailable\t1.0\t\tskill\t'
    tl info sk
    expect_out "info names the directory and the claude link" "Files *$sk_dir $sk_claude"
    expect_no_out "and no codex link while ~/.codex is not there" "$sk_codex"

    : > "$ROOT/curl.log"
    tl install sk -y
    expect_status "a skill installs" 0
    expect_out "its payload is fetched and checked before anything is put in place" "fetching sk"
    if grep -q "file://$FX/rel/3.0/sk-aarch64" "$ROOT/curl.log"; then pass; else fail "binaries:sk@3.0 resolved to <releases>/3.0/sk-aarch64" "$(cat "$ROOT/curl.log")"; fi
    expect_content "it unpacked into ~/.agents/skills/<name>, the folder's contents at the top" "$sk_dir/docs/guide.md" "guide of skill 1"
    if [ -x "$sk_dir/scripts/run.sh" ]; then pass; else fail "a script in it keeps its mode"; fi
    if [ -L "$sk_claude" ] && [ "$(readlink "$sk_claude")" = "$sk_dir" ]; then pass; else fail "~/.claude/skills/<name> is a link to it" "$(ls -la "$TESTHOME/.claude/skills" 2>&1)"; fi
    expect_content "and reads through" "$sk_claude/docs/guide.md" "guide of skill 1"
    expect_no_file "no codex link without ~/.codex" "$TESTHOME/.codex"
    expect_no_file "the download is not kept" "$TESTHOME/.cache/tlstore/sk.tgz"
    expect_no_file "nor the unpack directory" "$sk_dir.new"
    expect_no_file "and nothing is put on PATH" "$TESTHOME/.local/bin/sk"
    if awk -F'\t' -v d="$sk_dir $sk_claude" -v g="$(sha "$FX/rel/3.0/sk-aarch64")" '$1=="sk" { exit ($2=="skill" && $3=="1.0" && $5==d && $7==g) ? 0 : 1 }' "$TESTHOME/.local/share/tlstore/installed.tsv"; then pass; else fail "the state records the kind, version, directory, link and digest" "$(sk_state)"; fi
    tl doctor
    expect_no_out "doctor finds the directory and the link" "Missing"

    : > "$ROOT/curl.log"
    tl upgrade --offline -y sk
    expect_out "the same build again is not an update" "Everything is up to date."
    if grep -q "sk-aarch64" "$ROOT/curl.log"; then fail "and nothing is fetched for it"; else pass; fi

    # A newer build, after the person changed a file inside the directory and added one, and with
    # ~/.codex there now.
    printf 'my edit\n' > "$sk_dir/docs/guide.md"
    printf 'mine\n' > "$sk_dir/mine.txt"
    mkdir -p "$TESTHOME/.codex"
    write_skill_catalog 1.1 3.1 0
    tl upgrade --offline -y sk
    expect_status "the newer build installs" 0
    expect_content "the directory is replaced whole: an edit inside it goes" "$sk_dir/docs/guide.md" "guide of skill 2"
    expect_no_file "a file of yours in it goes too" "$sk_dir/mine.txt"
    expect_no_file "and so does one the new build no longer has" "$sk_dir/gone-later.md"
    expect_no_file "nothing is left beside it" "$sk_dir.old"
    if [ -L "$sk_claude" ] && [ "$(readlink "$sk_claude")" = "$sk_dir" ]; then pass; else fail "the claude link still points at it"; fi
    if [ -L "$sk_codex" ] && [ "$(readlink "$sk_codex")" = "$sk_dir" ]; then pass; else fail "with ~/.codex there, ~/.codex/skills/<name> links to it too" "$(ls -la "$TESTHOME/.codex" 2>&1)"; fi
    if awk -F'\t' -v d="$sk_dir $sk_claude $sk_codex" '$1=="sk" { exit ($3=="1.1" && $5==d && $8=="1.0") ? 0 : 1 }' "$TESTHOME/.local/share/tlstore/installed.tsv"; then pass; else fail "the state has the new version, the codex link, and the version before" "$(sk_state)"; fi

    tl rollback sk -y
    expect_status "a skill rolls back" 0
    expect_content "to the build it had before" "$sk_dir/gone-later.md" "only in the first build"
    tl unhold sk

    tl remove sk -y
    expect_status "a skill is removed" 0
    expect_no_file "its directory goes" "$sk_dir"
    if [ -L "$sk_claude" ] || [ -e "$sk_claude" ]; then fail "and its claude link"; else pass; fi
    if [ -L "$sk_codex" ] || [ -e "$sk_codex" ]; then fail "and its codex link"; else pass; fi
    if sk_state | grep -q '^sk	'; then fail "and its state row"; else pass; fi

    # A symlink at a link path, whatever it points at, is replaced.
    sk_clean
    write_skill_catalog 1.0 3.0 0
    mkdir -p "$TESTHOME/.claude/skills" "$ROOT/elsewhere"
    ln -s "$ROOT/elsewhere" "$sk_claude"
    tl install sk -y
    expect_status "a skill installs over a symlink" 0
    if [ "$(readlink "$sk_claude")" = "$sk_dir" ]; then pass; else fail "the symlink now points at the skill" "$(readlink "$sk_claude")"; fi
    expect_file "and what it pointed at is untouched" "$ROOT/elsewhere"

    # The person replaced the link with a folder of their own after install: remove leaves it.
    rm -f "$sk_claude"
    mkdir -p "$sk_claude"
    printf 'my own skill\n' > "$sk_claude/SKILL.md"
    tl remove sk -y
    expect_status "remove still succeeds" 0
    expect_no_file "the directory goes" "$sk_dir"
    expect_content "a folder of yours where the link was stays" "$sk_claude/SKILL.md" "my own skill"

    # A real folder of the person's at the link path: left, said on stderr, and the install succeeds.
    mkdir -p "$TESTHOME/.codex"
    tl install sk -y
    expect_status "a skill installs beside a folder of yours" 0
    expect_out "and says it left the folder alone" "left $sk_claude alone"
    expect_content "your folder is untouched" "$sk_claude/SKILL.md" "my own skill"
    if [ -L "$sk_claude" ]; then fail "no link replaces it"; else pass; fi
    if [ -L "$sk_codex" ]; then pass; else fail "the other agent's link is still made"; fi
    if awk -F'\t' -v d="$sk_dir $sk_codex" '$1=="sk" { exit ($5==d) ? 0 : 1 }' "$TESTHOME/.local/share/tlstore/installed.tsv"; then pass; else fail "the state records only the links it made" "$(sk_state)"; fi
    tl remove sk -y
    expect_content "remove leaves your folder too" "$sk_claude/SKILL.md" "my own skill"
    if [ -L "$sk_codex" ]; then fail "and takes the link it made"; else pass; fi

    # Moving over from the old loose files: an update installs the skill before it retires the
    # file rows, finds tlstore's own unchanged files at the link path, and replaces them.
    sk_clean
    write_skill_catalog 1.0 3.0 0
    tl install skb -y
    expect_status "the old bundle installs its loose files" 0
    expect_content "into ~/.claude/skills/<name>" "$sk_claude/SKILL.md" "$(cat "$FX/oldsk-SKILL.md")"
    write_skill_catalog 1.0 3.0 1
    tl upgrade --offline -y
    expect_status "the update that moves it over succeeds" 0
    expect_out "it says it replaced the old files" "replaced the files an earlier version put in $sk_claude"
    if [ -L "$sk_claude" ] && [ "$(readlink "$sk_claude")" = "$sk_dir" ]; then pass; else fail "~/.claude/skills/<name> is the link now" "$(ls -la "$TESTHOME/.claude/skills" 2>&1)"; fi
    expect_content "and reads the new skill" "$sk_claude/docs/guide.md" "guide of skill 1"
    if sk_state | grep -q '^oldsk-'; then fail "the old file rows are gone from the state" "$(sk_state)"; else pass; fi
    expect_no_out "and their retirement has nothing of yours to keep" "kept your"
    if sk_state | grep -q '^sk	'; then pass; else fail "the skill is recorded" "$(sk_state)"; fi

    # The same move with one old file edited: the folder is the person's now, so it stays.
    sk_clean
    write_skill_catalog 1.0 3.0 0
    tl install skb -y
    printf 'my notes\n' >> "$sk_claude/SKILL.md"
    write_skill_catalog 1.0 3.0 1
    tl upgrade --offline -y
    expect_status "the update succeeds with an edited old file" 0
    expect_out "it leaves the folder alone and says so" "left $sk_claude alone"
    if [ -L "$sk_claude" ]; then fail "no link replaces the folder"; else pass; fi
    if grep -q 'my notes' "$sk_claude/SKILL.md"; then pass; else fail "your edit is kept"; fi
    expect_out "the edited file's retirement keeps it" "kept your SKILL.md"
    expect_no_file "the unchanged old file is retired" "$sk_claude/scripts/run.sh"
    expect_file "and the skill is in place all the same" "$sk_dir/SKILL.md"

    # Tarballs that are not one folder named like the item are refused, with nothing put in place.
    sk_clean
    write_skill_catalog 1.0 3.0 0
    tl install skwrong -y
    if [ "$ST" != 0 ]; then pass; else fail "a skill whose folder has another name is refused"; fi
    expect_out "and says why" "does not hold one skwrong folder"
    expect_no_file "nothing is put in place" "$TESTHOME/.agents/skills/skwrong"
    expect_no_file "no unpack directory is left" "$TESTHOME/.agents/skills/skwrong.new"
    if [ -L "$TESTHOME/.claude/skills/skwrong" ]; then fail "and no link is made"; else pass; fi
    tl install skduo -y
    if [ "$ST" != 0 ]; then pass; else fail "a skill with two folders on top is refused"; fi
    expect_no_file "and nothing is put in place" "$TESTHOME/.agents/skills/skduo"
    if sk_state | grep -q '^sk[a-z]*	'; then fail "neither is recorded" "$(sk_state)"; else pass; fi

    # x86_64: its own asset name, as a binary's.
    : > "$ROOT/curl.log"
    ARCH_KNOB=x86_64
    tl install sk -y
    expect_status "the x86_64 build of a skill installs" 0
    if grep -q "file://$FX/rel/3.0/sk-x86_64" "$ROOT/curl.log"; then pass; else fail "binaries:sk@3.0 resolved to <releases>/3.0/sk-x86_64 on x86_64" "$(cat "$ROOT/curl.log")"; fi
    expect_file "and the x86_64 tarball is the one unpacked" "$sk_dir/x86.md"
    ARCH_KNOB=x86_64
    tl list --tsv
    expect_no_out "one without an x86_64 build is not offered there" $'^skwrong\t'
    ARCH_KNOB=x86_64
    tl remove sk -y
    sk_clean
    rm -rf "$TESTHOME/.local"
    mv "$ROOT/saved-local" "$TESTHOME/.local"

    # --- keeping tlstore itself current, with the store program that pairs with it ---
    if [ "$HAVE_MINISIGN" = 1 ]; then
        store="$TPREFIX/libexec/termux-launcher/tlstore"
        ui="$store/tlstore-ui"
        # Fixture releases, each laid out the way releases/latest/download is:
        # a newer script naming its UI's digests, the same version again, a
        # script nudged after signing, a newer script whose UI asset is not the
        # one it names, and a newer script with no UI asset at all.
        for d in new same bad badui noui; do mkdir -p "$FX/release-$d"; done
        printf '#!/bin/sh\necho the new ui\n' > "$FX/release-new/tlstore-ui-arm64-v8a"
        printf '#!/bin/sh\necho the new x86 ui\n' > "$FX/release-new/tlstore-ui-x86_64"
        # An update that takes it runs it in its own place, through its
        # shebang: /system/bin/sh on a phone, the shell under test here. It
        # says so when it is that run, so the test can see who planned.
        su_shell="$(command -v "${SHCMD[0]}") ${SHCMD[*]:1}"
        sed -e "1s|.*|#!${su_shell% }|" \
            -e 's/^TLSTORE_VERSION=.*/TLSTORE_VERSION=9.9\n[ -z "${TLSTORE_UPDATED_FROM:-}" ] || echo "the newer tlstore plans this, after $TLSTORE_UPDATED_FROM: $*"/' \
            "$TLSTORE" > "$FX/release-new/tlstore"
        printf '# the newer one\n' >> "$FX/release-new/tlstore"
        bash "$repo/scripts/embed-ui-digests.sh" "$FX/release-new" >/dev/null
        cp "$TLSTORE" "$FX/release-same/tlstore"
        cp "$FX/release-new/tlstore" "$FX/release-bad/tlstore"
        cp "$FX/release-new/tlstore" "$FX/release-badui/tlstore"
        cp "$FX/release-new/tlstore" "$FX/release-noui/tlstore"
        printf '#!/bin/sh\necho not the ui that was named\n' > "$FX/release-badui/tlstore-ui-arm64-v8a"
        for d in new same bad badui noui; do
            minisign -S -s "$ROOT/key.sec" -x "$FX/release-$d/tlstore.minisig" \
                -m "$FX/release-$d/tlstore" >/dev/null 2>&1
        done
        printf '# nudged after signing\n' >> "$FX/release-bad/tlstore"
        new_ui_digest="$(sha "$FX/release-new/tlstore-ui-arm64-v8a")"

        # The launcher's install: the script, a UI it wrote, and its marker.
        su_reset() {
            cp "$TLSTORE" "$TPREFIX/bin/tlstore"
            printf '#!/bin/sh\necho the old ui\n' > "$ui"
            chmod 755 "$ui"
            touch "$store/.installed"
            rm -f "$store/.standalone" "$store/.tlstore-ui-sha256"
        }
        su_untouched() {
            if grep -q "^# the newer one" "$TPREFIX/bin/tlstore"; then fail "$1: the old tlstore stays"; else pass; fi
            expect_content "$1: the old store program stays" "$ui" "$(printf '#!/bin/sh\necho the old ui')"
            expect_no_file "$1: no UI record is written" "$store/.tlstore-ui-sha256"
        }

        # --- channel_fetch self, called directly, once per outcome ---
        RELEASE_KNOB="file://$FX/release-new"
        ch_fetch self
        expect_out "channel_fetch self: a newer signed tlstore returns 0" "^rc=0$"
        expect_out "channel_fetch self: and is newer" "^outcome=newer$"
        expect_out "channel_fetch self: with no reason" "^reason=$"
        expect_out "channel_fetch self: and its version" "^version=9.9$"
        expect_out "channel_fetch self: the verified script waits in the cache" "^left=tlstore.new$"
        expect_out "channel_fetch self: the answer is kept" "^self${T}newer${T}[0-9-]*T[0-9:]*Z${T}-$"
        expect_out "channel_fetch self: beside the item list's" "^catalog${T}"

        RELEASE_KNOB="file://$FX/release-same"
        ch_fetch self
        expect_out "channel_fetch self: the same version returns 1" "^rc=1$"
        expect_out "channel_fetch self: and is current" "^outcome=current$"
        expect_no_out "channel_fetch self: and leaves nothing" "^left="

        ch_fetch self
        expect_out "channel_fetch self: no release returns 1" "^rc=1$"
        expect_out "channel_fetch self: and is offline" "^outcome=offline$"
        expect_out "channel_fetch self: and says so" "^reason=the release could not be reached$"

        RELEASE_KNOB="file://$FX/release-bad"
        ch_fetch self
        expect_out "channel_fetch self: a broken signature returns 1" "^rc=1$"
        expect_out "channel_fetch self: and is refused" "^outcome=refused$"
        expect_out "channel_fetch self: as not signed" "^reason=the tlstore that was offered is not signed by the launcher$"
        expect_no_out "channel_fetch self: a refused script is not kept" "^left="

        mv "$PUB" "$PUB.away"
        RELEASE_KNOB="file://$FX/release-new"
        ch_fetch self
        mv "$PUB.away" "$PUB"
        expect_out "channel_fetch self: no trusted key cannot verify" "^outcome=cannot-verify$"
        expect_out "channel_fetch self: and names the fix" "^reason=the trusted key is missing — reopen the app to put it back$"
        expect_no_out "channel_fetch self: nothing unchecked is left" "^left="

        RUNPATH_SAVED="$RUNPATH"; RUNPATH="$NOMINI_PATH"
        RELEASE_KNOB="file://$FX/release-new"
        ch_fetch self
        RUNPATH="$RUNPATH_SAVED"
        expect_out "channel_fetch self: no minisign returns 1" "^rc=1$"
        expect_out "channel_fetch self: and cannot verify" "^outcome=cannot-verify$"
        expect_out "channel_fetch self: and names the fix" "^reason=minisign is not installed (pkg install minisign)$"
        expect_out "channel_fetch self: and the kept answer says so" "^self${T}cannot-verify${T}[^${T}]*${T}minisign is not installed (pkg install minisign)$"

        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"
        tl upgrade -y
        expect_status "upgrade inside the launcher" 0
        expect_out "it says which version is in place now" "tlstore is now version 9.9"
        if grep -q "^# the newer one" "$TPREFIX/bin/tlstore"; then pass; else fail "the newer tlstore replaced the app's copy"; fi
        expect_content "the store program moved with it" "$ui" "$(printf '#!/bin/sh\necho the new ui')"
        if [ -x "$ui" ]; then pass; else fail "the new store program is executable"; fi
        expect_content "the launcher's record of the UI names the new one" "$store/.tlstore-ui-sha256" "$new_ui_digest"
        expect_no_file "no staging file is left beside the script" "$TPREFIX/bin/tlstore.new"
        expect_no_file "no staging file is left beside the UI" "$ui.new"

        # Revision 16: a plain upgrade takes the newer tlstore before it plans
        # anything, then runs it in its own place with the same arguments,
        # as upgrade (Revision 19).
        su_cur="$(sed -n 's/^TLSTORE_VERSION=//p' "$TLSTORE" | head -1)"
        expect_out "the newer tlstore plans the items, with the same arguments" "^the newer tlstore plans this, after $su_cur: upgrade -y$"
        if [ "$(printf '%s\n' "$OUT" | grep -c 'tlstore is now version')" = 1 ]; then pass; else fail "and it never offers itself again"; fi

        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"; TTY_KNOB=1; STDIN_TEXT=$'n\nn\n'
        tl -y update --configs
        expect_status "-y before update --configs, which is upgrade --configs" 0
        expect_out "the restart keeps the arguments, as upgrade" "^the newer tlstore plans this, after $su_cur: upgrade --configs$"
        expect_no_out "and the -y: nothing is asked" "Update now"

        su_reset
        UI_KNOB="$ui"; TTY_KNOB=1; STDIN_TEXT=$'y\ny\n'
        tl upgrade
        expect_status "upgrade with no release to reach" 0
        expect_no_out "carries on with this tlstore" "the newer tlstore plans this"
        expect_no_out "and asks nothing about itself" "Update now"
        su_untouched "upgrade, no release"

        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"; TTY_KNOB=1; STDIN_TEXT=$'y\ny\n'; FROM_KNOB="$su_cur"
        tl upgrade
        expect_status "the run a restart hands over to" 0
        expect_no_out "never offers a newer tlstore again" "Update now"
        expect_no_out "nor says one is there" "is available"
        su_untouched "upgrade after a restart"

        # An engine from before the split hands its run over as `update`.
        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"; TTY_KNOB=1; STDIN_TEXT=$'y\ny\n'; FROM_KNOB="0.17"
        tl update
        expect_status "an update a pre-split engine handed over" 0
        expect_no_out "never offers a newer tlstore again" "Update now"
        expect_no_out "nor names one" "is out"
        su_untouched "update after a pre-split restart"

        # A plain update names the newer tlstore, and takes nothing.
        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"; TTY_KNOB=1; STDIN_TEXT=$'y\ny\n'
        tl update
        expect_status "update with a newer tlstore out" 0
        expect_out "names it, and what installs it" "^tlstore 9.9 is out: tlstore upgrade installs it$"
        expect_no_out "and asks nothing" "Update now"
        expect_no_out "and takes nothing" "tlstore is now version"
        su_untouched "update, a newer tlstore"
        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"
        tl update -y
        expect_status "update -y with a newer tlstore out" 0
        expect_out "names it too" "^tlstore 9.9 is out: tlstore upgrade installs it$"
        expect_no_out "-y takes nothing either" "tlstore is now version"
        su_untouched "update -y, a newer tlstore"
        su_reset
        RELEASE_KNOB="file://$FX/release-same"; UI_KNOB="$ui"
        tl update
        expect_status "update with the same tlstore out" 0
        expect_no_out "names nothing" "is out"
        su_reset
        RELEASE_KNOB="file://$FX/release-bad"; UI_KNOB="$ui"
        tl update
        expect_status "update with a tlstore the signature does not cover exits 1" 1
        expect_out "and says it was refused" "not signed by the launcher"
        expect_no_out "and names nothing" "is out"
        su_untouched "update, bad signature"

        # The paths tlstore-ui reads keep what they did: nothing up front.
        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"; TTY_KNOB=1; STDIN_TEXT=$'y\ny\n'
        tl update --check
        expect_no_out "update --check never offers it" "Update now"
        su_untouched "update --check, someone there"

        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"
        tl_stdout upgrade --progress
        expect_no_out "upgrade --progress never offers it" "Update now"
        expect_no_out "nor says one is there" "is available"
        su_untouched "upgrade --progress"

        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"; TTY_KNOB=1; STDIN_TEXT=$'n\nn\n'
        tl upgrade --tsv
        if printf '%s\n' "$OUT" | tail -1 | grep -q "Update now"; then pass; else fail "upgrade --tsv still asks, at the end" "$OUT"; fi
        if [ "$(printf '%s\n' "$OUT" | grep -c 'Update now')" = 1 ]; then pass; else fail "and only there"; fi
        expect_no_out "and never restarts" "the newer tlstore plans this"
        su_untouched "upgrade --tsv"

        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"; TTY_KNOB=1; STDIN_TEXT=$'n\nn\n'
        tl update --tsv
        expect_no_out "update --tsv is a list: it never asks" "Update now"
        expect_no_out "nor names it among its rows" "is out"
        su_untouched "update --tsv"

        # update --check is the refresh tlstore-ui runs in the background: it
        # must never swap the files under a running UI (self-update --progress
        # does that in plain view).
        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"
        tl update --check
        expect_status "update --check, the UI's background refresh" 0
        expect_no_out "no longer updates tlstore itself" "tlstore is now version"
        expect_no_out "nor looks for one" "is out"
        su_untouched "update --check"

        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"
        tl_stdout update --check --tsv
        expect_no_out "nor under --tsv" "tlstore is now version"
        su_untouched "update --check --tsv"

        cur_ver_q="$(sed -n 's/^TLSTORE_VERSION=//p' "$TLSTORE" | head -1)"
        # upgrade asks before taking a newer tlstore: yes (or just Enter), no,
        # never; -y and nobody-to-ask are covered above and below.
        su_quiet="$TESTHOME/.local/share/tlstore/self-update-quiet"
        rm -f "$su_quiet"
        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"; TTY_KNOB=1; STDIN_TEXT=$'n\ny\n'
        tl upgrade
        expect_status "upgrade, answered no" 0
        expect_out "asks first" "tlstore 9.9 is available; you have $cur_ver_q. Update now"
        expect_no_out "does not update" "tlstore is now version"
        expect_no_out "carries on with this tlstore" "the newer tlstore plans this"
        if [ "$(printf '%s\n' "$OUT" | grep -c 'Update now')" = 1 ]; then pass; else fail "and does not ask again at the end"; fi
        su_untouched "upgrade, answered no"
        expect_no_file "no is not remembered" "$su_quiet"

        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"; TTY_KNOB=1; STDIN_TEXT=$'\ny\n'
        tl upgrade
        expect_status "upgrade, answered with Enter" 0
        expect_out "Enter means yes" "tlstore is now version 9.9"
        if grep -q "^# the newer one" "$TPREFIX/bin/tlstore"; then pass; else fail "Enter updates tlstore"; fi

        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"; TTY_KNOB=1; STDIN_TEXT=$'never\ny\n'
        tl upgrade
        expect_status "upgrade, answered never" 0
        expect_out "says how to get it later" "tlstore self-update still gets it"
        expect_file "never is remembered" "$su_quiet"
        su_untouched "upgrade, answered never"

        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"; TTY_KNOB=1; STDIN_TEXT=$'y\ny\n'
        tl upgrade
        expect_status "upgrade after never" 0
        expect_no_out "no question any more" "Update now"
        expect_no_out "and no update" "tlstore is now version"
        su_untouched "upgrade after never"
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"
        tl update
        expect_status "update after never" 0
        expect_no_out "names no newer tlstore either" "is out"

        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"
        tl self-update
        expect_status "self-update after never" 0
        expect_out "still updates" "tlstore is now version 9.9"
        expect_no_file "and asks again from then on" "$su_quiet"

        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"
        tl upgrade
        expect_status "upgrade, nobody to ask" 0
        expect_out "says it is there" "tlstore 9.9 is available. Run tlstore self-update to get it."
        expect_no_out "and asks nothing" "Update now"
        su_untouched "upgrade, nobody to ask"

        # --- self-update --check --tsv: the first thing tlstore-ui asks ---
        cur_ver="$(sed -n 's/^TLSTORE_VERSION=//p' "$TLSTORE" | head -1)"
        su_cache="$TESTHOME/.cache/tlstore"
        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"
        tl_stdout self-update --check --tsv
        expect_status "self-update --check --tsv, a newer release" 0
        expect_out "one self line: installed, latest, available, outcome, reason" $'^self\t'"$cur_ver"$'\t9.9\t1\tnewer\t-$'
        expect_file "the verified script waits in the cache for the install" "$su_cache/tlstore.new"
        expect_file "with its signature" "$su_cache/tlstore.new.minisig"
        su_untouched "the check alone"

        RELEASE_KNOB="file://$FX/release-same"; UI_KNOB="$ui"
        tl_stdout self-update --check --tsv
        expect_status "self-update --check --tsv, the same version" 0
        expect_out "names it, not available, current" $'^self\t'"$cur_ver"$'\t'"$cur_ver"$'\t0\tcurrent\t-$'
        expect_no_file "and keeps nothing in the cache" "$su_cache/tlstore.new"

        UI_KNOB="$ui"
        tl_stdout self-update --check --tsv
        expect_status "self-update --check --tsv, offline" 0
        expect_out "no version, not available, offline and why" $'^self\t'"$cur_ver"$'\t-\t0\toffline\tthe release could not be reached$'
        tl_stdout snapshot --tsv
        expect_out "the snapshot carries the self channel the check just found" $'^channel\tself\toffline\tthe release could not be reached$'
        UI_KNOB="$ui"
        tl self-update --check
        expect_status "self-update --check, offline" 0
        expect_out "says it could not check, and why" "^Could not check for a newer tlstore: the release could not be reached\.$"
        expect_no_out "and never that it is up to date" "up to date"
        RELEASE_KNOB="file://$FX/release-same"; UI_KNOB="$ui"
        tl self-update --check
        expect_out "self-update --check, the same version, is up to date" "^tlstore is up to date\.$"
        RUNPATH_SAVED="$RUNPATH"; RUNPATH="$NOMINI_PATH"
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"
        tl self-update --check
        expect_out "self-update --check without minisign says why" "^Could not check for a newer tlstore: minisign is not installed (pkg install minisign)\.$"
        expect_no_out "and not that it is up to date" "up to date"
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"
        tl_stdout self-update --check --tsv
        expect_out "self-update --check --tsv without minisign cannot verify" $'^self\t'"$cur_ver"$'\t-\t0\tcannot-verify\tminisign is not installed (pkg install minisign)$'
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"
        tl self-update
        expect_status "self-update without minisign exits 1" 1
        expect_out "and says why" "^Could not check for a newer tlstore: minisign is not installed (pkg install minisign)\.$"
        su_untouched "self-update, no minisign"
        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"
        tl_stdout self-update --progress
        expect_status "without minisign the --progress self-update fails" 1
        expect_out "with the real reason on the done line" $'^done\ttlstore\tfailed\tminisign is not installed (pkg install minisign)$'
        su_untouched "--progress, no minisign"
        RUNPATH="$RUNPATH_SAVED"

        RELEASE_KNOB="file://$FX/release-bad"; UI_KNOB="$ui"
        tl_stdout self-update --check --tsv
        expect_status "self-update --check --tsv, a bad signature" 0
        expect_out "no version, not available, refused and why" $'^self\t'"$cur_ver"$'\t-\t0\trefused\tthe tlstore that was offered is not signed by the launcher$'
        expect_no_file "a refused script is not kept" "$su_cache/tlstore.new"
        su_untouched "the check, bad signature"

        # --- self-update --progress: the stream the Installing screen reads ---
        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"
        tl_stdout self-update --check --tsv
        : > "$ROOT/curl.log"
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"
        tl_stdout self-update --progress
        expect_status "self-update --progress after the check" 0
        expect_out "the item is tlstore, fetched first" $'^step\ttlstore\t[0-9]*\tfetched$'
        expect_out "signature checked" $'^step\ttlstore\t85\tsignature checked$'
        expect_out "putting files in place" $'^step\ttlstore\t92\tputting files in place$'
        expect_out "ready" $'^step\ttlstore\t100\tready$'
        expect_out "the done line names the version" $'^done\ttlstore\tok\tupdated to 9.9$'
        got=$(printf '%s\n' "$OUT" | awk -F '\t' '$1 == "step" && $2 == "tlstore" { print $3 }' | tr '\n' ' ')
        if printf '%s\n' "$got" | tr ' ' '\n' | awk 'NF && $1 + 0 <= last { bad = 1 } NF { last = $1 + 0 } END { exit bad }'; then
            pass
        else
            fail "self-update step percentages only ever grow" "$got"
        fi
        case "$got" in
            *" 80 85 92 100 ") pass ;;
            *) fail "the store program's download fills the bar to 80, then the checks and the placing" "$got" ;;
        esac
        if grep -q "release-new/tlstore.minisig" "$ROOT/curl.log"; then fail "the script the check verified is not fetched again" "$(cat "$ROOT/curl.log")"; else pass; fi
        if grep -q "release-new/tlstore-ui-arm64-v8a" "$ROOT/curl.log"; then pass; else fail "the store program is fetched" "$(cat "$ROOT/curl.log")"; fi
        expect_no_out "stdout carries no narration" "tlstore is now version"
        if grep -q "^# the newer one" "$TPREFIX/bin/tlstore"; then pass; else fail "the newer tlstore is in place"; fi
        expect_content "the store program moved with it" "$ui" "$(printf '#!/bin/sh\necho the new ui')"
        if [ -x "$ui" ]; then pass; else fail "the new store program is executable"; fi
        expect_content "the launcher's record of the UI names the new one" "$store/.tlstore-ui-sha256" "$new_ui_digest"
        expect_no_file "nothing is left in the cache" "$su_cache/tlstore.new"
        expect_no_file "no staging file is left beside the script" "$TPREFIX/bin/tlstore.new"
        expect_no_file "no staging file is left beside the UI" "$ui.new"

        su_reset
        RELEASE_KNOB="file://$FX/release-badui"; UI_KNOB="$ui"
        tl_stdout self-update --progress
        expect_status "a tampered store program fails the --progress self-update" 1
        expect_out "with a done/failed line" $'^done\ttlstore\tfailed\tthe store program that was offered does not match'
        expect_no_out "and never claims to be ready" $'^step\ttlstore\t100\tready$'
        su_untouched "--progress, tampered UI"
        expect_no_file "the refused program is not kept" "$su_cache/tlstore-ui.new"
        expect_no_file "nor the script" "$su_cache/tlstore.new"

        su_reset
        UI_KNOB="$ui"
        tl_stdout self-update --progress
        expect_status "offline, the --progress self-update fails" 1
        expect_out "and says why on the stream" $'^done\ttlstore\tfailed\tthe release could not be reached$'
        su_untouched "--progress, offline"

        su_reset
        RELEASE_KNOB="file://$FX/release-same"; UI_KNOB="$ui"
        tl upgrade -y
        expect_no_out "the same version is not installed again" "tlstore is now version"
        su_untouched "same version"

        su_reset
        RELEASE_KNOB="file://$FX/release-bad"; UI_KNOB="$ui"
        tl upgrade -y
        expect_out "a tlstore whose signature does not cover it is refused" "not signed by the launcher"
        expect_status "and the upgrade exits 1" 1
        su_untouched "bad signature"

        su_reset
        RELEASE_KNOB="file://$FX/release-bad"; UI_KNOB="$ui"
        tl self-update
        expect_status "self-update exits 1 when the release is refused" 1
        su_untouched "bad signature, self-update"

        su_reset
        RELEASE_KNOB="file://$FX/release-same"; UI_KNOB="$ui"
        tl self-update
        expect_status "self-update exits 0 when already current" 0
        expect_out "and says so" "^tlstore is up to date\.$"
        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"
        tl self-update
        expect_status "self-update exits 0 when it updated" 0
        su_reset
        UI_KNOB="$ui"
        tl self-update
        expect_status "self-update exits 1 when it could not check" 1
        expect_out "and says why" "^Could not check for a newer tlstore: the release could not be reached\.$"
        expect_no_out "never that it is up to date" "up to date"

        su_reset
        RELEASE_KNOB="file://$FX/release-badui"; UI_KNOB="$ui"
        tl upgrade -y
        expect_status "a tampered store program fails the upgrade" 1
        expect_out "it is refused by the digest the signed script names" "does not match what tlstore 9.9 expects"
        expect_no_out "and nothing claims to be updated" "tlstore is now version"
        su_untouched "tampered UI"

        su_reset
        RELEASE_KNOB="file://$FX/release-noui"; UI_KNOB="$ui"
        tl upgrade -y
        expect_out "a release without the store program is refused" "could not download the store program"
        su_untouched "missing UI"

        su_reset
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"
        tl upgrade -y --offline
        expect_no_out "offline, tlstore leaves itself alone" "tlstore is now version"
        su_untouched "offline"

        # The hand-off from a phone's pre-split engine (0.20): its `update -y`
        # takes this engine (release-new is this source at 9.9) and runs it as
        # `update -y` with TLSTORE_UPDATED_FROM=0.20 — which has to upgrade the
        # items in that same run, or the phone's first update after the split
        # would quietly install nothing.
        su_old="$ROOT/tlstore-0.20"
        su_old_ok=0
        for su_c in $(git -C "$repo" log --format=%H -G '^TLSTORE_VERSION=0\.20$' -- engine/tlstore 2>/dev/null); do
            if git -C "$repo" show "$su_c:engine/tlstore" > "$su_old" 2>/dev/null &&
                grep -qx 'TLSTORE_VERSION=0.20' "$su_old"; then
                su_old_ok=1
                break
            fi
        done
        if [ "$su_old_ok" = 1 ]; then
            su_reset
            tl install fakebin hello -y
            cp "$su_old" "$TPREFIX/bin/tlstore"
            su_cat="$TESTHOME/.local/share/tlstore/catalog.tsv"
            write_catalog "$su_cat" 2026090680 3 fakebin-3
            RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ui"
            TLSTORE_SAVED="$TLSTORE"; TLSTORE="$su_old"
            tl update -y
            TLSTORE="$TLSTORE_SAVED"
            expect_status "a 0.20 update -y that takes the split engine" 0
            expect_out "the 0.20 engine took the newer tlstore" "tlstore is now version 9.9"
            expect_out "and handed it update -y, from 0.20" "^the newer tlstore plans this, after 0.20: update -y$"
            OUT="$("$TESTHOME/.local/bin/fakebin" 2>&1)"
            expect_out "which upgraded the items in the same run" "fakebin 3"
            write_catalog "$su_cat" 2026090603 2 fakebin-2
            tl upgrade fakebin hello -y --offline
        else
            skip "the hand-off from a 0.20 engine" "no commit with TLSTORE_VERSION=0.20 in this checkout's history"
        fi

        # A hand-installed tlstore on plain Termux: no store program to pair.
        su_reset
        rm -f "$ui" "$store/.installed"
        printf 'file://%s\n' "$FX" > "$store/.standalone"
        RELEASE_KNOB="file://$FX/release-new"; UI_KNOB="$ROOT/no-such-tlstore-ui"
        tl upgrade -y
        expect_out "a standalone tlstore updates itself" "tlstore is now version 9.9"
        if grep -q "^# the newer one" "$TPREFIX/bin/tlstore"; then pass; else fail "the newer tlstore replaced the hand-installed one"; fi
        expect_no_file "no store program is put down where none was" "$ROOT/no-such-tlstore-ui"
        rm -f "$store/.installed" "$store/.standalone" "$store/.tlstore-ui-sha256" "$TPREFIX/bin/tlstore" "$ui"
    else
        skip "self-update tests" "minisign is not installed"
    fi

    # --- styled output (Revision 16): on a terminal only, the sixteen ANSI
    # colours only, a status line, one closing line per item and a summary ---
    E=$'\033'
    tl remove fakebin -y
    STYLE_KNOB=0
    tl install fakebin -y
    expect_status "an install with styling off" 0
    expect_no_out "plain output has no escape sequences" "$E"
    expect_out "and says what it always said" "^fetching fakebin$"
    tl remove fakebin -y
    STYLE_KNOB=1; ICONS_KNOB=plain
    tl install fakebin -y
    expect_status "a styled install" 0
    expect_out "the item's closing line, with its diamond and version" "◇${E}\[0m  ${E}\[34mfakebin${E}\[0m ${E}\[34m[0-9][0-9]*${E}\[0m$"
    expect_out "the run opens with the intro" "^${E}\[2m┌${E}\[0m  ${E}\[34mtlstore${E}\[0m install$"
    expect_out "the rail runs between the steps" "^${E}\[2m│${E}\[0m$"
    expect_out "the run ends with the outro and its summary" "^${E}\[2m└${E}\[0m  .*1 installed"
    expect_out "the active step wears the spinner" "[◒◐◓◑]${E}\[0m  .*fakebin"
    expect_out "the status line is rewritten in place" $'\r'"${E}\[K"
    sgr_bad=$(printf '%s' "$OUT" | grep -o "${E}\[[0-9;]*m" | sed "s/^${E}\[//; s/m\$//" | tr ';' '\n' | grep -vxE '0|1|2|3[0-7]|9[0-7]')
    if [ -z "$sgr_bad" ]; then pass; else fail "only the sixteen colours, bold and dim" "$sgr_bad"; fi
    expect_no_out "never 256 colours" "38;5"
    expect_no_out "nor true colour" "38;2"
    expect_no_out "the item's narration stays off the page" "^fetching fakebin$"
    tl remove fakebin -y
    # The old plain and nerd icons are gone from a styled run; the knob is ignored.
    STYLE_KNOB=1; ICONS_KNOB=nerd
    tl install fakebin -y
    expect_out "styled output draws clack's glyphs whatever TLSTORE_ICONS says" "◇"
    expect_no_out "and not the old tick" "✓"

    # The look of the other multi-step commands, and the questions on the rail.
    STYLE_KNOB=1
    tl update fakebin -y
    expect_out "update opens with the intro" "┌.*tlstore.* update"
    expect_out "and closes with the outro" "└"
    STYLE_KNOB=1
    tl remove fakebin -y
    expect_status "a styled remove" 0
    expect_out "remove opens with the intro" "┌.*tlstore.* remove"
    expect_out "its item line is a finished step" "◇.*fakebin.* removed"
    expect_out "and the outro counts it" "└.*1 removed"
    STYLE_KNOB=1; STDIN_TEXT=$'n\n'; TTY_KNOB=1
    tl install fakebin
    expect_out "a question waits on the rail with a diamond" "◆.*Go ahead\?"
    expect_out "declining is said as a step" "●.*Nothing was installed"
    tl_status=$ST
    STYLE_KNOB=1
    tl install no-such-item -y
    expect_out "an error takes a step on the rail" "■.*no-such-item"
    expect_no_out "and loses the tlstore: prefix" "tlstore: "
    expect_out "the run still closes" "└.*Failed"
    STYLE_KNOB=1
    tl install fakebin -n
    expect_out "a dry run lists on the rail" "│${E}\[0m  *fakebin"
    # Machine output never changes: --tsv has no intro or rail even when styled, and
    # --progress is the same stream with or without the style forced.
    STYLE_KNOB=1
    tl_stdout update --check --tsv
    expect_no_out "--tsv carries no rail" "[│┌└◇◆]"
    expect_no_out "nor colour" "$E"
    tl remove fakebin -y
    STYLE_KNOB=0
    tl_stdout install fakebin --progress
    prog_plain="$OUT"
    tl remove fakebin -y
    STYLE_KNOB=1
    tl_stdout install fakebin --progress
    if [ "$OUT" = "$prog_plain" ]; then pass; else fail "--progress is byte-identical styled or not" "$prog_plain
$OUT"; fi
    STYLE_KNOB=0
    tl remove fakebin -y
    expect_no_out "plain remove: no rail or glyphs" "[│┌└◇◆■●▲]"

    # A package manager on a styled terminal writes to a log, not the screen.
    pm_log="$TESTHOME/.cache/tlstore/last-update.log"
    pm_had=$(awk -F "$T" '$1 == "demo-pkg"' "$TESTHOME/.local/share/tlstore/installed.tsv")
    tl remove demo-pkg -y
    rm -f "$pm_log"
    STYLE_KNOB=1; ICONS_KNOB=plain
    tl install demo-pkg -y
    expect_status "a styled package install" 0
    expect_no_out "the package manager's lines stay off the screen" ":: Synchronizing"
    if grep -q '^:: Synchronizing package databases' "$pm_log" 2>/dev/null; then pass; else fail "they are in the log" "$(cat "$pm_log" 2>/dev/null)"; fi
    expect_out "the status line counts its packages" "Installing Termux packages · 1 of 1"
    tl remove demo-pkg -y
    touch "$ROOT/pacman-fails"
    STYLE_KNOB=1; ICONS_KNOB=plain
    tl install demo-pkg -y
    rm -f "$ROOT/pacman-fails"
    expect_status "a styled package install that fails" 1
    expect_out "shows the last lines it said" "error: target not found"
    expect_out "and where the rest is" "~/.cache/tlstore/last-update.log"
    expect_out "the item's closing line says why" "■.*demo-pkg.*: the package manager could not install demo-one, demo-two"
    if [ -n "$pm_had" ]; then tl install demo-pkg -y; else tl remove demo-pkg -y; fi

    # --- --progress: the machine stream tlstore-ui reads ---
    tl remove fakebin -y
    tl_stdout install fakebin --progress
    expect_status "a successful --progress install" 0
    expect_out "the plan's row comes first" $'^row\tfakebin\tinstall\tbinary\t[^\t]*\trequested\t'
    fb_row=$(printf '%s\n' "$OUT" | grep -n $'^row\tfakebin\t' | cut -d: -f1)
    fb_step=$(printf '%s\n' "$OUT" | grep -n $'^step\tfakebin\t' | head -1 | cut -d: -f1)
    if [ -n "$fb_row" ] && [ -n "$fb_step" ] && [ "$fb_row" -lt "$fb_step" ]; then pass; else fail "the row line precedes its steps" "$OUT"; fi
    expect_out "the fetched step" $'^step\tfakebin\t10\tfetched$'
    expect_out "the signature-checked step" $'^step\tfakebin\t60\tsignature checked$'
    expect_out "the putting-files step" $'^step\tfakebin\t90\tputting files in place$'
    expect_out "the ready step" $'^step\tfakebin\t100\tready$'
    expect_out "the done line, ok" $'^done\tfakebin\tok\tinstalled$'
    # The download reports its own share of the bar (curl's progress, up to 55),
    # and no step is reported twice or out of order.
    got=$(printf '%s\n' "$OUT" | awk -F '\t' '$1 == "step" && $2 == "fakebin" { print $3 }' | tr '\n' ' ')
    case "$got" in
        "10 "*"55 60 90 100 ") pass ;;
        *) fail "the download fills 10..55, then checksum, placing, ready" "$got" ;;
    esac
    if printf '%s\n' "$got" | tr ' ' '\n' | awk 'NF && $1 + 0 <= last { bad = 1 } NF { last = $1 + 0 } END { exit bad }'; then
        pass
    else
        fail "step percentages only ever grow" "$got"
    fi
    expect_no_out "stdout alone carries no human narration" "Installing:"
    expect_file "the item really is installed" "$TESTHOME/.local/bin/fakebin"

    # A package-manager item: what pacman prints becomes steps, and none of it
    # reaches stdout.
    tl remove demo-pkg -y
    tl_stdout install demo-pkg --progress
    expect_status "a --progress package install" 0
    got=$(printf '%s\n' "$OUT" | awk -F '\t' '$1 == "step" && $2 == "demo-pkg" { print $3 }' | tr '\n' ' ')
    case "$got" in
        "10 "[1-5][0-9]" "*"60 75 85 90 100 ") pass ;;
        *) fail "the package manager moves the bar: download, integrity, unpack, ready" "$got" ;;
    esac
    if printf '%s\n' "$got" | tr ' ' '\n' | awk 'NF && $1 + 0 <= last { bad = 1 } NF { last = $1 + 0 } END { exit bad }'; then
        pass
    else
        fail "package step percentages only ever grow" "$got"
    fi
    expect_out "the package done line, ok" $'^done\tdemo-pkg\tok\tinstalled$'
    expect_no_out "the package manager's own words stay off stdout" "checking package integrity"

    tl install badsum --progress
    expect_status "a failing --progress install still exits nonzero" 1
    expect_out "the done line, failed, with the real reason" $'^done\tbadsum\tfailed\tbadsum does not match what the list expects — nothing was installed$'
    expect_no_out "a failed item never claims to be ready" $'^step\tbadsum\t100\tready$'

    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090699 9 fakebin-3
    tl upgrade --progress --offline
    expect_status "a --progress update" 0
    expect_out "the update steps stream on stdout" $'^step\tfakebin\t10\tfetched$'
    expect_out "and finish ready" $'^step\tfakebin\t100\tready$'
    expect_out "the done line for an update" $'^done\tfakebin\tok\tupdated$'
    expect_no_out "self-update never runs inside a --progress stream" "tlstore is now version"

    printf 'the users own greeting\n' > "$TESTHOME/.config/hello.conf"
    forget_state
    tl install hello --progress
    expect_status "a --progress install that would touch a config file still succeeds" 0
    expect_content "the users config is kept, never replaced" \
        "$TESTHOME/.config/hello.conf" "the users own greeting"
    expect_out "the done line says it was kept" $'^done\thello\tok\tkept your hello.conf$'
    expect_no_out "no diff leaks onto stdout" "^---"
    expect_no_out "and no replace question either" "Replace your"

    tl remove hello --progress
    expect_status "a --progress remove" 0
    expect_out "the remove steps stream too" $'^step\thello\t30\tfetched$'
    expect_out "and finish ready" $'^step\thello\t100\tready$'
    expect_out "the done line for a remove" $'^done\thello\tok\tremoved$'

    # --- retiring an item: update takes it away once its row carries
    # retired=1, or leaves an edited copy alone; install refuses it outright ---
    forget_state
    rm -rf "$TESTHOME/.config/retiree"
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090700 9 fakebin-3
    tl install retiree retiree-pkg -y
    expect_status "installing the fixture that will be retired" 0
    expect_file "the file item landed" "$TESTHOME/.config/retiree/nested/retiree.conf"
    if grep -q demo-retiree "$ROOT/pkg.log"; then pass; else fail "the pkg fixture's package was asked for"; fi

    # (c) install refuses a retired item
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090701 9 fakebin-3 1
    tl install retiree -y
    expect_status "install of a retired item fails" 1
    expect_out "and says why" "retiree was retired"

    # (e) the machine output never offers a retired item as an update (it is
    # hidden: the UI could count it but not show it); the human check says it
    tl update --check --tsv --offline
    expect_status "update --check --tsv --offline" 0
    expect_no_out "no tsv line for the retired file item" $'^retiree\t'
    expect_no_out "nor for the retired pkg item" $'^retiree-pkg\t'
    tl update --check --offline
    expect_out "the human check says it will go" "retiree was retired; upgrade will remove it"

    # (a) update removes an unmodified retired file item, and the now-empty
    # directories it leaves behind; the pkg item just stops being tracked
    tl upgrade -y --offline
    expect_status "update retires the fixture" 0
    expect_out "the file item was retired and removed" "retiree was retired and removed"
    expect_out "the pkg item just stops being tracked" \
        "retiree-pkg is no longer tracked; the package itself stays installed"
    expect_no_file "the shipped file is gone" "$TESTHOME/.config/retiree/nested/retiree.conf"
    expect_no_file "its now-empty directory went with it" "$TESTHOME/.config/retiree/nested"
    expect_no_file "and its now-empty parent too, up to \$HOME" "$TESTHOME/.config/retiree"
    if grep -q "$(printf '^retiree\t')" "$TESTHOME/.local/share/tlstore/installed.tsv" 2>/dev/null; then
        fail "retiree's state should have been forgotten"
    else
        pass
    fi
    if grep -q "$(printf '^retiree-pkg\t')" "$TESTHOME/.local/share/tlstore/installed.tsv" 2>/dev/null; then
        fail "retiree-pkg's state should have been forgotten"
    else
        pass
    fi

    # (b) an edited copy is kept, never overwritten or deleted — only the
    # state entry is forgotten
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090702 9 fakebin-3
    tl install retiree -y
    expect_status "reinstalling the fixture" 0
    printf 'edited by the person, never touched again\n' > "$TESTHOME/.config/retiree/nested/retiree.conf"
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090703 9 fakebin-3 1
    tl upgrade -y --offline
    expect_status "update still succeeds on an edited copy" 0
    expect_out "it says the edited file was kept" "kept your retiree.conf — retiree was retired"
    expect_content "and the file itself is never touched" \
        "$TESTHOME/.config/retiree/nested/retiree.conf" "edited by the person, never touched again"
    if grep -q "$(printf '^retiree\t')" "$TESTHOME/.local/share/tlstore/installed.tsv" 2>/dev/null; then
        fail "retiree's state should still have been forgotten"
    else
        pass
    fi

    # (d) update --progress emits the same step/done lines a remove does, with
    # a done message of "retired"
    rm -rf "$TESTHOME/.config/retiree"
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090704 9 fakebin-3
    tl install retiree -y
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090705 9 fakebin-3 1
    tl_stdout upgrade --progress --offline
    expect_status "a --progress retirement" 0
    expect_out "the remove-shaped steps stream" $'^step\tretiree\t30\tfetched$'
    expect_out "and finish ready" $'^step\tretiree\t100\tready$'
    expect_out "the done line says retired" $'^done\tretiree\tok\tretired$'

    # (g) snapshot (what the store UI runs on every start, when the launcher
    # has just written a new catalog) retires it quietly: no update line, a
    # clean stdout, the file gone
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090706 9 fakebin-3
    tl install retiree -y
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090707 9 fakebin-3 1
    tl_stdout snapshot --tsv
    expect_status "snapshot with a retired item installed" 0
    expect_no_out "no update line for it" $'^update\tretiree\t'
    expect_no_out "and no narration on stdout" "was retired"
    expect_no_file "snapshot retired the file" "$TESTHOME/.config/retiree/nested/retiree.conf"

    # Back to the catalog the rest of the suite expects.
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090603 2 fakebin-2
    forget_state
    rm -rf "$TESTHOME/.config/retiree"

    # --- cancel: SIGTERM to the whole process group (what tlstore-ui sends
    # when the person backs out of a running --progress job) stops cleanly ---
    forget_state
    rm -rf "$TESTHOME/.config/hello.conf" "$TESTHOME/.local/bin"
    CANCEL_OUT="$ROOT/cancel.out"
    CANCEL_PART="$TESTHOME/.local/bin/.slow.part"
    : > "$CANCEL_OUT"
    set -m
    env -i \
        HOME="$TESTHOME" PATH="$RUNPATH" \
        TLSTORE_PREFIX="$TPREFIX" \
        TLSTORE_CATALOG_URL="$CATALOG_URL" \
        TLSTORE_NPM_REGISTRY="file://$FX/registry" \
        TLSTORE_ARCH=aarch64 \
        TLSTORE_PATCHELF=true \
        "${SHCMD[@]}" "$TLSTORE" install hello slow -y --progress > "$CANCEL_OUT" 2>/dev/null &
    CANCEL_PID=$!
    CANCEL_I=0
    while ! pgrep -f 'slow\.pipe' >/dev/null 2>&1 && [ "$CANCEL_I" -lt 100 ]; do
        sleep 0.05
        CANCEL_I=$((CANCEL_I + 1))
    done
    if pgrep -f 'slow\.pipe' >/dev/null 2>&1; then
        pass
    else
        fail "the slow item's download really started before the cancel was sent"
    fi
    kill -TERM -- -"$CANCEL_PID" 2>/dev/null
    wait "$CANCEL_PID" 2>/dev/null
    set +m
    CANCEL_TXT="$(cat "$CANCEL_OUT" 2>/dev/null)"
    if printf '%s' "$CANCEL_TXT" | grep -q "$(printf 'done\tslow\tfailed\tCancelled.')"; then
        pass
    else
        fail "the cancelled item gets a done/failed/Cancelled line" "$CANCEL_TXT"
    fi
    if [ -e "$CANCEL_PART" ] || ls -A "$TESTHOME/.local/bin" 2>/dev/null | grep -q slow; then
        fail "the half-written part file was left behind"
    else
        pass
    fi
    no_stage "the staged payloads are dropped on cancel"
    # Every payload is fetched before any row is applied (Revision 13), so a cancel during
    # slow's download lands before hello, fetched already, was put in place: nothing changed.
    if printf '%s' "$CANCEL_TXT" | grep -q "$(printf 'done\thello\t')"; then
        fail "a cancel in the fetch phase applies nothing, so hello has no done line" "$CANCEL_TXT"
    else
        pass
    fi
    expect_no_file "nor its file" "$TESTHOME/.config/hello.conf"
    tl list -i
    expect_no_out "the cancelled item was never recorded as installed" "slow"
    if grep -q "^row${T}slow${T}" "$JOURNAL" && ! grep -q "^done" "$JOURNAL"; then
        pass
    else
        fail "the journal is left behind, with nothing done in it" "$(tr '\n' '|' < "$JOURNAL" 2>/dev/null)"
    fi
    rm -f "$JOURNAL"
    forget_state
    rm -rf "$TESTHOME/.config/hello.conf" "$TESTHOME/.local/bin"

    # --- conflicts=: refused while the package that owns the same commands is installed ---
    touch "$ROOT/have-termux-api"
    tl install shimset -y
    expect_status "an item is refused while its conflicting package is installed" 1
    expect_out "the refusal names the package" "termux-api package"
    expect_out "and says how to get out of it" "pkg uninstall termux-api"
    expect_no_file "nothing of it was installed" "$TESTHOME/.config/shimpart.conf"
    expect_no_out "the plan was never shown" "Installing:"
    tl install shimset -y --progress
    expect_status "the refusal holds for --progress too" 1
    expect_no_file "and installs nothing then either" "$TESTHOME/.config/shimpart.conf"
    rm -f "$ROOT/have-termux-api"
    tl install shimset -y
    expect_status "the same item installs once the package is gone" 0
    expect_file "and puts its part in place" "$TESTHOME/.config/shimpart.conf"
    touch "$ROOT/have-termux-api"
    tl install shimset -y
    expect_status "an item that is already installed is not refused afterwards" 0
    expect_out "it just says so" "already installed"
    rm -f "$ROOT/have-termux-api"
    tl remove shimset -y
    expect_no_file "removing it takes the part away" "$TESTHOME/.config/shimpart.conf"

    # --- conflicts-app=api: refused only while the Termux:API companion app is installed ---
    # The package alone does not count: without the app its commands hang.
    touch "$ROOT/have-termux-api"
    tl install termux-api-shims -y
    expect_status "the package without the app does not refuse an app-conflicting item" 0
    expect_file "it installs" "$TESTHOME/.config/apipart.conf"
    tl remove termux-api-shims -y
    expect_no_file "and removes again" "$TESTHOME/.config/apipart.conf"
    rm -f "$ROOT/have-termux-api"
    mkdir -p "$ROOT/data/data/com.termux.api"
    tl install termux-api-shims -y
    expect_status "an item is refused while the Termux:API app is installed" 1
    expect_out "the refusal says the app already provides the commands" "Termux:API app is installed and already provides"
    expect_no_out "it gives no advice to uninstall a package" "pkg uninstall"
    expect_no_file "nothing of it was installed" "$TESTHOME/.config/apipart.conf"
    tl install termux-api-shims -y --progress
    expect_status "the refusal holds for --progress too" 1
    expect_no_file "and installs nothing then either" "$TESTHOME/.config/apipart.conf"
    rmdir "$ROOT/data/data/com.termux.api"
    API_ENV_KNOB=1.0
    tl install termux-api-shims -y
    expect_status "the launcher's TERMUX_API_APP__VERSION_NAME alone counts as installed" 1
    expect_no_file "and installs nothing" "$TESTHOME/.config/apipart.conf"
    API_ENV_KNOB=""
    tl install termux-api-shims -y
    expect_status "with neither signal it installs" 0
    expect_file "and puts its part in place" "$TESTHOME/.config/apipart.conf"
    tl doctor
    expect_no_out "doctor says nothing of shadowing while the app is absent" "Shadowing"
    mkdir -p "$ROOT/data/data/com.termux.api"
    tl doctor
    expect_out "doctor notes an installed item that stands in for a later-installed app" "Shadowing"
    rmdir "$ROOT/data/data/com.termux.api"
    tl remove termux-api-shims -y
    forget_state

    # --- the numbered picker (the only picker now; fzf is gone) ---
    rm -rf "$TESTHOME/.local/share/tlstore" "$TESTHOME/.config/hello.conf"
    CATALOG_URL="file://$FX/newer.tsv"
    STDIN_TEXT='a
n
1

'
    tl install -y
    expect_status "the picker" 0
    expect_out "the picker numbers the items" "\[ \]  1"
    expect_content "the picker installed exactly what was ticked" "$TESTHOME/.config/hello.conf" "greeting from the catalog"
    expect_no_file "the picker installed nothing else" "$TESTHOME/.local/bin/twin"
    STDIN_TEXT='

'
    tl install -y
    expect_status "picking nothing" 0
    expect_out "picking nothing installs nothing" "Nothing to install"

    # --- --dry-run: the plan, and nothing else ---
    # hello is installed here (the picker did it), so remove has something to
    # show; the rest is fresh.
    dry_state="$TESTHOME/.local/share/tlstore/installed.tsv"
    dry_before="$(cat "$dry_state" 2>/dev/null)"
    : > "$ROOT/pkg.log"
    tl install --dry-run fakebin kit
    expect_status "install --dry-run" 0
    expect_out "install --dry-run names the item" "fakebin"
    expect_out "install --dry-run names what a bundle brings" "demo-pkg"
    expect_out "install --dry-run says nothing was changed" "Nothing was changed"
    expect_content "install --dry-run writes no state" "$dry_state" "$dry_before"
    tl install -n claude-code
    expect_status "install -n" 0
    expect_out "install --dry-run lists the parts it requires" "musl-loader"
    expect_out "install --dry-run lists the build tools" "demo-build"
    expect_content "install -n writes no state either" "$dry_state" "$dry_before"
    tl install --dry-run; expect_status "install --dry-run with no name is a usage error" 2
    tl remove --dry-run hello
    expect_status "remove --dry-run" 0
    expect_out "remove --dry-run names the file that would go" "hello.conf"
    expect_file "remove --dry-run leaves the file" "$TESTHOME/.config/hello.conf"
    tl update --dry-run
    expect_status "update --dry-run" 0
    expect_content "the state file is untouched" "$dry_state" "$dry_before"
    if [ -s "$ROOT/pkg.log" ]; then fail "the package manager was not called" "log: $(cat "$ROOT/pkg.log")"; else pass; fi

    # --- rollback, hold and unhold ---
    # Self-contained: every item here is removed first and again at the end,
    # and --offline keeps update from refreshing the list or touching tlstore.
    T=$'\t'
    held_file="$TESTHOME/.local/share/tlstore/held"
    state_file="$TESTHOME/.local/share/tlstore/installed.tsv"
    # A second version of demo-droid at the registry: latest moves to it,
    # and the exact documents stay for the rollback to read.
    mkdir -p "$FX/droidsrc31"
    cp -R "$FX/droidsrc/package" "$FX/droidsrc31/"
    sed 's/demo-droid 3.0.0/demo-droid 3.1.0/' "$FX/droidsrc/package/bin/droid.bin" > "$FX/droidsrc31/package/bin/droid.bin"
    chmod +x "$FX/droidsrc31/package/bin/droid.bin"
    tar czf "$FX/demo-droid-3.1.0.tgz" -C "$FX/droidsrc31" package
    cp "$FX/registry/demo-droid/latest" "$FX/registry/demo-droid/3.0.0"
    printf '{"name":"demo-droid","version":"3.1.0","dist":{"tarball":"file://%s/demo-droid-3.1.0.tgz","integrity":"sha512-%s"}}\n' \
        "$FX" "$(sha512_b64 "$FX/demo-droid-3.1.0.tgz")" > "$FX/registry/demo-droid/3.1.0"

    PATCHELF_KNOB=false
    tl remove droid -y
    PATCHELF_KNOB=false
    tl install droid -y
    expect_status "rollback: droid installs" 0
    tl rollback droid -y
    expect_status "rollback of an item that never updated exits 1" 1
    expect_out "and says nothing is recorded" "no earlier version of droid is recorded"
    cp "$FX/registry/demo-droid/3.1.0" "$FX/registry/demo-droid/latest"
    PATCHELF_KNOB=false
    tl upgrade droid -y --offline
    expect_status "rollback: droid updates to the newer version" 0
    OUT="$("$TESTHOME/.local/bin/droid" 2>&1)"
    expect_out "the newer droid is in place" "demo-droid 3.1.0"
    tl rollback droid -n
    expect_status "rollback --dry-run" 0
    expect_out "it names the version it would install" "3.0.0"
    expect_out "and says nothing was changed" "Nothing was changed"
    OUT="$("$TESTHOME/.local/bin/droid" 2>&1)"
    expect_out "the dry run left the newer droid" "demo-droid 3.1.0"
    expect_no_file "the dry run holds nothing" "$held_file"
    PATCHELF_KNOB=false
    tl rollback droid -y
    expect_status "npm rollback" 0
    expect_out "it says the item is back and held" "droid is back at 3.0.0 and held; 'tlstore unhold droid' lets it update again"
    OUT="$("$TESTHOME/.local/bin/droid" 2>&1)"
    expect_out "the older droid is back" "demo-droid 3.0.0"
    expect_content "droid's installed version is the old one" "$TESTHOME/.local/lib/droid/version" "3.0.0"
    if grep -qx droid "$held_file"; then pass; else fail "the rolled-back item is held"; fi
    tl rollback droid -y
    expect_status "a second rollback exits 1" 1
    expect_out "and says nothing is recorded" "no earlier version of droid is recorded"
    tl list -i
    expect_out "list -i marks the held item" "droid.*(held)"
    tl info droid
    expect_out "info says it is held" "Held"
    tl list -i --tsv
    expect_no_out "list --tsv columns carry no held marker" "held"
    tl update --check --offline
    expect_out "update --check says a held item is held" "droid is held at 3.0.0; 'tlstore unhold droid' lets it update"
    PATCHELF_KNOB=false
    tl upgrade -y --offline
    expect_out "a plain upgrade skips the held item and says so" "droid is held at 3.0.0"
    OUT="$("$TESTHOME/.local/bin/droid" 2>&1)"
    expect_out "and it stays at the old version" "demo-droid 3.0.0"
    tl update --check --tsv --offline
    expect_no_out "update --check --tsv has no row for it" "^droid${T}"
    PATCHELF_KNOB=false
    tl upgrade droid -y --offline
    expect_status "naming a held item upgrades it" 0
    expect_out "and says the hold is let go" "droid was held; updating it lets go of the hold"
    OUT="$("$TESTHOME/.local/bin/droid" 2>&1)"
    expect_out "it is at the newer version again" "demo-droid 3.1.0"
    if grep -qx droid "$held_file" 2>/dev/null; then fail "the hold was released"; else pass; fi
    PATCHELF_KNOB=false
    tl rollback droid -y
    expect_out "the update recorded the old version for a new rollback" "droid is back at 3.0.0 and held"

    # hold and unhold
    tl unhold droid
    expect_status "unhold" 0
    if grep -qx droid "$held_file" 2>/dev/null; then fail "unhold lets go"; else pass; fi
    tl unhold droid
    expect_status "unhold of what is not held is fine" 0
    expect_out "and says so" "droid was not held"
    tl hold droid
    expect_status "hold" 0
    tl hold droid
    expect_status "holding twice is fine" 0
    if [ "$(grep -cx droid "$held_file")" = 1 ]; then pass; else fail "a name is held once"; fi
    tl hold nonesuch
    expect_status "hold of something not installed exits 1" 1
    expect_out "and says so" "nonesuch is not installed"
    tl hold; expect_status "hold needs a name" 2
    tl unhold; expect_status "unhold needs a name" 2
    tl hold -x droid; expect_status "hold takes no options" 2
    tl rollback; expect_status "rollback needs a name" 2
    tl rollback -x droid; expect_status "rollback rejects an unknown option" 2
    tl hold -h; expect_status "hold -h" 0; expect_out "hold -h has its page" "Usage: tlstore hold"
    tl unhold --help; expect_out "unhold --help has its page" "Usage: tlstore unhold"
    tl rollback -h; expect_out "rollback -h has its page" "Usage: tlstore .*rollback"
    tl help; expect_out "help lists rollback" "rollback <name>"
    expect_out "help lists hold" "hold <name"
    PATCHELF_KNOB=false
    tl remove droid -y
    if grep -qx droid "$held_file" 2>/dev/null; then fail "remove drops the hold"; else pass; fi
    cp "$FX/registry/demo-droid/3.0.0" "$FX/registry/demo-droid/latest"

    # A binary: its old file comes back from the recorded source and digest.
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090620 1 fakebin-1
    tl remove fakebin -y
    tl install fakebin -y
    OUT="$("$TESTHOME/.local/bin/fakebin" 2>&1)"
    expect_out "fakebin 1 is in place" "fakebin 1"
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090621 2 fakebin-2
    tl upgrade fakebin -y --offline
    OUT="$("$TESTHOME/.local/bin/fakebin" 2>&1)"
    expect_out "fakebin 2 is in place" "fakebin 2"
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090622 3 fakebin-3
    tl update --check --tsv --offline
    expect_out "a newer fakebin is offered" "^fakebin${T}2${T}3"
    tl hold fakebin
    tl update --check --tsv --offline
    expect_no_out "a held binary is not offered by update --check --tsv" "^fakebin${T}"
    tl_stdout snapshot --tsv
    expect_no_out "snapshot --tsv has no update line for a held item" "^update${T}fakebin${T}"
    expect_out "but still lists it" "^item${T}fakebin${T}installed"
    tl upgrade -y --offline
    expect_out "a plain upgrade says fakebin is held" "fakebin is held at 2"
    OUT="$("$TESTHOME/.local/bin/fakebin" 2>&1)"
    expect_out "and leaves it" "fakebin 2"
    tl unhold fakebin
    tl_stdout snapshot --tsv
    expect_out "unheld, snapshot offers the update again" "^update${T}fakebin${T}2${T}3"
    # A recorded digest that no longer matches stops the rollback and keeps what is here.
    cp "$state_file" "$ROOT/installed.good"
    awk -F "$T" -v OFS="$T" '$1 == "fakebin" { $10 = "0000000000000000000000000000000000000000000000000000000000000000" } { print }' \
        "$ROOT/installed.good" > "$state_file"
    tl rollback fakebin -y
    expect_status "a rollback whose digest does not match fails" 1
    OUT="$("$TESTHOME/.local/bin/fakebin" 2>&1)"
    expect_out "and the file that was there stays" "fakebin 2"
    cp "$ROOT/installed.good" "$state_file"
    tl rollback fakebin -n
    expect_out "a binary dry run names its source" "fakebin-1"
    tl rollback fakebin -y
    expect_status "binary rollback" 0
    expect_out "and held" "fakebin is back at 1 and held"
    OUT="$("$TESTHOME/.local/bin/fakebin" 2>&1)"
    expect_out "the old file is back" "fakebin 1"
    tl rollback fakebin -y
    expect_out "one step only" "no earlier version of fakebin is recorded"

    # A row from before the new columns: five of them.
    tl remove fakebin -y
    printf 'fakebin\tbinary\t1\t20200101-000000\t%s\n' "$TESTHOME/.local/bin/fakebin" >> "$state_file"
    printf '#!/bin/sh\necho fakebin 1\n' > "$TESTHOME/.local/bin/fakebin"
    chmod 755 "$TESTHOME/.local/bin/fakebin"
    tl list -i
    expect_out "a five-column row still lists" "fakebin"
    tl rollback fakebin -y
    expect_status "rollback of a five-column row exits 1" 1
    expect_out "and says nothing is recorded" "no earlier version of fakebin is recorded"
    tl upgrade fakebin -y --offline
    expect_status "a five-column row still updates" 0
    OUT="$("$TESTHOME/.local/bin/fakebin" 2>&1)"
    expect_out "to the list's version" "fakebin 3"
    tl rollback fakebin -y
    expect_out "and the update has nothing earlier to offer back" "no earlier version of fakebin is recorded"
    tl remove fakebin -y
    expect_status "and it removes" 0
    expect_no_file "with its file" "$TESTHOME/.local/bin/fakebin"

    # Kinds that cannot go back.
    tl install demo-pkg -y
    tl rollback demo-pkg -y
    expect_status "pkg rollback exits 1" 1
    expect_out "and says why" "package"
    tl remove demo-pkg -y
    tl rollback nonesuch -y
    expect_status "rollback of something not installed exits 1" 1
    expect_out "and says so" "nonesuch is not installed"
    write_catalog "$TESTHOME/.local/share/tlstore/catalog.tsv" 2026090603 2 fakebin-2

    # --- Revision 19: update lists, upgrade installs, install refreshes first ---
    # Self-contained: nothing installed to start with, a list written by hand
    # (its serial ahead of every fixture's), and the release out of reach
    # unless a test points the refresh somewhere.
    T=$'\t'
    forget_state
    rm -rf "$TESTHOME/.local/bin" "$TESTHOME/.config/hello.conf" "$TESTHOME/.local/share/tlstore/held"
    sp_cat="$TESTHOME/.local/share/tlstore/catalog.tsv"
    sp_ver() { awk -F "$T" -v n="$1" '$1 == n { print $3 }' "$PSTATE"; }
    sp_fb() { "$TESTHOME/.local/bin/fakebin" 2>&1; }
    write_catalog "$sp_cat" 2026090680 1 fakebin-1
    CATALOG_URL="file://$FX/no-such.tsv"

    # install: the release out of reach is one line, and the install goes on.
    tl install fakebin hello -y
    expect_status "install with the release out of reach still installs" 0
    expect_out "and says so in one line" "^Could not check for a newer item list: the release could not be reached\. Using the one you have\.$"
    if [ "$(printf '%s\n' "$OUT" | grep -c 'Could not check')" = 1 ]; then pass; else fail "one line, no more" "$OUT"; fi
    if [ "$(sp_fb)" = "fakebin 1" ]; then pass; else fail "from the list it has" "$(sp_fb)"; fi
    tl_stdout install twin --progress
    expect_status "a --progress install with the release out of reach" 0
    expect_no_out "keeps the line off its stream" "Could not check"
    expect_out "and still streams" $'^done\ttwin\tok\tinstalled$'
    tl remove twin -y

    # update with a newer list in place: it names, and installs nothing.
    write_catalog "$sp_cat" 2026090681 2 fakebin-2
    sp_before="$(cat "$PSTATE")"
    tl update
    expect_status "a plain update with items out of date exits 0" 0
    expect_out "it says the list could not be checked" "^Could not check for a newer item list: the release could not be reached\.$"
    expect_out "it names what is out of date" "^fakebin 2 is available; you have 1$"
    expect_out "a config file too" "^hello has a new version; upgrade asks first if you changed it$"
    expect_out "and says what installs them" "^Run 'tlstore upgrade' to install them\.$"
    expect_content "update changes nothing installed" "$PSTATE" "$sp_before"
    if [ "$(sp_fb)" = "fakebin 1" ]; then pass; else fail "update leaves the payload" "$(sp_fb)"; fi
    tl update -y --offline
    expect_status "update -y --offline" 0
    expect_out "lists the same" "^fakebin 2 is available; you have 1$"
    expect_content "-y installs nothing either" "$PSTATE" "$sp_before"
    tl update -n
    expect_status "update -n" 0
    expect_out "says nothing was changed" "Nothing was changed"
    expect_no_out "and is no prompt to upgrade" "Run 'tlstore upgrade'"
    tl_stdout update --check --tsv
    expect_out "update --check --tsv keeps its rows" "^fakebin${T}1${T}2${T}\$"
    expect_out "the config row too" "^hello${T}1${T}2${T}config-asks\$"
    if [ "$(printf '%s\n' "$OUT" | grep -vc "${T}")" = 0 ]; then pass; else fail "and nothing else on stdout" "$OUT"; fi
    tl_stdout update --tsv
    expect_out "update --tsv is the same list" "^fakebin${T}1${T}2${T}\$"
    expect_content "and installs nothing" "$PSTATE" "$sp_before"
    tl update --bogus
    expect_status "update with an option it does not know" 2
    expect_out "points at update's page" "tlstore help update"
    tl upgrade --bogus
    expect_status "upgrade with an option it does not know" 2
    expect_out "points at upgrade's page" "tlstore help upgrade"

    if [ "$HAVE_MINISIGN" = 1 ]; then
        # A newer signed list: update takes it, lists, and still installs nothing.
        write_catalog "$FX/split82.tsv" 2026090682 3 fakebin-3
        write_catalog "$FX/split83.tsv" 2026090683 3 fakebin-3
        for c in split82 split83; do
            minisign -S -s "$ROOT/key.sec" -x "$FX/$c.tsv.minisig" -m "$FX/$c.tsv" >/dev/null 2>&1
        done
        CATALOG_URL="file://$FX/split82.tsv"
        tl update
        expect_status "update with a newer signed list" 0
        expect_out "takes the list" "^Updated the list of items\.$"
        expect_out "and names what it moved on" "^fakebin 3 is available; you have 1$"
        expect_content "and installs nothing" "$PSTATE" "$sp_before"
        tl version
        expect_out "the newer list is in use" "2026090682"
        # install refreshes first, silently; an older list offered is one line.
        CATALOG_URL="file://$FX/split83.tsv"
        tl install mine -y
        expect_status "install refreshes first" 0
        expect_no_out "and says nothing of it" "item list"
        tl version
        expect_out "the list install refreshed to is in use" "2026090683"
        tl remove mine -y
        CATALOG_URL="file://$FX/newer.tsv"
        tl install mine -y
        expect_status "install with an older list offered" 0
        expect_out "says it, once" "^Could not check for a newer item list: the item list that was offered is older than the one you have\. Using the one you have\.$"
        tl remove mine -y
        CATALOG_URL="file://$FX/no-such.tsv"
    else
        skip "update and install against a newer signed list" "minisign is not installed"
    fi

    # upgrade <name>: only that one.
    write_catalog "$sp_cat" 2026090690 3 fakebin-3
    tl upgrade fakebin -y --offline
    expect_status "upgrade of one named item" 0
    if [ "$(sp_fb)" = "fakebin 3" ]; then pass; else fail "upgrades it" "$(sp_fb)"; fi
    if [ "$(sp_ver hello)" = 1 ]; then pass; else fail "and only it" "hello is at $(sp_ver hello)"; fi
    # update <name> is upgrade <name>, word for word.
    write_catalog "$sp_cat" 2026090691 2 fakebin-2
    tl update fakebin -y --offline
    expect_status "update with a name" 0
    if [ "$(sp_fb)" = "fakebin 2" ]; then pass; else fail "upgrades it, as upgrade does" "$(sp_fb)"; fi
    if [ "$(sp_ver hello)" = 1 ]; then pass; else fail "and only it, too" "hello is at $(sp_ver hello)"; fi
    # update --progress <names> (what a store app before the split runs) is upgrade too.
    write_catalog "$sp_cat" 2026090692 3 fakebin-3
    tl_stdout update --progress --offline fakebin
    expect_status "update --progress with a name" 0
    expect_out "streams the upgrade" $'^done\tfakebin\tok\tupdated$'
    if [ "$(sp_fb)" = "fakebin 3" ]; then pass; else fail "and upgrades it" "$(sp_fb)"; fi
    # update --configs with no name is upgrade --configs: everything.
    printf 'my edit of hello\n' >> "$TESTHOME/.config/hello.conf"
    tl update --configs -y --offline
    expect_status "update --configs" 0
    if [ "$(sp_ver hello)" = 3 ]; then pass; else fail "upgrades everything, as upgrade --configs does" "hello is at $(sp_ver hello)"; fi
    expect_content "replacing your edited config" "$TESTHOME/.config/hello.conf" "greeting from the catalog"
    rm -f "$TESTHOME/.config/hello.conf".bak-*

    # Held: a plain upgrade skips it; naming it upgrades it and lets go of the hold.
    tl hold fakebin
    write_catalog "$sp_cat" 2026090693 2 fakebin-2
    tl update
    expect_out "update says it is held" "^fakebin is held at 3; 'tlstore unhold fakebin' lets it update$"
    expect_no_out "and does not name it as out of date" "^fakebin 2 is available"
    tl upgrade -y --offline
    expect_status "upgrade with a held item" 0
    expect_out "says it is held" "^fakebin is held at 3"
    if [ "$(sp_fb)" = "fakebin 3" ]; then pass; else fail "and leaves it" "$(sp_fb)"; fi
    if [ "$(sp_ver hello)" = 2 ]; then pass; else fail "while it upgrades the rest" "hello is at $(sp_ver hello)"; fi
    tl upgrade fakebin -y --offline
    expect_status "upgrade of a held item, named" 0
    expect_out "lets go of the hold" "^fakebin was held; updating it lets go of the hold$"
    if [ "$(sp_fb)" = "fakebin 2" ]; then pass; else fail "and upgrades it" "$(sp_fb)"; fi
    if grep -qx fakebin "$TESTHOME/.local/share/tlstore/held" 2>/dev/null; then fail "the hold is gone"; else pass; fi

    # The hand-off: `update` from an engine before the split (TLSTORE_UPDATED_FROM
    # older than it) is that engine's whole update, so it upgrades; from one
    # after it, update is the list it always is.
    sp_cur="$(sed -n 's/^TLSTORE_VERSION=//p' "$TLSTORE" | head -1)"
    write_catalog "$sp_cat" 2026090694 3 fakebin-3
    FROM_KNOB=0.20
    tl update -y
    expect_status "update handed over by a 0.20 engine" 0
    if [ "$(sp_fb)" = "fakebin 3" ]; then pass; else fail "upgrades the items" "$(sp_fb)"; fi
    if [ "$(sp_ver hello)" = 3 ]; then pass; else fail "all of them" "hello is at $(sp_ver hello)"; fi
    write_catalog "$sp_cat" 2026090695 2 fakebin-2
    FROM_KNOB="$sp_cur"
    tl update -y
    expect_status "update handed over by an engine after the split" 0
    expect_out "lists" "^fakebin 2 is available; you have 3$"
    if [ "$(sp_fb)" = "fakebin 3" ]; then pass; else fail "and installs nothing" "$(sp_fb)"; fi

    forget_state
    rm -rf "$TESTHOME/.local/bin" "$TESTHOME/.config/hello.conf" "$TESTHOME/.config/mine.conf"
    write_catalog "$sp_cat" 2026090603 2 fakebin-2
    CATALOG_URL="file://$FX/newest.tsv"

    rm -rf "$ROOT"
}

# ---------------------------------------------------------------------------
# The termux-api-shims scripts (shims/termux-api/*) against a fake launcherctl
# ---------------------------------------------------------------------------

# The shims are POSIX sh wrappers over `launcherctl`. Here launcherctl is a
# script on PATH that logs its arguments (one line per call, |-separated) and
# answers from files, so what each shim sends and how it maps the answer back
# is exercised for real, under whichever shell the suite is running.
shim_suite() {
    local SD="$repo/shims/termux-api"
    local R FB FD want when when2 got name args f t
    R="$(mktemp -d)"
    FB="$R/bin"
    FD="$R/fake"
    mkdir -p "$FB" "$FD"
    SHIM_SH=("$(command -v "${SHCMD[0]}")" "${SHCMD[@]:1}")
    cat > "$FB/launcherctl" <<'EOF'
#!/bin/sh
# Fake launcherctl: logs the call, answers from $FAKE_DIR/reply.<command>, fails when rc says so.
d=$FAKE_DIR
{ printf 'launcherctl'; for a in "$@"; do printf '|%s' "$a"; done; printf '\n'; } >> "$d/log"
if [ -e "$d/rc" ]; then
    cat "$d/err" >&2
    exit "$(cat "$d/rc")"
fi
if [ "$1 $2" = "clipboard copy" ] && [ $# -eq 2 ]; then cat > "$d/stdin"; fi
[ -e "$d/reply.$1" ] && cat "$d/reply.$1"
exit 0
EOF
    chmod +x "$FB/launcherctl"
    printf 'a picture\n' > "$R/pic.png"

    fake_reset() { rm -rf "$FD"; mkdir -p "$FD"; }
    fake_reply() { printf '%s' "$2" > "$FD/reply.$1"; }
    fake_fail() { printf '%s\n' "$2" > "$FD/err"; printf '%s' "$1" > "$FD/rc"; }
    # shim <name> [args...] — OUT is stdout, ERR stderr, ST the status. stdin is $SHIM_IN when
    # set, else empty; SHIM_CWD runs it from another directory; SHIM_PATH replaces PATH.
    shim() {
        local name="$1"
        shift
        local in="${SHIM_IN:-/dev/null}" path="${SHIM_PATH:-$FB:/usr/bin:/bin}"
        (
            [ -z "${SHIM_CWD:-}" ] || cd "$SHIM_CWD" || exit 99
            env -i PATH="$path" HOME="$R" TZ=UTC TMPDIR="$R" FAKE_DIR="$FD" \
                "${SHIM_SH[@]}" "$SD/$name" "$@" < "$in" > "$R/out" 2> "$R/err"
        )
        ST=$?
        OUT="$(cat "$R/out")"
        ERR="$(cat "$R/err")"
        SHIM_IN=""; SHIM_CWD=""; SHIM_PATH=""
    }
    last_call() { tail -1 "$FD/log" 2>/dev/null; }
    expect_call() {
        local got
        got="$(last_call)"
        if [ "$got" = "$2" ]; then pass; else fail "$1" "launcherctl was called as '$got', expected '$2'"; fi
    }
    expect_stdout() {
        if [ "$OUT" = "$2" ]; then pass; else fail "$1" "stdout was '$OUT', expected '$2'"; fi
    }
    # expect_bytes <label> <printf format> — stdout is exactly that, byte for byte (no newline added).
    expect_bytes() {
        # shellcheck disable=SC2059
        printf "$2" > "$R/want"
        if cmp -s "$R/out" "$R/want"; then pass; else fail "$1" "stdout was $(od -An -c "$R/out" | tr -s ' ' | head -3 | tr '\n' ' ')"; fi
    }
    expect_err() {
        if printf '%s' "$ERR" | grep -q -- "$2"; then pass; else fail "$1" "stderr was '$ERR', expected it to match: $2"; fi
    }
    expect_no_err() {
        if printf '%s' "$ERR" | grep -q -- "$2"; then fail "$1" "stderr should not match: $2 (it was '$ERR')"; else pass; fi
    }

    # --- every shim: no launcherctl, launcherctl failing ---
    for name in termux-clipboard-get termux-clipboard-set termux-notification termux-notification-remove \
        termux-notification-list termux-toast termux-vibrate termux-torch termux-battery-status \
        termux-volume termux-wallpaper; do
        case "$name" in
            termux-notification) args="-t x" ;;
            termux-notification-remove) args="7" ;;
            termux-toast) args="hi" ;;
            termux-torch) args="on" ;;
            termux-clipboard-set) args="text" ;;
            termux-wallpaper) args="-f $R/pic.png" ;;
            *) args="" ;;
        esac
        fake_reset
        # shellcheck disable=SC2086
        SHIM_PATH="/usr/bin:/bin" shim "$name" $args
        expect_status "$name without launcherctl exits non-zero" 1
        expect_err "$name says launcherctl is missing" "launcherctl not found"
        expect_err "$name names the app it needs" "Termux Launcher"
        fake_reset
        fake_fail 1 "launcherctl: missing /home/x/.launcherctl/token; start Termux Launcher first"
        # shellcheck disable=SC2086
        shim "$name" $args
        expect_status "$name exits non-zero when the API is not up" 1
        expect_err "$name passes launcherctl's reason on" "start Termux Launcher first"
        expect_stdout "$name prints nothing to stdout on failure" ""
    done

    # --- termux-clipboard-get: plain text, JSON escapes undone ---
    fake_reset
    fake_reply clipboard '{"ok":true,"text":"hello world"}'
    shim termux-clipboard-get
    expect_status "clipboard-get" 0
    expect_call "clipboard-get asks launcherctl to paste" "launcherctl|clipboard|paste"
    expect_bytes "clipboard-get prints plain text, no JSON and no added newline" 'hello world'
    fake_reply clipboard '{"ok":true,"text":"a\nb\t\"q\" \\ é 😀 c\n"}'
    shim termux-clipboard-get
    expect_bytes "clipboard-get decodes newlines, tabs, quotes, backslashes, accents and emoji" \
        'a\nb\t"q" \\ \303\251 \360\237\230\200 c\n'
    fake_reply clipboard '{"ok":true,"text":"100% \\n %s \\0101 done"}'
    shim termux-clipboard-get
    expect_bytes "clipboard-get leaves percent signs and backslash sequences in the text alone" \
        '100%% \\n %%s \\0101 done'
    fake_reply clipboard '{"ok":true,"text":"é café ünï"}'
    shim termux-clipboard-get
    expect_bytes "clipboard-get passes raw UTF-8 through" '\303\251 caf\303\251 \303\274n\303\257'
    fake_reply clipboard '{"ok":true,"text":""}'
    shim termux-clipboard-get
    expect_bytes "clipboard-get prints nothing for an empty clipboard" ''
    shim termux-clipboard-get extra
    expect_status "clipboard-get takes no arguments" 1
    fake_reset
    fake_fail 1 '{"error":{"code":"launcher_not_visible"}}'
    shim termux-clipboard-get
    expect_status "clipboard-get fails when the launcher is off screen" 1
    expect_err "and passes the server's code on" "launcher_not_visible"

    # --- termux-clipboard-set: arguments or stdin ---
    fake_reset
    fake_reply clipboard '{"ok":true,"length":3}'
    shim termux-clipboard-set some words "and more"
    expect_status "clipboard-set with arguments" 0
    expect_call "clipboard-set joins its arguments with spaces" "launcherctl|clipboard|copy|some words and more"
    expect_stdout "clipboard-set prints nothing on success" ""
    fake_reset
    printf 'from stdin\nline two\n' > "$R/in.txt"
    SHIM_IN="$R/in.txt" shim termux-clipboard-set
    expect_status "clipboard-set from stdin" 0
    expect_call "clipboard-set with no arguments lets launcherctl read stdin" "launcherctl|clipboard|copy"
    expect_content "clipboard-set forwards stdin whole" "$FD/stdin" "$(printf 'from stdin\nline two\n')"

    # --- termux-notification ---
    fake_reset
    fake_reply notify '{"ok":true,"shown":true}'
    shim termux-notification -t Title -c "Body text" -i 7 --priority high
    expect_status "notification" 0
    expect_call "notification maps title, content, id and priority" \
        "launcherctl|notify|--title|Title|--id|7|--urgency|critical|--|Body text"
    expect_stdout "notification prints nothing on success" ""
    expect_no_err "notification with supported flags warns about nothing" "ignoring"
    shim termux-notification --title=T2 --content=B2 --id=x --priority=low
    expect_call "notification takes --opt=value" "launcherctl|notify|--title|T2|--id|x|--urgency|low|--|B2"
    shim termux-notification -tT3 -cB3 --priority default
    expect_call "notification takes -tVALUE and maps default" "launcherctl|notify|--title|T3|--urgency|normal|--|B3"
    shim termux-notification -c "-starts with a dash"
    expect_call "notification protects a body that starts with a dash" "launcherctl|notify|--|-starts with a dash"
    printf 'piped body\nsecond line\n' > "$R/in.txt"
    SHIM_IN="$R/in.txt" shim termux-notification -t FromStdin
    got="$(tail -2 "$FD/log")"
    want="launcherctl|notify|--title|FromStdin|--|piped body
second line"
    if [ "$got" = "$want" ]; then pass; else fail "notification reads content from stdin, trimming the last newline" "log was '$got'"; fi
    SHIM_IN="$R/in.txt" shim termux-notification -t T -c "arg wins"
    expect_call "notification content argument beats stdin" "launcherctl|notify|--title|T|--|arg wins"
    shim termux-notification \
        --button1 Yes --button1-action "termux-toast yes" --button2=No --action "true" --on-delete "true" \
        --ongoing --alert-once --sound --led-color ff0000 --led-on 100 --led-off 100 --vibrate 100,200 \
        --image-path /tmp/x.png --icon foo --group g --channel c --type media --media-play "true" \
        -t Kept -c Body
    expect_status "notification does not fail on options it cannot honour" 0
    expect_call "notification still sends what it can" "launcherctl|notify|--title|Kept|--|Body"
    for f in --button1 --button1-action --button2 --action --on-delete --ongoing --alert-once --sound \
        --led-color --led-on --led-off --vibrate --image-path --icon --group --channel "--type media" --media-play; do
        expect_err "notification warns about $f" "termux-notification: ignoring unsupported option $f\$"
    done
    shim termux-notification --type default -t T -c B
    expect_no_err "notification --type default is not a warning" "ignoring"
    shim termux-notification -c "no title"
    expect_call "notification works with content alone" "launcherctl|notify|--|no title"
    shim termux-notification
    expect_status "notification with nothing to show fails" 1
    shim termux-notification --nonsense
    expect_status "notification rejects an option upstream does not have" 1
    expect_err "and names it" "unrecognized option '--nonsense'"
    shim termux-notification -t
    expect_status "notification -t with no value fails" 1
    shim termux-notification -t T -c B stray
    expect_status "notification with a stray argument fails" 1

    # --- termux-notification-remove ---
    fake_reset
    fake_reply notify '{"ok":true}'
    shim termux-notification-remove 7
    expect_status "notification-remove" 0
    expect_call "notification-remove closes by id" "launcherctl|notify|--close|7"
    shim termux-notification-remove
    expect_status "notification-remove needs an id" 1
    expect_err "notification-remove says so" "no notification id specified"

    # --- termux-toast ---
    fake_reset
    shim termux-toast hello world
    expect_status "toast" 0
    expect_call "toast joins its arguments" "launcherctl|toast|--|hello world"
    shim termux-toast -s brief
    expect_call "toast -s is the short toast" "launcherctl|toast|--short|--|brief"
    shim termux-toast -g top -c red -b blue tinted
    expect_status "toast accepts -g -c -b" 0
    expect_call "toast sends the text without them" "launcherctl|toast|--|tinted"
    expect_err "toast warns about -g" "termux-toast: ignoring unsupported option -g\$"
    expect_err "toast warns about -c" "termux-toast: ignoring unsupported option -c\$"
    expect_err "toast warns about -b" "termux-toast: ignoring unsupported option -b\$"
    printf 'from stdin\n' > "$R/in.txt"
    SHIM_IN="$R/in.txt" shim termux-toast
    expect_call "toast reads stdin when it has no text" "launcherctl|toast|--|from stdin"
    shim termux-toast
    expect_status "toast with no text fails" 1

    # --- termux-vibrate ---
    fake_reset
    shim termux-vibrate
    expect_status "vibrate" 0
    expect_call "vibrate with no options leaves the default to launcherctl" "launcherctl|vibrate"
    shim termux-vibrate -d 300 -f
    expect_call "vibrate -d and -f" "launcherctl|vibrate|-d|300|--force"
    shim termux-vibrate -f
    expect_call "vibrate -f alone" "launcherctl|vibrate|--force"
    shim termux-vibrate -d abc
    expect_status "vibrate rejects a duration that is not a number" 1
    shim termux-vibrate -x
    expect_status "vibrate rejects an unknown option" 1

    # --- termux-torch ---
    fake_reset
    shim termux-torch on
    expect_call "torch on" "launcherctl|torch|on"
    shim termux-torch off
    expect_call "torch off" "launcherctl|torch|off"
    shim termux-torch maybe
    expect_status "torch rejects anything else" 1
    shim termux-torch
    expect_status "torch needs an argument" 1

    # --- termux-battery-status: upstream's field names and layout ---
    fake_reset
    fake_reply battery '{"health":"GOOD","percentage":87,"plugged":"UNPLUGGED","status":"DISCHARGING","temperature":29.5,"current":-312000}'
    shim termux-battery-status
    expect_status "battery-status" 0
    expect_call "battery-status asks for the battery" "launcherctl|battery"
    want='{
  "health": "GOOD",
  "percentage": 87,
  "plugged": "UNPLUGGED",
  "status": "DISCHARGING",
  "temperature": 29.5,
  "current": -312000
}'
    expect_stdout "battery-status prints upstream's object, two-space indented" "$want"
    fake_reply battery '{
  "ok": true,
  "health": "COLD",
  "percentage": 100,
  "plugged": "PLUGGED_AC",
  "status": "FULL",
  "temperature": 12.0,
  "current": 0
}'
    shim termux-battery-status
    want='{
  "health": "COLD",
  "percentage": 100,
  "plugged": "PLUGGED_AC",
  "status": "FULL",
  "temperature": 12.0,
  "current": 0
}'
    expect_stdout "battery-status reads a pretty-printed answer too, and drops ok" "$want"
    fake_reply battery 'not json'
    shim termux-battery-status
    expect_status "battery-status fails on an answer it cannot read" 1

    # --- termux-volume: a top-level array, streams unwrapped ---
    fake_reset
    fake_reply volume '{"ok":true,"streams":[{"stream":"call","volume":5,"max_volume":5},{"stream":"music","volume":7,"max_volume":15},{"stream":"ring","volume":0,"max_volume":7}]}'
    shim termux-volume
    expect_status "volume" 0
    expect_call "volume with no arguments lists the streams" "launcherctl|volume"
    want='[
  {
    "stream": "call",
    "volume": 5,
    "max_volume": 5
  },
  {
    "stream": "music",
    "volume": 7,
    "max_volume": 15
  },
  {
    "stream": "ring",
    "volume": 0,
    "max_volume": 7
  }
]'
    expect_stdout "volume prints a top-level array, not the streams wrapper" "$want"
    fake_reply volume '{"ok":true,"streams":[]}'
    shim termux-volume
    expect_stdout "volume with no streams prints an empty array" "[]"
    fake_reset
    shim termux-volume music 7
    expect_status "volume set" 0
    expect_call "volume STREAM VALUE sets it" "launcherctl|volume|music|7"
    expect_stdout "volume set prints nothing, as upstream does" ""
    shim termux-volume music loud
    expect_status "volume rejects a value that is not a number" 1
    shim termux-volume music
    expect_status "volume rejects one argument" 1

    # --- termux-notification-list: upstream's fields, mapped from launcherctl ---
    fake_reset
    fake_reply notifications '{"ok":true,"count":2,"notifications":[{"id":9,"time":1790000000000,"timeIso":"2026-09-21T14:13:20Z","package":"com.example.chat","app":"Chat","conversation":null,"title":"Ann \"A\"","sender":null,"text":"Lunch, }{ at 12?","subText":null,"category":"msg","channel":"c1","key":"0|com.example.chat|42|null|10123","postTime":1790000000000,"removedTime":null},{"time":1790003600000,"timeIso":"2026-09-21T15:13:20Z","package":"com.example.mail","app":"Mail","conversation":"Inbox","title":null,"sender":"Bo","text":"café \\ done","subText":null,"category":null,"channel":"m","key":"0|com.example.mail|7|thread-1|10099","postTime":1790003600000,"removedTime":null}]}'
    shim termux-notification-list
    expect_status "notification-list" 0
    expect_call "notification-list asks for the active notifications as JSON" "launcherctl|notifications|active|--json"
    when=$(date -u -d @1790000000 '+%Y-%m-%d %H:%M:%S' 2>/dev/null || true)
    when2=$(date -u -d @1790003600 '+%Y-%m-%d %H:%M:%S' 2>/dev/null || true)
    if [ -z "$when" ]; then
        skip "notification-list maps the fields" "date -d @seconds is not available here"
    else
        want='[
  {
    "id": 42,
    "tag": "",
    "key": "0|com.example.chat|42|null|10123",
    "group": "",
    "packageName": "com.example.chat",
    "title": "Ann \"A\"",
    "content": "Lunch, }{ at 12?",
    "when": "'"$when"'"
  },
  {
    "id": 7,
    "tag": "thread-1",
    "key": "0|com.example.mail|7|thread-1|10099",
    "group": "",
    "packageName": "com.example.mail",
    "title": "",
    "content": "café \\ done",
    "when": "'"$when2"'"
  }
]'
        expect_stdout "notification-list prints upstream's fields, id and tag from the key, escapes intact" "$want"
    fi
    fake_reply notifications '{"ok":true,"count":0,"notifications":[],"hint":"Notification access is not granted."}'
    shim termux-notification-list
    expect_status "notification-list with nothing to list" 0
    expect_stdout "notification-list prints an empty array" "[]"
    expect_err "and says why on stderr" "Notification access is not granted"
    fake_reply notifications '{"ok":true,"count":0,"notifications":[]}'
    shim termux-notification-list
    expect_stdout "notification-list with no hint prints just the array" "[]"
    expect_no_err "and says nothing" "notification-list:"
    fake_reply notifications 'nope'
    shim termux-notification-list
    expect_status "notification-list fails on an answer it cannot read" 1

    # --- termux-wallpaper ---
    fake_reset
    shim termux-wallpaper -f "$R/pic.png"
    expect_status "wallpaper -f" 0
    expect_call "wallpaper -f sets the home screen" "launcherctl|wallpaper|set|$R/pic.png|--home"
    shim termux-wallpaper -l -f "$R/pic.png"
    expect_call "wallpaper -l sets the lock screen" "launcherctl|wallpaper|set|$R/pic.png|--lock"
    SHIM_CWD="$R" shim termux-wallpaper -f pic.png
    expect_call "wallpaper makes a relative path absolute" "launcherctl|wallpaper|set|$R/pic.png|--home"
    shim termux-wallpaper -f "$R/missing.png"
    expect_status "wallpaper -f with no such file fails" 1
    shim termux-wallpaper
    expect_status "wallpaper needs -f or -u" 1
    shim termux-wallpaper -f "$R/pic.png" -u "file://$R/pic.png"
    expect_status "wallpaper refuses -f with -u" 1
    fake_reset
    shim termux-wallpaper -u "file://$R/pic.png"
    expect_status "wallpaper -u downloads then sets" 0
    got="$(last_call)"
    case "$got" in
        "launcherctl|wallpaper|set|$R/termux-wallpaper."*"|--home") pass ;;
        *) fail "wallpaper -u hands launcherctl the downloaded file" "call was '$got'" ;;
    esac
    if ls "$R"/termux-wallpaper.* >/dev/null 2>&1; then fail "wallpaper -u cleans up its download"; else pass; fi
    mkdir -p "$R/nocurl"
    for t in mktemp rm; do ln -sf "$(command -v $t)" "$R/nocurl/$t"; done
    ln -sf "$FB/launcherctl" "$R/nocurl/launcherctl"
    SHIM_PATH="$R/nocurl" shim termux-wallpaper -u "file://$R/pic.png"
    expect_status "wallpaper -u without curl fails" 1
    expect_err "and says it needs curl" "needs curl"
    fake_reset
    fake_fail 2 "launcherctl supports: launch, pane, window, agent, notify, progress, clipboard"
    shim termux-wallpaper -f "$R/pic.png"
    expect_status "wallpaper on a launcher without the command fails" 1
    expect_err "and says to update the app" "update the app"

    # --- help text ---
    fake_reset
    for name in termux-clipboard-get termux-clipboard-set termux-notification termux-notification-remove \
        termux-notification-list termux-toast termux-vibrate termux-battery-status termux-volume; do
        shim "$name" -h
        expect_status "$name -h exits 0" 0
        if printf '%s' "$OUT" | grep -q "sage"; then pass; else fail "$name -h prints a usage line" "stdout was '$OUT'"; fi
    done

    rm -rf "$R"
}

# ---------------------------------------------------------------------------
# Shells
# ---------------------------------------------------------------------------

shells=()
if [ $# -gt 0 ]; then
    for s in "$@"; do shells+=("$s"); done
else
    shells+=("/bin/sh")
    command -v dash >/dev/null 2>&1 && shells+=("$(command -v dash)")
    command -v busybox >/dev/null 2>&1 && shells+=("$(command -v busybox) sh")
    command -v mksh >/dev/null 2>&1 && shells+=("$(command -v mksh)")
    shells+=("/bin/bash --posix")
fi

for entry in "${shells[@]}"; do
    IFS=' ' read -r -a SHCMD <<< "$entry"
    if ! command -v "${SHCMD[0]}" >/dev/null 2>&1; then
        echo "== $entry — not installed, skipped"
        SKIP=$((SKIP + 1))
        continue
    fi
    SHELL_LABEL="$entry"
    before_fail=$FAIL
    echo "== $entry"
    run_suite
    shim_suite
    if [ "$FAIL" = "$before_fail" ]; then
        echo "   all checks passed"
    fi
done

echo
# ---------------------------------------------------------------------------
# Backward compatibility: a phone's already-installed tlstore against the new
# catalog. New columns only ever land at the end (see the TSV contract in
# docs/REVISION-5.md; Revision 6 added readme-skip the same
# way), so the script already on dev, unchanged, must still read this
# worktree's catalog shape.
# ---------------------------------------------------------------------------

echo "== the dev-branch tlstore reads the new catalog"
OLD_TLSTORE="$(mktemp)"
if git -C "$repo" show dev:dist/tlstore > "$OLD_TLSTORE" 2>/dev/null; then
    SHELL_LABEL="dev-branch tlstore"
    build_fixture
    CATALOG_URL="file://$FX/newer.tsv"
    old_env() {
        env -i HOME="$TESTHOME" PATH="$RUNPATH" \
            TLSTORE_PREFIX="$TPREFIX" TLSTORE_CATALOG_URL="$CATALOG_URL" \
            TLSTORE_ARCH=aarch64 TLSTORE_PATCHELF=true \
            /bin/sh "$OLD_TLSTORE" "$@" 2>&1
    }
    OUT="$(old_env list)"; ST=$?
    expect_status "its list command still exits 0 against this catalog" 0
    expect_out "and still shows an item from it" "hello"
    OUT="$(old_env info hello)"; ST=$?
    expect_status "its info command still works" 0
    expect_out "and still reads the summary, unaware of the columns after it" \
        "A greeting you can read."
    mkdir -p "$TESTHOME/.config"
    OUT="$(old_env install hello -y)"; ST=$?
    expect_status "it can still install an item from the new catalog" 0
    expect_file "the file landed" "$TESTHOME/.config/hello.conf"
    # An archive row (Revision 14): an engine from before it lists the item and refuses to
    # install it, putting nothing anywhere, until it takes the engine the same release
    # carries. One that knows the kind (do_archive) installs it like any other.
    mkdir -p "$FX/oldapp/bin"
    printf '#!/bin/sh\necho old app\n' > "$FX/oldapp/bin/app"
    chmod 755 "$FX/oldapp/bin/app"
    tar czf "$FX/oldapp.tgz" -C "$FX/oldapp" .
    mkdir -p "$TESTHOME/.local/share/tlstore"
    {
        printf '# tlstore catalog\tserial=2026090653\n'
        printf 'oldapp\tarchive\t1\t*\tfile://%s/oldapp.tgz\t%s\t-\t-\texe=bin/app\tAn app in a folder of its own.\t%s\n' \
            "$FX" "$(sha "$FX/oldapp.tgz")" "$R5_NONE"
    } > "$TESTHOME/.local/share/tlstore/catalog.tsv"
    OUT="$(old_env list)"; ST=$?
    expect_status "its list still works with an archive row in it" 0
    expect_out "and shows the item" "oldapp"
    OUT="$(old_env install oldapp -y)"; ST=$?
    if grep -q '^do_archive()' "$OLD_TLSTORE"; then
        expect_status "it installs an archive, a kind it knows" 0
        expect_file "and puts the directory down" "$TESTHOME/.local/lib/oldapp/bin/app"
        expect_file "and its wrapper" "$TESTHOME/.local/bin/oldapp"
    else
        if [ "$ST" != 0 ]; then pass; else fail "it refuses to install an archive" "$OUT"; fi
        expect_no_file "and puts no directory down" "$TESTHOME/.local/lib/oldapp"
        expect_no_file "nor a wrapper" "$TESTHOME/.local/bin/oldapp"
    fi
    # A skill row (Revision 20) the same: an engine from before it lists it, refuses it and
    # writes nothing; one that knows the kind (do_skill) installs it and links it.
    mkdir -p "$FX/oldsk/oldsk"
    printf 'old skill\n' > "$FX/oldsk/oldsk/SKILL.md"
    tar czf "$FX/oldsk.tgz" -C "$FX/oldsk" oldsk
    {
        printf '# tlstore catalog\tserial=2026090654\n'
        printf 'oldsk\tskill\t1\t*\tfile://%s/oldsk.tgz\t%s\t-\t-\t-\tA skill for agents.\t%s\n' \
            "$FX" "$(sha "$FX/oldsk.tgz")" "$R5_NONE"
    } > "$TESTHOME/.local/share/tlstore/catalog.tsv"
    OUT="$(old_env list)"; ST=$?
    expect_status "its list still works with a skill row in it" 0
    expect_out "and shows the item" "oldsk"
    OUT="$(old_env install oldsk -y)"; ST=$?
    if grep -q '^do_skill()' "$OLD_TLSTORE"; then
        expect_status "it installs a skill, a kind it knows" 0
        expect_file "and puts the folder down" "$TESTHOME/.agents/skills/oldsk/SKILL.md"
        expect_file "and links it" "$TESTHOME/.claude/skills/oldsk/SKILL.md"
    else
        if [ "$ST" != 0 ]; then pass; else fail "it refuses to install a skill" "$OUT"; fi
        expect_no_file "and puts no directory down" "$TESTHOME/.agents/skills/oldsk"
        expect_no_file "nor a link" "$TESTHOME/.claude/skills/oldsk"
    fi
    rm -rf "$ROOT"
else
    skip "dev-branch compatibility check" "no dev branch reachable from this worktree"
fi
rm -f "$OLD_TLSTORE"

echo
echo "== build-catalog.sh"
SHELL_LABEL=build-catalog
BC_ROOT="$(mktemp -d)"
mkdir -p "$BC_ROOT/scripts/pictures" "$BC_ROOT/dist"
cp "$repo/scripts/build-catalog.sh" "$BC_ROOT/scripts/build-catalog.sh"
printf 'a fake picture\n' > "$BC_ROOT/scripts/pictures/demo.jpg"
BC_PIC_DIGEST="$(sha "$BC_ROOT/scripts/pictures/demo.jpg")"
# A launcher: source is hashed at its ref in a launcher checkout (TLSTORE_LAUNCHER_REPO): a
# throwaway repo whose tag abc123 holds the picture.
BC_LAUNCHER="$(mktemp -d)"
mkdir -p "$BC_LAUNCHER/scripts/pictures"
cp "$BC_ROOT/scripts/pictures/demo.jpg" "$BC_LAUNCHER/scripts/pictures/demo.jpg"
git -C "$BC_LAUNCHER" init -q
git -C "$BC_LAUNCHER" add -A
git -C "$BC_LAUNCHER" -c user.name=t -c user.email=t@t commit -qm fixture
git -C "$BC_LAUNCHER" tag abc123
export TLSTORE_LAUNCHER_REPO="$BC_LAUNCHER"
BC_SUMS="$BC_ROOT/SHA256SUMS"
# One bare asset (looked up as "<asset>-aarch64", as always) and one path
# asset (a pinned readme, looked up by its exact repo-relative path — the
# pinned-content addendum's binaries: rule).
printf '1111111111111111111111111111111111111111111111111111111111111111  demo-aarch64\n' > "$BC_SUMS"
printf '3333333333333333333333333333333333333333333333333333333333333333  readme/demo.md\n' >> "$BC_SUMS"

# bc_write_items <items.tsv path> <featured 0|1> <category>
bc_write_items() {
    printf 'demo\tbinary\t1\t*\tbinaries:demo@1.0\t-\t-\t-\tA demo item.\t%s\tdemo/demo\t0\ta demo item for testing\tShows a demo\tDoes another thing\tDoes one more thing\tdemo\t-\tDemo Author\tMIT\t-\tlauncher:scripts/pictures/demo.jpg@abc123\t-\t%s\tPortability|Star history\tbinaries:readme/demo.md@1.0\n' \
        "$3" "$2" > "$1"
    printf 'part\tpkg\t-\t*\tdemo-pkg\t-\t-\thidden=1\tA hidden part.\t-\t-\t0\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t0\t-\t-\n' >> "$1"
}

bc_items="$BC_ROOT/scripts/items.tsv"
bc_cat="$BC_ROOT/dist/catalog.tsv"

bc_write_items "$bc_items" 1 Tools
OUT="$(cd "$BC_ROOT" && bash scripts/build-catalog.sh "$BC_SUMS" 2>&1)"; ST=$?
if [ "$ST" = 0 ]; then pass; else fail "build-catalog.sh runs against a Revision 6 items.tsv" "$OUT"; fi
if [ -f "$bc_cat" ]; then pass; else fail "it writes the catalog"; fi
if awk -F'\t' 'NR==3 { exit (NF == 30 && $27 == "readme-skip" && $28 == "readme" && $29 == "readme-digest" && $30 == "demo-digest") ? 0 : 1 }' "$bc_cat"; then pass; else fail "the header row has 30 columns, readme/readme-digest/demo-digest last"; fi
if awk -F'\t' '$1=="demo" { exit ($27=="Portability|Star history") ? 0 : 1 }' "$bc_cat"; then
    pass
else
    fail "readme-skip rides through unchanged"
fi
if awk -F'\t' -v want="3333333333333333333333333333333333333333333333333333333333333333" '$1=="demo" { exit ($28=="binaries:readme/demo.md@1.0" && $29==want) ? 0 : 1 }' "$bc_cat"; then
    pass
else
    fail "a path-style binaries: source resolves by its exact repo-relative path in SHA256SUMS"
fi
if awk -F'\t' '$1=="demo" { exit ($30=="-") ? 0 : 1 }' "$bc_cat"; then
    pass
else
    fail "an item with no demo carries - for demo-digest"
fi
if awk -F'\t' '$1=="part" { exit (NF == 30 && $27=="-" && $28=="-" && $29=="-" && $30=="-") ? 0 : 1 }' "$bc_cat"; then
    pass
else
    fail "a part carries - for readme-skip, readme, readme-digest and demo-digest"
fi
# The very catalog build-catalog.sh wrote, read back by this worktree's tlstore:
# the last columns come out of info --tsv under their own keys.
bc_prefix="$BC_ROOT/data/data/com.termux/files/usr"
mkdir -p "$BC_ROOT/home" "$bc_prefix/libexec/termux-launcher/tlstore"
cp "$bc_cat" "$bc_prefix/libexec/termux-launcher/tlstore/catalog.tsv"
OUT="$(env -i HOME="$BC_ROOT/home" PATH="/usr/bin:/bin" TLSTORE_PREFIX="$bc_prefix" \
    TLSTORE_ARCH=aarch64 /bin/sh "$TLSTORE" info --tsv demo 2>&1)"; ST=$?
if [ "$ST" = 0 ]; then pass; else fail "tlstore reads the catalog build-catalog.sh wrote" "$OUT"; fi
if printf '%s' "$OUT" | grep -q $'^Readme-skip\tPortability|Star history$'; then pass; else fail "and info --tsv prints Readme-skip from it" "$OUT"; fi
if printf '%s' "$OUT" | grep -q $'^Readme\tbinaries:readme/demo.md@1.0$'; then pass; else fail "and info --tsv prints the pinned readme source" "$OUT"; fi
if printf '%s' "$OUT" | grep -q $'^Readme-digest\t3333333333333333333333333333333333333333333333333333333333333333$'; then pass; else fail "and its digest alongside it" "$OUT"; fi
if awk -F'\t' -v want="$BC_PIC_DIGEST" '$1=="demo" { exit ($24==want) ? 0 : 1 }' "$bc_cat"; then
    pass
else
    fail "the picture's digest was computed the same way the item's own is"
fi
if awk -F'\t' '$1=="demo" { exit ($11=="Tools" && $26=="1") ? 0 : 1 }' "$bc_cat"; then
    pass
else
    fail "category and featured round-trip into the catalog"
fi

printf 'demo\tbinary\t1\t*\tbinaries:demo@1.0\t-\t-\t-\tA demo item.\tTools\n' > "$bc_items"
OUT="$(cd "$BC_ROOT" && bash scripts/build-catalog.sh "$BC_SUMS" 2>&1)"; ST=$?
if [ "$ST" != 0 ]; then pass; else fail "a row missing the Revision 5 columns is refused"; fi

printf 'demo\tbinary\t1\t*\tbinaries:demo@1.0\t-\t-\t-\tA demo item.\tTools\tdemo/demo\t0\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t1\n' > "$bc_items"
OUT="$(cd "$BC_ROOT" && bash scripts/build-catalog.sh "$BC_SUMS" 2>&1)"; ST=$?
if [ "$ST" != 0 ]; then pass; else fail "a Revision 5 row, without readme-skip, is refused"; fi

printf 'demo\tbinary\t1\t*\tbinaries:demo@1.0\t-\t-\t-\tA demo item.\tTools\tdemo/demo\t0\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t1\t-\n' > "$bc_items"
OUT="$(cd "$BC_ROOT" && bash scripts/build-catalog.sh "$BC_SUMS" 2>&1)"; ST=$?
if [ "$ST" != 0 ]; then pass; else fail "a Revision 6 row, without the pinned-content readme column, is refused"; fi

bc_write_items "$bc_items" 1 Nonsense
OUT="$(cd "$BC_ROOT" && bash scripts/build-catalog.sh "$BC_SUMS" 2>&1)"; ST=$?
if [ "$ST" != 0 ]; then pass; else fail "an unknown category is refused"; fi

bc_write_items "$bc_items" 0 Tools
OUT="$(cd "$BC_ROOT" && bash scripts/build-catalog.sh "$BC_SUMS" 2>&1)"; ST=$?
if [ "$ST" != 0 ]; then pass; else fail "no item at all being featured is refused"; fi

# x86_64 (Revision 12): a binary's x86_64:digest comes from SHA256SUMS, only once it is there.
bc_write_items "$bc_items" 1 Tools
printf 'cli\tnpm-musl\tlatest\t*\tnpm:demo-arm64#cli\t-\t-\tenv=A=1;x86_64:source=npm:demo-x64#cli\tAn npm tool.\t-\t-\t0\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t0\t-\t-\n' >> "$bc_items"
printf 'loader\tbinary\t1\t*\tbinaries:demo@1.0\t~/.local/lib/x/ld-aarch64\t-\thidden=1;x86_64:target=~/.local/lib/x/ld-x86_64\tA part.\t-\t-\t0\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t0\t-\t-\n' >> "$bc_items"
OUT="$(cd "$BC_ROOT" && bash scripts/build-catalog.sh "$BC_SUMS" 2>&1)"; ST=$?
if [ "$ST" = 0 ]; then pass; else fail "build-catalog.sh with x86_64 options and no x86_64 build" "$OUT"; fi
if awk -F'\t' '$1=="demo" { exit ($9=="-") ? 0 : 1 }' "$bc_cat"; then pass; else fail "no <asset>-x86_64 line: the binary gets no x86_64:digest"; fi
if awk -F'\t' '$1=="loader" { exit ($9=="hidden=1;x86_64:target=~/.local/lib/x/ld-x86_64") ? 0 : 1 }' "$bc_cat"; then pass; else fail "and a binary's other x86_64 options ride through"; fi
if awk -F'\t' '$1=="cli" { exit ($9=="env=A=1;x86_64:source=npm:demo-x64#cli" && $6=="-") ? 0 : 1 }' "$bc_cat"; then pass; else fail "an npm item's x86_64:source rides through, with no digest"; fi
cp "$BC_SUMS" "$BC_ROOT/SHA256SUMS.arm"
printf '4444444444444444444444444444444444444444444444444444444444444444  demo-x86_64\n' >> "$BC_SUMS"
OUT="$(cd "$BC_ROOT" && bash scripts/build-catalog.sh "$BC_SUMS" 2>&1)"; ST=$?
if [ "$ST" = 0 ]; then pass; else fail "build-catalog.sh with an x86_64 build published" "$OUT"; fi
if awk -F'\t' '$1=="demo" { exit ($9=="x86_64:digest=4444444444444444444444444444444444444444444444444444444444444444" && $6=="1111111111111111111111111111111111111111111111111111111111111111") ? 0 : 1 }' "$bc_cat"; then pass; else fail "with <asset>-x86_64 in SHA256SUMS the row gets x86_64:digest, its own digest unchanged" "$(grep '^demo' "$bc_cat" | cut -f6,9)"; fi
if awk -F'\t' '$1=="loader" { exit ($9=="hidden=1;x86_64:target=~/.local/lib/x/ld-x86_64;x86_64:digest=4444444444444444444444444444444444444444444444444444444444444444") ? 0 : 1 }' "$bc_cat"; then pass; else fail "appended after the options already there"; fi
if awk -F'\t' '$1=="cli" { exit ($9=="env=A=1;x86_64:source=npm:demo-x64#cli") ? 0 : 1 }' "$bc_cat"; then pass; else fail "an npm item never gets an x86_64:digest"; fi
cp "$bc_cat" "$bc_prefix/libexec/termux-launcher/tlstore/catalog.tsv"
OUT="$(env -i HOME="$BC_ROOT/home" PATH="/usr/bin:/bin" TLSTORE_PREFIX="$bc_prefix" \
    TLSTORE_CATALOG_URL="file://$BC_ROOT/none.tsv" TLSTORE_RELEASE_BASE="file://$BC_ROOT/none" \
    TLSTORE_ARCH=x86_64 /bin/sh "$TLSTORE" list --tsv 2>&1)"; ST=$?
if printf '%s' "$OUT" | grep -q $'^demo\t'; then pass; else fail "tlstore on x86_64 offers the row build-catalog.sh gave an x86_64:digest" "$OUT"; fi
cp "$BC_ROOT/SHA256SUMS.arm" "$BC_SUMS"
printf 'hand\tbinary\t1\t*\tbinaries:demo@1.0\t-\t-\tx86_64:digest=5555555555555555555555555555555555555555555555555555555555555555\tWritten by hand.\t-\t-\t0\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t0\t-\t-\n' >> "$bc_items"
OUT="$(cd "$BC_ROOT" && bash scripts/build-catalog.sh "$BC_SUMS" 2>&1)"; ST=$?
if [ "$ST" != 0 ]; then pass; else fail "a hand-written x86_64:digest is refused"; fi

# archive (Revision 14): digested like a binary, x86_64:digest included, and refused without
# an exe= that stays inside it.
bc_write_items "$bc_items" 1 Tools
printf '6666666666666666666666666666666666666666666666666666666666666666  app-aarch64\n' >> "$BC_SUMS"
printf '7777777777777777777777777777777777777777777777777777777777777777  app-x86_64\n' >> "$BC_SUMS"
printf 'app\tarchive\t1.0+abc1234.1\t*\tbinaries:app@1.0\t-\t-\texe=bin/app;command=app\tAn app.\t-\t-\t0\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t0\t-\t-\n' >> "$bc_items"
OUT="$(cd "$BC_ROOT" && bash scripts/build-catalog.sh "$BC_SUMS" 2>&1)"; ST=$?
if [ "$ST" = 0 ]; then pass; else fail "build-catalog.sh takes an archive row" "$OUT"; fi
if awk -F'\t' '$1=="app" { exit ($2=="archive" && $6=="6666666666666666666666666666666666666666666666666666666666666666" && $9=="exe=bin/app;command=app;x86_64:digest=7777777777777777777777777777777777777777777777777777777777777777") ? 0 : 1 }' "$bc_cat"; then pass; else fail "an archive gets its digest and x86_64:digest from SHA256SUMS as a binary does" "$(grep '^app' "$bc_cat" | cut -f2,6,9)"; fi
for bc_exe in "-" "exe=" "exe=/bin/app" "exe=../app" "exe=bin/../../app"; do
    bc_write_items "$bc_items" 1 Tools
    printf 'app\tarchive\t1.0\t*\tbinaries:app@1.0\t-\t-\t%s\tAn app.\t-\t-\t0\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t0\t-\t-\n' "$bc_exe" >> "$bc_items"
    OUT="$(cd "$BC_ROOT" && bash scripts/build-catalog.sh "$BC_SUMS" 2>&1)"; ST=$?
    if [ "$ST" != 0 ]; then pass; else fail "an archive with options '$bc_exe' is refused"; fi
done

# skill (Revision 20): digested like a binary, x86_64:digest included; a placeholder tag with no
# SHA256SUMS line stops the build.
bc_write_items "$bc_items" 1 Tools
printf '8888888888888888888888888888888888888888888888888888888888888888  skill-sk-aarch64\n' >> "$BC_SUMS"
printf '8888888888888888888888888888888888888888888888888888888888888888  skill-sk-x86_64\n' >> "$BC_SUMS"
printf 'sk\tskill\t09cd3773\t*\tbinaries:skill-sk@1.0\t-\t-\thidden=1\tA skill.\t-\t-\t0\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t0\t-\t-\n' >> "$bc_items"
OUT="$(cd "$BC_ROOT" && bash scripts/build-catalog.sh "$BC_SUMS" 2>&1)"; ST=$?
if [ "$ST" = 0 ]; then pass; else fail "build-catalog.sh takes a skill row" "$OUT"; fi
if awk -F'\t' '$1=="sk" { exit ($2=="skill" && $6=="8888888888888888888888888888888888888888888888888888888888888888" && $9=="hidden=1;x86_64:digest=8888888888888888888888888888888888888888888888888888888888888888") ? 0 : 1 }' "$bc_cat"; then pass; else fail "a skill gets its digest and x86_64:digest from SHA256SUMS as a binary does" "$(grep '^sk' "$bc_cat" | cut -f2,6,9)"; fi
bc_write_items "$bc_items" 1 Tools
printf 'sk\tskill\t09cd3773\t*\tbinaries:skill-new@bins-pending\t-\t-\thidden=1\tA skill.\t-\t-\t0\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t0\t-\t-\n' >> "$bc_items"
OUT="$(cd "$BC_ROOT" && bash scripts/build-catalog.sh "$BC_SUMS" 2>&1)"; ST=$?
if [ "$ST" != 0 ]; then pass; else fail "a skill row still waiting on its build stops the catalog"; fi
expect_out "naming the asset" "skill-new-aarch64 is not in"

rm -rf "$BC_ROOT"

echo
echo "== embed-ui-digests.sh, bins-plan.sh, bins-record.sh"
SHELL_LABEL=bins
BN_ROOT="$(mktemp -d)"
mkdir -p "$BN_ROOT/scripts" "$BN_ROOT/dist" "$BN_ROOT/assets"
cp "$repo/scripts/embed-ui-digests.sh" "$repo/scripts/bins-plan.sh" "$repo/scripts/bins-record.sh" "$BN_ROOT/scripts/"

# --- embed-ui-digests.sh: the signed script names the UI built beside it ---
cp "$TLSTORE" "$BN_ROOT/dist/tlstore"
printf 'the arm64 ui\n' > "$BN_ROOT/dist/tlstore-ui-arm64-v8a"
printf 'the x86_64 ui\n' > "$BN_ROOT/dist/tlstore-ui-x86_64"
if grep -qx 'TLSTORE_UI_SHA256_arm64_v8a=' "$TLSTORE" && grep -qx 'TLSTORE_UI_SHA256_x86_64=' "$TLSTORE"; then pass; else fail "engine/tlstore carries the two empty placeholder lines"; fi
OUT="$(bash "$BN_ROOT/scripts/embed-ui-digests.sh" "$BN_ROOT/dist" 2>&1)"; ST=$?
expect_status "embed-ui-digests.sh fills both lines in" 0
if grep -qx "TLSTORE_UI_SHA256_arm64_v8a=$(sha "$BN_ROOT/dist/tlstore-ui-arm64-v8a")" "$BN_ROOT/dist/tlstore"; then pass; else fail "the arm64-v8a line is that file's sha256"; fi
if grep -qx "TLSTORE_UI_SHA256_x86_64=$(sha "$BN_ROOT/dist/tlstore-ui-x86_64")" "$BN_ROOT/dist/tlstore"; then pass; else fail "the x86_64 line is that file's sha256"; fi
if [ "$(grep -c '^TLSTORE_UI_SHA256_' "$BN_ROOT/dist/tlstore")" = 2 ]; then pass; else fail "only the two placeholder lines carry a digest"; fi
if sh -n "$BN_ROOT/dist/tlstore" 2>/dev/null; then pass; else fail "the script is still a script afterwards"; fi
if [ "$(grep -vc '^TLSTORE_UI_SHA256_' "$BN_ROOT/dist/tlstore")" = "$(grep -vc '^TLSTORE_UI_SHA256_' "$TLSTORE")" ]; then pass; else fail "nothing else in the script changed"; fi
OUT="$(bash "$BN_ROOT/scripts/embed-ui-digests.sh" --check "$BN_ROOT/dist" 2>&1)"; ST=$?
expect_status "--check passes for the binaries it was filled from" 0
printf 'rebuilt since\n' >> "$BN_ROOT/dist/tlstore-ui-x86_64"
OUT="$(bash "$BN_ROOT/scripts/embed-ui-digests.sh" --check "$BN_ROOT/dist" 2>&1)"; ST=$?
if [ "$ST" != 0 ]; then pass; else fail "--check refuses a UI that changed after the digests were written"; fi
expect_out "and says which one" "tlstore-ui-x86_64"

# --- bins-plan.sh: the build matrix ---
OUT="$(bash "$BN_ROOT/scripts/bins-plan.sh" all 2>&1)"; ST=$?
expect_status "bins-plan.sh all" 0
expect_out "a per-edition tool gets a job per edition" '{"tool":"dawn","edition":"io.vaj.tl","arch":"aarch64","asset":"dawn-io.vaj.tl-aarch64"}'
expect_out "with the unsuffixed asset for com.termux" '{"tool":"dawn","edition":"com.termux","arch":"aarch64","asset":"dawn-aarch64"}'
expect_out "an edition-agnostic tool gets one job per processor" '{"tool":"btop","edition":"-","arch":"aarch64","asset":"btop-aarch64"}'
expect_out "x86_64 included" '{"tool":"btop","edition":"-","arch":"x86_64","asset":"btop-x86_64"}'
expect_out "a per-edition tool's x86_64 build for com.termux" '{"tool":"dawn","edition":"com.termux","arch":"x86_64","asset":"dawn-x86_64"}'
expect_no_out "and none for io.vaj.tl, which is aarch64 only" '"edition":"io.vaj.tl","arch":"x86_64"'
expect_out "the musl runtime is one job for two assets" '"asset":"musl-libgcc-aarch64,musl-libstdcxx-aarch64"'
expect_out "on each processor" '"asset":"musl-libgcc-x86_64,musl-libstdcxx-x86_64"'
expect_out "herdr-nightglass is one job for every processor, one tarball under both names" \
    '{"tool":"herdr-nightglass","edition":"-","arch":"any","asset":"herdr-nightglass-aarch64,herdr-nightglass-x86_64"}'
expect_out "mesa-wayland-egl is one job per processor, for the com.termux build" \
    '{"tool":"mesa-wayland-egl","edition":"-","arch":"x86_64","asset":"mesa-wayland-egl-x86_64"}'
expect_out "pulse-aaudio-sink is one job per processor, for the com.termux build" \
    '{"tool":"pulse-aaudio-sink","edition":"-","arch":"aarch64","asset":"pulse-aaudio-sink-aarch64"}'
expect_out "the launcher skills are one job for every processor, each tarball under both names" \
    '{"tool":"launcher-skills","edition":"-","arch":"any","asset":"skill-termux-launcher-aarch64,skill-termux-launcher-x86_64,skill-termux-launcher-speak-aarch64,skill-termux-launcher-speak-x86_64"}'
if command -v python3 >/dev/null 2>&1; then
    if printf '%s' "$OUT" | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if len(d["include"]) == 37 else 1)'; then pass; else fail "the matrix is JSON with thirty-seven entries" "$OUT"; fi
fi
OUT="$(bash "$BN_ROOT/scripts/bins-plan.sh" dawn,btop 2>&1)"; ST=$?
expect_status "bins-plan.sh with a comma list" 0
if [ "$(printf '%s' "$OUT" | grep -o '"tool"' | wc -l)" = 5 ]; then pass; else fail "dawn,btop is five jobs" "$OUT"; fi
OUT="$(bash "$BN_ROOT/scripts/bins-plan.sh" nonsense 2>&1)"; ST=$?
expect_status "an unknown tool is refused" 2

# --- bins-record.sh: SHA256SUMS lines and items.tsv tags after a build ---
printf 'built dawn\n' > "$BN_ROOT/assets/dawn-aarch64"
printf 'built dawn for vaj\n' > "$BN_ROOT/assets/dawn-io.vaj.tl-aarch64"
printf 'built btop\n' > "$BN_ROOT/assets/btop-aarch64"
{
    printf '1111111111111111111111111111111111111111111111111111111111111111  dawn-aarch64\n'
    printf '%s  btop-aarch64\n' "$(sha "$BN_ROOT/assets/btop-aarch64")"
    printf '2222222222222222222222222222222222222222222222222222222222222222  sigye-aarch64\n'
    printf '3333333333333333333333333333333333333333333333333333333333333333  hero/dawn.png\n'
} > "$BN_ROOT/SHA256SUMS"
bn_tail='-	-	-	Tools	-	0	-	-	-	-	-	-	-	-	-	binaries:scripts/pictures/dawn.jpg@2026.09.25-2	-	0	-	-'
{
    printf '# a comment line stays\n'
    printf 'dawn\tbinary\t0.1.3+0e958747.3\tcom.termux\tbinaries:dawn@2026.09.25-2\t%s\n' "$bn_tail"
    printf 'dawn\tbinary\t0.1.3+0e958747.3\tio.vaj.tl\tbinaries:dawn-io.vaj.tl@2026.09.25-2\t%s\n' "$bn_tail"
    printf 'btop\tbinary\t1.4.7\t*\tbinaries:btop@2026.09.25-2\t%s\n' "$bn_tail"
    printf 'sigye\tbinary\t0.6.0\t*\tbinaries:sigye@2026.09.02\t%s\n' "$bn_tail"
    printf 'fisher\tfile\t4.4.8\t*\thttps://example.invalid/fisher.fish\t%s\n' "$bn_tail"
} > "$BN_ROOT/scripts/items.tsv"
OUT="$(cd "$BN_ROOT" && bash scripts/bins-record.sh bins-2026.09.26 assets 2>"$BN_ROOT/record.err")"; ST=$?
expect_status "bins-record.sh" 0
if grep -qx "$(sha "$BN_ROOT/assets/dawn-aarch64")  dawn-aarch64" "$BN_ROOT/SHA256SUMS"; then pass; else fail "a rebuilt asset's SHA256SUMS line is replaced"; fi
if [ "$(head -1 "$BN_ROOT/SHA256SUMS")" = "$(sha "$BN_ROOT/assets/dawn-aarch64")  dawn-aarch64" ]; then pass; else fail "in place, keeping the line order"; fi
if grep -qx "$(sha "$BN_ROOT/assets/dawn-io.vaj.tl-aarch64")  dawn-io.vaj.tl-aarch64" "$BN_ROOT/SHA256SUMS"; then pass; else fail "a new asset's line is added"; fi
if grep -qx '2222222222222222222222222222222222222222222222222222222222222222  sigye-aarch64' "$BN_ROOT/SHA256SUMS" && grep -qx '3333333333333333333333333333333333333333333333333333333333333333  hero/dawn.png' "$BN_ROOT/SHA256SUMS"; then pass; else fail "lines for what was not built are untouched"; fi
if [ "$(grep -c . "$BN_ROOT/SHA256SUMS")" = 5 ]; then pass; else fail "SHA256SUMS has exactly the old lines plus the new asset" "$(cat "$BN_ROOT/SHA256SUMS")"; fi
if awk -F'\t' '$1=="dawn" && $4=="com.termux" { exit ($5=="binaries:dawn@bins-2026.09.26" && $3=="0.1.3+0e958747.4") ? 0 : 1 }' "$BN_ROOT/scripts/items.tsv"; then pass; else fail "a rebuilt +commit.N item moves to the tag with N bumped" "$(cat "$BN_ROOT/scripts/items.tsv")"; fi
if awk -F'\t' '$1=="dawn" && $4=="io.vaj.tl" { exit ($5=="binaries:dawn-io.vaj.tl@bins-2026.09.26" && $3=="0.1.3+0e958747.4") ? 0 : 1 }' "$BN_ROOT/scripts/items.tsv"; then pass; else fail "the other edition's row moves and bumps too"; fi
if awk -F'\t' '$1=="btop" { exit ($5=="binaries:btop@bins-2026.09.26" && $3=="1.4.7") ? 0 : 1 }' "$BN_ROOT/scripts/items.tsv"; then pass; else fail "an unchanged binary moves to the tag and keeps its version"; fi
if awk -F'\t' '$1=="sigye" { exit ($5=="binaries:sigye@2026.09.02" && $3=="0.6.0") ? 0 : 1 }' "$BN_ROOT/scripts/items.tsv"; then pass; else fail "a tool that was not built keeps its tag"; fi
if awk -F'\t' '$1=="dawn" { exit ($21=="binaries:scripts/pictures/dawn.jpg@2026.09.25-2") ? 0 : 1 }' "$BN_ROOT/scripts/items.tsv"; then pass; else fail "a path-style source in another column is left alone"; fi
if awk -F'\t' '$1=="fisher" { exit ($5=="https://example.invalid/fisher.fish") ? 0 : 1 }' "$BN_ROOT/scripts/items.tsv"; then pass; else fail "a plain URL source is left alone"; fi
if [ "$(head -1 "$BN_ROOT/scripts/items.tsv")" = "# a comment line stays" ]; then pass; else fail "comment lines survive"; fi
expect_out "the summary names the version bump" "0.1.3+0e958747.3 -> 0.1.3+0e958747.4"
if [ -s "$BN_ROOT/record.err" ]; then fail "nothing needed a hand" "$(cat "$BN_ROOT/record.err")"; else pass; fi
# A rebuilt binary at a plain upstream version: recorded, not bumped, and said so.
printf 'btop built again\n' > "$BN_ROOT/assets/btop-aarch64"
rm -f "$BN_ROOT/assets/dawn-aarch64" "$BN_ROOT/assets/dawn-io.vaj.tl-aarch64"
OUT="$(cd "$BN_ROOT" && bash scripts/bins-record.sh bins-2026.09.27 assets 2>"$BN_ROOT/record.err")"; ST=$?
expect_status "bins-record.sh for a plain-versioned rebuild" 0
if awk -F'\t' '$1=="btop" { exit ($5=="binaries:btop@bins-2026.09.27" && $3=="1.4.7") ? 0 : 1 }' "$BN_ROOT/scripts/items.tsv"; then pass; else fail "the row moves to the tag, version untouched"; fi
if grep -q 'bins-record: btop (\*): the binary changed but its version 1.4.7 did not' "$BN_ROOT/record.err"; then pass; else fail "and stderr says the version needs a hand" "$(cat "$BN_ROOT/record.err")"; fi
if awk -F'\t' '$1=="dawn" && $4=="com.termux" { exit ($5=="binaries:dawn@bins-2026.09.26") ? 0 : 1 }' "$BN_ROOT/scripts/items.tsv"; then pass; else fail "dawn, not in this build, keeps the earlier tag"; fi
# Both processors in one build: the x86_64 lines are recorded the same way, and an asset whose
# x86_64 build alone is new still moves its row and bumps a +commit.N version.
printf 'btop for x86_64\n' > "$BN_ROOT/assets/btop-x86_64"
printf 'built dawn\n' > "$BN_ROOT/assets/dawn-aarch64"
printf 'built dawn for x86_64\n' > "$BN_ROOT/assets/dawn-x86_64"
OUT="$(cd "$BN_ROOT" && bash scripts/bins-record.sh bins-2026.09.28 assets 2>"$BN_ROOT/record.err")"; ST=$?
expect_status "bins-record.sh for a build of both processors" 0
if grep -qx "$(sha "$BN_ROOT/assets/btop-x86_64")  btop-x86_64" "$BN_ROOT/SHA256SUMS" && grep -qx "$(sha "$BN_ROOT/assets/dawn-x86_64")  dawn-x86_64" "$BN_ROOT/SHA256SUMS"; then pass; else fail "the x86_64 assets' lines are added" "$(cat "$BN_ROOT/SHA256SUMS")"; fi
if grep -qx "$(sha "$BN_ROOT/assets/btop-aarch64")  btop-aarch64" "$BN_ROOT/SHA256SUMS"; then pass; else fail "beside the aarch64 ones"; fi
if awk -F'\t' '$1=="dawn" && $4=="com.termux" { exit ($5=="binaries:dawn@bins-2026.09.28" && $3=="0.1.3+0e958747.5") ? 0 : 1 }' "$BN_ROOT/scripts/items.tsv"; then pass; else fail "a new x86_64 build moves the row and bumps its build number" "$(grep '^dawn' "$BN_ROOT/scripts/items.tsv" | cut -f3-5)"; fi
if awk -F'\t' '$1=="dawn" && $4=="io.vaj.tl" { exit ($5=="binaries:dawn-io.vaj.tl@bins-2026.09.26") ? 0 : 1 }' "$BN_ROOT/scripts/items.tsv"; then pass; else fail "the aarch64-only edition's row stays where it was"; fi
if awk -F'\t' '$1=="btop" { exit ($5=="binaries:btop@bins-2026.09.28") ? 0 : 1 }' "$BN_ROOT/scripts/items.tsv"; then pass; else fail "btop moves with both builds"; fi
# A later aarch64-only rebuild moves the row to a tag without the x86_64 file: its line goes.
printf 'btop a third time\n' > "$BN_ROOT/assets/btop-aarch64"
bn_dawn_x86="$(sha "$BN_ROOT/assets/dawn-x86_64")"
rm -f "$BN_ROOT/assets/btop-x86_64" "$BN_ROOT/assets/dawn-aarch64" "$BN_ROOT/assets/dawn-x86_64"
OUT="$(cd "$BN_ROOT" && bash scripts/bins-record.sh bins-2026.09.29 assets 2>"$BN_ROOT/record.err")"; ST=$?
expect_status "bins-record.sh for an aarch64-only rebuild" 0
if grep -q '  btop-x86_64$' "$BN_ROOT/SHA256SUMS"; then fail "the x86_64 line not under the new tag is dropped" "$(cat "$BN_ROOT/SHA256SUMS")"; else pass; fi
if grep -q 'bins-record: btop-x86_64 was not part of this build' "$BN_ROOT/record.err"; then pass; else fail "and stderr says so" "$(cat "$BN_ROOT/record.err")"; fi
if grep -qx "$bn_dawn_x86  dawn-x86_64" "$BN_ROOT/SHA256SUMS"; then pass; else fail "another tool's x86_64 line is untouched"; fi
# An x86_64 build without its aarch64 one cannot move the row: nothing is recorded.
rm -f "$BN_ROOT/assets/btop-aarch64"
printf 'sigye for x86_64\n' > "$BN_ROOT/assets/sigye-x86_64"
bn_before="$(sha "$BN_ROOT/SHA256SUMS") $(sha "$BN_ROOT/scripts/items.tsv")"
OUT="$(cd "$BN_ROOT" && bash scripts/bins-record.sh bins-2026.09.30 assets 2>"$BN_ROOT/record.err")"; ST=$?
if [ "$ST" != 0 ]; then pass; else fail "an x86_64 build without its aarch64 one is refused"; fi
if [ "$bn_before" = "$(sha "$BN_ROOT/SHA256SUMS") $(sha "$BN_ROOT/scripts/items.tsv")" ]; then pass; else fail "and nothing is changed"; fi
# --- keep-older.sh: a build stays for older launchers while the next one moves on ---
cp "$repo/scripts/keep-older.sh" "$repo/scripts/build-catalog.sh" "$BN_ROOT/scripts/"
rm -f "$BN_ROOT/assets/"*
printf 'btop before\n' > "$BN_ROOT/assets/btop-aarch64"
printf 'btop before, x86_64\n' > "$BN_ROOT/assets/btop-x86_64"
bn_old="$(sha "$BN_ROOT/assets/btop-aarch64")"; bn_old_x86="$(sha "$BN_ROOT/assets/btop-x86_64")"
printf '%s  btop-aarch64\n%s  btop-x86_64\n' "$bn_old" "$bn_old_x86" > "$BN_ROOT/SHA256SUMS"
bn_rest='-	-	host=launcher	A monitor.	Tools	-	0	-	-	-	-	-	-	-	-	-	-	-	1	-	-'
printf 'btop\tbinary\t1.4.7+tl.1\t*\tbinaries:btop@bins-1\t%s\n' "$bn_rest" > "$BN_ROOT/scripts/items.tsv"
bn_part='-	-	hidden=1	A part.	Tools	-	0	-	-	-	-	-	-	-	-	-	-	-	0	-'
{
    printf 'shim\tfile\t1\t*\tbinaries:shims/shim@ref1\t%s\tbinaries:readme/shim.md@ref1\n' "$bn_part"
    printf 'web\tfile\t1\t*\thttps://example.invalid/v1/web.fish\t%s\t-\n' "$bn_part"
    printf 'plain\tpkg\t-\t*\tplain\t%s\t-\n' "$bn_part"
} >> "$BN_ROOT/scripts/items.tsv"
bn_dig() { printf "%064d" "$1"; }
printf '%s  shims/shim\n%s  readme/shim.md\n' "$(bn_dig 1)" "$(bn_dig 2)" >> "$BN_ROOT/SHA256SUMS"
# What the address holds is the address itself, so each one has its own digest.
mkdir -p "$BN_ROOT/bin"
printf '#!/bin/sh\nwhile [ $# -gt 1 ]; do [ "$1" != -o ] || out="$2"; shift; done\nprintf %%s "$1" > "$out"\n' > "$BN_ROOT/bin/curl"
chmod 755 "$BN_ROOT/bin/curl"
OUT="$(bash "$BN_ROOT/scripts/keep-older.sh" btop nonsense 2>&1)"; ST=$?
expect_status "keep-older.sh wants a launcher version" 2
OUT="$(bash "$BN_ROOT/scripts/keep-older.sh" nosuch 2.0.0 2>&1)"; ST=$?
expect_status "and an item that is there" 1
OUT="$(bash "$BN_ROOT/scripts/keep-older.sh" plain 2.0.0 2>&1)"; ST=$?
expect_status "which is not a package from elsewhere" 1
OUT="$(bash "$BN_ROOT/scripts/keep-older.sh" btop 2.0.0-pre.13 2>&1)"; ST=$?
expect_status "keep-older.sh" 0
for bn_i in shim web; do bash "$BN_ROOT/scripts/keep-older.sh" "$bn_i" 2.0.0-pre.13 > /dev/null; done
# The next versions of the two: the file in git has a new line and ref, the other a new address.
sed -i -e "s|^.*  shims/shim\$|$(bn_dig 3)  shims/shim|" -e "s|^.*  readme/shim.md\$|$(bn_dig 4)  readme/shim.md|" "$BN_ROOT/SHA256SUMS"
awk -F '\t' -v OFS='\t' '$8 !~ /kept=1/ { gsub(/@ref1/, "@ref2"); gsub(/v1\/web/, "v2/web") } { print }' "$BN_ROOT/scripts/items.tsv" > "$BN_ROOT/moved" && mv "$BN_ROOT/moved" "$BN_ROOT/scripts/items.tsv"
printf 'btop after\n' > "$BN_ROOT/assets/btop-aarch64"
printf 'btop after, x86_64\n' > "$BN_ROOT/assets/btop-x86_64"
OUT="$(cd "$BN_ROOT" && bash scripts/bins-record.sh bins-2 assets 2>&1)"; ST=$?
expect_status "bins-record.sh after it" 0
OUT="$(cd "$BN_ROOT" && PATH="$BN_ROOT/bin:$PATH" bash scripts/build-catalog.sh 2>&1)"; ST=$?
expect_status "build-catalog.sh with a kept row" 0
bn_rows="$(awk -F '\t' '$1 == "shim" { print $5, $6, $29 }' "$BN_ROOT/dist/catalog.tsv")"
if [ "$bn_rows" = "binaries:shims/shim@ref2 $(bn_dig 3) $(bn_dig 4)
binaries:shims/shim@ref1 $(bn_dig 1) $(bn_dig 2)" ]; then pass; else fail "a kept file from git keeps its digest and its readme's" "$bn_rows"; fi
bn_rows="$(awk -F '\t' '$1 == "web" { print $5, $6 }' "$BN_ROOT/dist/catalog.tsv")"
if [ "$bn_rows" = "https://example.invalid/v2/web.fish $(printf 'https://example.invalid/v2/web.fish' | sha256sum | cut -d' ' -f1)
https://example.invalid/v1/web.fish $(printf 'https://example.invalid/v1/web.fish' | sha256sum | cut -d' ' -f1)" ]; then pass; else fail "and so does one from an address" "$bn_rows"; fi
bn_rows="$(awk -F '\t' '$1 == "btop" { print $3, $5, $6, $9 }' "$BN_ROOT/dist/catalog.tsv")"
bn_want="1.4.7+tl.2 binaries:btop@bins-2 $(sha "$BN_ROOT/assets/btop-aarch64") host=launcher;min-launcher=2.0.0-pre.13;x86_64:digest=$(sha "$BN_ROOT/assets/btop-x86_64")
1.4.7+tl.1 binaries:btop@bins-1 $bn_old host=launcher;kept=1;x86_64:digest=$bn_old_x86"
if [ "$bn_rows" = "$bn_want" ]; then pass; else fail "the newest build is for the newer launcher, the kept one keeps its tag and digests" "$bn_rows"; fi
OUT="$(bash "$BN_ROOT/scripts/keep-older.sh" btop 2.0.0-pre.12 2>&1)"; ST=$?
expect_status "keep-older.sh refuses a launcher the item is past already" 1
expect_out "and says which it is for" "btop is for 2.0.0-pre.13 and newer already"
# A second one: both older builds stay, newest first.
OUT="$(bash "$BN_ROOT/scripts/keep-older.sh" btop 2.1.0 2>&1)"; ST=$?
expect_status "keep-older.sh again" 0
bn_rows="$(awk -F '\t' '$1 == "btop" { print $3, $8 }' "$BN_ROOT/scripts/items.tsv")"
if [ "$bn_rows" = "1.4.7+tl.2 host=launcher;min-launcher=2.1.0
1.4.7+tl.2 host=launcher;min-launcher=2.0.0-pre.13;kept=1
1.4.7+tl.1 host=launcher;kept=1" ]; then pass; else fail "each build keeps the launchers it had" "$bn_rows"; fi
grep -v '@bins-1$' "$BN_ROOT/SHA256SUMS" > "$BN_ROOT/sums" && mv "$BN_ROOT/sums" "$BN_ROOT/SHA256SUMS"
OUT="$(cd "$BN_ROOT" && PATH="$BN_ROOT/bin:$PATH" bash scripts/build-catalog.sh 2>&1)"; ST=$?
expect_status "a kept row without its digest stops the catalog" 1
expect_out "and says what writes it" "btop-aarch64@bins-1 is not in"
rm -rf "$BN_ROOT"

# --- herdr-nightglass and the herdr-app start script ---------------------------------------------
# The wrapper is POSIX sh and runs under Termux's dash, so each case runs under every shell here.
# A fake item tree sits at <fake ~>/.local/lib/herdr-nightglass, so a bare environment (no HOME)
# finds the fake ~ by walking up from the script.
echo
echo "== herdr-nightglass and the herdr-app start script"
NG_SRC="$repo/recipes/cross/herdr-nightglass/herdr-nightglass"
NG_START="$repo/recipes/cross/build-herdr-gui.sh"
ng_shells=(sh)
command -v dash >/dev/null 2>&1 && ng_shells+=(dash)
command -v busybox >/dev/null 2>&1 && ng_shells+=("busybox sh")
for ng_entry in "${ng_shells[@]}"; do
    IFS=' ' read -r -a SHCMD <<< "$ng_entry"
    SHELL_LABEL="herdr-nightglass under $ng_entry"
    NG="$(mktemp -d)"
    NG_HOME="$NG/home"
    NG_ITEM="$NG_HOME/.local/lib/herdr-nightglass"
    NG_HAPP="$NG/happ"
    mkdir -p "$NG_ITEM/bin" "$NG_ITEM/share/nightglass/layouts" "$NG_ITEM/share/nightglass/mods/nightglass" "$NG_ITEM/share/nightglass/themes"
    cp "$NG_SRC" "$NG_ITEM/bin/herdr-nightglass"
    chmod 755 "$NG_ITEM/bin/herdr-nightglass"
    printf 'abc1234-000000000001\n' > "$NG_ITEM/share/nightglass/BUILD"
    printf '{"a":1}\n' > "$NG_ITEM/share/nightglass/layouts/nightglass.json"
    printf '{"a":2}\n' > "$NG_ITEM/share/nightglass/layouts/nightglass-phone.json"
    printf 'main\n' > "$NG_ITEM/share/nightglass/mods/nightglass/main.js"
    printf '<svg/>\n' > "$NG_ITEM/share/nightglass/mods/nightglass/a b.svg"
    printf '{"t":1}\n' > "$NG_ITEM/share/nightglass/themes/nightglass.json"
    NG_ENV="HOME=$NG_HOME HERDR_APP_HOME=$NG_HAPP"
    # ng <args> — the wrapper in a bare environment plus $NG_ENV.
    # shellcheck disable=SC2086
    ng() { env -i PATH="$PATH" $NG_ENV "${SHCMD[@]}" "$NG_ITEM/bin/herdr-nightglass" "$@"; }

    # a. install
    mkdir -p "$NG_HAPP/layouts" "$NG_HAPP/mods/nightglass" "$NG_HAPP/themes"
    printf 'mine\n' > "$NG_HAPP/layouts/mine.json"
    printf 'extra\n' > "$NG_HAPP/mods/nightglass/extra.js"
    printf 'old\n' > "$NG_HAPP/themes/tokyo-night.json"
    OUT="$(ng install 2>&1)"; ST=$?
    expect_status "install exits 0" 0
    expect_out "install names the count" "(5 files)"
    expect_out "install says how to switch" "Switch with: herdr-nightglass phone   or   herdr-nightglass desktop"
    expect_out "install mentions the old tokyo-night files" "Old tokyo-night layouts, mods and themes are still in"
    expect_content "install copies a layout" "$NG_HAPP/layouts/nightglass-phone.json" '{"a":2}'
    expect_content "install copies a name with a space" "$NG_HAPP/mods/nightglass/a b.svg" '<svg/>'
    expect_content "install writes the stamp" "$NG_HAPP/.nightglass-version" "abc1234-000000000001"
    expect_content "install keeps an unrelated file" "$NG_HAPP/layouts/mine.json" mine
    expect_content "install keeps another file of the mod's folder" "$NG_HAPP/mods/nightglass/extra.js" extra
    expect_content "install keeps the tokyo-night theme" "$NG_HAPP/themes/tokyo-night.json" old
    if [ "$(find "$NG_HAPP" -name '.nightglass-tmp.*' | wc -l)" = 0 ]; then pass; else fail "install leaves no temp file"; fi
    OUT="$(ng 2>&1)"; ST=$?
    expect_out "no argument installs" "Installed the Nightglass layouts"
    rm -f "$NG_HAPP/themes/tokyo-night.json"
    OUT="$(ng install 2>&1)"; ST=$?
    expect_no_out "no tokyo-night line when there is none" "tokyo-night"

    # b. where the Herdr home is
    rm -rf "$NG/xdg"
    OUT="$(env -i PATH="$PATH" HOME="$NG_HOME" XDG_CONFIG_HOME="$NG/xdg" "${SHCMD[@]}" "$NG_ITEM/bin/herdr-nightglass" install 2>&1)"; ST=$?
    expect_file "XDG_CONFIG_HOME/herdr-app is used" "$NG/xdg/herdr-app/layouts/nightglass.json"
    OUT="$(env -i PATH="$PATH" HOME="$NG_HOME" XDG_CONFIG_HOME= HERDR_APP_HOME= "${SHCMD[@]}" "$NG_ITEM/bin/herdr-nightglass" install 2>&1)"; ST=$?
    expect_file "empty values count as unset: HOME/.config/herdr-app" "$NG_HOME/.config/herdr-app/layouts/nightglass.json"
    rm -rf "$NG_HOME/.config"
    OUT="$(env -i PATH="$PATH" "${SHCMD[@]}" "$NG_ITEM/bin/herdr-nightglass" install 2>&1)"; ST=$?
    expect_status "no HOME at all still installs" 0
    expect_file "HOME unset: the fake ~ is found from the script's place" "$NG_HOME/.config/herdr-app/layouts/nightglass.json"
    rm -rf "$NG_HOME/.config"

    # c. sync
    rm -rf "$NG_HAPP"
    OUT="$(ng sync 2>&1)"; ST=$?
    expect_status "sync with no stamp exits 0" 0
    if [ -z "$OUT" ]; then pass; else fail "sync prints nothing"; fi
    expect_file "sync with no stamp installs" "$NG_HAPP/mods/nightglass/main.js"
    printf 'edited\n' > "$NG_HAPP/mods/nightglass/main.js"
    OUT="$(ng sync 2>&1)"; ST=$?
    expect_content "sync with the stamp current does nothing" "$NG_HAPP/mods/nightglass/main.js" edited
    printf 'older-build\n' > "$NG_HAPP/.nightglass-version"
    OUT="$(ng sync 2>&1)"; ST=$?
    expect_status "sync with another stamp exits 0" 0
    if [ -z "$OUT" ]; then pass; else fail "and is silent"; fi
    expect_content "and copies the files again" "$NG_HAPP/mods/nightglass/main.js" main
    expect_content "and stamps the build" "$NG_HAPP/.nightglass-version" "abc1234-000000000001"

    # d. remove
    printf 'mine\n' > "$NG_HAPP/layouts/mine.json"
    printf 'extra\n' > "$NG_HAPP/mods/nightglass/extra.js"
    printf 'old\n' > "$NG_HAPP/themes/tokyo-night.json"
    OUT="$(ng remove 2>&1)"; ST=$?
    expect_status "remove exits 0" 0
    expect_out "remove counts the files it deleted" "(5 files)"
    expect_no_file "remove deletes a layout" "$NG_HAPP/layouts/nightglass.json"
    expect_no_file "remove deletes a name with a space" "$NG_HAPP/mods/nightglass/a b.svg"
    expect_no_file "remove deletes a theme" "$NG_HAPP/themes/nightglass.json"
    expect_content "remove keeps an unrelated layout" "$NG_HAPP/layouts/mine.json" mine
    expect_content "remove keeps the mod folder's other file" "$NG_HAPP/mods/nightglass/extra.js" extra
    expect_content "remove keeps the tokyo-night theme" "$NG_HAPP/themes/tokyo-night.json" old
    expect_file "remove keeps layouts/" "$NG_HAPP/layouts"
    expect_content "remove stamps removed" "$NG_HAPP/.nightglass-version" removed
    printf 'x\n' > "$NG_HAPP/mods/nightglass/main.js"
    OUT="$(ng sync 2>&1)"; ST=$?
    expect_content "sync does not put removed files back" "$NG_HAPP/mods/nightglass/main.js" x
    rm -f "$NG_HAPP/mods/nightglass/extra.js" "$NG_HAPP/mods/nightglass/main.js"
    OUT="$(ng remove 2>&1)"; ST=$?
    expect_no_file "remove takes an emptied mod folder with it" "$NG_HAPP/mods/nightglass"
    expect_file "but never mods/ itself" "$NG_HAPP/mods"
    OUT="$(NG_ENV="HOME=$NG_HOME HERDR_APP_HOME=$NG/none" ng remove 2>&1)"; ST=$?
    expect_status "remove with no Herdr home exits 0" 0
    expect_out "and says nothing is installed" "Nothing is installed"
    expect_no_file "and creates nothing" "$NG/none"

    # e. phone and desktop
    NG_GUI="$NG_HOME/.local/lib/herdr-gui"
    mkdir -p "$NG_GUI/libexec"
    rm -rf "$NG_HAPP"
    printf '#!/bin/sh\nprintf "%%s|" "$@" > "%s/args"\nprintf "%%s" "$HERDR_APP_HOME" > "%s/apphome"\n' "$NG" "$NG" > "$NG_GUI/libexec/herdr-app"
    chmod 755 "$NG_GUI/libexec/herdr-app"
    OUT="$(ng phone 2>&1)"; ST=$?
    expect_status "phone with a window open exits 0" 0
    expect_out "and says it switched" "Switched the Herdr app to nightglass-phone\."
    expect_out "and installed first when the stamp was missing" "Installed the Nightglass layouts"
    expect_content "the client got the layout.switch call" "$NG/args" "do|layout.switch|--name|nightglass-phone|"
    expect_content "and the Herdr home" "$NG/apphome" "$NG_HAPP"
    OUT="$(ng desktop 2>&1)"; ST=$?
    expect_content "desktop passes nightglass" "$NG/args" "do|layout.switch|--name|nightglass|"
    expect_no_out "and does not install again" "Installed"
    printf '#!/bin/sh\necho "herdr-app: no Herdr window at /x: refused" >&2\nexit 1\n' > "$NG_GUI/libexec/herdr-app"
    OUT="$(ng phone 2>&1)"; ST=$?
    expect_status "no window open exits 0" 0
    expect_out "and says the app is not open" "The Herdr app is not open\. The layout is installed"
    printf '#!/bin/sh\necho "herdr-app: something broke" >&2\nexit 1\n' > "$NG_GUI/libexec/herdr-app"
    OUT="$(ng phone 2>&1)"; ST=$?
    expect_status "another failure exits 1" 1
    expect_out "and shows the client's message" "something broke"
    rm -rf "$NG_GUI"
    OUT="$(ng phone 2>&1)"; ST=$?
    expect_status "no client exits 1" 1
    expect_out "and names the item to install" "tlstore install herdr-gui"

    # f. help
    OUT="$(ng --help 2>&1)"; ST=$?
    expect_status "--help exits 0" 0
    expect_out "--help lists sync" "sync "
    expect_out "--help shows the Herdr home" "$NG_HAPP"
    OUT="$(ng bogus 2>&1)"; ST=$?
    expect_status "an unknown argument exits 2" 2
    rm -rf "$NG"
done

# The start script, extracted from the recipe, runs the item's sync before the app and never stops
# the app because of it.
for ng_entry in "${ng_shells[@]}"; do
    IFS=' ' read -r -a SHCMD <<< "$ng_entry"
    SHELL_LABEL="herdr-app start script under $ng_entry"
    NG="$(mktemp -d)"
    mkdir -p "$NG/lib/herdr-gui/bin" "$NG/lib/herdr-gui/libexec" "$NG/usr/share/vulkan/icd.d"
    awk '/^cat > "\$stage\/bin\/herdr-app" <<.EOF.$/ { on = 1; next } /^EOF$/ { on = 0 } on' "$NG_START" > "$NG/lib/herdr-gui/bin/herdr-app"
    chmod 755 "$NG/lib/herdr-gui/bin/herdr-app"
    printf '{}\n' > "$NG/usr/share/vulkan/icd.d/x.json"
    printf '#!/bin/sh\necho "ran $*" > "%s/ran"\n' "$NG" > "$NG/lib/herdr-gui/libexec/herdr-app"
    chmod 755 "$NG/lib/herdr-gui/libexec/herdr-app"
    # ngs <args> — the start script in a bare environment.
    ngs() { env -i PATH="$PATH" HOME="$NG/home" PREFIX="$NG/usr" "${SHCMD[@]}" "$NG/lib/herdr-gui/bin/herdr-app" "$@"; }
    OUT="$(ngs one two 2>&1)"; ST=$?
    expect_status "the start script runs with no nightglass item" 0
    expect_content "and the app got its arguments" "$NG/ran" "ran one two"
    expect_no_file "and no Herdr home was made" "$NG/home"
    rm -f "$NG/ran"
    mkdir -p "$NG/lib/herdr-nightglass/bin"
    printf '#!/bin/sh\necho "$1" > "%s/called"\n' "$NG" > "$NG/lib/herdr-nightglass/bin/herdr-nightglass"
    chmod 755 "$NG/lib/herdr-nightglass/bin/herdr-nightglass"
    OUT="$(ngs go 2>&1)"; ST=$?
    expect_content "the item is called with sync" "$NG/called" sync
    expect_content "and the app still ran" "$NG/ran" "ran go"
    rm -f "$NG/ran" "$NG/called"
    printf '#!/bin/sh\necho "nightglass broke" >&2\necho "and said so"\nexit 3\n' > "$NG/lib/herdr-nightglass/bin/herdr-nightglass"
    OUT="$(ngs again 2>&1)"; ST=$?
    expect_status "an item that fails does not stop the app" 0
    expect_content "the app ran" "$NG/ran" "ran again"
    if [ -z "$OUT" ]; then pass; else fail "and nothing from the item is printed"; fi
    rm -rf "$NG"
done

# --- upstream-watch.sh: ours against theirs, and the bump, with a +tl.N row ---
# The script runs from a copy of the tree (it writes the items.tsv and the recipes beside it),
# with the real recipes, so their pin lines keep the shape a bump rewrites. gh and curl are stubs
# that answer from files: releases/latest per upstream, and the assets a bump downloads and
# checks. herdr's row carries the store's build number (0.9.5+tl.N), which reads as upstream's
# 0.9.5; kitten's is a plain version, as every row was before.
echo
echo "== upstream-watch.sh"
SHELL_LABEL=upstream-watch
UW="$(mktemp -d)"
mkdir -p "$UW/scripts" "$UW/recipes/cross" "$UW/dist" "$UW/bin" "$UW/fx/assets"
# herdr is built from a pinned commit now (a commit-style row), so the asset style, still
# supported for an upstream's own release binary, is covered by a fixture: the copy's herdr row is
# the old asset one, over a fixture recipe with an asset recipe's pin lines. The commit style is
# covered below, against the real build-herdr.sh.
sed -e '/^herdr-\(gui\|core\) /d' -e 's#^herdr .*#herdr      herdrdev/herdr           asset=herdr-linux-{arch}  recipes/cross/fetch-herdr.sh      HERDR      herdr#' \
    "$repo/scripts/upstream-watch.sh" > "$UW/scripts/upstream-watch.sh"
grep -q 'fetch-herdr.sh' "$UW/scripts/upstream-watch.sh" || fail "the fixture row replaced herdr's"
cat > "$UW/recipes/cross/fetch-herdr.sh" <<'EOF'
#!/bin/bash
# a fixture: an asset-style recipe's pin lines
HERDR_VERSION=${HERDR_VERSION:-v0.9.5}
case "$TL_ARCH" in
    aarch64) HERDR_SHA256=0000000000000000000000000000000000000000000000000000000000000000 ;;
    x86_64)  HERDR_SHA256=1111111111111111111111111111111111111111111111111111111111111111 ;;
esac
EOF
for uw_r in build-btop build-fastfetch build-kitten build-sigye build-tuios; do
    cp "$repo/recipes/cross/$uw_r.sh" "$UW/recipes/cross/"
done
uw_herdr="$(sed -n 's/^HERDR_VERSION=\${HERDR_VERSION:-v\([^}]*\)}$/\1/p' "$UW/recipes/cross/fetch-herdr.sh")"
uw_kitten="$(sed -n 's/^KITTY_TAG=\${KITTY_TAG:-v\([^}]*\)}$/\1/p' "$UW/recipes/cross/build-kitten.sh")"
cat > "$UW/bin/gh" <<'EOF'
#!/bin/sh
# gh api repos/<owner>/<repo>/releases/latest --jq .tag_name
# gh api repos/<owner>/<repo>/releases/tags/<tag> --jq '<the digest of one named asset>'
case "$2" in
    */releases/latest)
        r="${2#repos/}"; r="${r%/releases/latest}"
        awk -v r="$r" '$1 == r { print $2; f = 1 } END { exit !f }' "$UW_FX/latest" ;;
    */releases/tags/*)
        a="$(printf '%s' "$4" | sed 's/.*select(.name == "\([^"]*\)").*/\1/')"
        [ -f "$UW_FX/assets/$a" ] || exit 1
        printf 'sha256:%s\n' "$(sha256sum "$UW_FX/assets/$a" | cut -d' ' -f1)" ;;
    *) exit 1 ;;
esac
EOF
cat > "$UW/bin/curl" <<'EOF'
#!/bin/sh
# curl ... -o <file> <url>: the url's last segment, from the fixture's assets.
out=""; url=""
while [ $# -gt 0 ]; do
    case "$1" in -o) out="$2"; shift ;; -*) ;; *) url="$1" ;; esac
    shift
done
[ -f "$UW_FX/assets/${url##*/}" ] || exit 22
cp "$UW_FX/assets/${url##*/}" "$out"
EOF
chmod 755 "$UW/bin/gh" "$UW/bin/curl"
printf 'herdr for aarch64\n' > "$UW/fx/assets/herdr-linux-aarch64"
printf 'herdr for x86_64\n' > "$UW/fx/assets/herdr-linux-x86_64"
uw_tail=$'-\t-\t-\tTools\t-'
# uw_items <herdr's version> — the copy's items.tsv: herdr at that version, kitten at its pin.
uw_items() {
    {
        printf '# a comment line\n'
        printf 'herdr\tarchive\t%s\t*\tbinaries:herdr@bins-1\t%s\n' "$1" "$uw_tail"
        printf 'kitten\tbinary\t%s\t*\tbinaries:kitten@bins-1\t%s\n' "$uw_kitten" "$uw_tail"
        # A build kept for older launchers: never looked at, never moved.
        printf 'herdr\tarchive\t0.0.1\t*\tbinaries:herdr@bins-0\t-\t-\tkept=1\tTools\t-\n'
    } > "$UW/scripts/items.tsv"
}
# The last store release still has herdr at upstream's plain version, under an older tag.
printf 'herdr\tbinary\t%s\t*\tbinaries:herdr@bins-0\n' "$uw_herdr" > "$UW/dist/catalog.tsv"
uw() { OUT="$(UW_FX="$UW/fx" PATH="$UW/bin:$PATH" bash "$UW/scripts/upstream-watch.sh" "$@" 2>&1)"; ST=$?; }
# uw_col <item> <column> — a column of the item's --check --tsv line in OUT.
uw_col() { printf '%s\n' "$OUT" | awk -F '\t' -v i="$1" -v c="$2" '$1 == i { print $c }'; }
uw_ver() {
    awk -F '\t' -v i="$1" '$1 == i && $8 == "kept=1" && $3 != "0.0.1" { print "the kept row moved" }
        $1 == i && $8 != "kept=1" { print $3 }' "$UW/scripts/items.tsv"
}

printf 'herdrdev/herdr v%s\nkovidgoyal/kitty v%s\n' "$uw_herdr" "$uw_kitten" > "$UW/fx/latest"
uw_items "$uw_herdr+tl.3"
uw --check --tsv
expect_status "--check runs against the copy" 0
if [ "$(uw_col herdr 5)" = current ]; then pass; else fail "a +tl.N row at the recipe's pin is current, not a mismatch" "$(uw_col herdr 0)"; fi
if [ "$(uw_col herdr 2)" = "$uw_herdr" ]; then pass; else fail "and ours is the recipe's version, without the suffix" "$(uw_col herdr 0)"; fi
if [ "$(uw_col herdr 7)" = no ]; then pass; else fail "nothing is owed while upstream has not moved" "$(uw_col herdr 0)"; fi
if [ "$(uw_col kitten 5)" = current ]; then pass; else fail "a plain row at its pin is current, as before" "$(uw_col kitten 0)"; fi
uw_items "0.0.1+tl.3"
uw --check --tsv
if [ "$(uw_col herdr 5)" = mismatch ]; then pass; else fail "a +tl.N row at another version is still a mismatch" "$(uw_col herdr 0)"; fi
uw --check
expect_out "and the line names the row's whole version" "items.tsv says 0.0.1+tl.3"

printf 'herdrdev/herdr v99.0.0\nkovidgoyal/kitty v99.1.0\n' > "$UW/fx/latest"
uw_items "$uw_herdr+abc.2"
uw_before="$(sha "$UW/scripts/items.tsv") $(sha "$UW/recipes/cross/fetch-herdr.sh")"
uw --bump herdr
if [ "$ST" != 0 ]; then pass; else fail "a bump refuses a suffix other than +tl.N"; fi
expect_out "and says to settle it by hand" "settle this one by hand"
if [ "$uw_before" = "$(sha "$UW/scripts/items.tsv") $(sha "$UW/recipes/cross/fetch-herdr.sh")" ]; then pass; else fail "writing nothing"; fi

uw_items "$uw_herdr+tl.3"
uw --check --tsv
if [ "$(uw_col herdr 5)" = behind ]; then pass; else fail "a +tl.N row is behind a newer upstream" "$(uw_col herdr 0)"; fi
uw --bump herdr
expect_status "--bump herdr" 0
if [ "$(uw_ver herdr)" = "99.0.0+tl.0" ]; then pass; else fail "a +tl.N row moves to the new version with +tl.0" "$(uw_ver herdr)"; fi
if grep -qx 'HERDR_VERSION=${HERDR_VERSION:-v99.0.0}' "$UW/recipes/cross/fetch-herdr.sh"; then pass; else fail "the recipe's version pin moves"; fi
if grep -q "^ *aarch64) *HERDR_SHA256=$(sha "$UW/fx/assets/herdr-linux-aarch64") ;;" "$UW/recipes/cross/fetch-herdr.sh" &&
    grep -q "^ *x86_64) *HERDR_SHA256=$(sha "$UW/fx/assets/herdr-linux-x86_64") ;;" "$UW/recipes/cross/fetch-herdr.sh"; then pass; else fail "and both digests, from the downloads"; fi
if [ "$(uw_ver kitten)" = "$uw_kitten" ]; then pass; else fail "another item's row is untouched" "$(uw_ver kitten)"; fi
if [ "$(head -1 "$UW/scripts/items.tsv")" = "# a comment line" ]; then pass; else fail "comment lines survive the bump"; fi
uw --bump kitten
expect_status "--bump kitten" 0
if [ "$(uw_ver kitten)" = "99.1.0" ]; then pass; else fail "a plain row moves to the plain new version, as before" "$(uw_ver kitten)"; fi
if grep -qx 'KITTY_TAG=${KITTY_TAG:-v99.1.0}' "$UW/recipes/cross/build-kitten.sh"; then pass; else fail "with its recipe's tag"; fi
uw --check --tsv
if [ "$(uw_col herdr 5)" = current ] && [ "$(uw_col herdr 2)" = 99.0.0 ]; then pass; else fail "after the bump herdr is current at 99.0.0" "$(uw_col herdr 0)"; fi
if [ "$(uw_col herdr 7)" = yes ]; then pass; else fail "and a release is owed: newer than the released version, on a new bins tag" "$(uw_col herdr 0)"; fi
uw --bump herdr 99.0.0
expect_out "a second bump to the same tag has nothing to do" "already at 99.0.0"
if [ "$(uw_ver herdr)" = "99.0.0+tl.0" ]; then pass; else fail "and leaves the row alone" "$(uw_ver herdr)"; fi
rm -rf "$UW"

# The commit style, with the real herdr recipe: a bump moves the commit (with its # v<tag> comment)
# and the version, and the row to <version>+tl.0. git ls-remote answers from a stub.
UW="$(mktemp -d)"
mkdir -p "$UW/scripts" "$UW/recipes/cross" "$UW/dist" "$UW/bin" "$UW/fx"
cp "$repo/scripts/upstream-watch.sh" "$UW/scripts/"
cp "$repo/recipes/cross/build-herdr.sh" "$UW/recipes/cross/"
uw_herdr="$(sed -n 's/^HERDR_VERSION="\([^"]*\)".*/\1/p' "$UW/recipes/cross/build-herdr.sh")"
cat > "$UW/bin/gh" <<'EOF'
#!/bin/sh
# gh api repos/<owner>/<repo>/releases/latest --jq .tag_name
r="${2#repos/}"; r="${r%/releases/latest}"
awk -v r="$r" '$1 == r { print $2; f = 1 } END { exit !f }' "$UW_FX/latest"
EOF
cat > "$UW/bin/git" <<'EOF'
#!/bin/sh
# git ls-remote <url> <refs...>: one peeled commit for the tag
printf '%s\trefs/tags/v99.0.0^{}\n' 0123456789abcdef0123456789abcdef01234567
EOF
chmod 755 "$UW/bin/gh" "$UW/bin/git"
printf 'herdrdev/herdr v99.0.0\n' > "$UW/fx/latest"
printf 'herdr\tarchive\t%s+tl.3\t*\tbinaries:herdr@bins-1\t-\t-\t-\tTools\t-\n' "$uw_herdr" > "$UW/scripts/items.tsv"
uw --check --tsv
if [ "$(uw_col herdr 5)" = behind ] && [ "$(uw_col herdr 2)" = "$uw_herdr" ]; then pass; else fail "herdr (commit style) reads its version from the recipe and is behind" "$(uw_col herdr 0)"; fi
uw --bump herdr
expect_status "--bump herdr, commit style" 0
if grep -qx 'HERDR_COMMIT="0123456789abcdef0123456789abcdef01234567"   # v99.0.0' "$UW/recipes/cross/build-herdr.sh" &&
    grep -qx 'HERDR_VERSION="99.0.0"' "$UW/recipes/cross/build-herdr.sh"; then pass; else fail "the commit and version pins move"; fi
if [ "$(uw_ver herdr)" = "99.0.0+tl.0" ]; then pass; else fail "and the row goes to 99.0.0+tl.0" "$(uw_ver herdr)"; fi
rm -rf "$UW"

# The @tags source (herdr-gui, herdr-core: upstreams with git tags and no releases): "theirs" is the
# highest stable vX.Y.Z tag from git ls-remote, and a +<commit>.N row bumps to <ver>+<commit>.0.
UW="$(mktemp -d)"
mkdir -p "$UW/scripts" "$UW/recipes/cross" "$UW/dist" "$UW/bin" "$UW/fx"
sed "/^\(herdr\|btop\|fastfetch\|kitten\|tuios\|sigye\|fisher\) /d" "$repo/scripts/upstream-watch.sh" > "$UW/scripts/upstream-watch.sh"
cp "$repo/recipes/cross/build-herdr-gui.sh" "$repo/recipes/cross/build-herdr-core.sh" "$UW/recipes/cross/"
# Fixed pins, so these cases do not follow the real recipes as they move.
sed -i -e 's/^APP_COMMIT="[0-9a-f]*".*/APP_COMMIT="adf94cb2c9b6f1cadbb31c51f84114b1aa332f0a"   # v0.1.13/' \
    -e 's/^APP_VERSION="[^"]*"/APP_VERSION="0.1.13"/' "$UW/recipes/cross/build-herdr-gui.sh"
sed -i -e 's/^CORE_COMMIT="[0-9a-f]*".*/CORE_COMMIT="9ce385d9c8abb041dd4437476d770365b3fb5282"   # v0.1.18/' \
    -e 's/^CORE_VERSION="[^"]*"/CORE_VERSION="0.1.18"/' "$UW/recipes/cross/build-herdr-core.sh"
cat > "$UW/bin/gh" <<'EOF'
#!/bin/sh
exit 1
EOF
cat > "$UW/bin/git" <<'EOF'
#!/bin/sh
# git ls-remote --tags <url>: lightweight, annotated (the peeled commit is pinned) and unstable tags, unsorted
printf '1111111111111111111111111111111111111111\trefs/tags/v0.1.9\n'
printf '2222222222222222222222222222222222222222\trefs/tags/v0.1.16-rc1\n'
printf '3333333333333333333333333333333333333333\trefs/tags/v0.1.100\n'
printf '4444444444444444444444444444444444444444\trefs/tags/v0.1.101\n'
printf '5555555555555555555555555555555555555555\trefs/tags/v0.1.101^{}\n'
printf '6666666666666666666666666666666666666666\trefs/tags/v0.2.0-beta\n'
printf '7777777777777777777777777777777777777777\trefs/tags/nightly\n'
EOF
chmod 755 "$UW/bin/gh" "$UW/bin/git"
{
    printf 'herdr-gui\tarchive\t0.1.13+adf94cb.9\t*\tbinaries:herdr-gui@bins-1\t-\t-\t-\tTools\t-\n'
    printf 'herdr-core\tarchive\t0.1.18+9ce385d.3\t*\tbinaries:herdr-core@bins-1\t-\t-\t-\tTools\t-\n'
} > "$UW/scripts/items.tsv"
uw --check --tsv
if [ "$(uw_col herdr-gui 4)" = v0.1.101 ] && [ "$(uw_col herdr-gui 5)" = behind ]; then pass; else fail "herdr-gui's theirs is the highest stable tag, numerically, ignoring pre-releases and peels" "$(uw_col herdr-gui 0)"; fi
if [ "$(uw_col herdr-gui 2)" = 0.1.13 ] && [ "$(uw_col herdr-core 5)" = behind ]; then pass; else fail "ours is the recipe's version, row suffix aside" "$(uw_col herdr-core 0)"; fi
uw --bump herdr-gui
expect_status "--bump herdr-gui from tags" 0
if grep -qx 'APP_COMMIT="5555555555555555555555555555555555555555"   # v0.1.101' "$UW/recipes/cross/build-herdr-gui.sh" &&
    grep -qx 'APP_VERSION="0.1.101"' "$UW/recipes/cross/build-herdr-gui.sh"; then pass; else fail "the commit and version pins move to the tag's commit"; fi
if [ "$(uw_ver herdr-gui)" = "0.1.101+5555555.0" ]; then pass; else fail "a +<commit>.N row goes to <ver>+<commit7>.0" "$(uw_ver herdr-gui)"; fi
if [ "$(uw_ver herdr-core)" = "0.1.18+9ce385d.3" ]; then pass; else fail "the other row is untouched" "$(uw_ver herdr-core)"; fi
rm -rf "$UW"

# --- upstream-notes.sh: which items, which releases are new, the rating, Discord, the dedupe ---
# The script runs from a copy of the tree with a fixture items.tsv and an upstream-watch.sh that
# only knows --list. gh and curl are stubs that answer from files: releases, tags and compare
# results per repository, the issue "Upstream notes" as one file, NanoGPT's replies in sequence,
# and a record of every Discord post. Nothing reaches the network.
echo
echo "== upstream-notes.sh"
SHELL_LABEL=upstream-notes
UN="$(mktemp -d)"
mkdir -p "$UN/scripts" "$UN/bin" "$UN/fx"
cp "$repo/scripts/upstream-notes.sh" "$UN/scripts/"
printf '#!/bin/sh\n[ "$1" = --list ] && printf "watched\\nother-watched\\n"\n' > "$UN/scripts/upstream-watch.sh"
un_row() { printf '%s\t%s\t%s\t*\t%s\t-\t-\t-\t%s\tTools\t%s\n' "$1" "$2" "$3" "$4" "$5" "$6"; }
{
    printf '# a comment line\n'
    un_row alpha binary 1.2.0+abc1234.1 binaries:alpha@bins-1 "Alpha, a thing." org/alpha
    un_row alpha binary 1.2.0+abc1234.1 binaries:alpha-ed@bins-1 "Alpha, a thing." org/alpha
    un_row beta archive v0.5.0 binaries:beta@bins-1 "Beta." org/beta
    un_row gamma binary 1.0 binaries:gamma@bins-1 "No upstream." -
    un_row delta pkg - delta "A pkg." org/delta
    un_row eps npm-musl latest npm:eps#eps "Follows npm." org/eps
    un_row watched binary 1.0 binaries:watched@bins-1 "Auto-bumped." org/watched
    un_row zeta archive 1.0 binaries:zeta@bins-1 "Nothing published." org/zeta
} > "$UN/scripts/items.tsv"
cat > "$UN/bin/gh" <<'GHEOF'
#!/bin/sh
echo "gh $*" >> "$UN_FX/gh.log"
case "$1 $2" in
    "api --paginate")
        r="${3#repos/}"; r="${r%\?per_page=100}"
        case "$r" in
            */releases) f="$UN_FX/$(echo "${r%/releases}" | tr / _).releases" ;;
            */tags) f="$UN_FX/$(echo "${r%/tags}" | tr / _).tags" ;;
        esac
        case "$r" in
            */releases) [ -f "$f" ] || f="$UN_FX/empty.json"; jq -c "$5" "$f" ;;
            *) [ -f "$f" ] || exit 0; jq -r "$5" "$f" ;;
        esac ;;
    "api repos/"*)
        c="${2#repos/}"; c="${c#*/compare/}"
        f="$UN_FX/compare.$(echo "$c" | tr / _)"
        [ -f "$f" ] || exit 1
        jq -r "$4" "$f" ;;
    "issue list") [ -f "$UN_FX/issue" ] && echo 7 ;;
    "issue view") cat "$UN_FX/issue" ;;
    "issue create"|"issue edit")
        while [ $# -gt 0 ]; do [ "$1" = --body-file ] && cp "$2" "$UN_FX/issue"; shift; done
        echo "https://github.com/x/y/issues/7" ;;
    *) exit 1 ;;
esac
exit 0
GHEOF
cat > "$UN/bin/curl" <<'CURLEOF'
#!/bin/sh
out=""; cfg=""; data=""; url=""
while [ $# -gt 0 ]; do
    case "$1" in
        -o) out="$2"; shift ;;
        --config) cfg="$(cat "$2")"; shift ;;
        --data-binary) data="${2#@}"; shift ;;
        -w|-X|-H|--max-time) shift ;;
        -*) ;;
        *) url="$1" ;;
    esac
    shift
done
if [ "$url" = "https://nano.test/v1" ]; then
    n=$(( $(cat "$UN_FX/nano.n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$UN_FX/nano.n"
    cp "$data" "$UN_FX/nano.req.$n"
    printf '%s\n' "$cfg" > "$UN_FX/nano.cfg.$n"
    f="$UN_FX/nano.resp.$n"; [ -f "$f" ] || f="$UN_FX/nano.resp"
    cp "$f" "$out"; echo 200
else
    n=$(( $(cat "$UN_FX/hook.n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$UN_FX/hook.n"
    cp "$data" "$UN_FX/hook.$n"
    printf '%s' "$cfg" | grep -q 'hooks.test/secret' || { echo 000; exit 0; }
    : > "$out"; cat "$UN_FX/hook.code" 2>/dev/null || echo 204
fi
CURLEOF
chmod 755 "$UN/bin/gh" "$UN/bin/curl"
echo '[]' > "$UN/fx/empty.json"
cat > "$UN/fx/org_alpha.releases" <<'EOF'
[
 {"tag_name":"v1.3.0","html_url":"https://github.com/org/alpha/releases/tag/v1.3.0","body":"Fixes a crash on startup.\r\n","draft":false,"prerelease":false},
 {"tag_name":"v1.10.0","html_url":"https://github.com/org/alpha/releases/tag/v1.10.0","body":"","draft":false,"prerelease":false},
 {"tag_name":"v2.0.0-rc1","html_url":"https://github.com/org/alpha/releases/tag/v2.0.0-rc1","body":"rc","draft":false,"prerelease":true},
 {"tag_name":"v1.9.0","html_url":"https://github.com/org/alpha/releases/tag/v1.9.0","body":"a draft","draft":true,"prerelease":false},
 {"tag_name":"v1.11.0-beta","html_url":"https://github.com/org/alpha/releases/tag/v1.11.0-beta","body":"beta","draft":false,"prerelease":false},
 {"tag_name":"nightly","html_url":"https://github.com/org/alpha/releases/tag/nightly","body":"n","draft":false,"prerelease":false},
 {"tag_name":"v1.2.0","html_url":"https://github.com/org/alpha/releases/tag/v1.2.0","body":"ours","draft":false,"prerelease":false},
 {"tag_name":"v1.1.0","html_url":"https://github.com/org/alpha/releases/tag/v1.1.0","body":"older","draft":false,"prerelease":false}
]
EOF
printf '%s\n' '{"total_commits":3,"commits":[{"commit":{"message":"Speed up the parser\n\nlong body"}},{"commit":{"message":"Fix @everyone leak"}}]}' > "$UN/fx/compare.v1.3.0...v1.10.0"
printf 'v0.6.0\n0.7.0\nv0.5.0\n0.8.0-rc1\njunk\n' | jq -R . | jq -s 'map({name: .})' > "$UN/fx/org_beta.tags"
printf '%s\n' '{"total_commits":1,"commits":[{"commit":{"message":"Tag six"}}]}' > "$UN/fx/compare.v0.5.0...v0.6.0"
printf '%s\n' '{"total_commits":1,"commits":[{"commit":{"message":"Tag seven"}}]}' > "$UN/fx/compare.v0.6.0...0.7.0"
# un_src <code>: run <code> in a shell that has sourced the script, with the stubs and a work dir.
un_src() {
    OUT="$(UN_FX="$UN/fx" PATH="$UN/bin:$PATH" bash -c 'source "$1/scripts/upstream-notes.sh"; W="$(mktemp -d)"; '"$1" _ "$UN" 2>&1)"; ST=$?
}

un_src 'candidates | cut -f1,3,5'
expect_status "candidates runs" 0
if [ "$OUT" = "$(printf 'alpha\torg/alpha\tbinaries:alpha@bins-1\nbeta\torg/beta\tbinaries:beta@bins-1\nzeta\torg/zeta\tbinaries:zeta@bins-1')" ]; then pass
else fail "candidates: upstream set, not pkg, not latest, not watched, one line per item"; fi
un_src 'ours_of v1.2.0+abc.1; ours_of 0.13.4+c140fc1.1; ours_of 2.0'
if [ "$OUT" = "$(printf '1.2.0\n0.13.4\n2.0')" ]; then pass; else fail "ours is the version before the +suffix, without a v"; fi

un_src 'lookup org/alpha 1.2.0; echo "$LK_STATUS $LK_LATEST $LK_COUNT"; cat "$W/links"; cat "$W/notes"'
if printf '%s\n' "$OUT" | head -1 | grep -qx 'new 1.10.0 2'; then pass; else fail "semver: 1.10.0 is latest, rc, draft, suffixed and non-version tags skipped" "$(printf '%s' "$OUT" | head -1)"; fi
expect_out "the links are ascending, with their urls" "^v1.3.0	https://github.com/org/alpha/releases/tag/v1.3.0"
expect_no_out "no prerelease or draft is listed" "v2.0.0-rc1\|v1.9.0\|v1.11.0-beta\|nightly\|v1.1.0"
if printf '%s\n' "$OUT" | grep '^## v1.10.0$\|^## v1.3.0$' | tr '\n' ' ' | grep -qx '## v1.10.0 ## v1.3.0 '; then pass; else fail "notes are newest first"; fi
expect_out "a body is kept" "Fixes a crash on startup"
expect_out "an empty body becomes commit subjects since the previous release" "commit subjects since v1.3.0"
expect_out "the first line of each message" "^- Speed up the parser$"
expect_out "and a note when the compare API listed fewer commits" "1 more commits not listed"
un_src 'lookup org/alpha 1.10.0; echo "$LK_STATUS"; lookup org/alpha v1.11.0; echo "$LK_STATUS"'
if [ "$OUT" = "$(printf 'current\ncurrent')" ]; then pass; else fail "at or past the latest stable release is current"; fi
un_src 'lookup org/beta 0.5.0; echo "$LK_STATUS $LK_LATEST $LK_COUNT"; cat "$W/links"; cat "$W/notes"'
if printf '%s\n' "$OUT" | head -1 | grep -qx 'new 0.7.0 2'; then pass; else fail "a repo with no releases is read by its tags: v and bare, no suffix" "$(printf '%s' "$OUT" | head -1)"; fi
expect_out "a tag's notes are its commit subjects" "^- Tag seven$"
expect_out "from the previous tag" "commit subjects since v0.6.0"
un_src 'lookup org/zeta 1.0; echo "$LK_STATUS"'
if [ "$OUT" = none ]; then pass; else fail "no releases and no tags is none, not an error"; fi
un_src 'NOTES_CAP=20; printf "%s" "0123456789012345678901234567890123456789" | cap_text; NOTES_CAP=100; printf abc | cap_text'
if [ "$OUT" = "$(printf '01234567890123456789\n[... 20 more chars omitted]\nabc')" ]; then pass; else fail "the cap says how much it dropped, and leaves short text alone"; fi

un_src 'is_marked alpha 1.3.0 "alpha 1.3.0 2026-01-01
beta 0.7.0 2026-01-01" && echo y; is_marked alpha 1.4.0 "alpha 1.3.0 d" || echo n; is_marked al 1.3.0 "alpha 1.3.0 d" || echo n2'
if [ "$OUT" = "$(printf 'y\nn\nn2')" ]; then pass; else fail "dedupe: a mark matches the item and the version exactly"; fi

# The whole run, against the stubs.
UN_NANO_GOOD='{"choices":[{"message":{"content":"```json\n{\"verdict\":\"rebuild-now\",\"summary\":\"Fixes a crash. @everyone <@999> see [x](http://evil) **bold**\",\"key_changes\":[\"a\",\"b\",\"c\",\"d\",\"e\",\"f\"]}\n```"}}]}'
un_reset() { rm -f "$UN"/fx/nano.* "$UN"/fx/hook.* "$UN/fx/issue" "$UN/fx/gh.log"; : > "$UN/fx/summary"; }
# un_run <args...>; the environment comes from UNENV, a list of VAR=value words.
un_run() {
    # shellcheck disable=SC2086
    OUT="$(env -u NANOGPT_API_KEY -u DISCORD_WEBHOOK_URL -u DISCORD_USER_ID -u DRY_RUN $UNENV UN_FX="$UN/fx" GITHUB_STEP_SUMMARY="$UN/fx/summary" \
        NANOGPT_URL=https://nano.test/v1 GITHUB_REPOSITORY=x/y PATH="$UN/bin:$PATH" bash "$UN/scripts/upstream-notes.sh" "$@" 2>&1)"; ST=$?
}
un_reset
printf 'not json at all' > "$UN/fx/nano.resp.1"
printf '%s' "$UN_NANO_GOOD" > "$UN/fx/nano.resp"
UNENV="NANOGPT_API_KEY=sk-secret-key-123 DISCORD_WEBHOOK_URL=https://hooks.test/secret DISCORD_USER_ID=424242424242 NANOGPT_MODEL=m/x"
un_run
expect_status "a full run" 0
if [ "$(cat "$UN/fx/nano.n")" = 3 ]; then pass; else fail "invalid JSON is asked for again once (alpha 2 tries, beta 1, none for current items)" "$(cat "$UN/fx/nano.n")"; fi
if jq -e '.response_format and .model == "m/x"' "$UN/fx/nano.req.1" >/dev/null && jq -e 'has("response_format") | not' "$UN/fx/nano.req.2" >/dev/null; then pass
else fail "the first try asks for a JSON object, the retry does not rely on it; the model is the variable"; fi
if jq -e '.messages[1].content | contains("<release_notes>") and contains("Fixes a crash on startup") and contains("Alpha, a thing.") and contains("Termux") and contains("our own patches")' "$UN/fx/nano.req.1" >/dev/null; then pass
else fail "the prompt: description, platform, fork, notes in a delimited block"; fi
if grep -q 'sk-secret-key-123' "$UN/fx/nano.cfg.1" && ! grep -q 'sk-secret-key-123' "$UN/fx/nano.req.1" && ! printf '%s' "$OUT" | grep -q 'sk-secret-key-123' && ! grep -q 'sk-secret-key-123' "$UN/fx/summary"; then pass
else fail "the key goes to curl in its config only, never into the body, the output or the summary"; fi
if [ "$(cat "$UN/fx/hook.n")" = 2 ]; then pass; else fail "one Discord post per item with news" "$(cat "$UN/fx/hook.n" 2>/dev/null)"; fi
if jq -e '.allowed_mentions == {"parse":[],"users":["424242424242"]} and (.content | startswith("<@424242424242>"))' "$UN/fx/hook.1" >/dev/null; then pass
else fail "rebuild-now with DISCORD_USER_ID mentions only that user"; fi
if jq -e '.embeds[0].description | (contains("<@") or contains("[x](") or contains("**bold**") or contains("@everyone")) | not' "$UN/fx/hook.1" >/dev/null &&
    jq -e '.embeds[0].description | contains("Verdict: rebuild-now") and contains("Releases") and contains("v1.10.0") and (contains("- f") | not)' "$UN/fx/hook.1" >/dev/null; then pass
else fail "the model's text cannot mention, link or format, at most 5 key changes, and links to the releases"; fi
if jq -e '.embeds[0].title == "alpha: 1.2.0 → 1.10.0" and (.embeds[0].description | length) < 4096' "$UN/fx/hook.1" >/dev/null; then pass; else fail "the title says ours → theirs"; fi
if grep -q '^<!-- notified alpha 1.10.0 ' "$UN/fx/issue" && grep -q '^<!-- notified beta 0.7.0 ' "$UN/fx/issue"; then pass; else fail "the issue records what Discord accepted"; fi
if grep -q '| alpha | 1.2.0 | 1.10.0 | 2 new | rebuild-now | yes |' "$UN/fx/summary" && grep -q 'zeta.*skipped' "$UN/fx/summary"; then pass; else fail "the step summary has the table, with the skipped item's note"; fi
un_run
if [ "$(cat "$UN/fx/hook.n")" = 2 ] && [ "$(cat "$UN/fx/nano.n")" = 3 ]; then pass; else fail "a second run posts and rates nothing again"; fi
if grep -q 'already notified' "$UN/fx/summary"; then pass; else fail "and says so"; fi

# No key: unrated, with a warning. No webhook: summary only, nothing recorded.
un_reset
UNENV="DISCORD_WEBHOOK_URL=https://hooks.test/secret"
un_run
expect_out "no key warns" "NANOGPT_API_KEY is not set"
if [ ! -e "$UN/fx/nano.n" ] && jq -e '.allowed_mentions == {"parse":[]} and (.embeds[0].description | contains("unrated"))' "$UN/fx/hook.1" >/dev/null; then pass
else fail "no key: no model call, posted unrated, no mention"; fi
un_reset
printf '%s' "$UN_NANO_GOOD" > "$UN/fx/nano.resp"
UNENV="NANOGPT_API_KEY=k"
un_run
expect_out "no webhook warns" "DISCORD_WEBHOOK_URL is not set"
if [ ! -e "$UN/fx/hook.n" ] && [ ! -e "$UN/fx/issue" ] && grep -q '| alpha | 1.2.0 | 1.10.0 | 2 new | rebuild-now | no: no webhook |' "$UN/fx/summary"; then pass
else fail "no webhook: summary only, and nothing recorded as notified"; fi
# A failed POST leaves the item un-notified and turns the run red.
un_reset
printf '%s' "$UN_NANO_GOOD" > "$UN/fx/nano.resp"; echo 400 > "$UN/fx/hook.code"
UNENV="NANOGPT_API_KEY=k DISCORD_WEBHOOK_URL=https://hooks.test/secret"
un_run
expect_status "a failed webhook POST fails the run" 1
if [ ! -e "$UN/fx/issue" ]; then pass; else fail "and records nothing"; fi
# Dry run: rates and prints, posts nothing, writes nothing.
un_reset
printf '%s' "$UN_NANO_GOOD" > "$UN/fx/nano.resp"
UNENV="NANOGPT_API_KEY=k DISCORD_WEBHOOK_URL=https://hooks.test/secret"
un_run --dry-run
expect_status "--dry-run" 0
if [ ! -e "$UN/fx/hook.n" ] && [ ! -e "$UN/fx/issue" ] && ! grep -q 'issue create\|issue edit' "$UN/fx/gh.log"; then pass; else fail "a dry run posts nothing and writes no issue"; fi
expect_out "but rates and prints" '"verdict": "rebuild-now"'
rm -rf "$UN"

echo
# ---------------------------------------------------------------------------
# The Neovim colour scheme nvim-theme installs
# ---------------------------------------------------------------------------

# The store's nvim-colors/nvim-palette rows still resolve against the pinned
# commit in catalog.tsv, but the working copy of that colour scheme moved into
# the theme-templates pack (and its palette module became a rendered template),
# so this section only runs where the old working copy is still checked out.
# scripts/theme-templates/check.sh covers the pack's own copy.
NVIMDIR="$repo/docs/en/examples/nvim"
if [ -d "$NVIMDIR" ] && command -v nvim >/dev/null 2>&1; then
    echo "== the Neovim colour scheme"
    SHELL_LABEL=nvim
    nvroot="$(mktemp -d)"
    mkdir -p "$nvroot/home/.termux"
    cat > "$nvroot/probe.lua" <<'PROBE'
vim.cmd.colorscheme "launcher-material"
-- Every group the scheme promises to paint, in the families a config actually
-- reads: buffer, syntax, chrome, diagnostics, treesitter, git.
local need = {
  "Normal", "NormalFloat", "Comment", "Constant", "String", "Identifier",
  "Function", "Statement", "Keyword", "Type", "Special", "Error", "Todo",
  "LineNr", "CursorLine", "Visual", "Search", "Pmenu", "PmenuSel",
  "StatusLine", "StatusLineNC", "DiagnosticError", "DiagnosticWarn",
  "DiagnosticInfo", "DiagnosticHint", "@keyword", "@string", "@function",
  "@type", "@comment", "GitSignsAdd", "DiffAdd", "DiffChange", "DiffDelete",
}
local missing = {}
for _, group in ipairs(need) do
  local hl = vim.api.nvim_get_hl(0, { name = group, link = false })
  if not (hl.fg or hl.bg or hl.sp) then
    table.insert(missing, group)
  end
end
local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
io.stdout:write(("colors_name=%s missing=%s normal_fg=%06X\n"):format(
  tostring(vim.g.colors_name),
  #missing == 0 and "none" or table.concat(missing, ","),
  normal.fg or 0))
PROBE
    cat > "$nvroot/palette.sh" <<'PALETTE'
export TERMUX_MATERIAL_TERMINAL_BACKGROUND='#1A1111'
export TERMUX_MATERIAL_TERMINAL_FOREGROUND='#F1DEDD'
export TERMUX_MATERIAL_TERMINAL_COLOR1='#FF5449'
export TERMUX_MATERIAL_TERMINAL_COLOR2='#4CAF50'
export TERMUX_MATERIAL_TERMINAL_COLOR3='#FFC107'
export TERMUX_MATERIAL_TERMINAL_COLOR4='#4D9BE6'
export TERMUX_MATERIAL_TERMINAL_COLOR5='#C77DFF'
export TERMUX_MATERIAL_TERMINAL_COLOR6='#4DD0E1'
export TERMUX_MATERIAL_TERMINAL_COLOR8='#8C7A78'
export TERMUX_MATERIAL_TERMINAL_COLOR9='#FF8A80'
export TERMUX_MATERIAL_TERMINAL_COLOR10='#81C784'
export TERMUX_MATERIAL_TERMINAL_COLOR11='#FFD54F'
export TERMUX_MATERIAL_TERMINAL_COLOR12='#82B1FF'
export TERMUX_MATERIAL_TERMINAL_COLOR13='#E1BEE7'
export TERMUX_MATERIAL_TERMINAL_COLOR14='#80DEEA'
export TERMUX_MATERIAL_TERMINAL_COLOR15='#FFFFFF'
export TERMUX_MATERIAL_ON_SURFACE_VARIANT='#D8C2C0'
export TERMUX_MATERIAL_SURFACE_CONTAINER='#271D1D'
export TERMUX_MATERIAL_SURFACE_CONTAINER_HIGH='#322828'
export TERMUX_MATERIAL_SURFACE_CONTAINER_HIGHEST='#3D3232'
export TERMUX_MATERIAL_OUTLINE='#A08C8B'
export TERMUX_MATERIAL_OUTLINE_VARIANT='#534343'
export TERMUX_MATERIAL_PRIMARY='#FFB4AB'
export TERMUX_MATERIAL_TERTIARY='#E7BF8F'
export TERMUX_MATERIAL_ERROR='#FF5449'
PALETTE

    nvprobe() {
        OUT="$(HOME="$nvroot/home" nvim --headless -u NONE \
            --cmd "set rtp^=$NVIMDIR" -l "$nvroot/probe.lua" 2>&1)"
        ST=$?
    }

    # No palette yet — plain Termux, or before the first wallpaper.
    rm -f "$nvroot/home/.termux/material-colors.sh"
    nvprobe
    expect_status "the colour scheme loads with no wallpaper palette" 0
    expect_out "it names itself" "colors_name=launcher-material"
    expect_out "every group it promises is painted" "missing=none"
    expect_out "the fixed palette is used" "normal_fg=ABB2BF"

    # With the palette the launcher writes on a wallpaper change.
    cp "$nvroot/palette.sh" "$nvroot/home/.termux/material-colors.sh"
    nvprobe
    expect_status "the colour scheme loads from the wallpaper palette" 0
    expect_out "it still names itself" "colors_name=launcher-material"
    expect_out "every group is still painted" "missing=none"
    expect_out "the wallpaper's foreground is used" "normal_fg=F1DEDD"

    rm -rf "$nvroot"
else
    echo "== nvim is not installed — the colour scheme was not loaded"
    SKIP=$((SKIP + 1))
fi

echo "== installer suite (scripts/test-install.sh)"
ti_out="$("$repo/scripts/test-install.sh" "$@" 2>&1)"
echo "$ti_out" | sed 's/^/   /' | tail -3
ti_line="$(echo "$ti_out" | grep '^passed ' | tail -1)"
if [ -n "$ti_line" ]; then
    read -r _ ti_p _ ti_f _ ti_s <<<"${ti_line//,/}"
    PASS=$((PASS + ti_p)); FAIL=$((FAIL + ti_f)); SKIP=$((SKIP + ti_s))
    [ "$ti_f" = 0 ] || FAILED_NAMES+=("test-install.sh")
else
    FAIL=$((FAIL + 1)); FAILED_NAMES+=("test-install.sh did not finish")
fi

# Revision 15 (what large Termux packages take, and a package that adds a package source) has a
# file of its own, so it can run alone: scripts/test-weight.sh [shell...].
echo "== package sizes and sources (scripts/test-weight.sh)"
tw_out="$("$repo/scripts/test-weight.sh" "$@" 2>&1)"
echo "$tw_out" | sed 's/^/   /' | tail -3
tw_line="$(echo "$tw_out" | grep '^passed ' | tail -1)"
if [ -n "$tw_line" ]; then
    read -r _ tw_p _ tw_f _ tw_s <<<"${tw_line//,/}"
    PASS=$((PASS + tw_p)); FAIL=$((FAIL + tw_f)); SKIP=$((SKIP + tw_s))
    [ "$tw_f" = 0 ] || FAILED_NAMES+=("test-weight.sh")
else
    FAIL=$((FAIL + 1)); FAILED_NAMES+=("test-weight.sh did not finish")
fi

echo
if command -v shellcheck >/dev/null 2>&1; then
    echo "== shellcheck -s sh"
    if shellcheck -s sh "$TLSTORE" "$repo/scripts/install.sh" "$repo/recipes/cross/herdr-nightglass/herdr-nightglass"; then
        echo "   clean"
    else
        FAIL=$((FAIL + 1))
        FAILED_NAMES+=("shellcheck")
    fi
else
    echo "== shellcheck is not installed — not run"
fi

# --- the shipped items.tsv: mesa-wayland-egl is installable by name, so never hidden ---
MESA_ROW=$(awk -F'\t' '$1=="mesa-wayland-egl"' "$(dirname "$0")/items.tsv")
if [ -n "$MESA_ROW" ] && ! printf '%s' "$MESA_ROW" | awk -F'\t' '{ exit ($8 ~ /(^|;)hidden=1(;|$)/) ? 0 : 1 }'; then pass; else fail "mesa-wayland-egl is a visible item, so install by name plans it"; fi

echo
echo "passed $PASS, failed $FAIL, skipped $SKIP"
if [ "$FAIL" != 0 ]; then
    printf '  %s\n' "${FAILED_NAMES[@]}"
    exit 1
fi
exit 0
