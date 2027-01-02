# AGENTS.md — homelab-cluster

GitOps-managed k3s homelab on five Raspberry Pi 5 nodes plus an amd64 gVisor
microVM. ArgoCD applies `manifests/dist/`; the repository is the deployment
source of truth. This file is a short index for agents. Details live in `docs/`.

**Active services:** `manifests/cluster/kustomization.yaml` is authoritative.
Commented-out entries are disabled.

---

## Commands

```bash
task bootstrap   # install the toolchain pinned in scripts/tools.env
task check       # render dist/ and apply every invariant — the pre-PR gate
task render      # regenerate manifests/dist/ after changing manifests/cluster/
task bootstrap   # regenerate manifests/bootstrap/ from the cluster kustomization
task admission   # prove the admission rules fire (server-side dry-run, no writes)
task pss         # check namespace Pod Security labels against their workloads
task netpol      # check NetworkPolicy components build and inherit the namespace
task conftest    # advisory Rego fixtures + report (not a merge gate)
task ci          # test the workflow helper scripts in scripts/ci/
task pins        # report unpinned images (report-only)
task tools       # compare local kustomize/helm versions with tools.env
```

## Repository map

- `manifests/cluster/<service>/` — per-service Kustomize manifests.
- `manifests/dist/` — **generated** rendered objects; this is what ArgoCD applies.
- `manifests/bootstrap/` — **generated** ArgoCD `Application` objects.
- `tests/policy/`, `tests/fixtures/` — advisory Conftest rules and their proofs.
- `scripts/` — grouped by purpose (`render/`, `verify/`, `ops/`, `ci/`); see `scripts/README.md`.
- `docs/` — architecture, guides, reference, and operator runbooks.

## Non-negotiables

1. **GitOps only.** Do not use `kubectl apply`, `create`, or `patch` as an implementation step.
2. **Never hand-edit generated files**: `manifests/dist/`, `manifests/bootstrap/`,
   `manifests/cluster/*/helm-chart.yaml`, or `.github/workflows/actions.lock`.
   Run the generator instead (`render-dist.sh`, `generate-apps.sh`, `task helm`, `gh actions-lock`).
3. **Never commit secrets.** Cluster secrets come from External Secrets Operator; CI uses
   GitHub Actions secrets. No key, token, or password in any file.
4. **Never delete or change a PersistentVolume/PersistentVolumeClaim** without explicit instruction.
5. **Pin every image by digest** (`tag@sha256:…`). `sandbox-node` is amd64; every other node is arm64.
6. **Do not change sync waves or the `generate-apps.sh` namespace map** without understanding the
   full dependency chain; both affect every service.
7. **Pull requests are the only path to `main`.** Do not push to `main`, force-push, or merge a red PR.
8. **A merge to `homelab-cluster` can reconcile the cluster**, including the host that runs the
   sandbox; review the diff with that blast radius in mind.
9. **ArgoCD manages its own install.** Change `manifests/cluster/argocd/` and re-render, never
   the Terraform seed, when changing the running ArgoCD. The seed in `homelab-terraform` is
   excluded from CI's apply queue and exists only to rebuild a cold cluster. The `argocd`
   Application carries no cascade finalizer and the ArgoCD CRDs are `Prune=false` on purpose —
   do not "fix" either.

## Change workflow

- Branch: `<type>/<short-slug>`; one topic per branch.
- Commits: conventional (`feat:`, `fix:`, `chore:`, `docs:`, `ci:`), scoped to the service where useful.
- Before a PR: `task check`. For a behaviour change, write or update a test first.
- Update the relevant `docs/` page in the same change. A stale doc is a bug; CI cannot catch it.
- Keep this file an index. Put new detail in `docs/`, not here.

## Where the details live

