#!/usr/bin/env bash
# seed-sandbox-workspace.sh — seed seven repo clones and the ai-skills catalog.
#
# Operator-run helper for spec 35 FR-28/FR-29. It clones from operator-side
# checkouts (never inside the sandbox), removes the clone's origin remote so no
# credential-bearing URL is copied, streams the clean clones into
# /home/agent/<repo>, and seeds the operator's ai-skills catalog into
# /home/agent/.agents/skills via kubectl cp. Run with --dry-run first.
set -euo pipefail

NAMESPACE="${NAMESPACE:-agent-sandbox}"
LABEL_SELECTOR="${LABEL_SELECTOR:-app=opencode-sandbox}"
POD=""
REPOS_DIR="${REPOS_DIR:-/home/bee}"
SKILLS_DIR="${AI_SKILLS_DIR:-/home/bee/ai-skills}"
DRY_RUN=0
FORCE=0
SKIP_SKILLS=0
REPOS=(nixos homelab-cluster homelab-terraform ai-artifacts-vault game-panel game-proxies mexico-trip)

usage() {
  cat <<'EOF'
Usage: seed-sandbox-workspace.sh [options]

Options:
  --repos-dir DIR    operator checkouts root (default /home/bee)
  --skills-dir DIR   operator ai-skills checkout root (default /home/bee/ai-skills)
  --skip-skills      do not seed /home/agent/.agents/skills
  --pod NAME         sandbox pod (default: resolve app=opencode-sandbox)
  --namespace NS     namespace (default agent-sandbox)
  --dry-run          validate inputs and print the plan/sizes; make no changes
  --force            overwrite existing /home/agent/<repo> and seeded skills
  --help             show this help

The script refuses to run without a sandbox pod unless --dry-run is set.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --repos-dir) [ "$#" -ge 2 ] || { echo "need value for --repos-dir" >&2; exit 2; }; REPOS_DIR="$2"; shift 2 ;;
    --skills-dir) [ "$#" -ge 2 ] || { echo "need value for --skills-dir" >&2; exit 2; }; SKILLS_DIR="$2"; shift 2 ;;
    --skip-skills) SKIP_SKILLS=1; shift ;;
    --pod) [ "$#" -ge 2 ] || { echo "need value for --pod" >&2; exit 2; }; POD="$2"; shift 2 ;;
    --namespace) [ "$#" -ge 2 ] || { echo "need value for --namespace" >&2; exit 2; }; NAMESPACE="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --force) FORCE=1; shift ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

for repo in "${REPOS[@]}"; do
  src="$REPOS_DIR/$repo"
  [ -d "$src" ] || { echo "missing operator checkout: $src" >&2; exit 1; }
  git -C "$src" rev-parse --verify -q refs/heads/main >/dev/null \
    || { echo "operator checkout has no local main branch: $src" >&2; exit 1; }
done

# OpenCode loads this file via opencode.json's `instructions` array; keep it in
# the seeded nixos clone so agents see the patch-submission handoff, not just
# each repository's own AGENTS.md.
INSTRUCTIONS="$REPOS_DIR/nixos/images/opencode-sandbox/AGENTS.md"
[ -f "$INSTRUCTIONS" ] || { echo "missing sandbox instructions: $INSTRUCTIONS" >&2; exit 1; }

if [ "$SKIP_SKILLS" -eq 0 ]; then
  [ -d "$SKILLS_DIR/skills" ] || { echo "missing ai-skills catalog: $SKILLS_DIR/skills" >&2; exit 1; }
fi

if [ "$DRY_RUN" -eq 0 ]; then
  command -v kubectl >/dev/null 2>&1 || { echo "kubectl is required" >&2; exit 1; }
  if [ -z "$POD" ]; then
    POD="$(kubectl -n "$NAMESPACE" get pod -l "$LABEL_SELECTOR" \
      -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  fi
  [ -n "$POD" ] || { echo "no sandbox pod matching $LABEL_SELECTOR in $NAMESPACE" >&2; exit 1; }
fi

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

for repo in "${REPOS[@]}"; do
  src="$REPOS_DIR/$repo"
  dest="$STAGE/$repo"
  git clone -q --no-hardlinks --branch main "$src" "$dest"
  git -C "$dest" remote remove origin
  commit="$(git -C "$dest" rev-parse HEAD)"
  size="$(du -sh "$dest" | cut -f1)"
  printf '%-20s %s %s\n' "$repo" "$commit" "$size"
  if [ "$DRY_RUN" -eq 0 ]; then
    if [ "$FORCE" -eq 0 ]; then
      if kubectl -n "$NAMESPACE" exec "$POD" -- test -e "/home/agent/$repo" 2>/dev/null; then
        echo "dest /home/agent/$repo exists; rerun with --force to replace" >&2
        exit 1
      fi
    else
      kubectl -n "$NAMESPACE" exec "$POD" -- rm -rf "/home/agent/$repo"
    fi
  fi
done

if [ "$SKIP_SKILLS" -eq 0 ]; then
  count="$(find "$SKILLS_DIR/skills" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
  commit="$(git -C "$SKILLS_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"
  printf '%-20s %s %s skills\n' "ai-skills" "$commit" "$count"
fi

if [ "$DRY_RUN" -eq 1 ]; then
  echo "dry-run complete; no changes made"
  exit 0
fi

tar -C "$STAGE" -cf - "${REPOS[@]}" | kubectl -n "$NAMESPACE" exec -i "$POD" -- \
  tar -xf - -C /home/agent
kubectl -n "$NAMESPACE" exec "$POD" -- find /home/agent -maxdepth 1 -mindepth 1 -type d \
  \( -name nixos -o -name homelab-cluster -o -name homelab-terraform -o -name ai-artifacts-vault -o -name game-panel -o -name game-proxies -o -name mexico-trip \) \
  -printf '%f\n' | sort

if [ "$SKIP_SKILLS" -eq 0 ]; then
  if [ "$FORCE" -eq 0 ]; then
    if kubectl -n "$NAMESPACE" exec "$POD" -- test -e /home/agent/.agents/skills 2>/dev/null; then
      echo "dest /home/agent/.agents/skills exists; rerun with --force to replace" >&2
      exit 1
    fi
  else
    kubectl -n "$NAMESPACE" exec "$POD" -- rm -rf /home/agent/.agents/skills
  fi
  kubectl -n "$NAMESPACE" exec "$POD" -- mkdir -p /home/agent/.agents/skills
  kubectl cp "$SKILLS_DIR/skills/." "$NAMESPACE/$POD:/home/agent/.agents/skills"
  kubectl -n "$NAMESPACE" exec "$POD" -- chmod -R a-w /home/agent/.agents/skills
  echo "seeded ai-skills into /home/agent/.agents/skills on $NAMESPACE/$POD"
fi
echo "seeded seven repositories into /home/agent on $NAMESPACE/$POD"
