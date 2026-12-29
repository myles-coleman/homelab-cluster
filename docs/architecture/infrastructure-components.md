# Infrastructure Components

This page documents the key infrastructure services that support the cluster. These are deployed before application workloads via [sync waves](../reference/sync-wave-reference.md).

## ArgoCD

- **Purpose**: GitOps continuous delivery — syncs Kubernetes manifests from this repository to the cluster
- **Deployment**: Helm chart rendered into `manifests/cluster/argocd/helm-chart.yaml` and applied by the `argocd` Application. ArgoCD manages its own install; `modules/argocd-install` in [`myles-coleman/homelab-terraform`](https://github.com/myles-coleman/homelab-terraform) is only the seed for a cold cluster and is excluded from CI's apply queue
- **Namespace**: `argocd`
- **Sync wave**: 90 (last, so a controller rollout cannot interrupt the rest of a sync)
- **URL**: [argocd.cowlab.org](https://argocd.cowlab.org)
- **Authentication**: Dex OIDC connector (integrated with Authentik)
- **Key config**: RBAC policies, metrics enabled, automated sync with prune and self-heal; GitHub push webhooks hit `https://argocd-webhook.cowlab.org/api/webhook` so merges trigger an immediate refresh (HMAC-verified via `webhook.github.secret` in `argocd-secret`; the UI host stays LAN-only); the notifications controller posts health-degraded and sync-failed events to the `#homelab-alerts` Discord channel (see the [ArgoCD self-management runbook](../operator-guide/runbooks/argocd-self-management.md#discord-alerts))
- **Self-management limits**: the `argocd` Application has no cascade finalizer and the ArgoCD CRDs carry `Prune=false`. Deleting the `argocd` namespace, or committing a broken `argocd-cm`/RBAC policy, still requires the Terraform seed — nothing running inside ArgoCD can reconcile its own removal

The `bootstrap` Application is created by the `argocd-configure` unit in [`myles-coleman/homelab-terraform`](https://github.com/myles-coleman/homelab-terraform) and points ArgoCD at `manifests/bootstrap/`. It runs under a bounded `AppProject` and self-heals a deleted child Application.

Adoption, day-to-day changes, and recovery are in the [ArgoCD self-management runbook](../operator-guide/runbooks/argocd-self-management.md).

## Traefik

- **Purpose**: Ingress controller and reverse proxy — routes external HTTP(S) traffic to services
- **Deployment**: Helm chart rendered into `manifests/cluster/traefik/helm-chart.yaml`
- **Namespace**: `traefik`
- **Sync wave**: 2
- **LoadBalancer IP**: 10.0.0.99 (assigned by MetalLB)
- **Key config**:
    - Entry points: `web` (HTTP, redirects to HTTPS), `websecure` (HTTPS with TLS), `websecure-http3` (HTTP/3 UDP)
    - Gateway API provider: renders `GatewayClass/traefik` and `Gateway/traefik-gateway` with
      listeners `web` (8000/HTTP) and `websecure` (8443/HTTPS, wildcard certificate)
    - CRD provider: `kubernetescrd` with `ingressClass=traefik-external`, kept enabled for
      `Middleware` as `ExtensionRef`
    - Cross-namespace routing: `allowedRoutes.namespaces.from: All` on both listeners
    - Prometheus metrics on port 9100; dashboard/API on the unexposed internal entrypoint 8080

All services use Gateway API `HTTPRoute`s attached to `Gateway/traefik-gateway` — never standard
Kubernetes `Ingress` (provider disabled) and never the retired Traefik `IngressRoute`.

## MetalLB

- **Purpose**: Bare-metal load balancer — assigns external IPs to `LoadBalancer`-type Kubernetes services
- **Deployment**: Helm chart rendered into `manifests/cluster/metallb/helm-chart.yaml`
- **Namespace**: `metallb-system` (mapped from directory name `metallb` via `namespace_map` in `scripts/render/generate-apps.sh`)
- **Sync wave**: 2
- **Key config**: Provides the IP pool that includes 10.0.0.99 for Traefik

## Longhorn

- **Purpose**: Distributed block storage — provides persistent volumes replicated across cluster nodes
- **Deployment**: Helm chart rendered into `manifests/cluster/longhorn/helm-chart.yaml`
- **Namespace**: `longhorn`
- **Sync wave**: 3
- **Key config**:
    - Default StorageClass for the cluster
    - S3 backup bucket provisioned by the `s3-backups` unit in [`myles-coleman/homelab-terraform`](https://github.com/myles-coleman/homelab-terraform); the target is set in `manifests/cluster/longhorn/values.yaml` (`backupTarget`)
    - Requires `open-iscsi` on all nodes (configured in NixOS)
    - Each `longhorn-manager` DaemonSet pod carries `signoz.io/scrape` annotations and is scraped by the otel-agent Prometheus receiver (`longhorn-system` is in the `signoz-k8s-infra` namespace allowlist), so volume robustness and last-backup ages reach SigNoz for the storage alerts

See [Backup and Restore Runbook](../operator-guide/runbooks/backup-and-restore.md) for Longhorn backup procedures.

## External Secrets Operator (ESO)

- **Purpose**: Syncs secrets from Vaultwarden/Bitwarden into Kubernetes Secrets
- **Deployment**: Helm chart rendered into `manifests/cluster/external-secrets/helm-chart.yaml`
- **Namespace**: `external-secrets`
- **Sync wave**: 0 (first to deploy — other services depend on secrets)
- **Key config**:
    - 4 `ClusterSecretStore` types: `bitwarden-login`, `bitwarden-fields`, `bitwarden-notes`, `bitwarden-attachments`
    - Backed by a `bitwarden-cli` webhook service running in the cluster
    - Services reference secrets via `ExternalSecret` resources

See [Managing Secrets](../guides/managing-secrets.md) for usage patterns.

## Alert relay

- **Purpose**: Translates SigNoz alert webhooks (Alertmanager JSON) into Discord messages for the `#homelab-alerts` channel
- **Deployment**: Raw manifests in `manifests/cluster/alert-relay/`; internal-only Service, no HTTPRoute
- **Namespace**: `alert-relay`
- **Sync wave**: 10
- **Key config**: SigNoz posts to `http://alert-relay.alert-relay.svc.cluster.local:8080/webhook`; the relay's Discord webhook URL comes from the Vaultwarden secure note `Homelab alerts Discord webhook` via ESO. See the [alerting runbook](../operator-guide/runbooks/alerting.md).

## cert-manager

- **Purpose**: Automated TLS certificate management
- **Deployment**: Helm chart rendered into `manifests/cluster/cert-manager/helm-chart.yaml`
- **Namespace**: `cert-manager`
- **Sync wave**: 1
- **Metrics**: The controller pod carries `signoz.io/scrape` annotations on port 9402 and `cert-manager` is in the `signoz-k8s-infra` Prometheus namespace allowlist, so `certmanager_certificate_*` series back the certificate-expiry and readiness alerts

## Dex

- **Purpose**: OIDC connector — provides authentication for ArgoCD
- **Deployment**: Helm chart rendered into `manifests/cluster/dex/helm-chart.yaml`
- **Namespace**: `dex`
- **Sync wave**: 4
- **Key config**: Integrates with Authentik as the upstream identity provider

## Authentik

- **Purpose**: Identity provider — centralized authentication and SSO
- **Deployment**: Helm chart rendered into `manifests/cluster/authentik/helm-chart.yaml`, with providers and applications configured by the `authentik` unit in [`myles-coleman/homelab-terraform`](https://github.com/myles-coleman/homelab-terraform)
- **Namespace**: `authentik`
- **Sync wave**: 10
- **Production tier**: the forward-auth outpost stays single-replica because the standalone proxy outpost stores sessions in a per-pod `/dev/shm` filesystem store; scaling it to two replicas breaks Authentik login callbacks with HTTP 400 `invalid state`. The server and worker also remain single-replica until the workers have enough memory request headroom; the bundled PostgreSQL StatefulSet is also a single point of failure. See [`docs/reference/production-tier.md`](../reference/production-tier.md).

## Cloudflare Tunnel (cloudflared)

- **Purpose**: Secure tunnel for public-facing services without exposing ports on the home network
- **Deployment**: Helm chart rendered into `manifests/cluster/cloudflared/helmchart.yaml`
- **Namespace**: `cloudflared`
- **Sync wave**: 10
- **Key config**:
    - Tunnel ingress rules managed by the `cloudflare` unit in [`myles-coleman/homelab-terraform`](https://github.com/myles-coleman/homelab-terraform)
    - One `*.cowlab.org` rule routes every host to the Gateway's `websecure` listener, with `match_sn_ito_host` so the request's `Host` is the SNI the wildcard certificate covers. Off-cluster hosts such as `jellyfin.cowlab.org` go through Traefik and `external-proxy` like any other host, and the required `http_status:404` catch-all is last
    - Remote access is per-host and opt-in: a proxied CNAME in `modules/cloudflare/records.tf`, created by the same `cloudflare` unit. The `*.cowlab.org` A record is LAN-only, so a host without that CNAME resolves inside the network and nowhere else
    - The chart's default liveness probe (`/ready`, 1s timeout, 1 failure) is widened to a 5s timeout and 3 failures in `manifests/cluster/cloudflared/kustomization.yaml`, so a brief `cloudflared` response under node load does not restart the only connector and cause Cloudflare Error 1033
