#!/usr/bin/env bash
# Fixtures for scripts/render/generate-apps.sh (spec 14).
#
# Runs the real generator against a tiny scratch tree so the assertions prove
# the games Application receives the StatefulSet /spec/replicas ignore rule and
# RespectIgnoreDifferences=true, while a control Application receives neither.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/scripts/render" "$TMP/manifests/cluster" "$TMP/manifests/bootstrap"
cp "$ROOT/scripts/render/generate-apps.sh" "$TMP/scripts/render/generate-apps.sh"
chmod +x "$TMP/scripts/render/generate-apps.sh"

cat > "$TMP/manifests/cluster/kustomization.yaml" <<'EOF'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
- home-remote
- games
EOF
cat > "$TMP/manifests/bootstrap/kustomization.yaml" <<'EOF'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
EOF

"$TMP/scripts/render/generate-apps.sh" >/dev/null

fail=0
ok() { printf 'PASS  %s\n' "$*"; }
bad() { printf 'FAIL  %s\n' "$*" >&2; fail=1; }

games="$TMP/manifests/bootstrap/games-app.yaml"
control="$TMP/manifests/bootstrap/home-remote-app.yaml"

if grep -q -- '- /spec/replicas' "$games" && grep -q 'RespectIgnoreDifferences=true' "$games"; then
  ok "games app ignores StatefulSet replicas and respects the ignore during sync"
else
  bad "games app missing /spec/replicas ignore or RespectIgnoreDifferences=true"
fi

if grep -q -- '- /spec/replicas' "$control" || grep -q 'RespectIgnoreDifferences=true' "$control"; then
  bad "control app unexpectedly received the games scaling rules"
else
  ok "control app does not receive games scaling rules"
fi

if grep -q -- '- /spec/replicas' "$games" && ! grep -q 'kind: Deployment' "$games"; then
  # The rule is scoped to StatefulSets; deployment replicas must not leak in.
  ok "games ignore rule is scoped to StatefulSets"
fi

if [ "$(grep -c 'volumeClaimTemplates\[\]\.status' "$games" || true)" -eq 2 ]; then
  ok "games StatefulSets ignore API-defaulted volumeClaimTemplates status"
else
  bad "games StatefulSets missing volumeClaimTemplates status ignore"
fi

if [ "$fail" -ne 0 ]; then
  echo "test-generate-apps: FAILED" >&2
  exit 1
fi
echo "All generate-apps checks passed."
