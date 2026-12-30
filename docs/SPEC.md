# tlstore — the launcher's tool store

`tlstore` (aliases `tl`, `tls`) is a small package-manager-style CLI shipped inside the launcher
APK. It installs, lists, updates and removes the tools and configs the launcher shows off but does
not ship: the showcase binaries from `PickleHik3/tlstore`, the opinionated shell
configs from `docs/en/examples`, apt/pacman packages, and Claude Code. It replaces the interactive
`setup-launcher` script (which stays, but points here).

Written 2026-09-06. Decisions here are settled; raise, do not silently change.

## Shape

- One POSIX `sh` program, `app/src/main/assets/tlstore/tlstore`, no bash-isms (Termux `sh` is dash).
  Runtime needs only the bootstrap: `curl`, `tar`, `sha256sum`, `sha512sum`, `base64`, `od`, `sed`,
  `awk`. Optional: `fzf` (picker), `patchelf` (npm-musl), `minisign` (catalog refresh).
- The app writes it on every start (`TlstoreInstaller`, modelled on `app/x11/X11CliInstaller`):
  `$PREFIX/bin/tlstore`, symlinks `$PREFIX/bin/tl` and `$PREFIX/bin/tls`,
  `$PREFIX/libexec/termux-launcher/tlstore/{catalog.tsv,trusted.pub,.installed}`. Marker comment
  `# written by termux-launcher` in the script's first lines; a foreign `tlstore`/`tl`/`tls` is left
  alone and reported, never overwritten.
- User state: `~/.local/share/tlstore/installed.tsv` (what tlstore installed, with files; columns
  `name kind version when files source digest prev_version prev_source prev_digest` — the last five
  were added for `rollback`, are appended only, and older rows without them read as empty ones, so
  an item installed before them has no earlier version to go back to until it updates once),
  `~/.local/share/tlstore/held` (names `hold` keeps out of `upgrade`, one per line),
  `~/.local/share/tlstore/catalog.tsv` (verified refreshed catalog, optional),
  `~/.cache/tlstore/` (downloads). Payloads go to `~/.local/bin/<name>` and `~/.local/lib/<name>/`,
  never `$PREFIX/bin` (a bootstrap reinstall wipes it; apt owns names there). Replaced user files
  get a timestamped `.bak` beside them, as setup-launcher does today.
- Edition/prefix is read from `$PREFIX` (`/data/data/<app package>/files/usr`); env override
  `TLSTORE_PREFIX` for tests on a Linux host.

## Catalog

Tab-separated, UTF-8, `#` comment lines, one header comment carrying the serial:

```
# tlstore catalog	serial=2026090601
# name	kind	version	prefixes	source	digest	target	requires	options	summary
```

Columns:

