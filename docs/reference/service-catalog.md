# Service Catalog

This catalog lists all services defined in `manifests/cluster/`. The **source of truth** for which services are actively deployed is `manifests/cluster/kustomization.yaml`.

## Active Services

| Service | Namespace | Wave | URL | Storage | Type | Description |
|---------|-----------|------|-----|---------|------|-------------|
| external-secrets | external-secrets | 0 | — | No | Helm | Secret syncing from Vaultwarden via bitwarden-cli |
| cert-manager | cert-manager | 1 | — | No | Helm | Automated TLS certificate management |
| traefik | traefik | 2 | — | No | Helm | Ingress controller and reverse proxy (LB: 10.0.0.99) |
| external-proxy | external-proxy | 10 | printer.cowlab.org, jellyfin.cowlab.org | No | Raw | Shared reverse proxy for off-cluster hosts (QIDI Q2 Fluidd, Jellyfin) |
| metallb | metallb-system | 2 | — | No | Helm | Bare-metal load balancer for external IP allocation |
| longhorn | longhorn | 3 | longhorn.cowlab.org | Yes | Helm | Distributed block storage with S3 backup |
| dex | dex | 4 | — | No | Helm | OIDC connector for ArgoCD authentication |
| authentik | authentik | 4 | auth.cowlab.org | Yes | Helm | Identity provider; forward-auth gate for every gated host |
| argocd | argocd | 90 | argocd.cowlab.org (LAN), argocd-webhook.cowlab.org (GitHub webhook) | No | Helm | GitOps controller; manages its own install from `manifests/dist/argocd` (Terraform only seeds a cold cluster); GitHub push webhook triggers immediate refresh |
| sonarr | sonarr | 10 | sonarr.cowlab.org | Yes | Raw | TV show management and download automation |
| radarr | radarr | 10 | radarr.cowlab.org | Yes | Raw | Movie management and download automation |
| prowlarr | prowlarr | 10 | prowlarr.cowlab.org | Yes | Raw | Indexer manager for *arr applications |
| seerr | jellyseerr | 10 | seerr.cowlab.org | Yes | Raw | Media requests for Jellyfin/Plex/Emby (formerly Jellyseerr; directory and namespace keep the old name) |
| discord-bot | discord-bot | 10 | — | No | Raw | Custom Discord bot |
| qbittorrent | qbittorrent | 10 | qbittorrent.cowlab.org | Yes | Raw | BitTorrent client |
| openbooks | openbooks | 10 | openbooks.cowlab.org | Yes | Raw | eBook search and download |
| youtubedl-material | youtubedl-material | 10 | ytdl.cowlab.org | Yes | Raw | YouTube video downloader with web UI |
| homepage | homepage | 10 | portal.cowlab.org | No | Raw | Dashboard/homepage for cluster services (LAN only, ungated) |
| home-remote | home-remote | 10 | home.cowlab.org | No | Raw | Gated household launcher for the five remotely reachable apps; no widgets |
| mexico | mexico | 10 | mexico.cowlab.org (Authentik `mexico-trip`) | Yes | Raw | Authentik-gated collaborative Mexico City family trip planner: dashboard, day cards, hosts’ city guide, editable budget, shared ideas and seeded itinerary (Postgres on Longhorn, 2 replicas with PDB and node spread, live sync, PWA) |
| website | website | 10 | www.cowlab.org | No | Raw | Public homepage, privacy policy, and terms; the one intentionally ungated remote host (Google OAuth review must fetch it) |
| copyparty | copyparty | 10 | copyparty.cowlab.org | Yes | Raw | File sharing and upload server |
| open-webui | open-webui | 10 | chat.cowlab.org | Yes | Raw | AI chat interface backed by local Strata (default) or DeepSeek via OpenCode Go, with SearXNG web search (no code/write tools); admin chat access/export off, public egress via web-egress |
| web-egress | web-egress | 10 | — | Yes | Raw | Squid forward proxy for Open WebUI/SearXNG ONLY; exits public web through the Vault tailnet exit node and Mullvad; no access log, private destinations denied |
| cloudflared | cloudflared | 10 | — | No | Helm | Cloudflare Zero Trust Tunnel agent |
| argocd-secret | argocd-secret | 10 | — | No | Raw | ArgoCD secret configuration |
| node-exporter | node-exporter | 10 | — | No | Raw | Host thermal and CPU-frequency metrics for the Pi 5 nodes |
| alert-relay | alert-relay | 10 | — | No | Raw | Internal SigNoz alert webhook → Discord message relay for `#homelab-alerts` |
| sandbox-telemetry | sandbox-telemetry | 10 | — | No | Raw | Pull-based sandbox pod/guest metrics and Strata `/metrics` for SigNoz |
| games | games | 10 | NodePorts 30211/udp, 30469/tcp | Yes | Raw | Palworld and Minecraft Java StatefulSets on tainted `games-node`; Minecraft runs Cobblemon Fabric 1.21.1 with pinned Modrinth mods; fresh `local-path-retain` worlds; internal REST/RCON/Query services |
| games-panel | games-panel | 10 | games.cowlab.org (Authentik `games-admins`) | No | Raw | Admin-only panel for game status, logs/metrics, lifecycle and EC2 proxy control |

## Temporarily paused services

These services remain enabled in `manifests/cluster/kustomization.yaml` so their ArgoCD
Application, Namespace, storage and data stay intact, but their Deployments are set to
`replicas: 0` and their `httproute.yaml` is commented out in the service kustomization
(no public route and no Homepage tile). To restore one, set its Deployment back to
`replicas: 1`, uncomment `httproute.yaml`, and re-render `manifests/dist/` with
`./scripts/render/render-dist.sh`.

Do **not** comment a service out of `manifests/cluster/kustomization.yaml` to pause it.
`scripts/render/generate-apps.sh` removes the service's ArgoCD Application, and its
`resources-finalizer` cascade-deletes the namespace and its PersistentVolumeClaims/Volumes.
`Prune=false` only protects against sync-time pruning, not Application deletion.

| Service | Namespace | Paused | Notes |
|---------|-----------|--------|-------|
| lidarr | lidarr | 2026-12-29 | Music management and download automation; data and config retained |
| sportarr | sportarr | 2026-12-29 | Sports event collection manager; data and config retained |
| calibre-web | calibre | 2026-12-29 | eBook library management and reader; data and config retained |
| youtube-proxy | youtube-proxy | 2026-12-29 | Materialious YouTube frontend; data, secret and config retained |

## Production tier

Production workloads carry `cowlab.org/tier: production` and must have at least
two replicas on separate nodes, a `PodDisruptionBudget` with `minAvailable: 1`,
and coverage from the SigNoz production availability alert. See
[`docs/reference/production-tier.md`](production-tier.md) for the standard,
the current labelled set, and the stateful/off-cluster blockers.

Currently labelled: `home-remote/home-remote`, `external-proxy/external-proxy`,
and `mexico/mexico`. The remaining remote-page apps (`seerr`, `open-webui`,
`copyparty`), the Authentik outpost (standalone session store is per-pod), and
the Authentik server/worker/postgres are production-intended but blocked on
storage, secret, session-store, database, or memory prerequisites.

## Disabled Services

These services are commented out in `manifests/cluster/kustomization.yaml`:

| Service | Description |
|---------|-------------|
| vaultwarden | Password manager (runs outside cluster) |
| dapr | Distributed Application Runtime |
