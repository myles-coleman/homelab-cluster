#!/usr/bin/env bash
#
# Fixtures for scripts/ops/report-new-unpinned-images.sh.
#
# Each case is a small old/new pair and the expected verdict. The interesting
# ones are the negatives: a reference that was already unpinned before the bump
# is not "new", and a block-style `image:` mapping is not an image reference at
# all. A pre-check that fires on those would be ignored, which is worse than no
# pre-check.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
REPORT="${ROOT}/scripts/ops/report-new-unpinned-images.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

fail=0
checks=0

# run_case NAME EXPECT_EXIT EXPECT_STDOUT_SUBSTRING -- <old body> -- <new body>
run_case() {
  local name="$1" expect_rc="$2" expect_text="$3"
  shift 3
  [ "$1" = "--" ] || { echo "bad fixture: $name" >&2; exit 2; }
  shift
  local body=""
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do body+="$1"$'\n'; shift; done
  [ "$#" -gt 0 ] && shift
  printf '%s' "${body}" > "${TMP}/old.yaml"
  body=""
  while [ "$#" -gt 0 ]; do body+="$1"$'\n'; shift; done
  printf '%s' "${body}" > "${TMP}/new.yaml"

  local out rc
  out="$("${REPORT}" svc "${TMP}/old.yaml" "${TMP}/new.yaml" 2>&1)" && rc=0 || rc=$?
  checks=$((checks + 1))

  if [ "${rc}" -ne "${expect_rc}" ]; then
    printf 'FAIL  %-52s exit %s, expected %s\n%s\n' "${name}" "${rc}" "${expect_rc}" "${out}"
    fail=1
    return 0
  fi
  if [ -n "${expect_text}" ] && ! printf '%s' "${out}" | grep -qF "${expect_text}"; then
    printf 'FAIL  %-52s output does not mention %q\n%s\n' "${name}" "${expect_text}" "${out}"
    fail=1
    return 0
  fi
  if [ -z "${expect_text}" ] && [ -n "${out}" ]; then
    printf 'FAIL  %-52s expected silence, got:\n%s\n' "${name}" "${out}"
    fail=1
    return 0
  fi
  printf 'PASS  %s\n' "${name}"
}

# A pinned image that stays pinned: nothing to say.
run_case "pinned stays pinned" 0 "" -- \
  '      image: docker.io/busybox:1.35@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' -- \
  '      image: docker.io/busybox:1.36@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'

# The #216 case: the bump adds a subchart image with no values key.
run_case "new unpinned image is reported" 1 "quay.io/metallb/frr-k8s:v0.0.27" -- \
  '      image: quay.io/metallb/controller:v0.14.8@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc' -- \
  '      image: quay.io/metallb/controller:v0.14.8@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc
      image: quay.io/metallb/frr-k8s:v0.0.27'

# Already-unpinned before the bump: old news, not this bump's problem.
run_case "pre-existing unpinned is not new" 0 "" -- \
  '      image: docker.io/busybox:1.35' -- \
  '      image: docker.io/busybox:1.35'

# A tag move on an unpinned reference is still a new reference.
run_case "unpinned tag move is reported" 1 "docker.io/busybox:1.36" -- \
  '      image: docker.io/busybox:1.35' -- \
  '      image: docker.io/busybox:1.36'

# Block-style image mapping: not an image string, so no finding.
run_case "block-style image mapping is ignored" 0 "" -- \
  '' -- \
  '        image:
          repository: longhornio/longhorn-engine
          tag: v1.11.2'

# CR-managed image passed as an argument (Longhorn's engine image).
run_case "arg image is reported" 1 "longhornio/longhorn-engine:v1.11.2" -- \
  '' -- \
  '        - --engine-image=longhornio/longhorn-engine:v1.11.2'

# Quoted and trailing-comment forms are normalised.
run_case "quoted reference with comment" 1 "example.com/app:1.2.3" -- \
  '' -- \
  '      image: "example.com/app:1.2.3"  # chart default'

echo
if [ "${fail}" -ne 0 ]; then
  echo "test-report-new-unpinned-images: FAIL (${checks} cases)"
  exit 1
fi
echo "test-report-new-unpinned-images: PASS (${checks} cases)"
