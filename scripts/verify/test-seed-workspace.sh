#!/usr/bin/env bash
# test-seed-workspace.sh — offline checks for seed-sandbox-workspace.sh (spec 35).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${SEED_TEST_ROOT:-$(cd "$HERE/../.." && pwd)}"
SCRIPT="$ROOT/scripts/ops/seed-sandbox-workspace.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PASS=0
pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

"$SCRIPT" --help | grep -q -- '--dry-run' || fail "--help does not document --dry-run"
pass "--help works"

for repo in nixos homelab-cluster homelab-terraform ai-artifacts-vault game-panel game-proxies; do
  git init -q -b main "$WORK/$repo"
  git -C "$WORK/$repo" -c user.name=t -c user.email=t@t.invalid commit -q --allow-empty -m init
done

out="$("$SCRIPT" --repos-dir "$WORK" --dry-run)"
printf '%s\n' "$out" | grep -q 'dry-run complete' || fail "dry-run did not finish"
for repo in nixos homelab-cluster homelab-terraform ai-artifacts-vault game-panel game-proxies; do
  printf '%s\n' "$out" | grep -q "^$repo " || fail "dry-run missed $repo"
done
pass "dry-run lists all six real-history clones without touching a pod"

if "$SCRIPT" --repos-dir "$WORK/nope" --dry-run >/dev/null 2>&1; then
  fail "missing repos dir was accepted"
fi
pass "missing repos dir fails closed"

# A dry-run must not contain any credential-bearing remote in the output.
if printf '%s' "$out" | grep -qE 'https://|@github'; then
  fail "dry-run output leaked remote credentials/url"
fi
pass "dry-run output has no credential-bearing remote"

printf 'OK: %d seed-workspace checks passed\n' "$PASS"
