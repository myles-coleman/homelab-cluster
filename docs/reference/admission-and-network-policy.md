# Admission and Network Policy

## Admission policy — pod invariants

`manifests/cluster/admission-policy/` holds four `ValidatingAdmissionPolicy` +
binding pairs that match **Pods**, not Deployments. That is deliberate: a policy
that matches a Deployment never sees the pod a controller generates from a custom
resource. These do see the `agents.x-k8s.io Sandbox` pod and the
`ClickHouseInstallation` pods, which no `manifests/dist/` check can reach.

| Rule | Action | Rejects | Exempt namespaces |
|------|--------|---------|-------------------|
| `deny-privileged` | `Deny` | any `privileged: true` container, including init/ephemeral | `kube-system`, `longhorn-system`, `cert-manager` |
| `deny-host-namespaces` | `Deny` | `hostNetwork`, `hostPID`, `hostIPC` | `kube-system`, `metallb-system`, `sandbox-telemetry`, `node-exporter` |
| `deny-unpinned-images` | `Deny` | any image without `@sha256:<64 hex>` | `kube-system`, `argocd`, `longhorn-system` |
| `require-nonroot` | `Deny` | explicit `runAsUser: 0`, `runAsNonRoot: false`, `allowPrivilegeEscalation: true` | `kube-system`, `longhorn-system`, `cert-manager` |

`deny-unpinned-images` was the last rule in audit mode. It was blocked by the
chart-hardcoded `busybox:1.35` in the `signoz` and `signoz-k8s-infra` Helm
test-hook Pods, which no chart value overrides. Those Pods carry
`helm.sh/hook: test` / `test-success`, which is not an Argo hook: ArgoCD never
applies them, and they were absent from the live Application's resource tree.
Each service's `kustomization.yaml` now deletes them from the render, so no
unpinned reference reaches `dist/` and `scripts/dist-allowlist.txt` is empty
(`MAX_ALLOWLIST` is 0). Prefer pinning or deleting the object over widening an
exemption.

The exemptions are enumerated in each policy's `matchConditions`, one namespace
per line with a comment naming the measured violation. They are not a label
selector, so adding one is a reviewed line in a manifest.

**A controller that creates its own pods needs the same audit as a workload.**
Longhorn's `longhorn-driver-deployer` discovers the kubelet root directory by
creating a short-lived `hostPID` pod (`discover-proc-kubelet-cmdline`) that reads
the kubelet's `/proc/<pid>/cmdline`. `deny-host-namespaces` denies that pod in
`longhorn-system`, so the deployer exits with `failed to get arg root-dir ...
forbidden: hostNetwork, hostPID and hostIPC are not allowed in this namespace`
and CrashLoopBackOffs on every restart. The failure is latent by construction:
the probe only runs at deployer startup, so the cluster looked healthy for the 13
days between the policy's promotion to `Deny` (2026-11-27) and the pod's first
recreation. Fixed in `manifests/cluster/longhorn/values.yaml` by setting
`csi.kubeletRootDir`, which renders `KUBELET_ROOT_DIR` and skips detection
entirely. Pinning the value the probe would have found beats exempting
`longhorn-system` here: that namespace is already exempt from `deny-privileged`
(a privileged pod can take host namespaces anyway), but a host-namespace
exemption would permit every pod in it to do so without being privileged.

**Check before promoting a rule.** `task admission` runs
`scripts/verify/verify-admission-policy.sh`: server-side dry-run only, one bad pod per
rule, one exempt pod per rule, a re-submission of every running pod under a fresh
name, and a re-submission of every `Pod` object in `manifests/dist/` — including
Helm test hooks that are not running. A rule may be promoted from `Audit, Warn`
to `Deny` only when both sweeps report zero unexpected findings for it.

