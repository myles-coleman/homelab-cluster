# external-proxy — Traefik `*.cowlab.org` ingress for off-cluster hosts

This namespace holds a two-replica nginx reverse proxy (spread one per node by
a hard topology constraint, with a PodDisruptionBudget of `minAvailable: 1`)
and the `HTTPRoute`s for services that do **not** run in the cluster. Traefik
still terminates the wildcard `*.cowlab.org` certificate and routes by
hostname; this proxy is the bridge from a cluster Service to a backend on
another LAN segment or on the tailnet.

## Why not a native Traefik backend?

The Gateway API provider in the pinned Traefik (`v3.7.18`) resolves an
`HTTPRoute` backend only to a Kubernetes `Service` and builds servers from its
`EndpointSlice`s:

- `Service` type `ExternalName` is rejected directly:
  `type ExternalName is not supported for Kubernetes Service reference`
  (`pkg/provider/kubernetes/gateway/kubernetes.go`). `allowExternalNameServices`
  only affects the CRD/Ingress providers; `IngressRoute` is retired here.
- A selectorless `Service` needs a hand-written `Endpoints` or `EndpointSlice`,
  and `argocd-cm` excludes both kinds from GitOps management. Removing that
  exclusion would change pruning for every app in the cluster.

A tiny in-cluster proxy is the narrow workaround: it is a normal Deployment with
a normal `Service`, an explicit `HTTPRoute`, and an explicit `NetworkPolicy`.

## Adding an off-cluster host

1. Add an upstream server block to `config/default.conf` (or a separate file in
   `config/` listed in `kustomization.yaml`) and keep Host preserved. The config
   is a generated ConfigMap, so editing it rolls both pods.
2. Add an `HTTPRoute` with the public `*.cowlab.org` hostname and
   `backendRefs: Service/external-proxy port 80` in this namespace.
3. Allow the upstream in `networkpolicy.yaml`: IP/CIDR and port only. Keep the
   egress list as narrow as the stack allows.
4. If the upstream is on a `protecli-vault` segment, add a matching source- and
   destination-scoped rule in `nixos/hosts/protecli-vault/modules/firewall.nix`
   and update its `RUNBOOK.md`. Pod egress leaves a k3s node and is SNATed to the
   node address (`10.0.0.140`–`144`).
5. No Cloudflare DNS or `homelab-terraform` change is needed for a LAN/tailnet
   host: `*.cowlab.org` already resolves to Traefik (`10.0.0.99`) and the
   wildcard certificate covers it. Only add a proxied tunnel CNAME if the host
   genuinely needs public internet access — and gate it.

## Tailscale Serve upstreams

A service published only with `tailscale serve` on a tailnet machine can be
fronted the same way. Every k3s node runs Tailscale, and pods can reach
`100.64.0.0/10` peer IPs through the node (Open WebUI already reaches Strata at
`100.127.170.8:8080`). The cluster's resolver (`10.0.0.1` → Pi-hole/Unbound)
does **not** resolve MagicDNS `*.ts.net` names, so use the tailnet IP literal and
put the MagicDNS name in TLS SNI / Host:

```nginx
location / {
    proxy_pass https://100.127.170.8:443;
    proxy_ssl_server_name on;
    proxy_ssl_name bee-gpu-server.tail6d2e9b.ts.net;
    proxy_ssl_verify on;
    proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;
    proxy_set_header Host $http_host;
    proxy_set_header X-Forwarded-Proto https;
    # same WebSocket / streaming headers as the printer block above
}
```

The tailnet IP is stable per device; the pod needs no tailnet identity of its
own and the upstream's `tailscale serve` continues to own the `*.ts.net` path.

## Routes

### Printer

`printer.cowlab.org` → `external-proxy` → `10.40.0.10:10088` (QIDI Q2 Fluidd).
The printer lives on `br-printer` behind `protecli-vault`; the proxy's strict
egress policy only allows that one address and port, and the Vault firewall
allows only the five k3s node addresses to reach it.

### Jellyfin

`jellyfin.cowlab.org` → `external-proxy` → `10.0.0.150:8096` (Jellyfin OCI
container on the homelab host). The container publishes 8096 on the host, and
Traefik terminates TLS and the forward-auth gate before the request reaches this
proxy. The pod egress policy allows only that host and port.

Both hosts are gated by Authentik forward-auth (`homelab` group). This namespace
has its own copies of the `authentik` and `authentik-error-page` Middleware
(Traefik resolves `ExtensionRef` per route namespace), `/outpost.goauthentik.io`
callback HTTPRoutes to `authentik-outpost` for each host, and an entry for
`external-proxy` in `authentik/referencegrant-outpost.yaml`. The applications
themselves are declared in `homelab-terraform/modules/authentik/terragrunt.hcl`
— the gate fails closed if a provider is missing.

Jellyfin's own login uses an OIDC provider (`jellyfin-sso`) bound to the same
`homelab` group: the forward-auth gate stays in front, and the aussierk SSO
plugin turns the Authentik identity into a Jellyfin session, mapping `homelab`
to standard playback and `jellyfin-admins` to administrator. The
`jellyfin.cowlab.org` Cloudflare tunnel CNAME remains so remote access reaches
Traefik through the wildcard tunnel rule; no per-host tunnel ingress rule or
Cloudflare Access application is involved.

Unlike the source `http://10.40.0.10:10088/` URL, the cluster hostname needs no
Tailscale client on the printer; it still terminates in the cluster's Traefik,
so a host without a route to `10.0.0.99` needs the tailnet subnet route just
like any other `*.cowlab.org` service.
