#!/usr/bin/env bash
# Fixtures for scripts/ci/install-tool.sh.
#
# Offline: INSTALL_TOOL_BASE_URL points the download at a file:// fixture built
# from the script's own --dry-run output, so the archive name, checksums file,
# extract path and version are exactly the ones a real run would use. The cases
# that matter are the refusals: a tampered archive and a checksums file with no
# entry for the archive must both stop before anything is installed. If the
# checksum step silently passed, every workflow that installs a tool would trust
# whatever the network handed it.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
INSTALL="${ROOT}/scripts/ci/install-tool.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

# shellcheck disable=SC1091
. "${ROOT}/scripts/tools.env"

fail=0
checks=0
ok() { checks=$((checks + 1)); printf 'PASS  %s\n' "$*"; }
bad() { checks=$((checks + 1)); fail=1; printf 'FAIL  %s\n' "$*"; }

expect_rc() { # NAME WANT ACTUAL
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (exit $3, want $2)"; fi
}

expect_text() { # NAME HAYSTACK NEEDLE
  if printf '%s' "$2" | grep -qF -- "$3"; then
    ok "$1"
  else
    bad "$1 (output does not contain '$3')"
  fi
}

no_text() { # NAME HAYSTACK NEEDLE
  if printf '%s' "$2" | grep -qF -- "$3"; then
    bad "$1 (output unexpectedly contains '$3')"
  else
    ok "$1"
  fi
}

field() { # DRYRUN_OUTPUT KEY
  printf '%s\n' "$1" | sed -n "s/^$2:[[:space:]]*//p"
}

# make_release TOOL — build a fake release directory under $TMP from the tool's
# own dry-run description, and print its path. The archive contains exactly the
# path the installer expects to extract, so a wrong extract path also fails.
make_release() {
  local tool="$1" dry base src archive checksums extract name
  dry="$("${INSTALL}" --dry-run "$tool")"
  archive="$(field "$dry" archive)"
  checksums="$(field "$dry" checksums)"; checksums="${checksums##*/}"
  extract="$(field "$dry" extract)"
  base="${TMP}/base-${tool}"
  src="${TMP}/src-${tool}"
  mkdir -p "$base" "$(dirname "${src}/${extract}")"
  printf '#!/bin/sh\necho fake-%s\n' "$tool" > "${src}/${extract}"
  chmod +x "${src}/${extract}"
  tar -czf "${base}/${archive}" -C "$src" "$extract"
  ( cd "$base" && sha256sum "$archive" > "$checksums" )
  printf '%s' "$base"
}

# --- --list reports the pinned versions from tools.env -----------------------
listing="$("${INSTALL}" --list)"
for pair in \
  "kustomize ${KUSTOMIZE_VERSION}" \
  "helm ${HELM_VERSION}" \
  "helmfile ${HELMFILE_VERSION}" \
  "conftest ${CONFTEST_VERSION}" \
  "task ${TASK_VERSION}"; do
  # shellcheck disable=SC2086
  set -- $pair
  if printf '%s\n' "$listing" | awk -v t="$1" -v v="$2" \
      '$1 == t && $2 == v { found = 1 } END { exit(found ? 0 : 1) }'; then
    ok "--list pins $1 $2"
  else
    bad "--list does not pin $1 $2"
  fi
done

# --- --dry-run resolves the real URL from tools.env --------------------------
dry="$("${INSTALL}" --dry-run kustomize)"
expect_text "kustomize URL uses the pinned version" "$dry" \
  "releases/download/kustomize%2Fv${KUSTOMIZE_VERSION}/kustomize_v${KUSTOMIZE_VERSION}_linux_amd64.tar.gz"
expect_text "kustomize checksums come from the same release" "$dry" \
  "releases/download/kustomize%2Fv${KUSTOMIZE_VERSION}/checksums.txt"

dry="$("${INSTALL}" --dry-run helm)"
expect_text "helm URL uses the pinned version" "$dry" \
  "https://get.helm.sh/helm-v${HELM_VERSION}-linux-amd64.tar.gz"
expect_text "helm checksums are the archive's .sha256sum" "$dry" \
  "helm-v${HELM_VERSION}-linux-amd64.tar.gz.sha256sum"

