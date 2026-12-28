#!/usr/bin/env bash
# verify-service-worker-guard.sh — static checks for the shared Authentik
# forward-auth service-worker guard. No cluster or PyYAML needed.
set -euo pipefail
cd "$(dirname "$0")/../.."

fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
pass() { printf 'PASS %s\n' "$*"; }

PAGE="manifests/cluster/authentik/error-page.yaml"
GRANT="manifests/cluster/authentik/referencegrant-service-worker-guard.yaml"

[ -f "$PAGE" ] || fail "missing $PAGE"
[ -f "$GRANT" ] || fail "missing $GRANT"

# The guard must not register a fetch handler: that is what stops it from
# intercepting navigations after an Authentik session expires.
if grep -qE 'addEventListener\("fetch"|addEventListener\('\''fetch'\''' "$PAGE"; then
  fail "sw-guard must not install a fetch handler"
fi
grep -q 'sw-guard.js: |' "$PAGE" || fail "guard script missing from ConfigMap"
grep -q 'location = /sw.js' "$PAGE" || fail "nginx /sw.js location missing"
grep -q 'location = /service-worker.js' "$PAGE" || fail "nginx /service-worker.js location missing"
grep -q 'subPath: sw-guard.js' "$PAGE" || fail "Deployment does not mount sw-guard.js"
pass "shared guard script is fetch-free and served at both worker paths"

# Guard applies to affected gated routers, unfiltered, with the defaulted
# backend fields spelled out for ArgoCD.
for route in \
  manifests/cluster/agent-sandbox/httproute.yaml \
  manifests/cluster/open-webui/httproute.yaml \
  manifests/cluster/open-webui/httproute-legacy-host.yaml \
  manifests/cluster/external-proxy/httproute.yaml
do
  [ -f "$route" ] || fail "missing $route"
  grep -q 'value: /sw.js' "$route" || fail "$route has no exact /sw.js guard rule"
  grep -q 'value: /service-worker.js' "$route" || fail "$route has no exact /service-worker.js guard rule"
  grep -q 'name: authentik-error-page' "$route" || fail "$route does not target authentik-error-page"
  grep -q 'namespace: authentik' "$route" || fail "$route backend has no authentik namespace"
  pass "$route routes worker scripts to the guard"
done

# The offline PWA exception must not be overridden by the guard routes.
if grep -q 'value: /sw.js\|value: /service-worker.js' manifests/cluster/mexico/httproute.yaml; then
  fail "mexico must keep its own offline auth-aware service worker"
fi
pass "mexico offline service worker is not overridden"

# Cross-namespace backend permission for every guarded namespace.
for ns in agent-sandbox open-webui external-proxy; do
  grep -q "namespace: $ns" "$GRANT" || fail "ReferenceGrant missing namespace $ns"
done
grep -q 'name: authentik-error-page' "$GRANT" || fail "ReferenceGrant missing authentik-error-page"
pass "ReferenceGrant names every guarded namespace and the guard Service"

echo "OK: service-worker guard verification passed"
