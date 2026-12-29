# DNS and Ingress

This guide covers how DNS resolution and ingress routing work in the cluster, and how to configure them for new services.

## DNS Overview

All DNS is managed through **Cloudflare**:

| Record | Type | Value | Purpose |
|--------|------|-------|---------|
| `*.cowlab.org` | A | 10.0.0.99 | Wildcard — every subdomain resolves to the Traefik LB, **LAN only** |
| `<service>.cowlab.org` | CNAME, proxied | `<tunnel-id>.cfargotunnel.com` | Opt-in remote access through the Cloudflare tunnel |
| `docs.cowlab.org` | CNAME | GitHub Pages | Retired: formerly the MkDocs site, no longer deployed |
| `pihole.cowlab.org` | A | Direct IP | Pi-hole DNS (not via Traefik) |
| `pikvm.cowlab.org` | A | Direct IP | PiKVM (not via Traefik) |
| `vaultwarden.cowlab.org` | A | Direct IP | Vaultwarden (not via Traefik) |

The wildcard record means **any new `<service>.cowlab.org` subdomain automatically resolves** to the Traefik load balancer without any DNS changes — from inside the network. It points at a private address, so it does nothing for a remote browser. Remote access is a second, per-host record: a proxied CNAME to the tunnel, described below.

## Ingress with Gateway API

All cluster services use the Kubernetes Gateway API: an `HTTPRoute` attached to the shared
`Gateway/traefik-gateway` in namespace `traefik`. **Never use a standard Kubernetes `Ingress`
(`networking.k8s.io/v1`)** — that provider is disabled — and `IngressRoute` is retired.

### Standard HTTPRoute Pattern

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: <service-name>
  namespace: <service-name>
spec:
  parentRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: traefik-gateway
      namespace: traefik
      sectionName: websecure
  hostnames:
    - <service-name>.cowlab.org
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /
      backendRefs:
        - group: ""
          kind: Service
          name: <service-name>
          port: <port>
          weight: 1
```

### Key Details

- **Gateway**: one `Gateway` (`traefik-gateway`) and one `GatewayClass` (`traefik`), both owned by
  the Traefik Helm chart through `gateway.listeners` in `manifests/cluster/traefik/values.yaml`.
  Listeners use the in-pod entrypoint ports: `web` = 8000/HTTP, `websecure` = 8443/HTTPS.
- **Section name**: attach to `websecure`. The `web` listener exists only for the HTTP → HTTPS
  redirect and serves no routes.
- **TLS**: the listener's `certificateRefs` (`cowlab-production-tls`) terminates TLS. Routes carry
  no `tls` block.
- **Cross-namespace**: both listeners set `allowedRoutes.namespaces.from: All`, so an `HTTPRoute`
  in any namespace can attach. This replaces the old `allowCrossNamespace` flag.
- **Redirect**: `http://` requests get a `308` to `https://<host>/` with no port in the `Location`
  header.
- **Verification**: `kubectl get httproute -n <namespace>` must show `Accepted=True` and
  `ResolvedRefs=True`.

## Off-Cluster Backends

`HTTPRoute` backends must be in-cluster Kubernetes Services. Traefik's Gateway
API provider rejects `Service` type `ExternalName`
(`type ExternalName is not supported for Kubernetes Service reference`), and a
selectorless `Service` needs `EndpointSlice`/`Endpoints` objects that
`argocd-cm` excludes from GitOps management. Do not work around either by
re-enabling the retired `IngressRoute` provider or by widening the ArgoCD
exclusion.

Use the shared `external-proxy` namespace instead:

1. Add a Host-matched upstream server block to
   `manifests/cluster/external-proxy/config/default.conf` (generated ConfigMap;
   editing it rolls the pod). Keep `Host $http_host`, WebSocket upgrade headers,
   and buffering/timeouts off for streaming services such as Fluidd.
2. Add an `HTTPRoute` in `manifests/cluster/external-proxy/httproute.yaml`
   pointing at `Service/external-proxy` port 80.
3. Add the upstream IP/port to `networkpolicy.yaml`. Its `_strict` default-deny
   posture means nothing else egresses. If DNS is needed, add an explicit
   kube-system DNS allow.
