# Alerting

Operator guide for the two outbound alert paths into Discord. Both post to the
`#homelab-alerts` channel through its own incoming webhook, separate from the
`#enrollment` webhook used by Authentik signup notifications.

## Paths

| Source | Path | Trigger |
|--------|------|---------|
| ArgoCD notifications controller | controller → Discord webhook directly | Application health `Degraded`, or sync phase `Error`/`Failed` |
| SigNoz alertmanager | SigNoz → `alert-relay` Service → Discord webhook | The rules in `homelab-terraform/modules/signoz-alerts` and `modules/signoz-dashboards/homelab-overview` |
| Gatus | Gatus → Discord webhook directly | External/public endpoint failures and certificate expiry, with 3-failure threshold and resolution notice |

SigNoz has no native Discord notification channel. Its generic webhook channel
sends the Prometheus Alertmanager JSON body, which Discord rejects, so the
cluster runs `alert-relay` in the `alert-relay` namespace to format it into
Discord's `{"content": ...}` body. The relay is cluster-internal: its
NetworkPolicy allows port 8080 ingress only from the `signoz` namespace and
HTTPS egress to Discord.

## Webhook secret

The Discord webhook URL is a credential and is not committed. It lives in the
Vaultwarden secure note `Homelab alerts Discord webhook`, item UUID
`78c01be9-c30b-4d16-b980-1cadf5449a39`, in its Notes field. ESO syncs it into:

- `argocd-notifications-webhook` in namespace `argocd`, for the notifications controller
- `alert-relay-webhook` in namespace `alert-relay`, for the relay
- `gatus-webhook` in namespace `gatus`, for the uptime/certificate checker

The SigNoz side references the relay by its in-cluster URL, not by the Discord
webhook:
`http://alert-relay.alert-relay.svc.cluster.local:8080/webhook`.

## Rotate the webhook

1. In Discord create a new incoming webhook in `#homelab-alerts` and delete the old one.
2. Replace the note body in the Vaultwarden item with the new URL (the whole note is the URL, no label or trailing newline).
3. Wait for ESO to refresh its Secrets (default refresh is 1h), then restart the consumers so they re-read them:
   - `kubectl -n argocd rollout restart deployment/argocd-notifications-controller`
   - `kubectl -n alert-relay rollout restart deployment/alert-relay`
   - `kubectl -n gatus rollout restart deployment/gatus`
4. Confirm the next alert arrives in `#homelab-alerts`.

## Verify the relay

Check the pod and logs:

```bash
kubectl -n alert-relay get pods,svc
kubectl -n alert-relay logs deployment/alert-relay
```

Port-forward the Service and POST a sample Alertmanager payload:

```bash
kubectl -n alert-relay port-forward svc/alert-relay 18080:8080 &
curl -i -X POST http://127.0.0.1:18080/webhook \
  -H 'Content-Type: application/json' \
  --data '{"status":"firing","alerts":[{"status":"firing","labels":{"alertname":"Relay test","severity":"info"},"annotations":{"summary":"relay test from operator"}}]}'
```

A message should appear in `#homelab-alerts`. A `204` with no message means the
relay could not reach Discord; check its logs for `discord delivery failed`.

## SigNoz rule notifications

The SigNoz rules are Terraform-managed in
[`myles-coleman/homelab-terraform`](https://github.com/myles-coleman/homelab-terraform):

- `modules/signoz-dashboards/homelab-overview/alert.tf` owns the notification
  channel `homelab-alerts-discord` and the ClickHouse capacity rule.
- `modules/signoz-alerts/alerts.tf` owns the sandbox, Strata, and game-panel
  rules. They reference the channel by its display name, so the channel must
  exist before that unit applies.

The old `homelab-alerts-email` channel still exists in SigNoz, but SigNoz email
delivery is disabled (`SIGNOZ_EMAILING_ENABLED=false`). New rules should use
`homelab-alerts-discord`.

Longhorn storage metrics (`longhorn_volume_robustness`,
`longhorn_volume_last_backup_at`, backup state) are scraped from every
`longhorn-manager` pod through its `signoz.io/scrape` annotations. Each manager
exports the volumes attached on its node, so all four DaemonSet pods must stay
annotated and `longhorn-system` must stay in the Prometheus namespace allowlist
in `manifests/cluster/signoz-k8s-infra/values.yaml`.

cert-manager Certificate metrics (`certmanager_certificate_expiration_timestamp_seconds`,
`certmanager_certificate_ready_status`) are scraped from the `cert-manager`
controller pod on port 9402. The chart already emits `prometheus.io` annotations;
a Kustomize patch in `manifests/cluster/cert-manager/kustomization.yaml` adds
`signoz.io/scrape` for the SigNoz receiver, and `cert-manager` is in the same
Prometheus namespace allowlist. These back the agent mTLS leaf/CA expiry and
Certificate-not-Ready alerts in `homelab-terraform/modules/signoz-alerts`.

## Gatus checks

The monitor list is `manifests/cluster/gatus/config/config.yaml` and rolls the
Gatus pod whenever it changes. Gatus posts directly to the same Discord webhook;
its secret is `gatus-webhook` in the `gatus` namespace, synced from the same
Vaultwarden note as the other consumers. `alerting.discord.default-alert`
applies to every endpoint with `alerts: - type: discord`: three consecutive
failures trigger, two consecutive successes resolve, and both states post.

PiKVM is probed at `/api/auth/check` and expects `401`: its root path returns
`500` from inside the cluster through Nginx Proxy Manager, while the kvmd API
returning a normal authentication challenge proves the service is up.
