#!/usr/bin/env bash
# verify-runbooks.sh — assert the spec 30 Unit 5 operator runbooks exist, have
# the required headings, and are linked into the docs site.
#
# Requirements:
#   FR-58  the agent-mtls CA key and GitHub App private key rotation runbook,
#          including leaf reissue, trust redistribution, and expiry monitoring.
#   FR-59  the recorded answer to "is k3s secret encryption at rest enabled",
#          with the command, the observed result, and — when it is not enabled —
#          the accepted risk and a fixed rotation cadence.
#
# The MkDocs site and its awesome-pages navigation were removed in #173, so the
# .pages reachability assertions are gone: a runbook is reachable when it exists
# under docs/, which the file checks below already prove.
#
# Usage:
#   scripts/verify/verify-runbooks.sh
#   scripts/verify/verify-runbooks.sh --help
#
# Exit: 0 only when every assertion passes; non-zero on the first failure.
set -euo pipefail

usage() {
  cat <<'EOF'
verify-runbooks.sh — verify spec 30 Unit 5 operator runbooks (FR-58, FR-59)

Checks:
  * docs/operator-guide/runbooks/agent-mtls-rotation.md exists and contains the
    required headings: CA key rotation, GitHub App key rotation, Leaf reissue,
    Trust redistribution, Expiry monitoring, Threat model.
  * docs/operator-guide/runbooks/agent-secret-encryption.md exists and contains
    Observed result, Command, Accepted risk, an enabled/not-enabled answer, and
    Rotation cadence.
  * The repository AGENTS.md links agent-mtls-rotation.md.
  * The rotation runbook mentions GitHub App key rotation, the CA key, leaf
    expiry, and a SigNoz query containing a filter.

Options:
  -h, --help   Show this help and exit.

Exit status is 0 only when every assertion passes. The first failure exits
non-zero immediately.
EOF
}

case "${1:-}" in
  -h|--help)
    usage
    exit 0
    ;;
  "")
    ;;
  *)
    echo "verify-runbooks: unknown argument: $1" >&2
    usage >&2
    exit 2
    ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${VERIFY_RUNBOOKS_ROOT:-$(cd "$SCRIPT_DIR/../.." && pwd)}"

RUNBOOKS="$ROOT/docs/operator-guide/runbooks"
ROTATION="$RUNBOOKS/agent-mtls-rotation.md"
ENCRYPTION="$RUNBOOKS/agent-secret-encryption.md"

PASS=0
TOTAL=25

pass() { PASS=$((PASS + 1)); printf 'PASS %2d/%d  %s\n' "$PASS" "$TOTAL" "$*"; }
fail() { printf 'FAIL %2d/%d  %s\n' "$((PASS + 1))" "$TOTAL" "$*" >&2; exit 1; }

# has_prefix FILE PREFIX — true when any line starts with PREFIX exactly.
has_prefix() {
  local file="$1" prefix="$2"
  awk -v p="$prefix" 'index($0, p) == 1 { found = 1 } END { exit(found ? 0 : 1) }' "$file"
}

require_heading() {
  local file="$1" label="$2" prefix="$3"
  [ -f "$file" ] || fail "$label: missing file ${file#"$ROOT"/}"
  has_prefix "$file" "$prefix" \
    || fail "$label: missing heading line starting with '$prefix'"
  pass "$label: heading '$prefix'"
}

# 1. FR-58 — the rotation runbook exists.
[ -f "$ROTATION" ] \
  || fail "rotation runbook missing: docs/operator-guide/runbooks/agent-mtls-rotation.md"
pass "rotation runbook exists"

# 2-7. FR-58 — required rotation headings.
require_heading "$ROTATION" "rotation runbook" "## CA key rotation"
require_heading "$ROTATION" "rotation runbook" "## GitHub App key rotation"
require_heading "$ROTATION" "rotation runbook" "## Leaf reissue"
require_heading "$ROTATION" "rotation runbook" "## Trust redistribution"
require_heading "$ROTATION" "rotation runbook" "## Expiry monitoring"
require_heading "$ROTATION" "rotation runbook" "## Threat model"

