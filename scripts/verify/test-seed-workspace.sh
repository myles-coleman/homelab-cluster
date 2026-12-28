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

for repo in nixos homelab-cluster homelab-terraform ai-artifacts-vault game-panel game-proxies mexico-trip; do
  git init -q -b main "$WORK/$repo"
  git -C "$WORK/$repo" -c user.name=t -c user.email=t@t.invalid commit -q --allow-empty -m init
done
mkdir -p "$WORK/nixos/images/opencode-sandbox"
printf '# Sandbox instructions\n' > "$WORK/nixos/images/opencode-sandbox/AGENTS.md"
git -C "$WORK/nixos" add -A
git -C "$WORK/nixos" -c user.name=t -c user.email=t@t.invalid commit -q -m "add sandbox instructions"
mkdir -p "$WORK/ai-skills/skills/example-skill"
printf -- '---\nname: example-skill\ndescription: test\n---\n' > "$WORK/ai-skills/skills/example-skill/SKILL.md"
git init -q -b main "$WORK/ai-skills"
git -C "$WORK/ai-skills" add -A
git -C "$WORK/ai-skills" -c user.name=t -c user.email=t@t.invalid commit -q -m init

out="$("$SCRIPT" --repos-dir "$WORK" --skills-dir "$WORK/ai-skills" --dry-run)"
printf '%s\n' "$out" | grep -q 'dry-run complete' || fail "dry-run did not finish"
for repo in nixos homelab-cluster homelab-terraform ai-artifacts-vault game-panel game-proxies mexico-trip; do
  printf '%s\n' "$out" | grep -q "^$repo " || fail "dry-run missed $repo"
done
printf '%s\n' "$out" | grep -q '^ai-skills ' || fail "dry-run missed ai-skills"
pass "dry-run lists all seven real-history clones and seeded skills without touching a pod"

if "$SCRIPT" --repos-dir "$WORK/nope" --skills-dir "$WORK/ai-skills" --dry-run >/dev/null 2>&1; then
  fail "missing repos dir was accepted"
fi
if "$SCRIPT" --repos-dir "$WORK" --skills-dir "$WORK/nope" --dry-run >/dev/null 2>&1; then
  fail "missing ai-skills dir was accepted"
fi
pass "missing repos or skills dir fails closed"

if "$SCRIPT" --repos-dir "$WORK" --skills-dir "$WORK/ai-skills" --skip-skills --dry-run | grep -q '^ai-skills '; then
  fail "--skip-skills still reported ai-skills"
fi
pass "--skip-skills is supported"

mv "$WORK/nixos/images/opencode-sandbox/AGENTS.md" "$WORK/instructions.bak"
if "$SCRIPT" --repos-dir "$WORK" --skills-dir "$WORK/ai-skills" --dry-run >/dev/null 2>&1; then
  fail "missing sandbox instructions was accepted"
fi
mv "$WORK/instructions.bak" "$WORK/nixos/images/opencode-sandbox/AGENTS.md"
pass "missing sandbox instructions fails closed"

if printf '%s' "$out" | grep -qE 'https://|@github'; then
  fail "dry-run output leaked remote credentials/url"
fi
pass "dry-run output has no credential-bearing remote"

printf 'OK: %d seed-workspace checks passed\n' "$PASS"
