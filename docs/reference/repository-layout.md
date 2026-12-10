# Repository Layout

Repository Layout

- `manifests/cluster/<service>/` — Per-service Kubernetes manifests (Kustomize). Each service has namespace.yaml, deployment.yaml, service.yaml, httproute.yaml, and kustomization.yaml.
- `manifests/cluster/_template/` — Skeleton manifests for new services (NOT deployed). Copy this when adding a service.
- `manifests/cluster/kustomization.yaml` — Source of truth for all active services.
- `manifests/bootstrap/` — AUTO-GENERATED ArgoCD Application definitions. Never edit directly.
- `manifests/dist/` — AUTO-GENERATED rendered manifests. This is what ArgoCD applies. Never edit directly.
- `tests/policy/` — advisory Conftest/Rego rules over `manifests/dist/`; `tests/fixtures/` holds the pass/fail cases that prove each rule fires.
- `docs/` — Plain Markdown documentation, browsable in the repository. Cluster topology,
  GitOps flow and infrastructure components live in `docs/architecture/cluster-topology.md`,
  `docs/architecture/gitops-flow.md` and `docs/architecture/infrastructure-components.md`;
  runbooks and the backup/restore procedures live under `docs/operator-guide/`.
- `scripts/ci/` — the bash the GitHub workflows run, kept out of the YAML so it can be tested:
  `install-tool.sh` (a tool pinned in `scripts/tools.env`, checksum-verified),
  `generate-apps-changes.sh` (the bootstrap change decisions), `pr-comment.sh` (the advisory
  comment upsert). `task ci` runs their fixtures.
- `scripts/render/generate-apps.sh` — Generates ArgoCD Application YAMLs from the cluster kustomization.
- `renovate.json` — Renovate config. It bumps image tags in `manifests/cluster/` and is blocked from `manifests/dist/`, so a Renovate PR always needs a re-render (see below).
- `.github/workflows/actions.lock` — machine-generated: the commit every action used by these workflows resolves to.
- `.github/workflows/verify-lockfile.yml` — fails CI when the lockfile is stale.

---

## Generated artifacts — do NOT hand-edit

Two trees in this repository are generated. Editing them by hand produces a change
that either disappears on the next regeneration or, worse, drifts from the source
it claims to represent.

| Tree | Produced by | What it is |
|------|-------------|------------|
| `manifests/dist/` | `scripts/render/render-dist.sh` | The rendered manifests ArgoCD actually applies: one file per object, named `<Kind>_<namespace>_<name>.yaml`, plus a generated `kustomization.yaml` per service. |
| `manifests/bootstrap/` | `scripts/render/generate-apps.sh` | One ArgoCD `Application` per active service. |
| `manifests/cluster/*/helm-chart.yaml` and `manifests/cluster/cloudflared/helmchart.yaml` | `helmfile template --skip-deps` | Pre-rendered Helm output. Never edit the file; change `values.yaml` and re-render. |

**Why `manifests/dist/` exists.** ArgoCD used to build `manifests/cluster/<service>/` at sync
time, so nothing in the repository proved what reached the cluster. `manifests/dist/` is that
proof: the deployed YAML is committed, reviewable as a diff, and checked by CI
before merge.

**What to do instead of editing `manifests/dist/`:**

```bash
./scripts/render/render-dist.sh          # regenerate after changing manifests/cluster/
./scripts/render/render-dist.sh --check  # what CI runs: fail if manifests/dist/ is stale
```

**What CI enforces** (`.github/workflows/dist-verify.yml`, `scripts/verify/verify-dist.py`):

- every image reference in `manifests/dist/` is pinned as `repository:tag@sha256:…`, with
  exceptions listed by exact value in `scripts/dist-allowlist.txt`, each with a reason;
- `manifests/dist/<service>` has the same object set as `kustomize build manifests/cluster/<service>`,
  and the same bodies apart from image digests;
- `manifests/dist/` matches a fresh render;
- every `Namespace`, `PersistentVolumeClaim` and `PersistentVolume` carries
  `argocd.argoproj.io/sync-options: Prune=false`.

**Image updates come from Renovate, and the bot re-renders for you.** `renovate.json` bumps
tags in `manifests/cluster/` and is deliberately blocked from `manifests/dist/`, because that
tree is generated. Its `postUpgradeTasks` runs two scripts before it commits, in this order:

1. `./scripts/render/render-helm-charts.sh` — re-renders `helm-chart.yaml` for any service whose
   `values.yaml` changed.
2. `./scripts/render/render-dist.sh` — re-renders `manifests/dist/`.

so a Renovate PR arrives with the rendered tree already updated and `dist-verify` green.

A chart bump can also add a subchart image with no matching `values.yaml` key,
which Renovate cannot pin because it cannot see it. `render-helm-charts.sh`
therefore compares each fresh render with the committed chart and prints the
references the bump *introduced* that are not digest-pinned, naming the service
and the fix (`scripts/ops/report-new-unpinned-images.sh`; `task pins-check` runs its
fixtures). It warns rather than fails, so the pull request still shows the diff
and `dist-verify` stays the gate — and that failure message now carries the same
hint instead of a bare list.

**Helm-based services have two layers, and only the lower one is deployed.** The chart's
`values.yaml` is the source of truth; `helm-chart.yaml` is its render; `manifests/dist/` is
the render of *that*. Editing `values.yaml` alone changes nothing until `helmfile template`
runs — and `dist-verify` cannot catch the disagreement, because it renders from
`helm-chart.yaml` and sees no change. Use `task helm SERVICE=<name>`, which
`render-helm-charts.sh` wraps.

That only works in the self-hosted workflow (`.github/workflows/renovate.yaml`), because
`postUpgradeTasks` is a self-hosted-only feature — so do not swap it for the Mend-hosted app
without also accepting a manual re-render on every PR.

Re-render by hand when you *amend* a Renovate PR, or when its run failed:

```bash
git fetch origin && git switch <renovate-branch>
./scripts/render/render-dist.sh
git commit -am "chore(dist): re-render after image bump"
git push
```

Every image is pinned as `tag@sha256:…`, so Renovate only has to move the tag and the render
recomputes the digest. Never hand-edit a digest in either tree.

Never delete a `Prune=false` annotation to "clean up" a manifest. Those annotations
are what stops a short render from deleting a namespace or a Longhorn volume.

## Workflow dependencies — the lockfile, not inline SHAs

Workflow `uses:` references name readable tags (`actions/checkout@v7.0.1`). What pins them
is `.github/workflows/actions.lock`, which records the commit each reference resolves to,
including the actions a composite action calls itself, plus the source repository's numeric
identity. It replaces pinning by hand inside the workflow files.

- After adding or changing any `uses:`, run `gh actions-lock` from the repository root and
  commit the regenerated lockfile in the same change. `.github/workflows/verify-lockfile.yml`
  runs `gh actions-lock --verify` on every pull request, so an un-locked reference fails CI.
- Never edit `actions.lock` by hand; it is machine-generated and the next run overwrites it.
- Keep tags in workflows. A SHA written into a `uses:` is locked as a SHA, which adds nothing
  over the lockfile entry and makes the workflow harder to read.
- Renovate regenerates the lockfile in the same pull request as an action bump. Its lockfile
  support is marked experimental, so review an actions PR as two files: the workflow and
  `actions.lock`. `pinDigests` is disabled for the `github-actions` manager because the
  lockfile is the pin now.
- An action bump does not touch `manifests/`, so the `postUpgradeTasks` render is a no-op for
  it: `render-helm-charts.sh` and `render-dist.sh` still run, find nothing to change, and
  `dist-verify`'s `test` job stays green.