**Rollback is deleting the binding, never the policy.** A
`ValidatingAdmissionPolicyBinding` with no binding is inert, so
`git revert <promotion-commit>` and let ArgoCD sync restores admission
immediately while leaving the policy object in place. Do not delete the policy
first: the binding would then have nothing to apply, but the safer, reversible
move is the reverse.

**Mutating policies are deliberately not used.** `MutatingAdmissionPolicy` has no
audit mode — its first apply mutates the whole fleet — so seccomp defaulting and
similar defaulting work needs its own canary spec first.

## Network policy and Pod Security

**NetworkPolicy components.** `manifests/cluster/_netpols/` holds four Kustomize
Components. A service opts in with one line in its `kustomization.yaml` and needs
a top-level `namespace:` so the component's policies land in the right place:

```yaml
namespace: myservice
components:
  - ../_prune-protection
  - ../_netpols/_baseline
```

| Component | Posture |
|---|---|
| `_strict` | Default-deny ingress and egress. Add explicit allows, including DNS. |
| `_baseline` | Default-deny; allow in-namespace, `traefik`, and SigNoz ingress; **all egress including DNS**. |
| `_permissive` | Default-deny; allow ingress from anywhere in the cluster; all egress. |
| `_standalone` | API-server egress allow only; combine with `_strict`. |

`_baseline` is the default in `_template` and is adopted by `gatus`,
`homepage`, `speedtest`, `cloudflared`, `openbooks`, `youtubedl-material` and
`qbittorrent`. `qbittorrent` also carries `networkpolicy-api-clients.yaml`,
which admits sonarr, radarr and sportarr to its WebUI on port 8080: they live in
their own namespaces, and the allow-list is the measured set of callers from
qBittorrent's own login log. `copyparty`, `open-webui`, `searxng` and
`web-egress` keep hand-written policies because their inbound/egress path is a
narrow, single-caller one: `open-webui` and `searxng` have no direct public
egress and reach only the Mullvad-backed `web-egress` proxy (plus in-cluster
Strata/SearXNG/DNS), and only those two workloads may reach the proxy; `searxng`
is default-deny on egress and only `open-webui` and `traefik` can reach it (see
[`open-webui-research.md`](../operator-guide/runbooks/open-webui-research.md)).
The remaining namespaces are not migrated yet: each needs its cross-namespace
callers enumerated, and a wrong deny is an outage.

The `agent-*` namespaces keep hand-written policies on purpose. The sandbox
drops DNS as an exfiltration control, the validator has no resolver at all, and
the publisher allows egress only to GitHub. A generic baseline would undo all
three. `agent-sandbox-system` also has hand-written policies: default-deny with
API-server egress only (`networkpolicy-system.yaml`), because the controller
holds cluster-wide pod-create and needs no inbound caller. See
`manifests/cluster/_netpols/README.md`.

**`create sandboxes` is a privileged verb.** A `Sandbox` object embeds a full
pod template — `privileged`, `hostNetwork`, `hostPath` and all — so creating one
is equivalent to creating an arbitrary pod in that namespace, and admission
sees the result only after the parent object is accepted. Never grant `create`
on `sandboxes.agents.x-k8s.io` to a lower-trust principal or an agent. The same
applies to the controller's ClusterRole: it can create pods, services and PVCs
in every namespace, which is why its namespace is fenced to the API server.

**Pod Security labels are measured, never guessed.** Every repo-managed
namespace carries `pod-security.kubernetes.io/{enforce,audit,warn}`. The level is
derived by `scripts/verify/audit-pss.py` from **both** live pods and rendered templates:
`baseline` when both are clean, `privileged` when either has a host-level
requirement, and `restricted` is kept only where the workloads actually satisfy
it (the five `agent-*` namespaces).

Run `task pss` after changing a workload. It fails when a namespace has no
label, when a baseline-clean namespace is labelled `privileged`, or when a
`restricted` label is not satisfied — the latent case where the cluster looks
healthy until the next pod restart.

The nine `privileged` namespaces and their measured reasons:

