# Sandbox Workspace Seeding

Operator runbook for spec 35 FR-28/FR-29. The sandbox has no general internet, no DNS,
and no Git credential; the seven repositories are materialised into the workspace PVC from
operator-side real-history clones and the `ai-skills` catalog is copied into
`/home/agent/.agents/skills` (via `kubectl cp`) by `scripts/ops/seed-sandbox-workspace.sh`.
`opencode.json` also loads the sandbox-specific instructions from the seeded nixos clone
at `/home/agent/nixos/images/opencode-sandbox/AGENTS.md`; the seed script fails closed if
that file is missing.

## Safety rules

- Seed from the operator host, never by adding egress or a credential to the sandbox.
- Private repos (`ai-artifacts-vault`, `game-panel`, `game-proxies`, `mexico-trip`) come from operator
  checkouts; public repos use the same local-clone path so the result is uniform.
- The script clones with `git clone --no-hardlinks --branch main`, removes the `origin`
  remote from the staged copy, and streams the working tree + `.git` into
  `/home/agent/<repo>`. It refuses to overwrite existing directories unless `--force`.
- The script excludes transient caches by using a clean local clone, not by copying the
  operator's dirty checkout. The staged clone has real history, so the agent's
  `BASE_COMMIT=$(git rev-parse HEAD)` is a real `main` commit for seeded clones.

## Procedure

1. Update the operator checkouts and confirm each has a local `main`.
2. Run a dry run and record the seven commits, sizes, and skills snapshot count; verify the
   footprint leaves at least 2x headroom in the 20Gi `opencode-workspace` PVC:

   ```bash
   ./scripts/ops/seed-sandbox-workspace.sh --repos-dir /home/bee \
     --skills-dir /home/bee/ai-skills --dry-run
   ```

3. Resolve the sandbox pod and run the seed (add `--pod` if multiple pods exist):

   ```bash
   kubectl -n agent-sandbox get pod -l app=opencode-sandbox
   ./scripts/ops/seed-sandbox-workspace.sh --repos-dir /home/bee \
     --skills-dir /home/bee/ai-skills
   ```

4. Verify the clones and the absence of a remote credential:

   ```bash
   kubectl -n agent-sandbox exec <pod> -- sh -c 'for r in nixos homelab-cluster homelab-terraform ai-artifacts-vault game-panel game-proxies mexico-trip; do echo "$r $(git -C /home/agent/$r rev-parse HEAD) $(git -C /home/agent/$r remote)"; done'
   kubectl -n agent-sandbox exec <pod> -- du -sh /home/agent/nixos /home/agent/homelab-cluster /home/agent/homelab-terraform /home/agent/ai-artifacts-vault /home/agent/game-panel /home/agent/game-proxies /home/agent/mexico-trip
   ```

5. Verify the sandbox instructions are present (OpenCode loads them via
   `opencode.json`'s `instructions` array; in a new session, asking how to hand off a
   change should mention submitting a patch to the validator), then verify the skills
   were copied into the OpenCode-discovered compatibility path and are not writable by
   uid 1000:

   ```bash
   kubectl -n agent-sandbox exec <pod> -- test -f /home/agent/nixos/images/opencode-sandbox/AGENTS.md
   kubectl -n agent-sandbox exec <pod> -- find /home/agent/.agents/skills -maxdepth 2 -name SKILL.md | sort | wc -l
   kubectl -n agent-sandbox exec <pod> -- sh -c 'test ! -w /home/agent/.agents/skills'
   ```

6. Confirm the PVC headroom: total seeded bytes must be at most half of 20Gi. If a
   measured footprint exceeds that threshold, update
   `manifests/cluster/agent-sandbox/pvc.yaml` in a reviewed change before expanding the
   seed set; never change the PVC casually.

## Stale-base and synthetic bundles

Seeded clones have real history: use `BASE_COMMIT=$(git rev-parse HEAD)`. A repository
fetched from `GET /v1/repos/<repo>/bundle` has a synthetic parentless commit; read the
real tip from the `X-Bundle-Commit` response header instead. See
`nixos/images/opencode-sandbox/AGENTS.md` for the literal commands.
