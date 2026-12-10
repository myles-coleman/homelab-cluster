#!/usr/bin/env bash
# verify-workflows.sh — reject a `run:` that YAML will fold.
#
# A plain (unquoted) YAML scalar folds its continuation lines into spaces. So
# this:
#
#   run: ./tool.sh \
#     --flag value
#
# reaches the shell as `./tool.sh \ --flag value`: the backslash now escapes a
# space, and the option arrives as one argument with a leading space. The step
# fails with "unknown argument ' --flag'", and if it is continue-on-error the
# failure is invisible.
#
# Only two shapes are safe: a block scalar (`run: |`), or a single line.
#
# Usage:
#   scripts/verify/verify-workflows.sh [DIR]
#   scripts/verify/verify-workflows.sh --help
#
# DIR defaults to .github/workflows. Exit 0 when every `run:` is safe; 1 when a
# plain scalar folds, with file:line for each; 2 when no `run:` is found at all
# (a parser or path mistake must not look like a pass).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' \
    "${BASH_SOURCE[0]}"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

DIR="${1:-${ROOT}/.github/workflows}"
[ -d "$DIR" ] || { printf 'verify-workflows: not a directory: %s\n' "$DIR" >&2; exit 2; }

shopt -s nullglob
files=("$DIR"/*.yml "$DIR"/*.yaml)
shopt -u nullglob

if [ "${#files[@]}" -eq 0 ]; then
  printf 'verify-workflows: no workflow files in %s\n' "$DIR" >&2
  exit 2
fi

# One pass over every file. `run:` may sit after a list dash, so the key's own
# column (the position of "run:") is what a continuation must exceed; the
# indent of the whole line would mistake a sibling key for a continuation.
rc=0
out="$(awk '
  function indent(s,   i) {
    i = 0
    while (substr(s, i + 1, 1) == " ") i++
    return i
  }
  FNR == 1 { pending = 0 }
  {
    if (pending) {
      if ($0 ~ /^[[:space:]]*$/) next
      if ($0 ~ /^[[:space:]]*#/) next
      if (indent($0) > run_col) {
        printf "FAIL %s:%d  plain run: continues on the next line; use a block scalar (run: |)\n", FILENAME, run_line
        fails++
      }
      pending = 0
    }
    if (match($0, /^[ ]*(-[ ]+)?run:[ ]*/)) {
      col = index($0, "run:") - 1
      rest = substr($0, col + 5)
      sub(/^[ ]+/, "", rest)
      checked++
      if (rest ~ /^[|>]/) next
      if (rest ~ /\\[[:space:]]*$/) {
        printf "FAIL %s:%d  plain run: ends with a backslash that YAML will not honour; use a block scalar (run: |)\n", FILENAME, FNR
        fails++
        next
      }
      pending = 1
      run_col = col
      run_line = FNR
    }
  }
  END {
    if (fails) exit 1
    if (checked == 0) exit 2
    printf "verify-workflows: %d run: block(s) safe\n", checked
  }
' "${files[@]}")" || rc=$?

[ -n "$out" ] && printf '%s\n' "$out"

case "$rc" in
  0) exit 0 ;;
  2)
    printf 'verify-workflows: found no run: blocks under %s; the path or the parser is wrong\n' "$DIR" >&2
    exit 2
    ;;
  *)
    printf '\nverify-workflows: a plain run: scalar folds; use run: | for a multi-line command\n' >&2
    exit 1
    ;;
esac
