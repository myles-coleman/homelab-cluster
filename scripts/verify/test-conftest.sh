#!/usr/bin/env bash
#
# Run the advisory Conftest suite.
#
#   --fixtures   assert each rule fires on its fail fixture and passes on its
#                pass fixture. This is the anti-vacuity check and is the part
#                that should never be skipped.
#   --report     run the policies over manifests/dist/ and print findings.
#                Advisory: the first run is expected to be noisy.
#   --junit FILE write the same report as JUnit XML for CI.
#   --all        fixtures, then report (default).
#
# `--combine` is required: the rules index `input[i].contents` and the
# NetworkPolicy rule is a cross-document assertion. Without it, the policies
# match nothing and every run is green.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${ROOT}"

# shellcheck disable=SC1091
. "${ROOT}/scripts/tools.env"

if ! command -v conftest >/dev/null 2>&1; then
  echo "test-conftest: conftest not found. Install ${CONFTEST_VERSION} (scripts/tools.env)." >&2
  exit 1
fi

have="$(conftest --version 2>/dev/null | sed -n 's/^Conftest: //p')"
if [ "$have" != "$CONFTEST_VERSION" ]; then
  echo "test-conftest: conftest ${CONFTEST_VERSION} required, found ${have:-none}" >&2
  exit 1
fi

POLICY="tests/policy"

run_fixture() {
  local rule="$1" expect="$2" dir="$3" marker="$4" out rc
  out="$(conftest test --combine --policy "$POLICY" "$dir" 2>&1)" && rc=0 || rc=$?
  if [ "$expect" = "pass" ]; then
    if [ "$rc" -ne 0 ]; then
      printf 'FAIL  %-9s pass fixture was denied:\n%s\n' "$rule" "$out"
      return 1
    fi
    printf 'PASS  %-9s pass fixture\n' "$rule"
    return 0
  fi
  if [ "$rc" -eq 0 ]; then
    printf 'FAIL  %-9s fail fixture passed vacuously\n' "$rule"
    return 1
  fi
  if ! printf '%s' "$out" | grep -q "$marker"; then
    printf 'FAIL  %-9s fail fixture denied for the wrong reason (wanted %q):\n%s\n' \
      "$rule" "$marker" "$out"
    return 1
  fi
  printf 'PASS  %-9s fail fixture denied for the right reason\n' "$rule"
  return 0
}

fixtures() {
  local fail=0
  run_fixture images    pass tests/fixtures/images/pass    ""                   || fail=1
  run_fixture images    fail tests/fixtures/images/fail    "unpinned image"     || fail=1
  run_fixture privilege pass tests/fixtures/privilege/pass ""                   || fail=1
  run_fixture privilege fail tests/fixtures/privilege/fail "is privileged"      || fail=1
  run_fixture netpol    pass tests/fixtures/netpol/pass    ""                   || fail=1
  run_fixture netpol    fail tests/fixtures/netpol/fail    "no NetworkPolicy"   || fail=1
  run_fixture secret    pass tests/fixtures/secret/pass    ""                   || fail=1
  run_fixture secret    fail tests/fixtures/secret/fail    "populated data"     || fail=1
  run_fixture httproute pass tests/fixtures/httproute/pass ""                     || fail=1
  run_fixture httproute fail-plaintext tests/fixtures/httproute/fail-plaintext \
    "sectionName websecure"                                                       || fail=1
  run_fixture httproute fail-backendref tests/fixtures/httproute/fail-backendref \
    "backendRef must state"                                                       || fail=1
  if [ "$fail" -ne 0 ]; then
    echo "test-conftest: fixtures FAIL"
    return 1
  fi
  echo "test-conftest: fixtures PASS"
}

report() {
  local out rc
  out="$(conftest test --combine --policy "$POLICY" manifests/dist/*/*.yaml 2>&1)" && rc=0 || rc=$?
  printf '%s\n' "$out"
  if [ "$rc" -eq 0 ]; then
    echo "test-conftest: report CLEAN"
    return 0
  fi
  echo "test-conftest: report found findings (advisory; not a gate)"
  return 1
}

junit() {
  local out="$1" rc
  mkdir -p "$(dirname "$out")"
  conftest test --combine --policy "$POLICY" -o junit manifests/dist/*/*.yaml \
    >"$out" && rc=0 || rc=$?
  # conftest exits 1 for policy findings and >1 for an execution error. Only the
  # latter should fail the step; findings go into the XML and the summary.
  if [ "$rc" -gt 1 ]; then
    echo "test-conftest: conftest failed with exit $rc" >&2
    return "$rc"
  fi
  echo "test-conftest: wrote $out"
}

mode="${1:---all}"
case "$mode" in
  --fixtures) fixtures ;;
  --report) report ;;
  --junit)
    [ $# -ge 2 ] || { echo "usage: $0 --junit FILE" >&2; exit 2; }
    junit "$2" ;;
  --all)
    fixtures
    report || true
    ;;
  *)
    echo "usage: $0 [--fixtures|--report|--junit FILE|--all]" >&2
    exit 2
    ;;
esac
