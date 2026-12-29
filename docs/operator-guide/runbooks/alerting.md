# Alerting

Operator guide for the two outbound alert paths into Discord. Both post to the
`#homelab-alerts` channel through its own incoming webhook, separate from the
`#enrollment` webhook used by Authentik signup notifications.

## Paths

| Source | Path | Trigger |
|--------|------|---------|
| ArgoCD notifications controller | controller → Discord webhook directly | Application health `Degraded`, or sync phase `Error`/`Failed` |
| SigNoz alertmanager | SigNoz → `alert-relay` Service → Discord webhook | The rules in `homelab-terraform/modules/signoz-alerts` and `modules/signoz-dashboards/homelab-overview` |
| Gatus | Gatus → Discord webhook directly | External/public endpoint failures and certificate expiry (3-failure threshold and resolution notice), plus the pushed Vaultwarden backup dead-man switch (1-failure threshold) |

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

SigNoz messages are formatted for Discord to be compact and actionable: one
status/severity/name line (`🔴 **FIRING** · **Alert name** · \`critical\`` or
`🟢 **RESOLVED** ...`), a quoted one-line description on firing alerts (capped
at 280 characters), and a `[View in SigNoz]` link. The relay builds the link
from SigNoz's `ruleId` label as
`https://signoz.cowlab.org/alerts/overview?ruleId=<ruleId>`, which opens that
rule in the SigNoz UI; if a payload has no `ruleId` it falls back to
`https://signoz.cowlab.org/alerts/overview`. Raw labels and duplicate
summary/description text are intentionally omitted, and resolved alerts drop
the description line. `SIGNOZ_UI_URL` overrides the UI base URL (default
`https://signoz.cowlab.org`).

The Gatus external-endpoint push token is a separate credential. It lives in the
Vaultwarden secure note `Gatus Vaultwarden backup push token` (item UUID
`6dcb1772-0cb1-4b99-a6fe-959cee1cd3fd`), in its Notes field only. ESO syncs it
into `gatus-backup-token` in namespace `gatus`; the same value is stored
encrypted in `~/nixos/secrets/hosts/homelab.yaml` as
`vaultwarden_backup_gatus_token` for the homelab backup script.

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
  --data '{"status":"firing","alerts":[{"status":"firing","labels":{"alertname":"Relay test","severity":"info","ruleId":"test-rule"},"annotations":{"summary":"relay test from operator"}}]}'
```

A message should appear in `#homelab-alerts` and the relay returns `204` on a
successful Discord delivery. A `502` means it could not reach Discord; check its
logs for `discord delivery failed`.

## SigNoz rule notifications

The SigNoz rules are Terraform-managed in
[`myles-coleman/homelab-terraform`](https://github.com/myles-coleman/homelab-terraform):

- `modules/signoz-dashboards/homelab-overview/alert.tf` owns the notification
  channel `homelab-alerts-discord` and the ClickHouse capacity rule.
- `modules/signoz-alerts/alerts.tf` owns the sandbox, Strata, game-panel,
  infrastructure, and production-availability rules. `production_app_availability`
  alerts when a production-tier or remote-homepage Deployment has fewer
  available replicas than desired for the full 5-minute window; its Deployment
  list must stay in sync with `docs/reference/production-tier.md` in this repo.
  The rules reference the channel by its display name, so the channel must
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

Jellyfin is the off-cluster remote-homepage app (OCI container on the homelab
host). Gatus probes its direct upstream `/health` at
`http://10.0.0.150:8096/health` rather than `jellyfin.cowlab.org`, because the
Authentik forward-auth redirect is answered before the request reaches Jellyfin;
a gated URL probe would stay green while the backend is down. The cluster-side
`external-proxy` is covered by the production availability rule.

## Vaultwarden backup dead-man switch

The nightly Vaultwarden backup on `homelab` (`~/nixos/hosts/homelab/modules/vaultwarden-backup.nix`,
timer at 03:15 local, script `~/nixos/scripts/vaultwarden-backup.sh`) pushes to
the Gatus external endpoint `System / Vaultwarden backup`:

- Endpoint key: `system_vaultwarden-backup`
- Push URL: `https://status.cowlab.org/api/v1/endpoints/system_vaultwarden-backup/external`
- Auth: `Authorization: Bearer <token>` from sops secret
  `vaultwarden_backup_gatus_token`, matching Gatus `gatus-backup-token`

The backup service pushes `success=true` after the encrypted archive is
uploaded and the manifest is written. A failed `vaultwarden-backup.service`
runs its `OnFailure` notifier, which pushes `success=false`; an hourly watchdog
on the host pushes `success=false` if `last-manifest.txt` is older than 26h.
The Gatus heartbeat is also 26h, so a powered-off host or stopped timer still
alerts. The endpoint's per-alert `failure-threshold: 1` and
`success-threshold: 1` make a failure page immediately and the next successful
backup resolve the alert, unlike the 3/2 thresholds on the 60s HTTP probes.

Verify the endpoint after Gatus syncs:

```bash
kubectl -n gatus logs deployment/gatus --since=10m | grep -E 'external endpoint|Vaultwarden backup'
kubectl -n gatus get secret gatus-backup-token
# After the next backup (or a manual push from homelab):
ssh bee@homelab 'sudo systemctl status vaultwarden-backup.service -n 20 --no-pager'
```

Rotate the push token by updating the Vaultwarden item and the sops ciphertext
with the same new value, then restart Gatus (`kubectl -n gatus rollout restart
deployment/gatus`) and redeploy `homelab` so the script reads the new secret.

To test the alert path without waiting for a failed backup, push a failing
result then a success from `homelab` with the sops-decrypted token, and confirm
the Discord message arrives and resolves.
