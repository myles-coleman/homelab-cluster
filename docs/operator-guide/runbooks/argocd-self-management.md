# ArgoCD Self-Management

Operator runbook for the one service that can delete its own controller. ArgoCD
manages its own install from `manifests/cluster/argocd/`; Terraform only seeds a
cold cluster.

## Ownership

| Object | Owner | Where |
|--------|-------|-------|
| ArgoCD namespace, chart, CRDs, RBAC, Deployments/StatefulSet, ConfigMaps | ArgoCD (`argocd` Application) | `manifests/cluster/argocd/` → `manifests/dist/argocd/` |
| `argocd-secret` (OIDC client secret, `server.secretkey`, GitHub webhook HMAC secret) | External Secrets Operator | `manifests/cluster/argocd-secret/` |
| `argocd-notifications-webhook` (Discord alerts webhook URL) | External Secrets Operator | `manifests/cluster/argocd-secret/notifications-external-secret.yaml` |
| Root `bootstrap` AppProject and Application | Terraform | `modules/argocd-configure/` |
| Cold-cluster seed | Terraform (hand-applied) | `modules/argocd-install/` |

The seed is excluded from CI's apply queue (`--queue-exclude-dir
modules/argocd-install` in `deploy.yaml`) and its `helm_release` carries
`lifecycle { ignore_changes = all }`. Applying it to a healthy cluster would
run `helm upgrade --force` over objects ArgoCD owns. Do not.

## Changing the running ArgoCD

Change the cluster repository, never the seed:

```bash
# chart version in manifests/cluster/argocd/helmfile.yaml
task helm argocd      # re-render helm-chart.yaml
task render           # re-render manifests/dist/argocd
task check            # images pinned, dist matches source
```

Open a pull request. ArgoCD syncs `manifests/dist/argocd` after merge. The chart
version and the `global.image.tag` digest in `values.yaml` must move together:
the pin, not the chart's appVersion, selects the binary that runs.

Expect one retried sync on a chart change. The sync rolls the controller and
repo-server that execute it, so the operation can be interrupted; the
Application's 5-attempt backoff resumes it. This is why the `argocd` Application
is sync wave 90.

## Discord alerts

The notifications controller is subscribed for every Application to two
triggers defined in `manifests/cluster/argocd/values.yaml`:

- `on-health-degraded`: `app.status.health.status == 'Degraded'`
- `on-sync-failed`: `app.status.operationState.phase` is `Error` or `Failed`

Both post to the `#homelab-alerts` Discord channel through a generic `webhook`
service. Discord needs a `{"content": ...}` body, not Slack's `attachments`
shape, so the template sends JSON directly.

The webhook URL is a credential in the Vaultwarden secure note
`Homelab alerts Discord webhook`, item UUID
`78c01be9-c30b-4d16-b980-1cadf5449a39`, stored in its Notes field. ESO syncs it
into `argocd-notifications-webhook` as `discord-webhook-url`; the chart's own
Secret rendering is disabled (`notifications.secret.create: false`) and the
ExternalSecret carries `Prune=false`. The Secret name differs from the chart's
old `argocd-notifications-secret` so the first sync can prune that empty
chart-rendered Secret without racing ESO over the live webhook.

To rotate the Discord webhook, create the new incoming webhook in the channel,
replace the note body in Vaultwarden, then wait for ESO (up to 1h) and restart
`argocd-notifications-controller` so it re-reads the secret. To verify the
plumbing without breaking anything, point the note at a scratch webhook or
force a test Reconciliation error, then check the controller logs and
`#homelab-alerts`.

## GitHub push webhooks

ArgoCD normally polls the repository on `timeout.reconciliation` (`120s` plus
`60s` jitter). To sync immediately on a merge to `main`, GitHub sends `push`
webhooks to the dedicated public hostname:

