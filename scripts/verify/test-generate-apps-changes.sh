#!/usr/bin/env bash
# Fixtures for scripts/ci/generate-apps-changes.sh.
#
# Both subcommands are pure stdin filters, so each case is a small input string
# and the verdict it must produce. The cases that matter are the near misses: a
# path under manifests/cluster-old/ must not count as a source change, and a
# bootstrap file that is not named *-app.yaml must not leak into the commit
# message.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="${ROOT}/scripts/ci/generate-apps-changes.sh"

fail=0
checks=0
ok() { checks=$((checks + 1)); printf 'PASS  %s\n' "$*"; }
bad() { checks=$((checks + 1)); fail=1; printf 'FAIL  %s\n' "$*"; }

# check SUBCOMMAND NAME WANT_EXIT WANT_STDOUT INPUT
check() {
  local sub="$1" name="$2" want_rc="$3" want_out="$4" input="$5"
  local out rc=0
  out="$(printf '%s' "$input" | "$SCRIPT" "$sub" 2>/dev/null)" || rc=$?
  if [ "$rc" -ne "$want_rc" ]; then
    bad "${sub}: ${name} (exit ${rc}, want ${want_rc})"
    return 0
  fi
  if [ "$out" != "$want_out" ]; then
    bad "${sub}: ${name} (stdout '${out}', want '${want_out}')"
    return 0
  fi
  ok "${sub}: ${name}"
}

# cluster-touched
check cluster-touched "a service file under manifests/cluster" 0 "" \
  'manifests/cluster/foo/kustomization.yaml'
check cluster-touched "the cluster kustomization" 0 "" \
  'manifests/cluster/kustomization.yaml'
check cluster-touched "a change elsewhere in manifests/" 1 "" \
  'manifests/dist/foo/Deployment_bar_foo.yaml'
check cluster-touched "a sibling directory with the same prefix" 1 "" \
  'manifests/cluster-old/foo/kustomization.yaml'
check cluster-touched "empty input" 1 "" ''
check cluster-touched "one matching path among others" 0 "" \
  'README.md
manifests/dist/foo/x.yaml
manifests/cluster/foo/kustomization.yaml'

# app-name
check app-name "one bootstrap application" 0 "foo" \
  ' M manifests/bootstrap/foo-app.yaml'
check app-name "two applications are sorted" 0 "bar foo" \
  ' M manifests/bootstrap/foo-app.yaml
?? manifests/bootstrap/bar-app.yaml'
check app-name "duplicates collapse" 0 "foo" \
  ' M manifests/bootstrap/foo-app.yaml
 M manifests/bootstrap/foo-app.yaml'
check app-name "a non-application file contributes nothing" 0 "" \
  '?? manifests/bootstrap/kustomization.yaml'
check app-name "empty input" 0 "" ''
check app-name "a rename takes the destination" 0 "new" \
  'R  manifests/bootstrap/old-app.yaml -> manifests/bootstrap/new-app.yaml'
check app-name "a bare -app.yaml has no stem" 0 "" \
  '?? manifests/bootstrap/-app.yaml'
check app-name "nested paths keep only the basename" 0 "foo" \
  '?? manifests/bootstrap/nested/foo-app.yaml'

# usage
rc=0; "$SCRIPT" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then ok "no subcommand exits 2"; else bad "no subcommand exits 2 (got ${rc})"; fi
rc=0; "$SCRIPT" bogus >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then ok "unknown subcommand exits 2"; else bad "unknown subcommand exits 2 (got ${rc})"; fi
out="$("$SCRIPT" --help)"
if printf '%s' "$out" | grep -q 'cluster-touched'; then
  ok "--help describes the subcommands"
else
  bad "--help describes the subcommands"
fi

if [ "$fail" -ne 0 ]; then
  printf '\n%d check(s) failed\n' "$checks" >&2
  exit 1
fi
printf '\nAll %d checks passed.\n' "$checks"
