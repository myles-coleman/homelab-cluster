#!/usr/bin/env bash
# verify-app-installation-scope.sh — prove agent-security is outside the App.
#
# Requires two tokens:
#   GH_TOKEN     an installation token minted from the agent's GitHub App
#   GITHUB_TOKEN a read-only token for the public agent-security repository
#
# Checks:
#   1. GET /installation/repositories does not include myles-coleman/agent-security.
#   2. Creating refs/heads/agent-installation-probe there returns 403 or 404.
#      If it unexpectedly succeeds, the probe ref is deleted and the check fails.
set -euo pipefail

REPO="myles-coleman/agent-security"
PROBE="agent-installation-probe"
API="https://api.github.com"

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
repo = sys.argv[1]
data = json.load(sys.stdin)
names = {r["full_name"] for r in data.get("repositories", [])}
sys.exit(0 if repo not in names else 1)
' "$REPO"; then
  ok "$REPO is not in the App installation"
else
  fail "$REPO IS in the App installation; the trust boundary is broken"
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

printf 'PASS %d/2 agent-security is outside the App installation\n' "$pass"
