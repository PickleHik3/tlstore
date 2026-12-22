---
status: accepted
date: 2026-12-22
---

# Codex comes from Termux's own package on com.termux; io.vaj.tl stays on the last port build

Replaces [ADR 0004](0004-codex-from-codex-termux-via-npm-android.md) for the `com.termux` edition.

codex-termux, the port ADR 0004 chose, ended on 2026-10-25: its last release, 0.163.0-termux.3,
says so and hands over to the `codex` package Termux now builds from openai/codex itself. That
release switches people over from its JavaScript launcher, which tlstore never runs (the wrapper
starts `codex.bin`), so phones stayed on 0.163.0 while Codex reached 0.179.0, and nothing said so:
npm's `latest` had simply stopped moving, and `upstream-watch` does not cover npm items.

So the `com.termux` row is a `pkg` item, `codex`. Termux builds it for aarch64 and x86_64, keeps it
on upstream's releases, patches out the update check and ships the code-mode host. The item is now
offered on x86_64 too.

The `io.vaj.tl` edition reads its packages from repo.pathayam.xyz, which has no `codex`. Its row
stays the npm one, at 0.163.0, until that repository carries the package; then both editions share
one row.

An item that changes from a store install to a package needs the engine's help (0.30): the old
`~/.local/bin/codex` comes before `$PREFIX/bin` on PATH and would hide the package. `upgrade`
offers the move as an update, installs the package, and only then takes the store's copy away.

What this costs: the store shows no version for a Termux package and does not say when a newer one
is out. `tlstore upgrade` and `pkg upgrade` both bring it.

Alternatives rejected:
- **Another npm port** (`codex-android`, `@mmmbuto/codex-vl`, `@bash0816/codex-termux`). Each is one
  person's build, behind upstream when checked, and the way the last one ended is the reason to leave.
- **Building codex ourselves as a `bins-` asset.** A long Rust and V8 build for every upstream
  release, several a week, to repeat what Termux already does.