4. If the upstream is on a segmented LAN (for example the QIDI Q2 on
   `br-printer` `10.40.0.10:10088`), add a source- and destination-scoped rule in
   `nixos/hosts/protecli-vault/modules/firewall.nix` for the k3s node addresses
   (`10.0.0.140`–`144`, SNAT of the proxy pod's egress) and update its allowed
   matrix/verification probes.
5. Add the Homepage tile in `manifests/cluster/homepage/config/services.yaml`
   (non-cluster services are listed there, not discovered from an HTTPRoute).
   No Cloudflare DNS change is needed for a LAN/tailnet-only host — the
   `*.cowlab.org` wildcard already points at Traefik and the wildcard
   certificate covers it.

Services published only through `tailscale serve` on a host fit the same
pattern. Cluster pods can reach tailnet peer IPs through the node's Tailscale
(Open WebUI reaches Strata at `100.127.170.8:8080`), but cluster DNS does not
resolve MagicDNS `*.ts.net` names. Target the tailnet IP literal and set
`proxy_ssl_server_name on` plus `proxy_ssl_name <host>.tail6d2e9b.ts.net` so the
upstream certificate and SNI match. See `manifests/cluster/external-proxy/README.md`.

## Adding DNS Records

### For Standard Services

If your service uses `<name>.cowlab.org` and only needs to be reachable from the
LAN, **no DNS changes are needed** — the wildcard record handles it.

If it also needs to be reachable from outside, add one proxied CNAME in
`modules/cloudflare/records.tf` in
[`myles-coleman/homelab-terraform`](https://github.com/myles-coleman/homelab-terraform),
then open a pull request there — that repository's `deploy.yaml` plans on the PR
and applies on merge to `main`. The tunnel needs no matching change: it has a
single `*.cowlab.org` rule.

DNS is managed as code, just not in this repository. Nothing in `homelab-cluster`
configures Cloudflare. These records are the last Terraform-owned piece of
publishing a service; they move to external-dns, driven by HTTPRoute annotations,
as a follow-up.

### For Non-Standard DNS

If you need a specific DNS record (e.g., a different domain, or an A record pointing to a specific IP instead of the load balancer), add it to `modules/cloudflare/records.tf` in [`myles-coleman/homelab-terraform`](https://github.com/myles-coleman/homelab-terraform), then open a pull request there — that repository's `deploy.yaml` plans on the PR and applies on merge to `main`.

DNS is managed as code, just not in this repository. Nothing in `homelab-cluster` configures Cloudflare.

## Cloudflare Zero Trust Tunnel

For services that need public internet access (outside the home network), the cluster uses a Cloudflare Zero Trust Tunnel:

- **Ingress**: one `*.cowlab.org` rule pointing at `https://traefik.traefik.svc.cluster.local:443`, with `match_sn_ito_host` so cloudflared presents the request's `Host` as SNI and the Gateway's wildcard certificate covers it. Every remotely reachable host, including off-cluster ones such as `jellyfin.cowlab.org`, goes through Traefik and the Authentik forward-auth gate. The required `http_status:404` catch-all stays last.
- **Configuration**: Managed by the `cloudflare` unit in [`myles-coleman/homelab-terraform`](https://github.com/myles-coleman/homelab-terraform) (`tunnel.tf`); the cluster side is only the tunnel token in `manifests/cluster/cloudflared/values.yaml`
- **How it works**: Cloudflare's edge network receives the request and forwards it through an encrypted tunnel to the `cloudflared` pod running in the cluster, which then routes to Traefik

### Adding Remote Access to a Service

1. Give the host an `HTTPRoute` in this repository, as for any other service.
2. Add a proxied CNAME for it in `modules/cloudflare/records.tf` in [`myles-coleman/homelab-terraform`](https://github.com/myles-coleman/homelab-terraform) — that is the **entire** tunnel-side change, because the ingress is one wildcard rule. Do not add an ingress rule.
3. Gate the host with Authentik forward-auth (namespace-local middleware, outpost route, and a `ReferenceGrant` entry); there is no Cloudflare Access policy — Cloudflare Access is retired.
4. Open a pull request in that repository — its `deploy.yaml` runs `terragrunt plan` for review

A proxied record with no matching `HTTPRoute` reaches Traefik and gets a 404 rather than the tunnel's catch-all. That is the better failure: it is visible in `kubectl get httproute` instead of the Cloudflare dashboard.

Exception: `argocd-webhook.cowlab.org` is a machine webhook endpoint, not a
browser UI. It is published only for `POST /api/webhook` to `argocd-server` and
authenticated by GitHub's HMAC signature (`webhook.github.secret`), so it
deliberately has no Authentik forward-auth gate. The main `argocd.cowlab.org`
UI stays LAN-only. See the [ArgoCD self-management runbook](../operator-guide/runbooks/argocd-self-management.md#github-push-webhooks).

## TLS Certificates

- **cert-manager** handles TLS certificate provisioning
- Deployed at sync wave 1, before Traefik (wave 2)
- Certificates are automatically provisioned for services using HTTPS ingress

## Traffic Flow Summary

```
Client → Cloudflare DNS (*.cowlab.org → 10.0.0.99)
       → Traefik (port 443, websecure entrypoint)
       → HTTPRoute hostnames match
       → Kubernetes Service
       → Pod
```

For tunnel-based access:
```
Client → Cloudflare Edge
       → Cloudflare Tunnel → cloudflared pod
       → Traefik (traefik.traefik.svc.cluster.local:80)
       → HTTPRoute hostnames match
       → Kubernetes Service
       → Pod
```