| Namespace | Why |
|---|---|
| `cert-manager` | CSI driver is privileged and mounts kubelet host paths |
| `longhorn-system` | Manager/engine/CSI pods are privileged with host mounts |
| `metallb-system` | Speaker is `hostNetwork` with `NET_RAW` |
| `node-exporter` | `hostPID` plus `/`, `/proc`, `/sys` host mounts |
| `prowlarr` | Tailscale sidecar adds `NET_ADMIN` and `/dev/net/tun` |
| `qbittorrent` | Same Tailscale sidecar shape |
| `web-egress` | Same Tailscale sidecar shape (Open WebUI/SearXNG Mullvad egress proxy) |
| `sandbox-telemetry` | `hostNetwork` to reach the sandbox node's tailnet route |
| `signoz-k8s-infra` | OTel agent mounts `/`, `/var/log`, `/var/lib/docker/containers` |

`kube-system` is unlabelled because this repository does not own it.

**Admission is the backstop for CR-generated pods.** NetworkPolicy and PSS are
namespace-level and render-time; they cannot see the `Sandbox` pod or the
`ClickHouseInstallation` pods. The `ValidatingAdmissionPolicy` rules above are
the enforcement point for those, and a render-time check must not be described
as if it covered them.

## Advisory manifest policy (Conftest)

`tests/policy/` holds five Rego rules run over `manifests/dist/`:

| Rule | Asserts |
|---|---|
| `images.rego` | every image is `tag@sha256:<64 hex>` |
| `privilege.rego` | no privileged, uid 0, or `allowPrivilegeEscalation` container; named triples are exempt |
| `netpol.rego` | a namespace with a workload has at least one NetworkPolicy |
| `secret.rego` | no `Secret` with a populated `data`/`stringData` in `dist/` |
| `httproute.rego` | every `HTTPRoute` attaches to `traefik-gateway` on `sectionName: websecure` and states its `backendRefs` fields |

**It is advisory, not a gate.** `task conftest` runs the fixtures and then the
report. The CI job `conftest-advisory` is `continue-on-error` and is not in the
`main-protection` required checks. The first run over the current tree reports
42 missing-NetworkPolicy findings, 4 allowlisted unpinned images, and 5 populated
`Secret` objects (Helm placeholders and a config-in-Secret) — that is the point
of starting advisory.

**The advisory job reports three ways.** It writes JUnit XML
(`conftest test -o junit`), renders a per-rule Markdown table into the job
summary, uploads the XML as the `conftest-junit` artifact, and maintains one
sticky pull-request comment (created once, updated in place by its
`<!-- conftest-advisory -->` marker). The comment step holds
`pull-requests: write` and `issues: write` and is `continue-on-error`, because a
fork PR's token cannot write. `reports/` is gitignored.

**Every rule has a `fixtures/<rule>/{pass,fail}` pair and the fail case is
asserted to fail for the right reason.** `httproute` has two fail cases
(plaintext listener, incomplete `backendRef`); the rest have one. There are 11
fixture cases in total. A rule without a fail fixture can match
nothing and pass vacuously; `tests/policy/lib.rego` exists because the
`spec.template.spec` / CronJob / Sandbox paths are easy to get wrong. Never
delete a fail fixture to make the suite green.

`--combine` is required: the rules index `input[i].contents` and the
NetworkPolicy rule is a cross-document assertion. Without it every run is green
and checks nothing.

**Blind spot, stated once:** this suite validates the artifact, not the cluster.
It cannot see the `Sandbox` pod, the `ClickHouse` pods, or runtime drift.
Admission (above) is the enforcement point; do not describe Conftest as if it
covered those pods.

**Promotion criterion:** the suite becomes a blocking check when `main` has been
clean on the report for two consecutive weeks, with the NetPolicy findings
triaged into adopt-fix-or-exempt. Until then it stays advisory, because a suite
that is disabled in week one is worse than no suite.
