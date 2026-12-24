#!/usr/bin/env bash
# Keeps an item's present build for older launchers, before a build that needs a newer one.
#
#   scripts/keep-older.sh <item> <launcher version>
#
# From then on the item has two rows in scripts/items.tsv: the first, which every later bump
# moves, is for that launcher version and newer (min-launcher=), and the one under it (kept=1)
# stays at today's build for the launchers before it. tlstore takes the first row that fits the
# launcher it runs in. SHA256SUMS keeps one line per file, the newest one's, so the digests of all
# the kept row names (its build, picture, readme and demo) get lines of their own, with the tag:
# `<asset>-<arch>@<tag>` or `<path>@<ref>`.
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

# The rows to split: not those kept earlier, nor those for plain Termux, which has no launcher to
# be older. Prints each one's kind, version, present limit and sources.
rows="$(awk -F '\t' -v item="$item" '
    function opt(list, key,   n, i, p) {
        n = split(list, p, ";")
        for (i = 1; i <= n; i++) if (index(p[i], key "=") == 1) return substr(p[i], length(key) + 2)
        return "-"
    }
    /^#/ || NF < 8 || $1 != item || opt($8, "kept") == "1" || opt($8, "host") == "termux" { next }
    { print $2 "\t" $3 "\t" opt($8, "min-launcher") "\t" $5 " " opt($8, "x86_64:source") " " $22 " " $23 " " $26 }' "$items")"
[ -n "$rows" ] || { echo "keep-older: $item has no row here that a launcher reads" >&2; exit 1; }

new=""
# keep_digest <SHA256SUMS name> <tag> — the line for the kept row; 1 when that file is not there.
keep_digest() {
    local digest
    digest="$(awk -v n="$1" '$2 == n { print $1; exit }' "$sums")"
    [ -n "$digest" ] || return 1
    case "$(cat "$sums")"$'\n'"$new" in *"  $1@$2"$'\n'*) ;; *) new="$new$digest  $1@$2"$'\n' ;; esac
}

while IFS=$'\t' read -r kind version present sources; do
    case "$kind:$version" in
        bundle:*)
            echo "keep-older: $item is a bundle and has no build of its own; keep what is in it" >&2
            exit 1
            ;;
        pkg:*|fisher:*|*:latest)
            echo "keep-older: $item follows the newest version of a package elsewhere, so there is no build to keep" >&2
            exit 1
            ;;
    esac
    # sort -V puts 2.0.0~pre.13 before 2.0.0, as semver does 2.0.0-pre.13.
    if [ "$present" != - ] && [ "$(printf '%s\n%s\n' "${present//-/\~}" "${least//-/\~}" | sort -V | tail -1)" = "${present//-/\~}" ]; then
        echo "keep-older: $item is for $present and newer already; name a launcher after that" >&2
        exit 1
    fi
    for source in $sources; do
        case "$source" in binaries:*) ;; *) continue ;; esac
        file="${source#binaries:}"
        tag="${file##*@}"
        file="${file%@*}"
        case "$file" in
            */*) keep_digest "$file" "$tag" || { echo "keep-older: $file is not in SHA256SUMS" >&2; exit 1; } ;;
            *)
                keep_digest "$file-aarch64" "$tag" || { echo "keep-older: $file-aarch64 is not in SHA256SUMS" >&2; exit 1; }
                keep_digest "$file-x86_64" "$tag" || :
                ;;
        esac
    done
done <<<"$rows"

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
awk -F '\t' -v OFS='\t' -v item="$item" -v least="$least" '
    function has(list, want) { return index(";" list ";", ";" want ";") > 0 }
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
    }' "$items" > "$tmp"
cat "$tmp" > "$items"
printf '%s' "$new" >> "$sums"
echo "$item: the present build stays for launchers before $least; the next one is for $least and newer"