- URL: `https://argocd-webhook.cowlab.org/api/webhook`
- Route: `manifests/cluster/argocd-secret/httproute-webhook.yaml` — exact
  `POST /api/webhook` to `argocd-server`; no other paths are published.
- Authentication: GitHub HMAC signature verified by ArgoCD using
  `webhook.github.secret` in `argocd-secret`, sourced by ESO from the
  Vaultwarden secure note `ArgoCD GitHub webhook secret` (item UUID
  `0a2c3e73-90ef-4b05-a9f8-8c55cc182450`). Do not put Authentik or Cloudflare
  Access login in front of this route; GitHub cannot complete interactive auth.

The webhook is configured on the `myles-coleman/homelab-cluster` repository
(`push` event, `application/json` content type). Its DNS record
(`argocd-webhook.cowlab.org` proxied tunnel CNAME) lives in
`homelab-terraform/modules/cloudflare/records.tf`; `argocd.cowlab.org` remains
LAN-only. To rotate the secret, generate a new value, update the Vaultwarden
note and the GitHub webhook secret together, wait for ESO refresh (or force the
ESO sync), and confirm a delivery returns `200`. A response of `401` means the
signature check is working and the secret is mismatched; `404` means the
HTTPRoute or DNS record is not in place.

## First adoption (one-time, already done on this cluster)

The Helm-installed objects carry `app.kubernetes.io/instance: argocd`, which is
also ArgoCD's default tracking label, so adoption is a label-only diff. Before
the first sync:

1. Confirm the live `argocd-secret` carries
   `argocd.argoproj.io/sync-options: Prune=false`. The ExternalSecret sets it
   (see its comment); the `argocd` Application does not render that Secret, so
   without the annotation ArgoCD would see an orphan and prune it — taking the
   OIDC client secret and `server.secretkey` with it.
2. Confirm `argocd-secret` is the only live object with the tracking label that
   the rendered tree does not contain. The `argocd-secret` Application is wave 10
   and `argocd` is wave 90, so ESO reconciles the annotation before the
   self-sync runs.
3. Diff before syncing:
   ```bash
   helm get manifest argocd -n argocd > /tmp/live.yaml
   kustomize build manifests/cluster/argocd > /tmp/desired.yaml
   ```
   The object sets should differ only by the `redis-secret-init` hook resources
   (Helm omits hooks from `get manifest`) and the `Namespace`. ConfigMap data
   should match exactly.

## Recovery

Self-management covers deleted objects and drift. It does not cover losing the
thing that reconciles:

| Failure | Recovery |
|---------|----------|
| A Deployment/ConfigMap/CRD deleted | Wait for self-heal, or `argocd app sync argocd` |
| A child `Application` deleted | Root self-heal recreates it |
| `argocd` namespace deleted | Run the seed, then let the next CI apply create the root Application |
| Broken `argocd-cm` or RBAC commit (locked out) | Revert the commit, or run the seed if ArgoCD cannot sync |

Seed a rebuilt cluster from `homelab-terraform`:

```bash
cd modules/argocd-install
terragrunt apply          # unit-scoped; never --all
```

Then let CI apply `argocd-configure` (or apply that unit by hand from a reviewed
plan). ArgoCD adopts the seed's objects on its next sync.

## Do not

- Re-run the seed on a healthy cluster. It is a second writer by construction.
- Run `helm upgrade` or `helm uninstall` against the `argocd` release. From the
  first sync the Helm release record is a historical artifact of the seed; the
  objects belong to the `argocd` Application.
- Add `resources-finalizer.argocd.argoproj.io` to the `argocd` Application.
  Deleting it would ask ArgoCD to delete the controller running the deletion.
- Remove `Prune=false` from the ArgoCD CRDs or the `argocd-secret` template.
  Pruning a CRD cascades to every `Application`; pruning the Secret takes SSO
  and server tokens down with it.
- Put `argocd-secret` or `argocd-notifications-webhook` data in `values.yaml`. ESO owns both.
