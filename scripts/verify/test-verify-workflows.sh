#!/usr/bin/env bash
# Fixtures for scripts/verify/verify-workflows.sh.
#
# The checker exists because a plain `run:` scalar silently folds a backslash
# continuation into an escaped space; on a continue-on-error step that produced
# a green check and no comment. The cases below are the two shapes that broke and
# the shapes that are fine, so the guard itself cannot go vacuous.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHECK="${ROOT}/scripts/verify/verify-workflows.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

failures=0
checks=0
ok() { checks=$((checks + 1)); printf 'PASS  %s\n' "$*"; }
bad() { checks=$((checks + 1)); failures=$((failures + 1)); printf 'FAIL  %s\n' "$*"; }

# run_case NAME WANT_EXIT WORKFLOW_BODY
run_case() {
  local name="$1" want="$2" body="$3" rc=0
  mkdir -p "${TMP}/wf"
  printf '%s\n' "$body" > "${TMP}/wf/test.yml"
  "$CHECK" "${TMP}/wf" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -ne "$want" ]; then
    bad "$name (exit $rc, want $want)"
    return 0
  fi
  ok "$name"
}

run_case "a block scalar is safe" 0 'jobs:
  a:
    steps:
      - run: |
          ./tool.sh \
            --flag value'

run_case "a single-line command is safe" 0 'jobs:
  a:
    steps:
      - run: task check'

run_case "a block scalar with a blank line is safe" 0 'jobs:
  a:
    steps:
      - run: |
          echo one

          echo two'

run_case "a plain run: ending in a backslash is rejected" 1 'jobs:
  a:
    steps:
      - run: ./tool.sh \'

run_case "a plain run: that continues on the next line is rejected" 1 'jobs:
  a:
    steps:
      - run: ./tool.sh
          --flag value'

run_case "a comment does not rescue a folded scalar" 1 'jobs:
  a:
    steps:
      - run: ./tool.sh
          # this is still a continuation
          --flag value'

run_case "a following sibling key is not a continuation" 0 'jobs:
  a:
    steps:
      - run: task check
        name: after'

run_case "a file with no run: block is not a pass" 2 'jobs:
  a:
    steps:
      - uses: actions/checkout@v7.0.1'

# Every workflow in this repository must pass, and the checker must have seen
# the blocks it claims to have checked.
rc=0
out="$("$CHECK" 2>&1)" || rc=$?
if [ "$rc" -eq 0 ]; then
  ok "the repository workflows are clean"
else
  bad "the repository workflows are clean"
  printf '%s\n' "$out" >&2
fi
if printf '%s' "$out" | grep -qE '^verify-workflows: [1-9][0-9]* run: block'; then
  ok "the repository scan found run: blocks"
else
  bad "the repository scan found run: blocks"
fi

# A folded scalar is reported with its line, not just an exit code.
mkdir -p "${TMP}/one"
printf '%s\n' 'jobs:
  a:
    steps:
      - run: ./tool.sh
          --flag value' > "${TMP}/one/test.yml"
out="$("$CHECK" "${TMP}/one" 2>&1)" || true
if printf '%s' "$out" | grep -q 'test\.yml:4'; then
  ok "a folded scalar names the offending line"
else
  bad "a folded scalar names the offending line"
fi

if [ "$failures" -ne 0 ]; then
  printf '\n%d of %d check(s) failed\n' "$failures" "$checks" >&2
  exit 1
fi
printf '\nAll %d checks passed.\n' "$checks"