dry="$("${INSTALL}" --dry-run task)"
expect_text "task archive is unversioned" "$dry" "task_linux_amd64.tar.gz"
expect_text "task checksums file" "$dry" "task_checksums.txt"

# --dry-run must not create anything, even with --dest.
"${INSTALL}" --dry-run --dest "${TMP}/dry-dest" kustomize >/dev/null
if [ -e "${TMP}/dry-dest" ]; then
  bad "--dry-run created the destination directory"
else
  ok "--dry-run created nothing"
fi

# --- usage errors are exit 2, distinct from a failed install ----------------
rc=0; "${INSTALL}" nosuch >/dev/null 2>&1 || rc=$?
expect_rc "unknown tool exits 2" 2 "$rc"
rc=0; "${INSTALL}" >/dev/null 2>&1 || rc=$?
expect_rc "no tool exits 2" 2 "$rc"
rc=0; "${INSTALL}" --dest >/dev/null 2>&1 || rc=$?
expect_rc "--dest without a value exits 2" 2 "$rc"
rc=0; "${INSTALL}" kustomize helm >/dev/null 2>&1 || rc=$?
expect_rc "two tools exit 2" 2 "$rc"

# --- a verified archive installs -------------------------------------------
base="$(make_release kustomize)"
dest="${TMP}/install-ok"
if INSTALL_TOOL_BASE_URL="file://${base}" \
    "${INSTALL}" --dest "$dest" kustomize >/dev/null 2>&1; then
  ok "installs kustomize from a verified archive"
else
  bad "installs kustomize from a verified archive"
fi
if [ -x "${dest}/kustomize" ]; then
  ok "installed binary is executable"
else
  bad "installed binary is executable"
fi

# helm extracts from a subdirectory, so it covers the non-trivial tar path.
base="$(make_release helm)"
if INSTALL_TOOL_BASE_URL="file://${base}" \
    "${INSTALL}" --dest "${TMP}/install-helm" helm >/dev/null 2>&1; then
  ok "installs helm from linux-amd64/helm in the archive"
else
  bad "installs helm from linux-amd64/helm in the archive"
fi

# --- a tampered archive is refused, and nothing is installed ---------------
base="$(make_release conftest)"
archive="$(field "$("${INSTALL}" --dry-run conftest)" archive)"
printf 'tampered' >> "${base}/${archive}"
dest="${TMP}/install-tampered"
rc=0
out="$(INSTALL_TOOL_BASE_URL="file://${base}" \
  "${INSTALL}" --dest "$dest" conftest 2>&1)" || rc=$?
if [ "$rc" -ne 0 ]; then ok "tampered archive fails"; else bad "tampered archive passed"; fi
expect_text "tampered archive says checksum mismatch" "$out" "checksum mismatch"
if [ -e "${dest}/conftest" ]; then
  bad "tampered archive installed a binary anyway"
else
  ok "tampered archive installed nothing"
fi

# --- a checksums file with no entry is refused -----------------------------
base="$(make_release task)"
checksums="$(field "$("${INSTALL}" --dry-run task)" checksums)"; checksums="${checksums##*/}"
: > "${base}/${checksums}"
rc=0
out="$(INSTALL_TOOL_BASE_URL="file://${base}" \
  "${INSTALL}" --dest "${TMP}/install-nosum" task 2>&1)" || rc=$?
if [ "$rc" -ne 0 ]; then ok "missing checksum entry fails"; else bad "missing checksum entry passed"; fi
expect_text "missing entry is named as such" "$out" "no checksum entry"

# --- an unreachable release is a failure, not a silent skip ----------------
mkdir -p "${TMP}/empty"
rc=0
out="$(INSTALL_TOOL_BASE_URL="file://${TMP}/empty" \
  "${INSTALL}" --dest "${TMP}/install-missing" kustomize 2>&1)" || rc=$?
if [ "$rc" -ne 0 ]; then ok "missing archive fails"; else bad "missing archive passed"; fi
expect_text "missing archive reports the download failure" "$out" "download failed"

if [ "$fail" -ne 0 ]; then
  printf '\ninstall-tool: %d check(s) failed\n' "$checks" >&2
  exit 1
fi
printf '\nAll %d checks passed.\n' "$checks"
