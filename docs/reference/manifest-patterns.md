# Manifest Patterns

## The two Homepage instances

There are two, and they are different pages on purpose:

| Directory | Host | Gate | What it is |
|---|---|---|---|
| `manifests/cluster/homepage` | `portal.cowlab.org` | none | The LAN cluster map: discovered tiles, widgets, status |
| `manifests/cluster/home-remote` | `home.cowlab.org` | Authentik forward auth | A launcher: four plain links, no widgets, no discovery |

`portal` is ungated because it only resolves on the LAN and only publishes topology to people who
are already there. `home-remote` is published through the Cloudflare Tunnel, so it is gated, and it
carries no `widget`, `siteMonitor`, `ping` or Kubernetes discovery — a widget is proxied
server-side and returns more than the tile renders, which would publish data to everyone past the
gate.

Adding a tile, or changing the shared theme, follows
[`docs/guides/remote-homepage.md`](../guides/remote-homepage.md). The two
`config/custom.css` files must stay byte-identical, and neither `settings.yaml` may set `theme:`
— that would disable the light/dark switcher rather than theme the page.

Manifest Patterns Reference

## Raw Manifest Services (e.g., sonarr, radarr, prowlarr)

Standard pattern: `namespace.yaml` + `deployment.yaml` + `service.yaml` + `httproute.yaml` + `kustomization.yaml`, plus optional PVC/PV files.

## Helm-Based Services (e.g., traefik, longhorn, cert-manager, external-secrets)

These services use a different pattern:

- **`helmfile.yaml`** — Defines the Helm release (chart repo, version, values file)
- **`helm-chart.yaml`** — Pre-rendered Helm chart output (the actual K8s resources)
- **`values.yaml`** — Helm chart configuration values
- **`kustomization.yaml`** — Lists all resources including the rendered chart

Helm-based services in the cluster: traefik, metallb, longhorn, external-secrets, cert-manager, dex, authentik, cloudflared, dapr.

To update a Helm chart: modify `values.yaml` and re-render the chart into `helm-chart.yaml`. Never hand-edit `helm-chart.yaml`.

## External Secrets Patterns

The cluster uses 4 `ClusterSecretStore` types, all backed by a `bitwarden-cli` webhook service:

| Store Name | Use Case | jsonPath |
|-----------|----------|----------|
| `bitwarden-login` | Username/password from login items | `$.data.login.{{ .remoteRef.property }}` |
| `bitwarden-fields` | Custom fields from items | `$.data.fields[?@.name=="{{ .remoteRef.property }}"].value` |
| `bitwarden-notes` | Secure notes content | `$.data.notes` |
| `bitwarden-attachments` | File attachments | Raw binary content |

For ExternalSecret examples, see any service with a `secret.yaml` file (e.g., search `manifests/cluster/` for `ExternalSecret` resources).

## Gateway API HTTPRoute Pattern

Always use a Gateway API `HTTPRoute` attached to `Gateway/traefik-gateway` in namespace `traefik`
with `sectionName: websecure`. **Never** use a standard Kubernetes `networking.k8s.io/v1 Ingress`
(that provider is disabled) and never a Traefik `IngressRoute` (retired — the CRD provider stays
enabled only for `Middleware` as `ExtensionRef`).

- `parentRefs` must state `group: gateway.networking.k8s.io`, `kind: Gateway`,
  `name: traefik-gateway`, `namespace: traefik`, `sectionName: websecure`.
- `backendRefs` must state `group: ""`, `kind: Service`, `name`, `port`, `weight: 1`, and the rule
  must state `matches: [{path: {type: PathPrefix, value: /}}]`. Omitted defaults leave the object
  permanently `OutOfSync` in ArgoCD even though it serves traffic.
- Do not add `tls` or `certResolver`: the `websecure` listener terminates TLS with the
  `cowlab-production-tls` wildcard certificate.
- Host is `<service>.cowlab.org`; the wildcard record resolves it with no DNS change.
- Verify with `kubectl get httproute -n <namespace>` showing `Accepted=True` and
  `ResolvedRefs=True`.
