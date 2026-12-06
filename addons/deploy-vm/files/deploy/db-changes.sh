#!/usr/bin/env bash
# List the schema changes a release carries, for whoever approves the deploy.
#
#   deploy/db-changes.sh <base-ref|""> <head-ref>     markdown on stdout
#
# <base> is the last PUBLISHED release (what production's schema already has),
# not the last tag: a deploy that failed leaves its tag behind, and its
# migrations still have to be listed next time. Empty base = first release.
#
# Framework-agnostic: what counts as a schema change is configured in
# deploy/db-changes.conf (path globs + risky-operation patterns). An unconfigured
# file says so loudly -- "None" from a detector that looked nowhere is worse
# than no detector.
set -euo pipefail

base="${1:-}"
head="${2:?usage: db-changes.sh <base-ref|\"\"> <head-ref>}"
conf="$(dirname "$0")/db-changes.conf"
EMPTY_TREE=4b825dc642cb6eb9a060e54bf8d69288fbee4904

mode=manual
paths=()
warns=()
if [ -f "$conf" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    line="${line%"${line##*[![:space:]]}"}"
    case "$line" in
      "mode "*) mode="${line#mode }" ;;
      "path "*) paths+=(":(glob)${line#path }") ;;
      "warn "*) warns+=("${line#warn }") ;;
      "") ;;
      *) echo "db-changes.conf: unknown line '$line'" >&2; exit 2 ;;
    esac
  done <"$conf"
fi

echo "### Database changes since ${base:-the beginning (first release)}"
echo
if [ ${#paths[@]} -eq 0 ]; then
  echo "> **Not configured.** No \`path\` lines in \`deploy/db-changes.conf\`, so schema"
  echo "> changes in this release are NOT listed. Check the diff by hand."
  exit 0
fi

from="${base:-$EMPTY_TREE}"
changed="$(git diff --name-only --diff-filter=AMR "$from" "$head" -- "${paths[@]}")"
if [ -z "$changed" ]; then
  echo "None."
  exit 0
fi

case "$mode" in
  manual) echo "Applied **by hand**: anything marked apply-before-deploy must already be on production." ;;
  on-deploy) echo "Applied **by the deploy** (\`MIGRATE_CMD\`), before the switch, while the old release still serves." ;;
  *) echo "db-changes.conf: mode must be manual or on-deploy, got '$mode'" >&2; exit 2 ;;
esac
echo
# shellcheck disable=SC2016 # literal backticks: markdown code spans
printf '%s\n' "$changed" | sed 's/.*/- `&`/'

# Risky operations: anything the PREVIOUS release could still depend on. A
# rollback does not undo migrations, and with on-deploy migrations the old code
# serves against the new schema during the switch.
[ ${#warns[@]} -gt 0 ] || exit 0
hits=""
while IFS= read -r f; do
  # Added lines only, minus comment-only lines (SQL --, Python #, JS //).
  added="$(git diff -U0 "$from" "$head" -- "$f" | sed -n 's/^+\([^+]\)/\1/p' | grep -Ev '^[[:space:]]*(--|#|//)' || true)"
  for w in "${warns[@]}"; do
    if m="$(printf '%s\n' "$added" | grep -Ei -- "$w")"; then
      hits+="$(printf '%s\n' "$m" | head -n 3 | sed "s|^[[:space:]]*|- \`$f\`: |")"$'\n'
    fi
  done
done <<<"$changed"
if [ -n "$hits" ]; then
  echo
  echo "**Contract-type operations.** The release you would roll back to may still read"
  echo "what these drop or rename. Ship them only after no kept release needs it:"
  echo
  printf '%s' "$hits" | sort -u
fi
