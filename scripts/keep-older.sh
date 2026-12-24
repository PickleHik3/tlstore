#!/usr/bin/env bash
# Keeps an item's present build for older launchers, before a build that needs a newer one.
#
#   scripts/keep-older.sh <item> <launcher version>
#
# From then on the item has two rows in scripts/items.tsv: the first, which every later bump
# moves, is for that launcher version and newer (min-launcher=), and the one under it (kept=1)
# stays at today's build for the launchers before it. tlstore takes the first row that fits the
# launcher it runs in. The digests of the kept build get lines of their own in SHA256SUMS,
# `<asset>-<arch>@<tag>`, as the plain lines follow the newest build.
#
# Run it once per such change, commit it, then build or bump as usual. A row kept earlier stays
# where it is, so an item can have several. To stop serving old launchers, delete the kept row and
# its SHA256SUMS lines, and take min-launcher= off the first row when nothing needs it.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
sums="$repo/SHA256SUMS"
items="$repo/scripts/items.tsv"
item="${1:-}"
least="${2:-}"
[ -n "$item" ] && [ -n "$least" ] || { echo "usage: scripts/keep-older.sh <item> <launcher version>" >&2; exit 2; }
[[ "$least" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] \
    || { echo "keep-older: $least is not a launcher version such as 2.0.0 or 2.0.0-pre.13" >&2; exit 2; }

tmp="$(mktemp)"
trap 'rm -f "$tmp" "$tmp.assets"' EXIT
: > "$tmp.assets"
# A row for plain Termux has no launcher to be older.
awk -F '\t' -v OFS='\t' -v item="$item" -v least="$least" -v assets="$tmp.assets" '
    function has(list, want,   n, i, p) {
        n = split(list, p, ";")
        for (i = 1; i <= n; i++) if (p[i] == want) return 1
        return 0
    }
    /^#/ || NF < 8 || $1 != item || has($8, "kept=1") || has($8, "host=termux") { print; next }
    {
        old = $0; options = $8
        n = split(options, p, ";"); rest = ""
        for (i = 1; i <= n; i++)
            if (p[i] != "-" && index(p[i], "min-launcher=") != 1) rest = rest p[i] ";"
        $8 = rest "min-launcher=" least
        print
        $0 = old
        $8 = (options == "-" ? "" : options ";") "kept=1"
        print
        if (index($5, "binaries:") == 1) print substr($5, 10) > assets
        found = 1
    }
    END { exit found ? 0 : 1 }' "$items" > "$tmp" \
    || { echo "keep-older: $item has no row here that a launcher reads" >&2; exit 1; }

new=""
while IFS= read -r source; do
    asset="${source%@*}"
    tag="${source##*@}"
    case "$asset" in */*) continue ;; esac
    for arch in aarch64 x86_64; do
        digest="$(awk -v n="$asset-$arch" '$2 == n { print $1; exit }' "$sums")"
        if [ -z "$digest" ]; then
            [ "$arch" = x86_64 ] && continue
            echo "keep-older: $asset-$arch is not in SHA256SUMS" >&2
            exit 1
        fi
        grep -q "  $asset-$arch@$tag\$" "$sums" || new="$new$digest  $asset-$arch@$tag"$'\n'
    done
done < "$tmp.assets"

cat "$tmp" > "$items"
printf '%s' "$new" >> "$sums"
echo "$item: the present build stays for launchers before $least; the next one is for $least and newer"
