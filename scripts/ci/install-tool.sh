#!/usr/bin/env bash
# install-tool.sh — install a release binary pinned in scripts/tools.env.
#
# The workflows used to repeat the same download / checksum-verify / extract /
# install block for every tool, five times over, with the checksum step drifting
# between two shapes. This is the one copy. Every archive is verified against
# the checksums the release publishes before it is unpacked, and the version
# comes from tools.env, so CI and a contributor resolve the same bytes.
#
# Usage:
#   scripts/ci/install-tool.sh [--dry-run] [--dest DIR] <tool>
#   scripts/ci/install-tool.sh --list
#   scripts/ci/install-tool.sh --help
#
# Tools:
#   kustomize  helm  helmfile  conftest  task
#
# Options:
#   -n, --dry-run    Print the resolved download, checksums, archive and install
#                    path, then exit 0. No network access, no writes.
#   -d, --dest DIR   Install into DIR instead of /usr/local/bin.
#       --list       Print every supported tool and its pinned version.
#   -h, --help       Show this help.
#
# Environment:
#   INSTALL_TOOL_DESTDIR   Same as --dest; the flag wins when both are set.
#   INSTALL_TOOL_BASE_URL  Replace the download directory for the chosen tool.
#                          The test suite points this at file:// to run offline.
#
# Exit: 0 on success; 2 on a usage error; 1 when a download, checksum, or
# install step fails. A checksum mismatch installs nothing.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091
. "${ROOT}/scripts/tools.env"

TOOLS=(kustomize helm helmfile conftest task)

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' \
    "${BASH_SOURCE[0]}"
}

die() { printf 'install-tool: %s\n' "$*" >&2; exit 1; }
usage_error() { printf 'install-tool: %s\n' "$*" >&2; usage >&2; exit 2; }

# describe TOOL — set BASE, ARCHIVE, CHECKSUMS, EXTRACT, DEST_BIN for TOOL.
# BASE is the directory both the archive and its checksums file hang off, which
# is why a single INSTALL_TOOL_BASE_URL can redirect a tool at a local fixture.
describe() {
  local tool="$1" version
  case "$tool" in
    kustomize)
      version="$KUSTOMIZE_VERSION"
      BASE="https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2Fv${version}"
      ARCHIVE="kustomize_v${version}_linux_amd64.tar.gz"
      CHECKSUMS="checksums.txt"
      EXTRACT="kustomize"
      ;;
    helm)
      version="$HELM_VERSION"
      BASE="https://get.helm.sh"
      ARCHIVE="helm-v${version}-linux-amd64.tar.gz"
      CHECKSUMS="${ARCHIVE}.sha256sum"
      EXTRACT="linux-amd64/helm"
      ;;
    helmfile)
      version="$HELMFILE_VERSION"
      BASE="https://github.com/helmfile/helmfile/releases/download/v${version}"
      ARCHIVE="helmfile_${version}_linux_amd64.tar.gz"
      CHECKSUMS="helmfile_${version}_checksums.txt"
      EXTRACT="helmfile"
      ;;
    conftest)
      version="$CONFTEST_VERSION"
      BASE="https://github.com/open-policy-agent/conftest/releases/download/v${version}"
      ARCHIVE="conftest_${version}_Linux_x86_64.tar.gz"
      CHECKSUMS="checksums.txt"
      EXTRACT="conftest"
      ;;
    task)
      version="$TASK_VERSION"
      BASE="https://github.com/go-task/task/releases/download/v${version}"
      ARCHIVE="task_linux_amd64.tar.gz"
      CHECKSUMS="task_checksums.txt"
      EXTRACT="task"
      ;;
    *)
      usage_error "unknown tool '$tool' (expected one of: ${TOOLS[*]})"
      ;;
  esac
  [ -n "${version:-}" ] || die "no pinned version for ${tool} in scripts/tools.env"
  BASE="${INSTALL_TOOL_BASE_URL:-$BASE}"
  VERSION="$version"
  DEST_BIN="$(basename "$EXTRACT")"
}

# verify_checksum DIR ARCHIVE SUMSFILE — fail unless SUMSFILE carries a line
# whose digest matches DIR/ARCHIVE. Both `awk` and `sha256sum -c` are used so a
# missing entry and a wrong digest produce different messages: "we did not
# verify" must never be mistaken for "we verified and it was fine".
verify_checksum() {
  local dir="$1" archive="$2" sums="$3" line
  [ -f "$sums" ] || die "checksums file missing: $(basename "$sums")"
  line="$(awk -v a="$archive" '
    { name = $2; sub(/^\*/, "", name) ; if (name == a) { print; found = 1 } }
    END { exit(found ? 0 : 1) }
  ' "$sums")" \
    || die "no checksum entry for ${archive} in $(basename "$sums"); refusing to install"
  ( cd "$dir" && printf '%s\n' "$line" | sha256sum -c - ) >/dev/null \
    || die "checksum mismatch for ${archive}; refusing to install"
}

dry_run=0
dest="${INSTALL_TOOL_DESTDIR:-/usr/local/bin}"
tool=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    -n|--dry-run) dry_run=1; shift ;;
    -d|--dest)
      [ "$#" -ge 2 ] || usage_error "--dest needs a directory"
      dest="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    --list)
      for t in "${TOOLS[@]}"; do
        describe "$t"
        printf '%-10s %s\n' "$t" "$VERSION"
      done
      exit 0 ;;
    -*) usage_error "unknown option '$1'" ;;
    *)
      [ -z "$tool" ] || usage_error "only one tool may be given"
      tool="$1"; shift ;;
  esac
done

[ -n "$tool" ] || usage_error "no tool given"
describe "$tool"

if [ "$dry_run" -eq 1 ]; then
  cat <<EOF
tool:      ${tool}
version:   ${VERSION}
url:       ${BASE}/${ARCHIVE}
checksums: ${BASE}/${CHECKSUMS}
archive:   ${ARCHIVE}
extract:   ${EXTRACT}
dest:      ${dest}/${DEST_BIN}
EOF
  exit 0
fi

for cmd in curl tar sha256sum install; do
  command -v "$cmd" >/dev/null 2>&1 || die "$cmd is required but not on PATH"
done

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

curl -fsSL --retry 3 -o "${work}/${ARCHIVE}" "${BASE}/${ARCHIVE}" \
  || die "download failed: ${BASE}/${ARCHIVE}"
curl -fsSL --retry 3 -o "${work}/${CHECKSUMS}" "${BASE}/${CHECKSUMS}" \
  || die "download failed: ${BASE}/${CHECKSUMS}"

verify_checksum "$work" "$ARCHIVE" "${work}/${CHECKSUMS}"

tar -xzf "${work}/${ARCHIVE}" -C "$work" "$EXTRACT" \
  || die "cannot extract ${EXTRACT} from ${ARCHIVE}"

mkdir -p "$dest"
install -m 0755 "${work}/${EXTRACT}" "${dest}/${DEST_BIN}"
printf 'installed %s %s to %s\n' "$tool" "$VERSION" "${dest}/${DEST_BIN}"
