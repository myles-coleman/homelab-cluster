#!/usr/bin/env bash
# measure-broker-bundles.sh — record bundle/full-history sizes for the seven repos.
#
# This is an offline operator helper for spec 35 FR-23. It uses local clones
# (REPOS_DIR, default /home/bee) so it needs no GitHub App secret; run the same
# commands against the publisher path when collecting live evidence.
set -euo pipefail

REPOS_DIR="${REPOS_DIR:-/home/bee}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

for repo in nixos homelab-cluster homelab-terraform ai-artifacts-vault game-panel game-proxies mexico-trip; do
  src="$REPOS_DIR/$repo"
  if [ ! -d "$src/.git" ] && [ ! -f "$src/.git" ]; then
    echo "SKIP $repo (missing checkout at $src)"
    continue
  fi
  ref="main"
  if ! git -C "$src" rev-parse --verify -q "refs/heads/$ref" >/dev/null; then
    ref="HEAD"
  fi
  full="$WORK/$repo-full.bundle"
  git -C "$src" bundle create "$full" "$ref" >/dev/null 2>&1 || true
  full_size="$(stat -c '%s' "$full" 2>/dev/null || echo 0)"
  printf '%-20s full_history_bytes=%s\n' "$repo" "$full_size"
done