# 8. FR-59 — the at-rest record exists.
[ -f "$ENCRYPTION" ] \
  || fail "at-rest record missing: docs/operator-guide/runbooks/agent-secret-encryption.md"
pass "at-rest encryption record exists"

# 9-15. FR-59 — required at-rest headings, the exact answer, and the flags.
require_heading "$ENCRYPTION" "at-rest record" "## Observed result"
require_heading "$ENCRYPTION" "at-rest record" "## Command"
require_heading "$ENCRYPTION" "at-rest record" "## Accepted risk"

# The live answer is recorded as not enabled. Assert the exact claim, not the
# substring "enabled": the two answers differ by three characters and a
# flipped result must fail this check.
grep -qF 'k3s secret encryption at rest is **not enabled**' "$ENCRYPTION" \
  || fail "at-rest record: the observed answer is not the recorded 'not enabled'"
pass "at-rest record: records the exact answer (not enabled)"

grep -qF 'encryption-config.json' "$ENCRYPTION" \
  || fail "at-rest record: command does not inspect encryption-config.json"
pass "at-rest record: command inspects encryption-config.json"

grep -qF -- '--secrets-encryption' "$ENCRYPTION" \
  || fail "at-rest record: command does not check the --secrets-encryption flag"
pass "at-rest record: command checks the --secrets-encryption flag"

require_heading "$ENCRYPTION" "at-rest record" "## Rotation cadence"

# 19. The repository AGENTS.md links the runbook.
grep -qF 'agent-mtls-rotation.md' "$ROOT/AGENTS.md" \
  || fail "AGENTS.md does not link agent-mtls-rotation.md"
pass "AGENTS.md links agent-mtls-rotation.md"

# 20. FR-58 — the rotation runbook covers the GitHub App private key rotation.
grep -qi 'github app' "$ROTATION" \
  && grep -qiE 'key rotation|private key' "$ROTATION" \
  || fail "rotation runbook does not describe GitHub App key rotation"
pass "rotation runbook mentions GitHub App key rotation"

# 21. FR-58 — the rotation runbook covers the CA key.
grep -qi 'CA key' "$ROTATION" \
  || fail "rotation runbook does not mention the CA key"
pass "rotation runbook mentions the CA key"

# 22. FR-58 — the rotation runbook covers leaf expiry.
grep -qi 'leaf' "$ROTATION" \
  && grep -qi 'expir' "$ROTATION" \
  || fail "rotation runbook does not mention leaf expiry"
pass "rotation runbook mentions leaf expiry"

# 23. FR-58 — the runbook documents a SigNoz query with a filter.
awk 'tolower($0) ~ /signoz/ && (tolower($0) ~ /filter/ || index($0, "|") > 0) { found = 1 }
     END { exit(found ? 0 : 1) }' "$ROTATION" \
  || fail "rotation runbook has no line containing a SigNoz query with a filter"
pass "rotation runbook documents a SigNoz query with a filter"

# 21. Spec 35 sandbox runbooks exist and are linked from AGENTS.md.
[ -f "$RUNBOOKS/sandbox-workspace-seed.md" ] \
  || fail "sandbox workspace seeding runbook missing"
pass "sandbox workspace seeding runbook exists"

[ -f "$RUNBOOKS/sandbox-opencode-go.md" ] \
  || fail "sandbox opencode-go runbook missing"
pass "sandbox opencode-go runbook exists"

grep -qF 'sandbox-opencode-go.md' "$ROOT/AGENTS.md" \
  || fail "AGENTS.md does not link sandbox-opencode-go.md"
pass "AGENTS.md links sandbox-opencode-go.md"

[ -f "$RUNBOOKS/sandbox-dictation.md" ] \
  || fail "sandbox dictation runbook missing"
pass "sandbox dictation runbook exists"

grep -qF 'sandbox-dictation.md' "$ROOT/AGENTS.md" \
  || fail "AGENTS.md does not link sandbox-dictation.md"
pass "AGENTS.md links sandbox-dictation.md"

[ "$PASS" -eq "$TOTAL" ] \
  || { echo "verify-runbooks: internal error: ran $PASS of $TOTAL checks" >&2; exit 1; }

printf '\nAll %d checks passed.\n' "$TOTAL"
