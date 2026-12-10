#!/usr/bin/env bash
#
# Report image references that a chart bump introduced and that nothing pins.
#
# A chart version bump can pull in a subchart whose default images have no
# corresponding key in values.yaml. Renovate cannot update an image it cannot
# see, so the bump arrives with an unpinned reference and `dist-verify` fails
# with a generic list. This is the earlier, louder report: it names only the
# references that are *new* in this render, so an existing allowlisted
# reference or a deliberate pin does not drown the signal.
#
# It is intentionally text-based and dependency-free: it runs inside Renovate's
# postUpgradeTasks, where PyYAML is not installed. `scripts/verify/verify-dist.py`
# remains the authority on what is pinned; this is an early warning, not a
# second gate.
#
# Usage:
#   ./scripts/ops/report-new-unpinned-images.sh <service> <old-chart> <new-chart>
#
# <old-chart> may be /dev/null or a missing path when there is no previous
# render. Exit 0 when the bump introduced nothing unpinned, 1 when it did.

set -euo pipefail

usage() {
  cat <<'EOF'
usage: report-new-unpinned-images.sh <service> <old-chart> <new-chart>

  <old-chart>  the committed render before the bump; may be /dev/null or absent
  <new-chart>  the render just produced

Exit codes: 0 nothing new and unpinned, 1 something new and unpinned, 2 usage.
EOF
}

[ "$#" -eq 3 ] || { usage >&2; exit 2; }
svc="$1"
old="$2"
new="$3"

[ -f "${new}" ] || {
  echo "report-new-unpinned-images: ${new}: no such file" >&2
  exit 2
}

# Every reference the renderer can produce:
#   image: repo:tag            a pod/workload image
#   - --some-image=repo:tag    a CR-managed image passed as an argument
#     (Longhorn constructs engine and instance-manager images this way)
# A block-style `image:` mapping (repository:/tag: keys) has no reference on the
# line, so it yields nothing — which is correct: it is not an image string.
refs_from() {
  local file="$1"
  [ -f "${file}" ] || return 0
  {
    grep -E '^[[:space:]]*-?[[:space:]]*image:[[:space:]]*[^[:space:]]' "${file}" || true
    grep -E '^[[:space:]]*-[[:space:]]*--[a-z0-9-]*image=[^[:space:]]+' "${file}" || true
  } |
    sed -E \
      -e 's/^[[:space:]]*-?[[:space:]]*image:[[:space:]]*//' \
      -e 's/^[[:space:]]*-[[:space:]]*--[a-z0-9-]*image=//' \
      -e 's/[[:space:]]+#.*$//' |
    tr -d "\"'" |
    sed -E 's/[[:space:]]+$//' |
    grep -v '^$' |
    sort -u || true
}

old_refs="$(refs_from "${old}")"
new_refs="$(refs_from "${new}")"

# comm needs sorted input on both sides; refs_from sorts.
new_only="$(comm -13 <(printf '%s\n' "${old_refs}") <(printf '%s\n' "${new_refs}") | grep -v '^$' || true)"
unpinned="$(printf '%s\n' "${new_only}" | grep -v '@sha256:' | grep -v '^$' || true)"

[ -n "${unpinned}" ] || exit 0

echo "report-new-unpinned-images: ${svc}: this chart bump added $(printf '%s\n' "${unpinned}" | wc -l | tr -d ' ') unpinned image reference(s):" >&2
printf '%s\n' "${unpinned}" | sed 's/^/  /' >&2
cat >&2 <<EOF

  These normally come from a chart default with no matching values.yaml key, so
  Renovate cannot pin them and dist-verify will reject this render. To fix:
    - pin each image in manifests/cluster/${svc}/values.yaml (or drop the object
      from the service's kustomization output if it is not wanted), then
    - run \`task helm SERVICE=${svc}\`, then \`task check\`.
  \`./scripts/ops/pin-digests.sh --scope chart\` prints the tag -> digest mapping.
EOF
exit 1
