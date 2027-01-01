# copyparty

Self-hosted file server for moving files between the fleet and peers.

| Item | Value |
|------|-------|
| Host | https://copyparty.cowlab.org |
| Image | `copyparty/ac:1.20.29` pinned by digest (multi-arch) |
| Namespace | `copyparty` |
| Config | `copyparty-config` ConfigMap (`copyparty.conf`) |
| UI stylesheet | `copyparty-ui` ConfigMap, served read-only at `/theme/theme.css` |
| Storage | `copyparty-data` (50Gi Longhorn RWO at `/w`), `copyparty-media` (1Ti NFS at `/w/media`), `copyparty-hists` (1Gi Longhorn RWO at `/cfg/hists`) |

## Authentication and access

Copyparty has no `[accounts]` block. Traefik's Authentik forward-auth gate
authenticates the browser and injects `X-Authentik-Username` /
`X-Authentik-Groups`; copyparty trusts those headers only with `X-Idp-Key`.
Volumes:

- `/` → `/w`: read/write for `@homelab`
- `/media` → `/w/media`: read/write for `@copyparty-admins`
- `/uploads` → `/w/uploads`: read/write for `@homelab`, with the simplified upload UI (see below)
- `/theme` → `/cfg/ui`: read-only stylesheet assets for `@homelab`

## Simplified upload UI

`/uploads` sets copyparty's built-in UI-hiding volflags (`ui_nombar`,
`ui_noacci`, `ui_nosrvi`, `ui_nonav`, `ui_nolbar`, `ui_noctxb`, `ui_norepl`),
which need copyparty >= 1.19.17. Append `?fullui` to a `/uploads` URL to get the
stock browser back for that visit. The stylesheet in `ui-configmap.yaml` is only
cosmetic and remains loaded.

`u2sz` is `64,96` (target,max MiB). Copyparty 1.20 rejects the old
`1,64,96` min/default/max form at startup; 64/96 preserves the previous default
chunking and stays under Cloudflare's 96 MiB request cap.

## CLI and non-browser access

- WebDAV is served on the same port; `rclone` can list, sync, and mount the
  server read/write. The in-instance `/?hc` connect page prints copy-paste
  setup commands.
- `u2c.py` (from `/.cpr/a/u2c.py`) uploads, searches, and one-way syncs with
  resumable chunked uploads; it is the safest option for large files through
  Cloudflare.
- All of these still pass through the Authentik forward-auth gate; there is no
  password path around it in the current config.

## Deployment

ArgoCD applies `manifests/dist/copyparty/` from this directory. Do not
`kubectl apply` or edit generated manifests; edit `manifests/cluster/copyparty/`
and run `task render`.