| Topic | Document |
| --- | --- |
| Cluster topology, IPs, hardware | [`docs/architecture/cluster-topology.md`](docs/architecture/cluster-topology.md) |
| GitOps pipeline, bootstrap, sync waves | [`docs/architecture/gitops-flow.md`](docs/architecture/gitops-flow.md) |
| ArgoCD, Traefik, MetalLB, Longhorn, ESO, cert-manager, Dex, Authentik | [`docs/architecture/infrastructure-components.md`](docs/architecture/infrastructure-components.md) |
| Repository layout, generated trees, actions lock | [`docs/reference/repository-layout.md`](docs/reference/repository-layout.md) |
| Admission policy, NetworkPolicy, Pod Security, Conftest | [`docs/reference/admission-and-network-policy.md`](docs/reference/admission-and-network-policy.md) |
| Manifest patterns, HTTPRoute, ExternalSecrets, Homepage instances | [`docs/reference/manifest-patterns.md`](docs/reference/manifest-patterns.md) |
| Production tier standard, labelled workloads, and blockers | [`docs/reference/production-tier.md`](docs/reference/production-tier.md) |
| Safe-to-reference values and secret handling | [`docs/reference/sensitive-values.md`](docs/reference/sensitive-values.md) |
| Active and disabled services | [`docs/reference/service-catalog.md`](docs/reference/service-catalog.md) |
| Sync wave assignments | [`docs/reference/sync-wave-reference.md`](docs/reference/sync-wave-reference.md) |
| Adding a service | [`docs/guides/adding-a-service.md`](docs/guides/adding-a-service.md) |
| Managing secrets | [`docs/guides/managing-secrets.md`](docs/guides/managing-secrets.md) |
| DNS and ingress | [`docs/guides/dns-and-ingress.md`](docs/guides/dns-and-ingress.md) |
| Remote Homepage | [`docs/guides/remote-homepage.md`](docs/guides/remote-homepage.md) |
| Debugging the cluster | [`docs/guides/debugging.md`](docs/guides/debugging.md) |
| CA and App-key rotation runbooks | [`docs/operator-guide/runbooks/`](docs/operator-guide/runbooks/) |

## Agent-specific notes

- SDD specs, proofs, and research live in the vault at
  `~/ai-artifacts-vault/homelab-cluster/`, not in this repository's `docs/`.
- The agent broker's **source** is `myles-coleman/agent-security`; this repository owns its
  manifests, digest pins, and live verification (`./scripts/verify/verify-agent-broker.sh`).
- CA and GitHub App key rotation: [runbook](docs/operator-guide/runbooks/agent-mtls-rotation.md), [encryption record](docs/operator-guide/runbooks/agent-secret-encryption.md); rotate on the 90-day cadence or on suspected exposure.
- Cost tracking (SigNoz Costs dashboard feed + Vaultwarden `Cost exporter` item): [runbook](docs/operator-guide/runbooks/cost-tracking.md).
- Sandbox workspace seeding: [runbook](docs/operator-guide/runbooks/sandbox-workspace-seed.md).
- Sandbox hosted model (`opencode-go/deepseek-v4.1-flash`) key and egress: [runbook](docs/operator-guide/runbooks/sandbox-opencode-go.md).
- Sandbox dictation / local Whisper transcription: [runbook](docs/operator-guide/runbooks/sandbox-dictation.md).
- Open WebUI phone research (SearXNG web search, no code/write tools, admin chat access off, Mullvad `web-egress` proxy, log redaction, config re-seed): [runbook](docs/operator-guide/runbooks/open-webui-research.md).
- Game panel and game servers (spec 14): operations [runbook](docs/operator-guide/runbooks/game-panel.md), credential rotation [runbook](docs/operator-guide/runbooks/game-panel-credentials.md). The panel is the only writer of `games` StatefulSet replicas; `games/games-runtime` is outside Git and never belongs in `manifests/cluster/`.
- The agent sandbox is untrusted. Do not add egress, credentials, or writable mounts to it without
  a spec and a security review.
