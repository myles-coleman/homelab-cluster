# Manifest Patterns

## The two Homepage instances

There are two, and they are different pages on purpose:

| Directory | Host | Gate | What it is |
|---|---|---|---|
| `manifests/cluster/homepage` | `portal.cowlab.org` | none | The LAN cluster map: discovered tiles, widgets, status |
| `manifests/cluster/home-remote` | `home.cowlab.org` | Authentik forward auth | A launcher: five plain links, no widgets, no discovery |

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

## Production-tier services

Workloads that must survive a single-node failure carry `cowlab.org/tier: production`
on the Deployment and pod template and add `replicas: 2` (or more), a hard
hostname `topologySpreadConstraints` rule, and a `PodDisruptionBudget` with
`minAvailable: 1`. The invariants are enforced by
`scripts/verify/verify-production-tier.py`; see
[`docs/reference/production-tier.md`](production-tier.md) for the standard and
the list of production-intended apps that are still blocked on stateful
migrations or memory headroom.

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

## Service workers behind Authentik forward auth

A gated app whose service worker precaches the app shell and answers navigation
requests from that cache (Workbox `NavigationRoute` / `createHandlerBoundToURL`,
the default of many Vite PWA builds) hides an expired Authentik session. After
the proxy provider's `access_token_validity` (currently 8h in
`homelab-terraform/modules/authentik/providers.tf`) lapses, the cached shell
still loads instead of a navigation to Traefik; its API or WebSocket calls fail
against the forward-auth redirect, which the UI reports as a connection error.
Unregistering the worker is only a manual workaround.

The shared guard lives in `manifests/cluster/authentik/error-page.yaml`
(`sw-guard.js`). Affected HTTPRoutes add an unfiltered, exact-match `/sw.js`
and `/service-worker.js` rule before their `PathPrefix /` rule, pointing at the
`authentik-error-page` Service (cross-namespace permission is the separate
`allow-service-worker-guard` ReferenceGrant in `authentik`). Those paths return
a no-op worker with no `fetch` handler: when the browser's regular worker
update fetch picks it up, it deletes the old caches, reloads controlled pages
once, and from then on navigations go to the network and hit the normal
Authentik redirect even while the session is expired.

Currently routed through the guard:

- `sandbox.cowlab.org` — OpenCode web UI (`/sw.js`, Workbox precache with a
  navigation fallback to `/index.html`).
- `chat.cowlab.org` — Open WebUI PWA (also `openwebui.cowlab.org`, the legacy
  host, so an old worker there can be replaced too).
- `printer.cowlab.org` — Fluidd PWA behind `external-proxy`.

Exception: `mexico.cowlab.org` is deliberately a PWA with offline storage. Its
own service worker (`/service-worker.js`) is network-first with an explicit
auth-expiry gate and preserves the IndexedDB outbox, so it is **not** routed
through this guard. Do not override its worker script.

When onboarding another gated app, check whether it registers a service worker
(devtools Application → Service Workers, or sniff `/sw.js` / `/service-worker.js`)
and add the same exact-path guard rule plus its namespace to the
`allow-service-worker-guard` ReferenceGrant if it caches the app shell for
navigation.

Homepage's Gateway API discovery derives a tile's `href` from
`rules[0].matches[0].path.value` when `gethomepage.dev/href` is absent. Because
the guard rule puts `/sw.js` first, a discovered route using the guard must set
`gethomepage.dev/href: https://<host>/` or the portal tile links to `/sw.js`.
`scripts/verify/verify-service-worker-guard.sh` enforces this for every
annotated `httproute*.yaml`.