| column | meaning |
|---|---|
| `name` | `[a-z0-9][a-z0-9-]*`, unique per prefix set |
| `kind` | `pkg` \| `binary` \| `archive` (Revision 14) \| `file` \| `file-once` \| `script` \| `npm-musl` \| `npm-android` \| `bundle` |
| `version` | `-` for pkg/bundle; upstream version for binary/file/script; `latest` or pinned for npm-musl |
| `prefixes` | `*` or comma list of app packages (`com.termux`, `io.vaj.tl`, `com.termux.launcher.nix`) |
| `source` | `pkg`: space-separated package names. `binary`/`file`/`file-once`/`script`: a URL, or `binaries:<asset>@<tag>` (→ `https://github.com/PickleHik3/tlstore/releases/download/<tag>/<asset>-<arch>`, a release asset, `<arch>` being `aarch64` or `x86_64` (Revision 12); with a slash in the asset, `binaries:<path>@<tag>` → `https://raw.githubusercontent.com/PickleHik3/tlstore/<tag>/<path>`, a file in the repository) or `launcher:<path>@<tag>` (→ `https://raw.githubusercontent.com/PickleHik3/termux-launcher/<tag>/<path>`). `npm-musl`: `npm:<package>#<executable inside package/>`. `bundle`: `-` |
| `digest` | sha256 hex of the downloaded file; `-` for pkg, bundle, npm-musl (npm's registry sha512 is the check) |
| `target` | install path with `~`; `-` = default (`~/.local/bin/<name>` for binary, `~/.local/lib/tlstore/priv/<name>` for a binary with `priv=shizuku`, `~/.local/lib/<name>` for npm-musl and archive, none for others) |
| `requires` | comma list of catalog names installed first; bundle members live here |
| `options` | `;`-separated `key=value`: `env=K=V` (wrapper exports, repeatable with `,`), `tz=1` (wrapper exports TZ from `persist.sys.timezone`), `mode=755`, `post=<catalog script name>`, `priv=shizuku` (binary only; Revision 5 below), `x86_64:source=`, `x86_64:digest=`, `x86_64:target=` (the x86_64 build, standing in for `source`, `digest` and `target` on an x86_64 device; Revision 12 below), `pkg-size=`, `pkg-what=`, `repo=1` (large Termux packages, and a package that adds a package source; Revision 15 below), `recommends=0` (`pkg` only; Revision 22 below) |
| `summary` | one plain sentence, product copy |

Rules: one row per (name, prefix set) — per-edition builds are separate rows with their own
digest (fastfetch, musl-loader). tlstore uses the first row whose `prefixes` matches. Items whose
kind needs a processor of its own (`binary`, `npm-musl`, `npm-android`) are shown on aarch64, on
x86_64 only with that build named in their `x86_64:` options (Revision 12), and hidden on any other CPU.

Generated, never hand-edited: `scripts/tlstore/build-catalog.sh` reads `docs/en/examples/*`
(digests), the checked-out binaries repo (`PickleHik3/tlstore`) `SHA256SUMS` (path argument), the item
definitions in `scripts/tlstore/items.tsv` (hand-maintained: everything but digests), and writes
`app/src/main/assets/tlstore/catalog.tsv` with `serial=YYYYMMDDNN`.

Initial items: `fish`, `oh-my-posh`, `zoxide`, `eza`, `neovim`, `build-tools` (pkg); `config-fish`
(file), `personal-fish` (file-once), `omp-theme` (file), `setup-nvim` (script); `sigye`, `kitten`,
`fastfetch` ×2 rows, `musl-loader` ×2 rows (binary); `claude-code` (npm-musl, requires
`musl-loader,patchelf`; options `env=DISABLE_AUTOUPDATER=1;tz=1`); `patchelf` (pkg); bundles
`shell-setup` (fish, oh-my-posh, zoxide, eza, config-fish, omp-theme, personal-fish), `dev-tools`
(build-tools, neovim, setup-nvim), `showcase` (sigye, fastfetch, kitten).

### Trust

- Baseline catalog = the one in the APK. Payload digests come from it; `pkg` goes through apt/pacman;
  `npm-musl` verifies the registry's `dist.integrity` sha512 over TLS.
- Refresh: `https://github.com/PickleHik3/tlstore/releases/latest/download/catalog.tsv`
  and `catalog.tsv.minisig` (the assets of the store's latest GitHub Release; Revision 8 — before
  that, the raw `dist/catalog.tsv` on `main`), verified with
  `minisign -V -p $PREFIX/libexec/termux-launcher/tlstore/trusted.pub`.
  Accepted only when its serial is newer than the active one. No `minisign` → offer `pkg install
  minisign`; still none → refresh is off and the baseline is used, said in one line.
  `TLSTORE_CATALOG_URL` overrides the URL (tests use `file://`).
- The signing key lives with the maintainer (`~/.config/vaj-apt/tlstore-minisign.key`), never in
  a repo or an agent worktree. `scripts/tlstore/sign.sh` signs; the orchestrator runs it.

## Commands

```
tlstore                       the store in the launcher, else the list
tlstore list [-i|-a]          everything (installed marked), or installed only / available only
tlstore search <term>         name and summary match
tlstore info <name>           version, kind, source, digest, requires, files, summary
tlstore install [name...] [-y] [--dry-run]   refresh catalog quietly, then install; no names → numbered picker
tlstore remove <name...> [-y] [--dry-run]
tlstore update [--check|--dry-run] [--offline]   refresh catalog, then list what is newer, tlstore too; installs nothing (Revision 19)
tlstore upgrade [name...] [--check|--dry-run] [--offline]   newer tlstore first, refresh catalog, then upgrade what is newer
tlstore rollback <name> [-y] [--dry-run]   one version back (npm, binary, file), then hold
tlstore hold <name...>        skip these in upgrade and in the store app's update list
tlstore unhold <name...>
tlstore refresh               catalog only
tlstore self-update [--check] tlstore itself (exit 1 when a newer one was refused or failed)
tlstore help [command]        the command list, or one command's options (also: <command> -h)
tlstore doctor                prefix, PATH order, tools present, catalog serial, drift, loader check
tlstore version
```

Global `-y`/`--yes`, `-h`, `-v` go before the command. Strict arguments: `doctor`, `version`,
`refresh` and `self-update` reject stray words (exit 2). `tlstore shell` was removed and says
`install fish-shell`. Exit codes 0/1/2 (ok / failed / usage). `TLSTORE_ASSUME_YES=1` = `-y` everywhere. Output is plain
text, one line per action, product copy (no mechanism talk); errors start with `tlstore: `.
`upgrade` for `pkg` items runs the package manager's own upgrade for exactly those names
(`apt install --only-upgrade` / `pacman -S --needed`).

## Build plan

| phase | branch | deliverable | model | depends on |
|---|---|---|---|---|
| P1 | `feat/tlstore-cli` | `app/src/main/assets/tlstore/tlstore`; `scripts/tlstore/{items.tsv,build-catalog.sh,test.sh}`; generated `catalog.tsv`; tests green under `sh`/`dash`/`busybox sh` on a Linux host with `file://` fixtures | opus | — |
| P2 | `feat/tlstore-installer` | `app/src/main/java/com/termux/app/store/TlstoreInstaller.java`, hook in `TermuxActivity` beside the X11 installer call, `TlstoreInstallerTest`; assets read by name only | sonnet | — |
| P3 | `feat/tlstore-docs` | `docs/en/Tlstore.md`, README section replacing the `setup-launcher` curl instructions, `setup-launcher` header pointing to tlstore, release-notes line | sonnet | P1 |
| P4 | orchestrator | minisign key, `trusted.pub` asset, `sign.sh` (named `sign-catalog.sh` at the time), signed catalog on `dev`; queue `minisign` for the VAJ apt repo | — | P1 |
| gate | — | debug APK on the emulator: tlstore written, `tlstore list/doctor` run; then pong by the developer | — | P1, P2 |

## As built (2026-09-06)

Deviations from the text above, all deliberate: an `args=` option passes arguments to a `script`
item (`setup-nvim`); a `fastfetch-libs` pkg item carries fastfetch's runtime libraries and both
fastfetch rows require it; the `npm-musl` wrapper is named after the executable in the source
(`claude`), its directory after the item; `musl-loader` targets `~/.local/lib/musl/` and the
npm-musl install copies it from there; `claude-code` is limited to the editions with a loader;
`update --check` asks the npm registry what a `latest`-pinned item's dist-tag points at and names it only when that differs from what is installed (offline or unreachable: by its last answer, Revision 21); a refused refresh exits 1;
`remove` on a pkg item only stops tracking it; a bundle member with no row on this device is
skipped with a line; the picker lists only what is not installed; the CLI reads two test knobs,
`TLSTORE_ARCH` and `TLSTORE_PATCHELF`. The app installer stamps the marker with the app's
versionName as well, so every release rewrites the files.

Verified 2026-09-06 on the x86_64 emulator (debug build): the app writes `tlstore`, `tl`, `tls`,
the catalog and key; list, info, doctor, a real apt install, update, a failed refresh, the picker
and remove behave. Not yet run on a device: binary, npm-musl and refresh against the published
catalog (the binaries tag `2026.09.06` and the catalog on `main` are not pushed yet).

Side queue: publish `minisign` in the VAJ apt repo (needs the build VM).

## Revision 2 (2026-09-06)

The developer tried the store and asked for a much smaller catalog and stricter handling of config
files. What follows supersedes the item list and the `script` kind above.

### Seven visible items

`list`, `search` and the picker show exactly `claude-code`, `fastfetch`, `fish-shell`, `kitten`,
`nvim-theme`, `omp-theme`, `sigye`, alphabetically. Everything else carries `hidden=1` in `options`:
it is a part another item pulls in through `requires`, never listed, never searched, never offered
in the picker, and `install <hidden name>` is refused with "that is part of another item". `info` on
a hidden name still works, because names appear in `Needs` lines.

Gone: `neovim`, `build-tools`, `dev-tools`, `shell-setup`, `showcase`, `setup-nvim`, and the
standalone `patchelf` pkg item. `config-fish` and `personal-fish` became hidden parts of
`fish-shell`. `tlstore shell` was `install fish-shell`, and is now an error that says so.

`list` drops the `installed`/`-` column for a leading `*`, and prints
`needs while installing: <tools>` indented under an item that declares `build=`.

### New kinds and options

| addition | meaning |
|---|---|
| `hidden=1` | a part, not a choice (above) |
| `build=<pkgs>` | packages needed only while installing |
| kind `fisher` | `source` is a space-separated plugin list; install runs `fish -c 'fisher install …'`, remove the matching `fisher remove`, version `-`, and `update` leaves it alone — fisher updates are the user's (`fisher update`) |

Removed with them: kind `script` and its `args=` and `post=` options, which only `setup-nvim` used.
The dependency sort now reasons about `requires` alone.

### Config files are never replaced silently

For a `file` item (not `file-once`, not a binary) whose destination exists and differs, tlstore
downloads the new file to the cache, prints the item name, shows `diff -u` (a before/after of the
first 25 lines each where `diff` is missing) and asks `Replace your <basename>? [y/N]`. **`-y` and
`TLSTORE_ASSUME_YES` do not answer this question** — only the new `--configs` flag on `install` and
`update` does. With no tty and no `--configs` the file is kept and one line says so.

Either answer records the item at the catalog version, so declining is not asked again until the
shipped file itself moves; `update --check` reports those as
`<name> has a new version; update shows the change and asks`. Replacing still leaves the timestamped
`.bak`.

`remove` deletes a `file` or `file-once` target only while it is still what tlstore wrote (its
digest matches the recorded one). One that changed (edited, or the person's own file kept when they
declined ours) is set aside as `<file>.bak-<timestamp>` after the pre-install `.bak` is put back,
and remove says `kept your changed <basename> as <copy>`; `--dry-run` marks it. Removal runs in the
reverse of the install order (dependents first), so a `fisher` item's `fisher remove` runs while
`fisher.fish` is still there; a `fisher remove` that fails is said, and the remove still goes through.

### Build tools

Before installing, tlstore notes which `build=` packages are missing (`pacman -Q`, else `dpkg -s`,
else "is the command there") and installs them. When the plan finishes it asks
`Remove the tools that were only needed for installing (<pkgs>)? [y/N]`, and on yes removes exactly
those (`pacman -R --noconfirm` / `apt remove -y`) and clears `~/.cache/tlstore`. `-y` may answer
this one. `info` shows a `Builds with` line. Only `claude-code` declares one, `patchelf`.

### `nvim-theme`

`docs/en/examples/nvim/lua/launcher/material_palette.lua` (lifted out of `setup-nvim` unchanged) and
`docs/en/examples/nvim/colors/launcher-material.lua` (a real colorscheme that paints the standard
groups, the `@` treesitter captures, diagnostics and git/diff groups from the palette's base16 and
base30 tables, keeps the glass default and falls back to a fixed dark palette when the launcher has
never written wallpaper colours). Both are hidden `file` items required by the visible `nvim-theme`
bundle; Neovim itself is not installed. The colorscheme overrides the palette module's `reload` so a
wallpaper change re-applies it rather than base46's, which only NvChad has.

Enabling it in each config — plain, lazy.nvim/LazyVim, AstroNvim, NvChad — is in `docs/en/Tlstore.md`
rather than the item summary, which stays one sentence.

### `tlstore display`

Runs `$PREFIX/bin/termux-x11-gpu-setup` (installed by the app) with whatever arguments it is given,
and says the app needs updating when the file is not there.

### Pinning

A file in this repository is pinned to a tag when it has not changed since one, otherwise to the
commit that added it (`launcher:<path>@<sha>`). `build-catalog.sh` now also hashes a plain `http(s)`
source by downloading it once, so `fisher` and the fastfetch logo GIF are pinned like everything
else; such a URL must name a tag or commit, never a branch.

### As built

`catalog.tsv` is regenerated at serial 2026090603 and **unsigned** — `catalog.tsv.minisig` was
deleted rather than left describing a file it no longer matches. The maintainer signs the new one
before it ships.

The test suite reads one more documented knob, `TLSTORE_ASSUME_TTY`, because it has no pty to answer
the two questions that are only asked of a person. 512 checks green under `sh`, `dash`, `busybox sh`
and `bash --posix`; `shellcheck -s sh` clean. The colorscheme was checked with `nvim --headless`
0.12, with a wallpaper palette and without one.

`docs/en/examples/fastfetch.jsonc` still names `/data/data/com.termux/files/home/Pictures/gif/skel.gif`
outright, so on the VAJ edition the logo path does not resolve. Left alone here: changing it would
need its own commit and a new pin, and fastfetch's handling of `~` in a logo source is not something
this phase verified.

**2026-09-06**: `docs/en/examples/setup-launcher`, `docs/en/examples/setup-nvim` and
`docs/en/examples/update-setup-launcher-digests.sh` — the scripts this store replaces — were
removed, along with every reference to them (P7).

## Revision 3 (2026-09-21) — hosts, a machine-readable face, a browser, upstream Termux

The developer wants to keep adding terminal tools (the fastfetch GIF patch is the model: special
work to run in Termux), a Pacsea-like browser, and the store on official Termux too. Decided
2026-09-21 without a review page ("not much for me to review, proceed"): TSV contract + fzf browser,
not a compiled TUI; CI signing is a later round.

### Hosts

Three environments run the store. `prefixes` already tells editions apart by `$PREFIX`; it cannot
tell the launcher built as `com.termux` from official Termux, which share a prefix. A second
dimension, the **host**:

| host | how tlstore knows | items that differ |
|---|---|---|
| `launcher` | `TERM_PROGRAM=termux-launcher`; when `TERM_PROGRAM` is unset (ssh), `$STORE_DIR/.installed` exists (the app writes it on every start, nothing else does) | everything |
| `termux` | `TERM_PROGRAM` set to anything else, or unset with no `.installed` | `fastfetch` is out (the GIF logo needs the launcher's kitty graphics); `sigye`, `claude-code`, `kitten`, `fish-shell` stay |

`TLSTORE_HOST=launcher|termux` overrides detection (tests, and a user who knows better). The nix
edition is out of scope: no apt/pacman, and nothing here targets it.

Catalog: new `options` key `host=<comma list of launcher|termux>`; absent means every host. A row
whose host does not match is filtered in `rows()` exactly like the arch filter — never listed,
searched, browsed or installable, `info` says "not in the list". Optional `min-launcher=X.Y.Z`
compares against `TERM_PROGRAM_VERSION` (the launcher's versionName; over ssh and in tmux, from
tlstore 0.31, the one in `$STORE_DIR/.installed`) as semver.org orders versions (`2.0.0-pre.13`
before `2.0.0`), and passes when that is unset. For a build from source (`+dev`, `+rel`) only the
first number counts. From tlstore 0.31, an item asked for by name that only a newer launcher may
have is refused with "needs launcher version X.Y.Z or newer". An item may have several rows: the
first one that fits is the item, so a newer build with a `min-launcher` stands above the build kept
for the launchers before it (`kept=1`, a mark for the maintainer's scripts alone;
`docs/maintainer/catalog.md`, "A build that needs a newer launcher").
`items.tsv`: both `fastfetch` rows gain `host=launcher`. `doctor` prints an `App` line:
`Termux Launcher 0.2.40 (com.termux)` or `Termux (com.termux)`.

### TSV contract (`--tsv` on list, search, info, update --check)

Tab-separated, no header, no colour, stable column order; product copy stays in `summary` only.

```
list   --tsv [-i|-a]    name  state  version  installed  kind  summary      state: installed|available
search --tsv <query>    same columns as list
info   --tsv <name>     key  value   one row per line info prints (Kind, Version, From, Checksum,
                                     Needs, Builds with, Files, Installed, Summary)
update --check --tsv    name  installed  available  note   note: "" | config-asks | latest (available is then the resolved version)
```

Nothing else changes shape. The browser and any later front end read only these.

### `tlstore browse`

`tlstore browse` (and plain `tlstore` on a tty when fzf is present; otherwise usage as today) is
the Pacsea-shaped view built on fzf: the item list on top with `*` for installed, `tlstore info` as
the preview pane, a header line naming the keys. Portrait phones are ~45 columns: preview goes
`down` when `COLUMNS` < 80, `right` otherwise. Keys: Tab marks, Enter installs the marked items
(or the current one), Ctrl-R removes the current item, Ctrl-U updates everything, Ctrl-F refreshes
the list, ? shows the keys, Esc leaves. Actions run outside fzf (its `--expect` returns the key
and the selection; tlstore runs the plan in the terminal so prompts work, waits for Enter, reopens
the view). Without fzf: offer to install it through the package manager as `refresh` does for
minisign; declined → the numbered picker from `install`. Marked items that are already installed
are skipped with one line. `motd.sh` points at `tlstore browse`.

### Standalone install on official Termux

`scripts/tlstore/install.sh`, run as
`curl -fsSL https://raw.githubusercontent.com/PickleHik3/termux-launcher/main/scripts/tlstore/install.sh | sh`.
It refuses outside a Termux prefix (`$PREFIX` under `/data/data/*/files/usr`) and on non-aarch64
says so but continues (pkg items still work). Steps: `pkg install -y minisign` (asks first unless
`-y`/`TLSTORE_ASSUME_YES`); fetch `trusted.pub`, `tlstore` + `tlstore.minisig`, `catalog.tsv` +
`.minisig` from `$TLSTORE_RAW_BASE` (default the raw `main` URL above); verify both signatures
against the fetched key (TLS + GitHub is the trust root, the same as any curl-pipe installer) and
stop on any failure; write `$PREFIX/bin/tlstore` (keeps the `# written by termux-launcher` marker
so the app takes the file over if the launcher is installed later), symlinks `tl`/`tls` only when
those names are free, `$STORE_DIR/{catalog.tsv,trusted.pub}` and `$STORE_DIR/.standalone`
containing the raw base URL. When the launcher is already there (`TERM_PROGRAM=termux-launcher` or
`.installed` present) it says so and changes nothing; a `tlstore` it did not write is refused unless
`-y`. Ends with the doctor line and
`tlstore browse`'s name.

Self-update (as first designed here; Revision 8 changes it): on a standalone install
(`.standalone` present, `.installed` absent) `tlstore update`
also fetches `tlstore` + `.minisig` from the recorded base, verifies, and replaces itself when the
`TLSTORE_VERSION` line is newer — after the item work, and it re-executes nothing. On the launcher
the app rewrites the script, so self-update is skipped. `sign-catalog.sh` becomes `sign.sh`:
signs the catalog and the script (`tlstore.minisig`, trusted comment `tlstore <version>`).
Tests point `TLSTORE_RAW_BASE` at a `file://` tree.

### Build plan

| phase | branch / worktree | deliverable | depends on | model |
|---|---|---|---|---|
| core | `feat/tlstore-core` / `tl-wt-tlstore-core` | host gating, `--tsv`, `browse`, self-update hook, items.tsv, motd, docs for browse and hosts, tests | — | opus |
| installer | `feat/tlstore-installer` / `tl-wt-tlstore-installer` | `install.sh`, `sign.sh`, installer tests (own file), docs section "On official Termux" | spec only (marker + URL contract above) | sonnet |

Merge order: core, then installer; the orchestrator wires the installer test into `test.sh`, runs
the suite on the merged state, regenerates and signs the catalog. Gate: `scripts/tlstore/test.sh`
all shells green and shellcheck clean; `browse` smoke on Waydroid (pkg items only, x86_64).
Later rounds: CI in `PickleHik3/tlstore` (tag → build → SHA256SUMS) and catalog signing on
push; the catalog itself grows item by item.

## Revision 4 — more of musl than its libc (tlstore 0.3)

`npm-musl` was written for Claude Code, whose binary needs nothing but musl's libc. opencode's
needs `libstdc++.so.6` and `libgcc_s.so.1` as well, and Termux's own are Bionic-linked, so the musl
loader cannot use them.

| addition | meaning |
|---|---|
| `musl-libs=<items>` | comma list of hidden `binary` items copied into the item's directory beside the loader, before patchelf. They land under their target's basename, which is what the binary's `NEEDED` names |

The libraries cannot be ordinary `requires` alone: the install builds `<dir>.new` and moves it over
the item, so anything put there first is thrown away. They stay in `requires` too, so a standalone
copy exists under `~/.local/lib/musl/` and the install reuses it instead of downloading twice.

`item_targets` now names an npm-musl wrapper after the executable's basename: the package that
prompted this keeps its binary at `package/bin/opencode`, and the wrapper is `~/.local/bin/opencode`,
not `~/.local/bin/bin/opencode`.

The two libraries are GCC's, redistributed unchanged from Alpine's aarch64 packages by
`recipes/fetch-musl-runtime.sh` in `PickleHik3/tlstore`, under the GPL with the GCC Runtime
Library Exception.

## Revision 5 — the privileged lane (tlstore 0.5)

Some tools only make sense with the whole phone in view: btop wants every process, every mount,
every interface. A Termux uid sees its own. Termux:Launcher, when Shizuku is running and has
granted it, can start a program as the shell uid (2000) through a Shizuku `UserService`, and
tlstore learns to install items that run that way.

| addition | meaning |
|---|---|
| `priv=shizuku` | a `binary` option. The program lands at `~/.local/lib/tlstore/priv/<name>` (or the row's `target`), off PATH, and a wrapper at `~/.local/bin/<name>` — `#!$PREFIX/bin/sh`, the launcher marker, then `exec "~/.local/bin/tl-priv" run "<program>" "$@"` — is what the user runs. Both are recorded, both are removed, and `info` names both. `build-catalog.sh` refuses the option on any other kind |
| `tl-priv` | a hidden `binary` item, `host=launcher`, that every `priv=shizuku` row requires: the client of the lane, plain C against Bionic, static, edition-agnostic (`recipes/cross/tl-priv/`) |

How a run goes: the wrapper execs `tl-priv run <abs path> [args]`; tl-priv connects to the abstract
unix socket `\0<package>.priv` (the package from `$TERMUX_APP__PACKAGE_NAME`, else `$PREFIX`, else
`com.termux`), sends one tab-separated line `tlpriv1 run <path> <TERM> <rows> <cols> [args…]`, and
gets back `ok <pid>` with the pty master over `SCM_RIGHTS`, or `err <message>` (tl-priv prints it
and exits 126; 127 when nothing listens). The launcher's service copies the binary to
`/data/local/tmp/tl/bin/`, allowlisting it by the catalog digest, and spawns it there as uid 2000
with `HOME=/data/local/tmp/tl/home/<name>`, `LANG=C.UTF-8`, `PATH=/system/bin` — no prefix at all,
which is why such a binary must be fully static. tl-priv puts the local tty in raw mode, relays it,
forwards `SIGWINCH` as `TIOCSWINSZ`, and after `exit <code>` exits with that code; closing the
socket ends the child. The first such item is `btop` (`recipes/cross/build-btop.sh`, four patches:
`/proc/net/dev` when sysfs counters are refused, no kill/terminate/signal/renice, Android mounts,
Bionic threads). `TLSTORE_VERSION` moves to 0.5.

## Revision 7 — one snapshot, one prefetch, a cache that lasts (tlstore 0.5)

The store felt slow on the phone: every screen ran the script several times (`list`, `update
--check`, an `info` per item, a `picture`/`readme`/`readme-asset` per asset), each a full start
with dozens of forks, and the UI decoded pictures and pushed uploads on its drawing thread. Two
subcommands replace the per-item traffic, and the cache stops forgetting.

### `tlstore snapshot --tsv`

Everything tlstore-ui's screens need, in one run and one awk pass over the active catalog and
`installed.tsv` (`load_item` no longer forks per field either). Line-typed, tab-separated, `#`
comment lines skipped; each type carries the columns of the command it stands in for:

```
# tlstore snapshot	key=<key>
item    name  state  version  installed  kind  summary  category  featured      (= list --tsv)
field   name  key  value                                                        (= info --tsv <name>, same keys, same order)
update  name  installed  available  note                                        (= update --check --tsv --offline)
cached  name  picture|demo|readme  path                                         (a verified copy already on disk)
```

`item` and `field` lines cover the visible items; `update` lines every installed row, hidden or
not, as `update --check` does. A README's pictures never appear as `cached`: the UI learns those
from the prefetch. The answer is written to `$CACHE_DIR/snapshot.tsv` with its key on the first
line and served from there while the key holds. The key names everything the answer depends on:
tlstore's version, the catalog (path, serial, mtime, size), `installed.tsv` (mtime, size), the
cache stamp `$CACHE_DIR/.changed` (mtime, size), and what `rows()` filters on (host, processor,
app package, launcher version, `$HOME`, `$PREFIX`). A relaunch with nothing changed reads one
small file. `list`, `info`, `update --check` keep working for other callers.

### `tlstore prefetch`

Fetches every picture, demo, readme and readme header picture that is missing, for every visible
item — the featured items first, then in list order, three items at a time — and prints one line
per asset as it lands, flushed per line:

```
ready   name  picture|demo|readme  path
ready   name  asset                path  src        (the README's first image; src as written in it)
failed  name  kind                 reason  [src]
```

Nothing is said about an asset the item does not have. What is cached and verified costs no
network at all. Every curl the script runs now carries `--connect-timeout 5` and either
`--max-time 60` (catalog, registry documents, readmes and pictures) or `--speed-limit 1
--speed-time 30` (payloads, which may be large: they give up on a stall, not on a long
transfer). Part files carry the pid, so a prefetch lane and an item opened early may fetch the
same file at once and both verify their own copy.

The UI starts the prefetch once the first snapshot is in (and again after a catalog refresh),
reads its lines as they arrive and shows each asset as it lands; while it runs, the UI never asks
for a picture, demo or readme on its own — they are all on their way — and asks for anything the
prefetch did not answer once it ends. A README's other pictures are still fetched one by one as
they scroll into view.

### The asset cache

Under `$CACHE_DIR` (`$HOME/.cache/tlstore`: the Termux home, inside the app's `files` directory,
which Android does not clear — it is not the app's cache directory):

| path | what | key | fetched again when |
|---|---|---|---|
| `pictures/<digest>.<ext>` | a picture or demo | its catalog digest (the sha256 of its URL for an old catalog's demo without one) | the catalog names a new digest for it |
| `readme/pinned/<digest>.md` | a pinned readme | its catalog digest | the catalog names a new digest |
| `readme/<name>-<version>.md`, `.ref` | an upstream readme and the revision it was read at | the item's version | the catalog moves the item to a new version; else revalidated by the prefetch at most once a day (`curl -z`), never on the open path |
| `readme/<name>/<ref>/<urldigest>.<ext>` | a picture that readme refers to | its address, under the readme's revision (the pinned commit for a pinned readme) | the readme's revision changes; the header picture is revalidated with the readme |
| `snapshot.tsv` | the last snapshot with its key | see above | its key no longer holds |
| `.changed` | touched whenever anything above is fetched or removed | — | — |

Rules: a digest-keyed copy is final for as long as the catalog names that digest, with no TTL; the
open path (`picture`, `readme`, `readme-asset`) always serves a copy that is here, offline or not,
and fetches only what is missing; only the prefetch looks upstream again, and only for
version-keyed copies a day old. `prefetch` first throws away what the active catalog no longer
names: pictures and pinned readmes under other digests, upstream readmes of other versions, the
readme pictures of items or revisions that are gone (and any picture left from before pictures had
revision directories). Dropping build tools no longer empties the cache: pictures, readmes and
the snapshot stay.

### tlstore-ui

The UI never runs the script synchronously: the snapshot, the prefetch, every fetch, the refresh,
gh, and now `launcherctl` too are tasks whose stdout the loop polls. Pictures are decoded, fitted
and encoded for the terminal by a two-thread worker that wakes the loop through a pipe; READMEs
are parsed there too. Frames of a clip are encoded by the frame thread. Uploads leave through a
write queue the loop drains as the terminal accepts them, with `POLLOUT` in the poll set, so a
clip streaming never blocks input. Up to three clips stay decoded, and up to three stay uploaded
in the terminal after their placements go, so going back re-places a clip instead of sending it
again. Nothing is asked for before an item has rested 150 ms under the cursor.

## Revision 8 — binaries as release assets, a store that updates itself (tlstore 0.6)

A launcher APK carrying an older `app/tlstore.lock` put engine 0.4 back under a 0.5 `tlstore-ui`
and the store broke. The engine and the UI now move together, from this repository's own
releases, whichever launcher version installed them; and the binaries the catalog installs are
no longer committed.

### Binaries as release assets

`bin/` is gone. `.github/workflows/build.yml` builds the tools of `recipes/cross` on a runner
(`recipes/cross/build-asset.sh <tool> [edition]`, one job per tool and per launcher edition where
the binary carries a prefix), publishes them as the assets of one GitHub Release tagged
`bins-YYYY.MM.DD[-N]` — a **prerelease**, so `releases/latest` keeps meaning the store release —
under their catalog names (`<tool>-aarch64`, `<tool>-<package>-aarch64`), and commits the record
to `main` with `scripts/bins-record.sh`: the assets' `SHA256SUMS` lines replaced, and every
`items.tsv` row with a bare `binaries:<asset>@<old tag>` source for a rebuilt asset moved to the
new tag. Tools not in that run keep their tag and digest, so tags differ per tool.

Resolution in the engine (`source_url`, and the awk `url_of` copies in `snapshot_rows` and
`prefetch_gc`): a bare `binaries:<asset>@<tag>` is
`$BINARIES_RELEASES/<tag>/<asset>-aarch64` (`https://github.com/PickleHik3/tlstore/releases/download`,
`TLSTORE_BINARIES_RELEASES` in tests); a path with a slash stays
`$BINARIES_RAW/<tag>/<path>`, a small file kept in git (`TLSTORE_BINARIES_RAW`). Digests still
come from `SHA256SUMS` at `build-catalog.sh` time, bare assets by `<asset>-aarch64`.

Update detection is by version: `update_items` and `snapshot_rows` compare the catalog's version
with the installed one and nothing else. A rebuilt binary is therefore an update only when its
version moves. `bins-record.sh` bumps the build number of a `+<commit>.<N>` version (dawn's
`0.1.3+0e958747.3` → `.4`) when the asset's digest changed; a plain upstream version (btop
`1.4.7`) is left alone and named on stderr and in the run summary for the maintainer to bump by
hand (`docs/maintainer/catalog.md`, "Rebuilding a binary").

### The store release

`release.yml` still commits `dist/` and `SHA256SUMS` and tags — the launcher's gradle fetch reads
`dist/` from the tag through raw URLs — and then creates the GitHub Release `<tag>`, marked
latest, with `tlstore`, `tlstore.minisig`, `catalog.tsv`, `catalog.tsv.minisig`, `trusted.pub`,
`tlstore-ui-arm64-v8a` and `tlstore-ui-x86_64` as its assets (`gh release create` with the
workflow token; the dry-run `publish` input stops before the commit as before).

Before signing, `release.sh --prepare` runs `scripts/embed-ui-digests.sh`: the engine carries two
placeholder lines, `TLSTORE_UI_SHA256_arm64_v8a=` and `TLSTORE_UI_SHA256_x86_64=`, empty in the
source and filled from `dist/tlstore-ui-<abi>` in `dist/tlstore`, so the signature over the
script covers the digests of the UI built beside it. The second `release.sh` pass runs the same
script with `--check` and refuses a `dist/tlstore` that names other bytes.

### Self-update, under the launcher too

`CATALOG_URL` defaults to `$RELEASE_BASE/catalog.tsv`, `RELEASE_BASE` being
`https://github.com/PickleHik3/tlstore/releases/latest/download` (`TLSTORE_RELEASE_BASE` in tests);
the serial and signature checks are unchanged. `self_update` no longer looks at `.standalone` or
`.installed`: it fetches `$RELEASE_BASE/tlstore` and `.minisig`, verifies against `trusted.pub`,
and goes on only when the new `TLSTORE_VERSION` is ahead. Where a `tlstore-ui` is in place
(`$PREFIX/libexec/termux-launcher/tlstore/tlstore-ui`), the new script must name a digest for
this processor's ABI (`uname -m`: `aarch64` → `arm64-v8a`, `x86_64` → `x86_64`), the matching
`tlstore-ui-<abi>` is downloaded and checked against that signed digest, and both files are
staged beside their targets and renamed into place — the script first, since an older UI reads a
newer script's output (columns only ever land at the end) and the reverse is what broke. A UI that
cannot be had, or does not match, keeps the old script too. The launcher's own record of the UI,
`.tlstore-ui-sha256`, is rewritten with the new digest so the app keeps treating the file as its
own. Nothing is re-executed. Without a UI in place (a standalone install on plain Termux) only
the script moves.

When: on `update` and on `update --check` (the refresh `tlstore-ui` runs when it starts, whose
stderr it discards) — never `--offline`, and never inside a `--progress` stream, which carries the
item lines alone. Under `--tsv` the self-update's one line of narration goes to stderr, so the
machine output stays clean.

The launcher's installer (`TlstoreInstaller`, in the launcher repository) is being changed
separately so an APK never puts an older release back; nothing here depends on that beyond the
`.tlstore-ui-sha256` record above.

## Revision 9 — the store updates itself in plain view (tlstore 0.7)

Revision 8's self-update ran silently inside `update --check`, the refresh `tlstore-ui` starts in
the background: the files were swapped under a running UI, the UI stayed old until the next
launch, and nobody saw anything. Now the UI asks first, installs the store itself on its own
Installing screen before anything else, and hands over to the new copy.

### Engine: `tlstore self-update`

```
tlstore self-update --check --tsv    self	<installed>	<latest>	<available 0|1>
tlstore self-update --progress       the --progress stream for the one item `tlstore`
tlstore self-update                  what `update` does for the script, narrated
```

`--check --tsv` fetches only `$RELEASE_BASE/tlstore` and `.minisig` (`--connect-timeout 5
--max-time 60`; offline it answers within that, available 0, latest `-`), verifies against
`trusted.pub`, and says available 1 when the script is newer *and*, where a `tlstore-ui` is in
place, names a `TLSTORE_UI_SHA256_<abi>` for this processor. The verified script then stays at
`$CACHE_DIR/tlstore.new` (+ `.minisig`) for the `--progress` run, which takes it from there when
it still verifies and is still newer rather than fetching it twice; on 0 nothing is left behind.
A refused signature is available 0 with one line on stderr, and no file is touched. Exit 0
whenever the line is printed.

`--progress` (`PROGRESS=1`, `CANCEL_ITEM=tlstore`): `step tlstore 2 fetched`; the script's
download, when it is not cached, fills 2–8 through `curl_to`; the store program's download
fills 8–80 as curl reports it; `step tlstore 85 signature checked` when its digest matches the
one the signed script names (the script's own minisign check came before that download, and a
refused script ends the job there); `step tlstore 92 putting files in place` before the staging
and renames of Revision 8 (unchanged: both staged beside their targets, the script renamed
first); `step tlstore 100 ready`; then `done tlstore ok updated to <v>`, exit 0 — or `done
tlstore failed <reason>`, exit 1, with both old files where they were. A cancel (SIGTERM to the
process group) drops the part file, the cached script pair and the staged copies, prints `done
tlstore failed Cancelled.` and exits 143, as for any job. `self_update` is now
`self_update_try` (`su_ready`, `su_fetch_script`, `su_fetch_ui`, `su_place`) under three
callers; `update` keeps self-updating as before, `update --check` no longer does (the test that
expected it now expects the opposite), and `--offline` and `--progress` item jobs never do.

### UI: Installing for `tlstore`, then the new `tlstore-ui`

`Store::new` starts `self-update --check --tsv` first, beside the snapshot; until it answers,
the store is exactly as before, and with available 0 nothing changes (no flash, no wait). With
available 1 and no job running, `Verb::SelfUpdate` starts `self-update --progress` at once (it
does not wait for the refresh) and the router pushes Installing over whatever is up: the header
reads `tlstore` in the script face, "the launcher's tool store", the masthead links
`PickleHik3/tlstore`, the facts strip reads `updating <old> → <new>` from the check, and the
number, steps and line follow the stream as for any item. `esc`/back, `x` and `q` all cancel
the job (a self-update left running would swap the files under the UI); `esc` then goes back,
`q` quits, `x` stays for the summary. A failed job shows its summary and `⏎ done` leads back
into the store on the old files.

On `done tlstore ok` the finished screen is held 600 ms (`SELF_UPDATE_HOLD`) with keys
ignored, then `Router::finished` ends the app loop the way a quit does: pending bytes flushed,
the terminal restored (`LEAVE`: mouse and resize modes off, kitty images deleted, cursor
shown, main screen, termios back), `Router::drop` (keyboard shown, prefetch stopped). `main`
then `exec`s the path `current_exe()` gave at startup — taken before the rename replaced the
file, since `/proc/self/exe` is stale after it — with the same arguments and environment plus
`TLSTORE_UI_SELF_UPDATED=<new version>`. The new copy reads that variable, skips the check
(so a launch never updates twice), and shows `tlstore updated to <version>` on Front's notice
row for four seconds or until a key. If the exec fails, the old copy prints `tlstore updated to
<version> — run tlstore again` and exits 0. `app::Screen` gains `finished() -> bool`, asked
after every tick.

`TLSTORE_VERSION` moves to 0.7: a phone on 0.6 only sees this once a release carries a newer
script.

## Revision 10 — items that own commands a package owns (tlstore 0.8)

`termux-api-shims` installs commands (`termux-clipboard-get`, `termux-notification`, ...) that the
apt package `termux-api` also installs. tlstore never writes into Termux's own `bin`, so the two
would not overwrite each other — but `~/.local/bin` comes first on PATH, and the shims would
silently shadow the real commands. The engine learns to refuse instead.

| addition | meaning |
|---|---|
| `conflicts=<pkg,pkg>` | any kind. `install` refuses the item — exit 1, `<name> cannot be installed while the <pkg> package is: both provide the same commands. Remove it first (pkg uninstall <pkg>), then install <name> again.` — while a listed package is installed (`pacman -Q`, else `dpkg-query` status `installed`, so a removed package with only config files left does not count, else `command -v`). It is checked for every item in the plan before the "Go ahead?" question and before anything is fetched, and again in `install_item`. An item that is already installed is not refused afterwards, and `update`, `remove` and `snapshot` never look at it. A part installs before the item that needs it, so the option goes on the visible item and on every part |
| `conflicts-app=<suffix>` | any kind. `install` refuses the item — exit 1, `<name> is not needed: the Termux:API app is installed and already provides these commands.` (`the <suffix> app` for another suffix) — while the launcher's companion app `<launcher package>.<suffix>` is installed. The signals: its data directory `$TLSTORE_APP_DATA` (default: the directory holding the launcher's own, taken from `$PREFIX`: `/data/data`, or `/data/user/<n>` in a work profile or second user) `/<launcher package>.<suffix>`, which the shared user id makes visible exactly while the app is installed, and for `api` the launcher's `TERMUX_API_APP__VERSION_NAME` in the environment. The launcher package is `TERMUX_APP__PACKAGE_NAME`, else the one in `$PREFIX`. Checked at the same two places as `conflicts=`, with the same exit and `--progress` note; the same goes on the item and on every part. The package alone never refuses: without the app its commands hang |

An engine older than 0.8 ignores the option (an unknown `options` key is skipped), which is why
`TLSTORE_VERSION` moves to 0.8: a phone takes the new script with the release that carries the
row. `scripts/test.sh` covers the option with a bundle and a part under a fake `pacman` that
reports `termux-api` only while a marker file exists.

**Revision 10, amended (tlstore 0.29).** `termux-api-shims` moved from `conflicts=termux-api` to
`conflicts-app=api`. The package without the Termux:API app is useless (its commands hang, and a
package such as `upower` can depend on it, so "remove it first" was advice that could not always
be followed); the shims are the working commands then, and they stay beside the package. The
refusal is kept for the case that matters: the app is installed and the package's real commands
work. `tlstore doctor` prints a `Shadowing` line when shims are installed and the app arrived
later. `conflicts=<pkg>` is unchanged and still works for any item.

The shims themselves are `file` items, one per command, each `mode=755` at
`~/.local/bin/<command>`, sourced as `binaries:shims/termux-api/<command>@<ref>` — a path in this
repository, digest-checked from `SHA256SUMS` like a pinned readme. The visible item is a
`bundle`. See `docs/maintainer/termux-api-shims.md`.

## Revision 11 — update asks before updating tlstore (tlstore 0.9)

Until 0.8 a plain `tlstore update` replaced tlstore itself whenever a newer signed release was out.
It now asks first. The release is fetched and verified exactly as before (`su_fetch_script`, the
same cache, a bad signature refused the same way); only the decision changed.

| situation | what `update` does |
|---|---|
| nothing newer, or offline | nothing, silently; exit status unchanged |
| newer, and `$DATA_DIR/self-update-quiet` exists | nothing, silently |
| newer, with `-y` | updates, no question, as before |
| newer, not interactive, no `-y` | one line, `tlstore <new> is available. Run tlstore self-update to get it.`, exit status unchanged |
| newer, interactive | `tlstore <new> is available; you have <old>. Update now? [Y/n/never] ` |

The answer is read from stdin like `ask_yn`. Empty, `y` or `yes` updates (the same completion line
as before). `n`, `no`, `later` or anything unrecognised does nothing more, and the question comes
back next run. `never` creates the empty file `self-update-quiet` in `$DATA_DIR` and prints one line
saying `tlstore self-update` still gets it. Under `--tsv` the question and the lines around it go to
stderr, stdout stays the machine output.

A plain `tlstore self-update` that actually updates removes the file, so "never" is undone by the
documented command. `self-update --check` and `self-update --progress` are unchanged and ignore the
file, which is what keeps tlstore-ui (it runs those two itself) untouched. `TLSTORE_VERSION` moves to
0.9 so a phone takes the engine with the release that carries the change.

## Revision 12 — x86_64 (tlstore 0.10)

Termux Launcher also runs on x86_64 tablets, where every `binary`, `npm-musl` and `npm-android` row
used to be hidden: the store offered two items. The catalog now carries an x86_64 build beside the
aarch64 one, in the same row, and the engine picks the one for the processor it runs on.

| addition | meaning |
|---|---|
| `x86_64:source=<source>` | an option: the x86_64 build's source, in place of column 5. For npm-musl and npm-android it is the x86_64 npm package (`npm:@anthropic-ai/claude-code-linux-x64-musl#claude`); a binary needs none, since its bare `binaries:<asset>@<tag>` already resolves per processor |
| `x86_64:digest=<sha256>` | an option, in place of column 6. Never hand-written: `build-catalog.sh` appends it to a binary row when `SHA256SUMS` has `<asset>-x86_64` (or the row names an `x86_64:source` of its own), and leaves it off otherwise |
| `x86_64:target=<path>` | an option, in place of column 7 (the musl loader lands as `ld-musl-x86_64.so.1`) |

There is no new column: the row's own `source`, `digest` and `target` stay the aarch64 build, so
an engine older than 0.10 reads every row exactly as before (an unknown option is skipped) and
still hides these kinds off aarch64.

Engine:

- `ARCH` is normalised to `aarch64` (`aarch64`, `arm64`) or `x86_64` (`x86_64`, `amd64`); anything
  else hides these kinds as before.
- `rows()` decides and rewrites in one place. On aarch64 nothing changes. On x86_64 a binary row is
  here only with `x86_64:digest`, an npm-musl or npm-android row only with `x86_64:source`, and
  every row comes out with its `x86_64:` options already in columns 5–7, so `load_item`, the
  musl loader and library lookups, `snapshot`, `prefetch`, `doctor` and `remove` all see the x86_64
  build without knowing about it.
- An npm-musl row is here only while the musl loader and every `musl-libs` item it names are here
  too (the catalog is read twice for that). On aarch64 they always are; on x86_64 the npm package
  exists before our own loader build does, and an item that cannot start is not offered.
- `source_url` and the two awk `url_of` copies resolve a bare `binaries:<asset>@<tag>` to
  `$BINARIES_RELEASES/<tag>/<asset>-$ARCH`; the musl loader is `ld-musl-$ARCH.so.1`, both where it
  is copied and in patchelf's interpreter.
- The snapshot key carries `ARCH` itself instead of `ARCH_OK`.

Build: `recipes/cross/build-asset.sh` takes `TL_ARCH` (`aarch64` default, or `x86_64`) and derives
every name from it — the NDK triple, `ANDROID_ABI`, compiler-rt, `GOARCH`, the Rust target, the
Termux and Alpine package architecture, the asset suffix. Three things differ on x86_64 beyond
names: kitten is linked by the NDK's clang (Go refuses to link android/amd64 itself); the musl
loader is compiled for `x86_64-linux-musl` against the host's `libgcc.a` (Android's x86_64 ABI has
a 128-bit long double, musl's x86_64 code an 80-bit one); and btop keeps GPU support off as on
aarch64. `scripts/bins-plan.sh` builds every tool for both processors — except the io.vaj.tl
edition's, which is aarch64 only — so one run puts both builds under one `bins-…` tag, and
`scripts/bins-record.sh` records `<asset>-aarch64` and `<asset>-x86_64` lines alike.

Not on x86_64: every io.vaj.tl row (and `codex`, until it became a Termux package; ADR 0008).
`TLSTORE_VERSION` moves to 0.10 so phones take the engine with the release that carries the rows.

## Revision 13 — a plan, and a channel that says when it could not check (tlstore 0.12)

Two problems, both seen on a phone. With minisign missing, the item list and tlstore itself never
moved, while `self-update --check` said "tlstore is up to date.". And an install was a loop of
separate installs: the package manager synced once per package, a failed item did not stop the
items that need it, a part with no row here counted as installed, and the dry run was a hand-kept
copy of the rules that had already drifted from the real run.

### A seam for tests

The last line of the engine is `[ "${TLSTORE_SOURCE_ONLY:-0}" = 1 ] || main "$@"`. A test sets the
environment, sources the file in a subshell and calls a function directly (`plan_build`,
`channel_fetch`) instead of driving the whole command line and reading logs.

### The signed channel

`channel_fetch catalog|self` fetches what the newest release offers and checks it. It is the only
place that does, and `refresh_catalog` and `su_fetch_script` are its callers. It sets `CH_OUTCOME`,
`CH_REASON` (one sentence, empty for `newer` and `current`) and, for `newer`, leaves the verified
file in the cache as before. It returns 0 for `newer` and 1 for anything else.

| outcome | when |
|---|---|
| `newer` | signed by the trusted key, and ahead of what is here |
| `current` | signed, and the same serial or version as what is here |
| `offline` | the release could not be reached |
| `cannot-verify` | minisign is not installed, or the trusted key is missing |
| `refused` | a bad signature, an unreadable serial or version, or an older list than the one here |

Each answer is kept in `$DATA_DIR/channel.tsv`, one line for each channel, replaced every time:
`catalog|self <TAB> outcome <TAB> when <TAB> reason`.

Everything that asks must say so when the answer is anything but `newer` or `current`:

- `refresh` says why it could not check, naming the fix. For a missing minisign that is
  `pkg install minisign`, after it has asked to install it as before.
- A plain `update` adds one line before the item lines, such as `Could not check for a newer item
  list: minisign is not installed (pkg install minisign).` When it is interactive and minisign is
  missing it asks to install it, as `refresh` does, and `-y` installs it. `--check`, `--tsv` and
  `--progress` never ask or install.
- `self-update --check` says `Could not check for a newer tlstore: <reason>.` and never "up to
  date". Its `--tsv` line gains two fields, `self <have> <latest> <available> <outcome> <reason>`;
  an older UI reads the first four.
- A plain `self-update` prints `tlstore is up to date.` for `current` and the reason otherwise,
  and exits 1 for anything but `newer` and `current`. `self-update --progress` ends with
  `done tlstore failed <reason>` and the real reason.
- `doctor` prints a `Channel` line for each channel: what was last found, and when. A missing
  minisign is a `doctor` failure, since nothing can be updated without it.
- `snapshot --tsv` gains `channel <TAB> catalog|self <TAB> outcome <TAB> reason` lines, and the
  snapshot key includes `channel.tsv`. tlstore-ui shows `Couldn't check for updates: <reason>` on
  the Front notice row when either channel is `cannot-verify` or `refused`. `offline` is normal on
  a phone and is not shown. The UI takes a fresh snapshot when its self-check ends, so the self
  channel shows up without waiting for the next launch.

### The plan

An install, update or remove is first built as a plan, then shown or applied. The plan is data:
one row for each item, in apply order, kept in the shell variable `PLAN`, with these fields:

`name <TAB> action <TAB> kind <TAB> version <TAB> by <TAB> why`

| action | meaning |
|---|---|
| `install` | not here yet, or (`update`, a forced reinstall) replaced |
| `skip` | already here in the version the list offers |
| `unavailable` | no row applies here; `why` says so |
| `remove` | taken away |
| `forget` | a `pkg` item: forgotten, and the package stays |
| `retire` | a retired item that `update` takes away |
| `absent` | asked to remove something that is not installed |

`by` is `requested` (named on the command line) or `auto` (pulled in). `why` says why the row is
there, for example `needed by fish-shell`, `part of fish-shell`, `needs fisher` or
`only fish-shell needed it`.

- `plan_build install|update|remove <names>` builds `PLAN`. It does every check that refuses the
  whole command before anything is asked or fetched: not in the list, retired, part of another
  item, or a package that owns the same commands. When it refuses, `PLAN` is empty and it
  returns 1, with the reason already said.
- `plan_show` prints the dry run from `PLAN`. It is the only dry-run code, so a dry run cannot
  drift from the real run.
- `plan_apply` runs `PLAN`, and `cmd_install`, `cmd_remove` and the item half of `update` are its
  callers.

A part with no row here is the one case that differs by kind. A bundle's member with no row is
another edition's build, and the bundle installs without it, as before. Any other item that
requires something with no row here is `unavailable` too, with the reason `needs <x>, which is
not available on this device`. When that item was named on the command line, `plan_build`
refuses the whole command.

`plan_apply`, in order:

1. Writes `$DATA_DIR/journal`: the verb and `PLAN`, then a `done <name> <outcome>` line as each
   row finishes. It removes the file at the end. A journal found at the start of the next
   `plan_apply`, or by `doctor`, is reported in one line: `The last install was interrupted;
   <names> did not finish.`.
2. Makes one package-manager call for every package the plan needs: the `pkg` rows and any
   missing `build=` tools. On pacman this is one `pacman -Sy --needed --noconfirm`, so the lists
   are synced once. On apt an update uses `--only-upgrade`, so build tools there are a second call.
   Under `--progress` the call's step lines belong to the first `pkg` row. Afterwards each `pkg` row
   is `ok` only when all its packages are present, and otherwise fails with the reason
   `the package manager could not install <packages>`.
3. Fetches and verifies the payload of every `binary`, `file` and `file-once` row into
   `$CACHE_DIR/stage.<pid>/` before any row is applied. Each process has its own, because the
   store app and a terminal can be installing at the same time. A `file-once` whose file is
   already there is not fetched, and neither is a row that will be skipped. A row whose payload does not arrive fails at
   this point. The npm kinds still fetch while they apply.
4. Applies the rows in order. A row that requires a row that failed or was skipped is skipped,
   with the reason `needs <x>, which did not install`. The rows around it carry on.
5. Records state. `installed.tsv` gains column 11, `by`. A reinstall keeps the old value, and an
   explicit install of an `auto` item makes it `requested`. A row without column 11 reads as
   unknown.

Each row ends with an outcome: `ok`, `failed` or `skipped`, and a reason. Under `--progress` the
`done` line carries that reason: the engine's own last error message for the item rather than
`could not install <name>`, and the skip reason for a skipped row. The exit status is 1 when any
row failed or was skipped.

Remove plans run in reverse install order and also take:

- a bundle's members, except members recorded as `requested` on their own (unknown counts as
  part of the bundle, as before);
- installed items that require something being removed (`needs <x>`);
- installed items recorded as `auto` that nothing installed will still need afterwards
  (`only <x> needed it`).

A `pkg` item being forgotten takes nothing with it, since its package stays installed. A member
or part that something staying still needs is kept. Only the parts that the removed items
required are taken; other leftovers stay.

An update plan is the update decisions as before (holds, retired items, versions, npm `latest`).
It adds an `install` row for any requirement the newer list gives an item that is not installed
yet. The unavailable rule applies only to those new rows: an item that is already installed keeps
updating. An update keeps each item's recorded `by`.

Under `--progress`, an `unavailable` row ends `ok` with its reason, and a skipped row ends `failed`
with its reason, so the done line keeps its shape. A cancel leaves the journal behind, so the next
run reports what did not finish.

`rollback` still installs its one item directly through `install_item`. A confirm screen in
tlstore-ui built on the plan (a `--dry-run --tsv`) is left for later. `TLSTORE_VERSION` moves to
0.12.

## Revision 14 — an app that is a whole directory (tlstore 0.15)

A `binary` installs exactly one file, and the npm kinds read only the npm registry. An app made of
many files (an Electron app: its `bin/`, its `dist/` trees and `node_modules`, its assets, ~40 MB)
fits neither. The new kind `archive` carries one.

| field | for an archive |
|---|---|
| `kind` | `archive` |
| `version` | the upstream version, in the `<upstream>+<commit>.<N>` shape when the store builds it (below) |
| `source` | `binaries:<asset>@<tag>`, a release asset of this repository resolved per processor exactly as a binary's is (`<asset>-aarch64`, `<asset>-x86_64`), or an immutable URL |
| `digest` | the sha256 of the `.tar.gz`, from `SHA256SUMS` as a binary's is. `build-catalog.sh` appends `x86_64:digest=` when `SHA256SUMS` has `<asset>-x86_64`; without it the row is not offered on x86_64. An archive is processor-specific, like a binary, so `rows()` treats the two alike |
| `target` | `-` = `~/.local/lib/<name>`, the directory it unpacks into |
| `options` | `exe=<path inside the archive>` (required: what the wrapper execs; relative, never leaving the directory), `command=<name>` (the wrapper's name, default the item's), and the npm kinds' `env=`, `tz=1` and `args=`, which go in the wrapper the same way |

The archive's top level is the app's root, packed with `tar czf <asset> -C <app dir> .`. Nothing is
stripped: an archive with a folder on top has no `exe=` where the row says, and is refused.

The default directory is `~/.local/lib/<name>`, where the npm kinds already unpack and where the
first section of this document puts larger tools. `~/.local/share/tlstore` is not used: it holds
the store's own state files (`installed.tsv`, `held`, `journal`, `channel.tsv`), and an item name
could collide with one of them.

Install:

1. The payload is fetched and checked against the digest in plan_apply's fetch phase, with the
   `binary`, `file` and `file-once` rows (Revision 13, step 3), so a bad download fails the row
   before anything is put in place. A rollback downloads it directly, as it does for a binary. A
   row without a digest is refused.
2. It is unpacked into `<dir>.new`. `<dir>.new/<exe>` must be a file and executable, or the install
   fails with `the <name> download has no <exe> to run — nothing was installed` and
   `<dir>.new` is removed. The download is not kept.
3. The old directory is replaced whole (`<dir>` to `<dir>.old`, `<dir>.new` to `<dir>`, `<dir>.old`
   removed), as the npm kinds do.
4. The wrapper `~/.local/bin/<command>` is written by the same code as the npm kinds' wrapper
   (`wrapper_write`): `#!$PREFIX/bin/sh`, the `# written by termux-launcher` marker, then
   `exec "<dir>/<exe>" "$@"`. A file of someone else's already at that path is kept as a `.bak`.
5. `installed.tsv` records `archive`, the version, the directory and the wrapper as its files, and
   the source and digest, so `rollback` can go back one version as it does for a binary.

A cancel (SIGTERM) drops the downloaded archive and `<dir>.new`.

The directory belongs to the store. There is no shipped-against-edited check as there is for a
`file`: an update replaces the directory whole, and anything changed or added inside it goes. An
app's settings belong under `~/.config` or its own home directory, never inside its install.
`remove` deletes the directory and the wrapper and puts back a wrapper-path file it had kept; a
retired archive is removed the same way.

Update follows the version, as for every other kind: an installed archive is updated when the
catalog's version differs from the installed one, and is otherwise skipped. A rebuilt archive at
the same version is not an update. An archive built by `build.yml` therefore uses the
`<upstream>+<commit>.<N>` version, which `bins-record.sh` bumps whenever the asset's bytes change
(`docs/maintainer/catalog.md`, "Rebuilding a binary").

An engine older than 0.15 does not know the kind. It lists the row (on every processor, since its
`rows()` does not gate an unknown kind), and `install` refuses it with `<name> cannot be installed
here`, after fetching nothing and writing nothing. `scripts/test.sh` checks this against the
`dev` branch's engine. No catalog option hides a row from those engines without hiding it from 0.15
too, so the guard is the one Revisions 10 and 12 use: `TLSTORE_VERSION` moves to 0.15, and the
first archive row ships in the same store release as the engine, which tlstore-ui takes at launch
and `tlstore update` offers.

## Revision 15 — large Termux packages, said first; a package that adds a source (tlstore 0.16)

terminal-browser (an archive, Revision 14) runs on Termux's `electron43` package, which lives in
Termux's x11 repository. On a stock Termux that repository is off, so `pkg install electron43`
fails, and once it is on, Electron and what it needs came to about 194 MB to download and 1040 MB
on disk then. Both have to be handled before that item can ship honestly: the store says what it pulls
in, and turns the repository on itself.

### The catalog

Three options, no new column. Revisions 10, 12 and 14 settled that an engine skips an `options`
key it does not know, and that is all an older engine needs to do here (below). A new column
would work too (an engine reads 30 fields and ignores more; `rows()` only needs 10), but
`build-catalog.sh` and every fixture row are fixed at 30 columns, and `size` already means the
item's own size, so the figures ride in options beside the other things the engine acts on.

| option | meaning |
|---|---|
| `pkg-size=<download MB>,<disk MB>` | a visible item whose Termux packages (its own and its parts') are large: what they take on a stock Termux, in whole decimal MB. Computed, never guessed: `python3 -I scripts/pkg-weight.py <packages>` walks every dependency in Termux's main and x11 package indexes, leaves out what a fresh Termux has (everything marked `Essential: yes` and the bootstrap's few extras, with their dependencies), sums `Size` and `Installed-Size`, and prints the option. `build-catalog.sh` refuses anything but two whole numbers |
| `pkg-what=<words>` | what those packages are, for the sentence below ("Termux's Electron and the libraries it needs"). Default `packages from Termux`. Refused without `pkg-size=` |
| `repo=1` | a `pkg` item whose package adds a package source (`x11-repo`). Refused on any other kind |

terminal-browser's parts are two hidden `pkg` rows, both `com.termux` only (Termux's repositories
build for that prefix): `x11-repo` (`repo=1`) and `electron43`, which requires `x11-repo`. The
terminal-browser row requires `electron43` and carries `pkg-size=` and `pkg-what=`; it is
added once `build.yml` has published its asset (`docs/maintainer/catalog.md` has it ready).

### The threshold

`WEIGH_ASK_MB=50`: more than 50 MB to download, or more than 50 MB on disk. Below it nothing in
this Revision shows or asks anything, so installing ripgrep or fish is exactly as before.

### What an item's page says

`info --tsv` and the snapshot's `field` lines gain two keys for an item whose `pkg-size=` is over
the threshold, and none otherwise:

- `Packages`: `Also installs <pkg-what>: about <download> MB to download, <disk> MB on disk (less
  if you already have some of them).`
- `Packages-size`: `<download>,<disk>`.

Plain `info` prints the sentence as a `Packages` line. tlstore-ui draws it at the top of the item
page, above the README, while the item is not installed. An older tlstore-ui skips keys it does not
know.

### What an install says, and asks

Before anything is installed, `plan_weigh` asks apt what this phone still needs for the plan's
packages: the same list `plan_packages` will install (every `pkg` row's packages and the missing
`build=` tools). It runs

```
LC_ALL=C apt-get install --print-uris --assume-no -q <packages>
```

and reads two lines: `Need to get <n> <unit>[/<total>] of archives.` (the first figure is what is
not in apt's cache yet) and `After this operation, <n> <unit> of additional disk space will be
used.` (`freed` counts as 0). apt 3's `Download size:` and `Space needed:` are read too. Units are
apt's decimal `B`, `kB`, `MB`, `GB`. `--assume-no` alone is not enough: apt asks only when it
would install more than the names it was given, and installs without asking otherwise.
`--print-uris` stops it before any download or install in that case, so the question never
changes anything. A dry run does not ask apt for sizes, as before this Revision, so it says the
catalog's `pkg-size=` figures when they are over the threshold. From tlstore 0.30 a `pkg` row
whose packages are all installed is left out of those figures, in a dry run too: every upgrade
plans it, for the package manager to check.

| apt says | figures used |
|---|---|
| the two lines | apt's: `The packages this needs from Termux take <n> MB to download and <m> MB more on disk.` |
| nothing to install, exit 0 | none: everything is here, nothing is said |
| an error (a package it does not know: electron43 before the x11 source is read), or no apt (pacman) | the sum of the `pkg-size=` figures of the plan's install rows (but for packages already installed), said as the item page says it |
| an error, and no row has `pkg-size=` | none: the install goes ahead without a figure |

Over the threshold the line is said, then:

- `install` asks its usual `Go ahead?`, which it always asks. `-y` and `TLSTORE_ASSUME_YES=1`
  answer it, and with nobody there it reads no answer, which is yes, as before.
- `update` asks nothing normally. Over the threshold it says the line and asks `Go ahead?` the same
  way (`ask_yn`); no says `Nothing was updated.`.
- `--progress` implies `-y`: the line goes to stderr with the rest of the narration, and stdout
  stays the machine stream.

tlstore-ui runs `install --progress`, which asks nothing, so the store asks itself: `i` on an item
that is not installed and has `Packages-size` (from its page or from Front, alone or in a
selection) puts `Press i again: <download> MB download, <disk> MB on disk` on the notice row
(the instruction first, since a narrow phone cuts the end off) and starts nothing. The same `i` again installs; any other key or tap lets it go. The figures there are
the catalog's: asking apt first would put a package-manager call in front of every install from
the store. A confirm screen built on the plan is still for later (Revision 13).

### A package that adds a package source

`plan_packages` makes one package-manager call for the whole plan (Revision 13). With
`x11-repo` and `electron43` in it, that call fails as a whole: apt resolves every name before it
installs anything, and electron43 is in a source it has not read. So a `repo=1` row's packages that
are not here yet go first, in a call of their own (`pkg install -y x11-repo`), then the lists are
read again (`apt-get update`; on pacman the next call's `-Sy` does it), then the rest as before.
`pkg` alone would not do it: it refreshes only when its main list is old, which a source added a
moment ago never is.

The flag is on the row, not found by watching `$PREFIX/etc/apt/sources.list.d` for a new file: the
split has to be known before the first call, and only the catalog knows that in advance. A file
appearing afterwards could trigger the refresh, but the electron43 in the same call would already
have failed. The flag also costs nothing when the package is already there: no separate call, no
refresh.

When the first call or the refresh fails, the rows that need the source cannot be had, so the rest
of the call leaves out the `repo=1` rows' packages and those of rows that require one of them; the
others install as usual. Then, as always, a `pkg` row whose packages are not all present fails
(`the package manager could not install x11-repo`), and what needs it is skipped (`needs
electron43, which did not install`).

### Older engines

An engine older than 0.16 skips all three options. It lists the rows as before (`x11-repo` and
`electron43` are hidden parts), shows no `Packages` line, asks nothing more, and installs items
without large packages exactly as before. Installing terminal-browser makes its one call with
`x11-repo electron43` together; apt refuses it, nothing is installed, and the rows end failed and
skipped. 0.13 (what phones run before 0.15) refuses the archive anyway. Nothing is written in
either case. `scripts/test-weight.sh` checks this against the `dev` branch's `dist/tlstore` and
`engine/tlstore`. As in Revisions 10, 12 and 14, `TLSTORE_VERSION` moves to 0.16 and the
terminal-browser row ships in the same store release as the engine.

Tests: `scripts/test-weight.sh` (also run by `scripts/test.sh`) covers the parse (apt 2 and 3,
kB/MB/GB, `0 B`, freed, nothing to install, an error), the threshold, the question and its answers
under `-y`, the dry run and `--progress`, the call order with a fake package manager and with a
faked `pm_run`, a failing `x11-repo`, pacman, `update`, the `info`/snapshot fields, the
`build-catalog.sh` checks and round trip, and the older engines. `ui/tests/screens.rs` covers the
page line and the second `i`.

## Revision 16 — update takes the newer tlstore first, and says less while it works (tlstore 0.18)

Until 0.17 `tlstore update` planned and installed the items with the engine that was running, and
offered a newer tlstore only at the end, so a release that fixed how an item installs reached the
phone one update late. On a terminal it also printed a diff for every config file that differed and
the package manager's whole transcript. Three changes, all on the terminal path; the `--progress`
stream, every `--tsv` format and the `self-update --check --tsv` line are unchanged.

### Self-update first

A plain `update` (any options but `--check`, `--tsv`, `--progress`, `--offline`, `--dry-run` or one
it does not know) runs `self_update_offer` before `update_items` parses anything. When tlstore moved
(`su_moved=1`), it `exec`s `$PREFIX/bin/tlstore update <the same arguments>` with
`TLSTORE_UPDATED_FROM=<old version>` and `TLSTORE_ASSUME_YES` (so a `-y` given before the command
carries over) in the environment; the newer engine plans and installs the items. The engine reads
`TLSTORE_UPDATED_FROM` once at start-up and unsets it, and while it is set never offers or restarts.

| situation | what a plain `update` does |
|---|---|
| newer, taken (`-y`, Enter, `y`) | the completion line, then the newer tlstore does the rest |
| newer, declined (`n`, `never`) | carries on with the running engine; not asked again at the end |
| nothing newer, offline, cannot verify, or after `never` | carries on, silently, as before |
| refused (a bad signature) | carries on; the exit status is 1, as before |
| `TLSTORE_UPDATED_FROM` set | no offer at all |

`update --check`, `--progress`, `--offline` and `--dry-run` still never offer. `update --tsv`
without `--check` still offers at the end, on stderr, as it has since Revision 11.

### Styled output

`STYLE=1` when stdout is a terminal, `NO_COLOR` is empty or unset and `TERM` is set and not `dumb`;
`TLSTORE_STYLE=1|0` decides it instead (the suite has no terminal). `styled` is `STYLE=1` and not
`--progress`. Off, the output is what 0.17 printed, bar the order above and the config question below.

- Colours: SGR 32 done, 31 failed, 33 needs you, 2 detail, 34 item names and versions, 0 reset.
  Never 256-colour or true colour: the launcher maps the sixteen to the person's scheme.
- Since 0.23 the look is `@clack/prompts`: `INTRO` (set by `intro` for install, add, remove, update,
  upgrade, rollback, refresh, self-update and doctor, never for `--tsv`) draws `┌  tlstore <command>`,
  a dim `│` rail between steps (`rail_gap`, never two in a row), `◇` a finished step, `◆` a question
  waiting on the person, `▲` a note, `■` a failure (also `err`, without its `tlstore:` prefix),
  `●` plain information (`say`), and `└  <summary>` (`outro`; the summary is `row_summary`'s
  counts). The active step wears a `◒◐◓◑` spinner that advances one frame per `status` redraw.
  Glyphs are only ever handed to `printf` as arguments, never expanded into another variable:
  dash inserts a stray `0x81` byte into some of them (`│`, `■`) when an assignment does.
  `TLSTORE_ICONS` is accepted and ignored. Plain runs, `--progress` and `--tsv` are unchanged.
- The status line is one line rewritten with `\r` + `ESC[K`, cut to `term_cols` (item names and
  versions are ASCII, so bytes are cells). It moves only when the work does: *Checking for a newer
  tlstore…*, *Checking the item list…*, *Asking npm for claude-code's latest version…*,
  *Downloading claude-code 2.1.300 ━━━━━━━━╺━━━━━━━━━━━ 40%* (curl's `-#` frames, as `--progress`
  reads them, one redraw per whole percent; the exit status still comes back through a file),
  *Installing Termux packages · 3 of 12*. No timer, no background process.
- While `plan_apply` runs styled (`STATUS_SCOPE=1`), `say` moves the status line instead of
  printing, and `err` inside a row only records `LAST_ERR`, which the row's closing line carries,
  the way a `--progress` done line does. Each row ends with one line (`row_mark`): `✓ <name>
  <version>` (or `installed`/`updated`/`removed` for a kind without one, with any note after a
  `·`), `✗ <name>: <reason>`, or nothing for one already current, which is counted. An update row
  whose version did not move (a package, an npm item already at its latest) counts as current. The
  run ends `2 updated · 1 failed · 6 already current` (install: `installed`/`already installed`;
  remove: `removed`/`not installed`), leaving out a count of 0.

### The package manager's log

Styled, `pm_run` writes everything the package manager says to `~/.cache/tlstore/last-update.log`
(emptied by the run's first call, appended to by the rest) and counts `(n/m)` lines and apt's
`Unpacking`/`Setting up` lines on the status line. Its stdin is `/dev/null`, since a question it
asked would be hidden in the log, and `DPKG_FORCE=confdef,confold` answers the one dpkg asks
about a package's config file the person changed: keep theirs, or take the default. On a failure the last 10 lines are printed, then where the log is.
`drop_build_tools` keeps the log when it clears the cache. Unstyled, `pm_run` passes through as
before; `--progress` keeps its awk stream.

### Config files: what tlstore wrote

No new column. For a `file` item, `installed.tsv` column 7 (`digest`, Revision 13) already holds
the sha256 of the payload tlstore put in place. After a declined replacement it holds the declined
version's digest while the person's own file stays on disk, so that file reads as changed, which
it is. `file-once` is untouched.

When `do_file` meets an existing file that differs from the new one:

- it matches column 7: nobody edited it, so it is replaced with no question and no backup;
- it differs from column 7: on a terminal, one line, `You changed ~/<path>. Replace it with the new
  one? [y/N/d]`;
- column 7 is empty or `-` (a row from before it, or no row at all), or the file cannot be hashed:
  the same question as `Replace your ~/<path> with the new one? [y/N/d]`.

`d` prints the `diff -u` and asks again. `--configs` still answers yes, `-y` still does not, and
`--progress` or nobody there still keeps the person's file. A yes to a changed file still leaves a
`.bak` copy.

`update --check` now says *has a new version; update asks first if you changed it*.

### Older engines

The state file is unchanged, so 0.17 and 0.18 read each other's rows. A 0.17 engine updating to 0.18
offers at the end, as it always did, and does not restart; the first update run by 0.18 is the first
to offer first. `TLSTORE_VERSION` moves to 0.18.

Tests (`scripts/test.sh`): the restart with `update -y` and `-y update --configs` (the fixture's
newer script names its arguments and the old version when it runs under the guard), declined,
unreachable and guarded runs, `--check`/`--progress`/`--tsv`, the unedited and edited config
(`d` then `n`, then `--configs`), a row written the pre-0.18 way, `TLSTORE_STYLE=0` without escapes,
`TLSTORE_STYLE=1` with plain and nerd icons and only the sixteen colours, and the package
manager's log on success and failure.

## Revision 17 — one bar per job: the plan is announced on the --progress stream

The Installing screen drew one bar from the latest `step` line, and every row of a plan reports
its own 10 → 100 run (the first `pkg` row's package-manager call, each fetch, each apply, and the
instant `10 60 90 100` of an already-installed row), so an install that pulls in parts filled the
bar once per row: it restarted, and flashed. The stream now says what the job consists of before
any of it runs, and the UI sums the rows into one bar that only ever grows.

Under `--progress`, `plan_apply` prints the plan first, one line per row in apply order, before the
package-manager call, the fetch phase or any row's steps:

```
row<TAB><name><TAB><action><TAB><kind><TAB><version><TAB><by><TAB><why>
```

the six fields being the `PLAN` row as `plan_add` writes it (an empty field is `-`; `why` is
`needed by <item>`, `part of <item>`, `needs <item>`, `only <item> needed it` or `-`). The `step`
and `done` lines that follow are unchanged and belong to those rows; every row still gets its `done`
line. `self-update --progress` announces no rows (its one item is `tlstore`), and a UI reading a
stream that announces none behaves as before. A UI older than this ignores the `row` lines
(`parse_progress` returns nothing for a first field it does not know).

tlstore-ui (Revision 9 of `ui/CONTRACT.md`): one bar for the whole job, from the rows' own
percentages weighted by kind, never stepping back; the rows drawn as lines beside the number, the
live one with its step words; the header stays with the item the person asked for while its parts
go by.

Tests (`scripts/test.sh`): the `row` line precedes the first `step` of a `--progress` install, and
a pulled-in row is announced `auto` with its reason, the named one `requested`.

## Revision 18 — an agent skill is a folder of its own (tlstore 0.19)

The launcher's agent skill was eight `file` rows, one per file, under `~/.claude/skills/termux-launcher/`.
The skill now carries the user guide as `docs/`, which its `help.md` points into, and a second skill,
`termux-launcher-speak`, sits beside it. The launcher packs each skill as one reproducible `.tar.gz`
(`scripts/pack-agent-skills.sh`), whose only top-level entry is the skill's folder. The new kind
`skill` installs one.

| field | for a skill |
|---|---|
| `kind` | `skill` |
| `version` | the launcher commit it was packed at, first eight characters |
| `source` | `binaries:skill-<name>@<tag>`, resolved per processor as a binary's is. The tarball is the same on every processor; `build.yml` packs it in one job and publishes it as both `skill-<name>-aarch64` and `skill-<name>-x86_64` |
| `digest` | the sha256 of the `.tar.gz`, from `SHA256SUMS`, with `x86_64:digest=` appended as for a binary; `rows()` gates a skill on it the same way |
| `target` | `-` = `~/.agents/skills/<name>`, the directory it unpacks into |

Install:

1. The payload is fetched and checked in plan_apply's fetch phase, with the binary, archive and
   file rows. A row without a digest is refused.
2. It is unpacked into `<dir>.new` by the archive kind's own code (`unpack_new`). `<dir>.new` must
   hold exactly one entry, a folder named like the item, or the install fails with `the <name>
   download does not hold one <name> folder — nothing was installed`.
3. That folder replaces `<dir>` whole (`replace_dir`, the archive kind's swap).
4. Links: `~/.claude/skills/<name>`, and `~/.codex/skills/<name>` when `~/.codex` is there (the rule
   terminal-browser's own skill links follow), each a symlink to `<dir>`. A symlink already at a
   link path is replaced. A real folder there is replaced only when every file in it came from a
   retired `file` or `file-once` row in `installed.tsv` and still matches the digest that row
   shipped (the list's, or the one recorded at install); those rows are then forgotten, so their
   retirement finds nothing left to do. A folder with nothing but empty folders in it counts as
   nothing of the person's. Anything else at a link path stays: stderr says `left <path> alone`,
   and the install succeeds without that link.
5. `installed.tsv` records `skill`, the version, and as its files the directory and the links it
   really made. There is no wrapper.

`remove` takes each recorded link only while it is still a symlink into the directory, then the
directory. A retired skill goes the same way. `rollback` goes back one version, as for an archive.

### Moving the launcher skill over

The eight `launcher-skill-*` rows are retired. The `launcher-skill` bundle, which claude-code and
opencode require, now names the two skill rows, so a phone that has the bundle gets them on its next
update as new parts. That update installs them before it retires the old rows, so the first skill
install finds `~/.claude/skills/termux-launcher` as a real folder of tlstore's own files, replaces
it with the link, and forgets those rows. When the store UI's snapshot retires the old rows first
(`docs/maintainer/catalog.md`, "Retiring an item"), their files go where they are unchanged, and
the folder with them; an edited file stays, and then so does the folder, with the warning above.
The links to `~/.codex/skills` appear only when `~/.codex` is there at install or update time.

### Older engines

An engine older than 0.19 does not know the kind: it lists the rows (hidden parts) and refuses to
install them with `<name> cannot be installed here`, writing nothing. As in Revisions 10, 12 and 14,
`TLSTORE_VERSION` moves to 0.19, and the skill rows ship in the same store release as the engine,
which update takes first (Revision 16).

Tests (`scripts/test.sh`): install, the link and the codex link, the state row, a tarball with the
wrong folder or two entries, an update that replaces the directory whole, a symlink at the link
path, a real folder of the person's (left, warned, install succeeds), the move from the retired
file rows (and an edited one, left), remove (and a link the person replaced), x86_64, the
`build-catalog.sh` row, the `bins-plan.sh` job, and the dev-branch engine refusing the kind.

## Revision 19 — update lists, upgrade installs (tlstore 0.21)

Termux's `pkg` uses two words: `pkg update` refreshes the package lists, `pkg upgrade` installs
what moved on. Until 0.20 `tlstore update` did both, and `upgrade` was its alias. The words now
mean what they mean in `pkg`, and `install` starts from a fresh list as well.

| command | what it does now |
|---|---|
| `update` | refresh the item list (`update_refresh`, as before), plan the items as `--check` does, and say what is pending: each line `plan_show_update` prints (now worded "upgrade will …"), then `Run 'tlstore upgrade' to install them.` when something would install or retire, then `tlstore <v> is out: tlstore upgrade installs it` when a newer tlstore checks out (`self_update_note`). Installs nothing, changes nothing installed |
| `upgrade [name...]` | what `update` did until 0.20: `self_update_offer` first and, when tlstore moved, `exec $PREFIX/bin/tlstore upgrade <the same arguments>` with `TLSTORE_UPDATED_FROM`; then refresh and install the pending items, all of them or the named ones. Held items are skipped unless named, and naming one lets go of its hold |
| `install` | `install_refresh` before planning: `refresh_catalog` silent (quiet level 2: not even "Updated the list of items"), never asking for minisign. Offline, cannot verify or refused, it says `Could not check for a newer item list: <reason>. Using the one you have.` (stderr under `--progress`) and installs from the list it has; the refresh never fails an install. `--dry-run` refreshes too, as `update --check` always has |

`self_update_note` fetches and verifies the newest release's script as the offer does, names it
only when it is newer and names a store program for this processor (otherwise it says why it
cannot be taken), and drops it again. It is silent when nothing is newer, offline, it cannot verify,
after "never", or under `TLSTORE_UPDATED_FROM`; a refused script is said on stderr.

### Which arguments make an `update` an upgrade

`update` with any of these is `upgrade` with the same arguments, word for word
(`update_wants_upgrade`), so a script, a habit, or a store app from before the split still installs:

| argument | `update` treats it as | why |
|---|---|---|
| an item name | upgrade | only means something when installing those items |
| `--progress` | upgrade | the store app's job stream; a tlstore-ui before 0.21 runs `update --progress <names>` |
| `--configs` | upgrade | answers a question only an install asks |
| (none) | list | |
| `-y`, `--yes` | list | the only question left is installing a missing minisign for the refresh |
| `--check` | list | already "change nothing"; it still never looks for a newer tlstore |
| `-n`, `--dry-run` | list | the same as `--check`, plus `Nothing was changed.` |
| `--tsv` | list | the rows `update --check --tsv` prints, with or without `--check`; byte for byte as before |
| `--offline` | list | the list from the item list already here: no refresh, no registry, no newer-tlstore check |
| anything else starting `-` | list | refused as before: exit 2, `run 'tlstore help update'` |

`upgrade` takes every option `update` took before: `--check`, `-n`, `--offline`, `--tsv`,
`--configs`, `--progress`, `-y`. `upgrade --tsv` without `--check` still offers a newer tlstore at
the end, on stderr; `upgrade --check`, `--progress` and `--offline` never offer.

### The hand-off from an older engine

A phone on 0.20 that runs `tlstore update` takes the newer tlstore first and `exec`s it as
`update <the same arguments>` with `TLSTORE_UPDATED_FROM=0.20` — meaning the whole update. So
`cmd_update` treats an `update` whose `TLSTORE_UPDATED_FROM` is older than `UPGRADE_SPLIT` (0.21)
as `upgrade`: the phone's first update after the split still installs its items, in that one run.
An engine at or after the split hands over as `upgrade`, so a later `update` with
`TLSTORE_UPDATED_FROM` set is the list.

### Exit status

`update` exits 0 once the list was checked, whether or not anything is pending (as `apt update`
does); "could not check" is one line, not a failure. It exits 1 only for a newer tlstore whose
signature was refused (as `update` always did) or when planning failed, and 2 for a usage error.
`upgrade` keeps update's old statuses.

### Store app

tlstore-ui's Verb::Update runs `tlstore upgrade --progress <names>` (`ui/CONTRACT.md`); every
engine before 0.21 took `upgrade` as update's alias, so the new UI works against an older engine,
and an older UI's `update --progress <names>` works against this one. The background check stays
`update --check --tsv`, unchanged. Its words on screen ("update", "updating", "updated") stay: in
the app it is still an update.

### Older engines

The state file and the TSV formats are unchanged. As always `TLSTORE_VERSION` moves (0.21), which
is also `UPGRADE_SPLIT`.

Tests (`scripts/test.sh`): a plain `update` lists and installs nothing, with the hint line and a
config's "upgrade asks first"; `update -y --offline`, `-n`, `--tsv` and `--check --tsv` (rows
only on stdout) list; `update <name>`, `update --progress <name>` and `update --configs` upgrade;
`upgrade <name>` leaves the rest; a held item skipped by a plain `upgrade` and released by naming
it; unknown options pointing at each command's page; `install` with the release out of reach (one
line, also kept off the `--progress` stream), against a newer signed list (taken silently) and an
older one (one line); `update` naming a newer tlstore (also with `-y`), the same one, a refused
one (exit 1) and after "never"; `upgrade -y` re-executing as `upgrade -y`, `update --configs` as
`upgrade --configs`; `TLSTORE_UPDATED_FROM=0.20` with `update -y` upgrading and the current
version listing; and the real hand-off — the 0.20 engine from this checkout's history running
`update -y`, taking this engine, which upgrades the items in the same run.

## Revision 20 — a failed job says why (tlstore 0.27)

Under `--progress`
the package manager's own words went to stderr, which the store discards, and a refusal before any
row was said on stderr too, so a failed install showed "failed" and nothing else. Three additions,
all under `--progress`; a run on the terminal changes only where noted.

**The `error` line.** `err()` also prints `error<TAB><sentence>` on stdout (exactly two fields),
in addition to its stderr line, whenever it is not row-scoped. A row's own reason still travels in
that row's `done` line, so it is not repeated. `die()` goes through `err()`, so a plan refused
before any row emits one. Nothing else was added to stdout: the stream is still `row`, `step`,
`done`, `note` and `error`. A reader that does not know `error` ignores it.

**The transcript** `~/.cache/tlstore/last-job.log`. Emptied where `--progress` is parsed (so a
refused plan leaves one), written only under `--progress`; install, update and upgrade with
`--progress` write it, a run on the terminal never creates or touches it. It holds, in order, every
`say()` text as is, every `err()` text as `tlstore: <text>` (row-scoped ones too), and everything the
package manager printed in `pm_run`'s `--progress` paths. Curl's percentage frames and status redraws
never reach it. At the end of the run (the end of `plan_apply`, and in `die()`) a file over 262144
bytes keeps its last 262144 bytes from the first whole line, under a first line
`… earlier lines dropped`. Then, when a fix command is known, the file starts with `To fix:`, the
command on the next line, and a blank line. `last-update.log` (above) is unchanged.

**Five outcomes.** `pm_run` keeps what the package manager printed in a call and, when the call
fails, `pm_classify` sets `PM_WHY` (a sentence, no command) and `PM_FIX` (a command, or empty).
Precedence when several match: conflict, lock, space, network, mirror. Anything else leaves both
empty.

| output contains | `PM_WHY` | `PM_FIX` |
|---|---|---|
| `<pkg>: <path> exists in filesystem`, `conflicting files` | `pacman found files it does not own (a, b, c[ and N more])` (up to three basenames) | `pacman -S --overwrite '*' <each pkg once, in order seen>` |
| `unable to lock database`, `could not lock database`, `Could not get lock` | `the package database is locked: another install is running, or one was interrupted` | none |
| `No space left on device`, `not enough free disk space` | `the phone is out of storage space` | none |
| `Could not resolve host`, `Temporary failure resolving`, `Network is unreachable` | `no network` | none |
| `failed retrieving file`, `failed to synchronize all databases`, `Failed to fetch`, ` 404 ` | `the package mirror could not be reached, or has no such package` | none |

`plan_packages` emits one unscoped `err` right after its package-manager call fails: `PM_WHY`, or
`the package manager stopped` when it is empty. The existing "could not install what is needed to
build" error follows, and the rows' reasons keep their old wording. On the terminal that `err` lands on
the rail as any error does, and `pm_styled`'s failure path adds `To fix: <command>` when one is
known, after the existing "The package manager stopped" line.

Tests (`scripts/test.sh`): the fake pacman says the contents of a `pacman-says` file and fails; the
stream carries the conflict sentence then the build-tools error, with the row lines unchanged; the
transcript's head, order and content; each other sentence and the unknown one; precedence; a clean
run leaves no `error` line and a fresh transcript; the cap; a terminal run writes none; a refused
plan emits an `error` line.

## Revision 21 — the check for updates is quick, seen and remembered (tlstore 0.30)

`tlstore-ui` has always run `update --check --tsv` when it starts, but on a phone the answer took
20 seconds and the snapshot after it 14 more, nothing on screen said a check was running, and the
npm items' updates were lost with the next snapshot.

**Quick.** Android's `/system/bin/sh` has no `printf` of its own and starting a program costs about
30 ms, so nothing in the check or the snapshot runs one per item or per line:

- `pb_load` reads every catalog row the plan can ask for in one pass, when `plan_build` starts;
  `plan_build_update` reads `installed.tsv` once. Both keep a shell variable per name (`kv_set`,
  `kv_get`), since cutting a value out of one long string is slow there. A name outside
  `[a-z0-9-]+` never reaches the `eval`.
- `retire_pending` finds retired items in one pass; `snapshot_cached` turns `check` lines into
  `cached` ones in awk, and only a picture with no digest (`probe`) still takes a hash each.
- npm's registry is asked about every `latest` item at once.

**Remembered.** `~/.cache/tlstore/npm-latest.tsv` holds what the registry last said, `package <TAB>
version`, written by a check and by an install. `snapshot` lists an npm item's update from it
(note `latest`), `update --check` falls back on it when the registry cannot be reached, and
`--offline` goes by it. It is part of the snapshot's key.

**Seen.** Front's masthead says `checking for updates…` (`checking…` where it is narrow) while the
check runs and no update is known. The answer is shown when it lands, before the snapshot that
follows, and is laid over every later snapshot until a job ends: the self-update check asks for a
snapshot of its own, which used to wipe it.

**An item that becomes a package.** When a row's kind is `pkg` and the state records `binary`,
`archive`, `npm-musl` or `npm-android`, the item is an update: `name <TAB> have <TAB> package <TAB>
package`. Applying it installs the package first, then removes the files the state records
under `~/.local/bin` and `~/.local/lib` (they would hide the package on PATH). If the package does
not install, nothing is removed. `rollback` refuses such an item. A tlstore before 0.30 that met such a
row installed the package and left its own copy in front of it, unrecorded; `pkg_unhide` finds that
by the npm source still in the row and gives the row back to the old copy, so the move is offered. On apt, `upgrade` installs the
packages that are not here yet in a call of their own, since `--only-upgrade` passes them by.

## Revision 22 — a large package without what it only recommends (tlstore 0.32)

apt installs what a package recommends along with what it needs. For `electron43` that is 17 more
packages (clang, lld, LLVM's tools, Tk), 61 MB to download and 374 MB on disk, which
terminal-browser does not use. The figures of Revision 15 left them out while the install put them
in.

`recommends=0` on a `pkg` row installs its packages without them. Nothing else changes, for any
other row: on apt, `plan_packages` puts the row's packages that are not here yet in a call of their
own, last, `pkg install -y --no-install-recommends <packages>`. A package that is here goes with the
rest, since an upgrade does not bring in recommended packages that were left out before. pacman
only names optional packages and never installs them, so its one call stays as it was.
`plan_weigh` asks apt about each call the same way and adds the figures up.

`fastfetch-libs` has it as well: ImageMagick leads to python and pip, which recommends clang, 93 MB
to download and 557 MB on disk that no logo needs. `herdr-gui-libs` does not: what its Vulkan loader
recommends is the software driver, which a phone without one of its own needs.

fastfetch and herdr-gui carry `pkg-size=` now; they were over the threshold and said nothing before
the install. herdr-nightglass requires herdr-gui and has no figures of its own. The store's notice
before an install adds up the selected items and the ones they require, each once and only those not
installed; it used to show the first item's figures. A plan that goes by the catalog's figures
leaves out an item whose packages are all here: on pacman, each `upgrade` of such an item used to
announce all of them again and ask.

`scripts/pkg-weight.py` counts recommended packages now, as apt does, and leaves them out with
`--no-recommends`. `build-catalog.sh` refuses `recommends=` with any other value or on any other
kind. An older engine does not know the option and installs the recommended packages as before.
Nobody loses any: a phone that has them keeps them.
