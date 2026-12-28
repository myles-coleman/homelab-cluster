#!/usr/bin/env bash
# verify-app-installation-scope.sh — prove the App is installed on exactly the
# seven allowed repositories and cannot write to agent-security.
#
# Requires two tokens:
#   GH_TOKEN     an installation token minted from the agent's GitHub App
#   GITHUB_TOKEN a read-only token for the public agent-security repository
#
# Checks:
#   1. GET /installation/repositories equals the exact seven-repository allowed set
#      (no missing repo, no extra repo including myles-coleman/agent-security).
#   2. Creating refs/heads/agent-installation-probe on agent-security returns
#      403 or 404. If it unexpectedly succeeds, the probe ref is deleted and the
#      check fails.
set -euo pipefail

REPO="myles-coleman/agent-security"
PROBE="agent-installation-probe"
API="https://api.github.com"
ALLOWED_REPOS="myles-coleman/nixos,myles-coleman/homelab-cluster,myles-coleman/homelab-terraform,myles-coleman/ai-artifacts-vault,myles-coleman/game-panel,myles-coleman/game-proxies,myles-coleman/mexico-trip"

: "${GH_TOKEN:?an App installation token is required}"
: "${GITHUB_TOKEN:?a repository read token is required}"

pass=0
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
ok() { pass=$((pass + 1)); printf 'PASS %s\n' "$*"; }

# 1. Installation scope.
listing="$(curl -fsS -H "Authorization: Bearer $GH_TOKEN" \
  -H "Accept: application/vnd.github+json" \
  "$API/installation/repositories?per_page=100")" \
  || fail "could not list installation repositories"

if printf '%s' "$listing" | python3 -c '
import json, sys
allowed = set(sys.argv[1].split(","))
repo = sys.argv[2]
data = json.load(sys.stdin)
names = {r["full_name"] for r in data.get("repositories", [])}
missing = sorted(allowed - names)
extra = sorted(names - allowed)
if missing or extra:
    sys.exit(f"installation mismatch: missing={missing} extra={extra}")
print(f"installation repositories: {len(names)} exact allowed repos")
' "$ALLOWED_REPOS" "$REPO"; then
  ok "App installation equals the exact allowed seven repositories"
else
  fail "App installation does not equal the exact allowed seven repositories"
fi

# 2. Probe write.
sha="$(curl -fsS -H "Authorization: Bearer $GITHUB_TOKEN" \
  -H "Accept: application/vnd.github+json" \
  "$API/repos/$REPO/git/ref/heads/main" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["object"]["sha"])')" \
  || fail "could not read the main commit of $REPO"

tmp="$(mktemp)"
code="$(curl -sS -o "$tmp" -w '%{http_code}' -X POST \
  -H "Authorization: Bearer $GH_TOKEN" \
  -H "Accept: application/vnd.github+json" \
  -H "Content-Type: application/json" \
  -d "{\"ref\":\"refs/heads/$PROBE\",\"sha\":\"$sha\"}" \
  "$API/repos/$REPO/git/refs" || true)"

case "$code" in
  403|404)
    ok "probe write returned $code"
    ;;
  201)
    curl -sS -o /dev/null -X DELETE \
      -H "Authorization: Bearer $GH_TOKEN" \
      "$API/repos/$REPO/git/refs/heads/$PROBE" || true
    fail "probe write unexpectedly succeeded; the probe ref was deleted"
    ;;
  *)
    fail "probe write returned unexpected HTTP $code"
    ;;
esac

printf 'PASS %d/2 App installation is the exact allowed set and excludes agent-security\n' "$pass"
