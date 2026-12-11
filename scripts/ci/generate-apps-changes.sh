#!/usr/bin/env bash
# generate-apps-changes.sh — the two decisions generate-apps.yml used to make
# with inline grep and sed.
#
# Both subcommands read their input on stdin, so the workflow pipes git straight
# in and the fixtures pipe a string. No git, no network, no state.
#
# Usage:
#   git diff --name-only BEFORE SHA | scripts/ci/generate-apps-changes.sh cluster-touched
#   git status --porcelain manifests/bootstrap/ \
#     | scripts/ci/generate-apps-changes.sh app-name
#   scripts/ci/generate-apps-changes.sh --help
#
# Subcommands:
#   cluster-touched  Exit 0 when any input path is under manifests/cluster/,
#                    non-zero otherwise. Decides whether to re-run the generator.
#   app-name         Print the service names from `*-app.yaml` paths, sorted and
#                    space-separated, for the bootstrap commit message.
#
# Exit: cluster-touched 0 = touched, 1 = not touched. app-name 0 always (it may
# print nothing). 2 on a usage error.
set -euo pipefail

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' \
    "${BASH_SOURCE[0]}"
}

case "${1:-}" in
  -h|--help)
    usage
    exit 0
    ;;
  cluster-touched)
    # The trailing slash matters: manifests/cluster-old/ is not the rendered
    # source tree.
    if grep -qE '^manifests/cluster/'; then
      exit 0
    fi
    exit 1
    ;;
  app-name)
    # A porcelain line ends with the path, including a rename's destination.
    # The stem must be non-empty, so a bare "-app.yaml" contributes nothing.
    sed -n 's|^.*/\([^/][^/]*\)-app\.yaml$|\1|p' \
      | LC_ALL=C sort -u \
      | paste -sd' ' -
    ;;
  "")
    usage >&2
    exit 2
    ;;
  *)
    printf 'generate-apps-changes: unknown subcommand %s\n' "$1" >&2
    usage >&2
    exit 2
    ;;
esac
