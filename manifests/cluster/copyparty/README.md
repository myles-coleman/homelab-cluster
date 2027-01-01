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

## Simplified UI

By default every folder view is redirected by `/theme/simple.js` (the
`js-browser` hook) to copyparty's built-in **basic browser** (`?b=u`): a plain
HTML table with a parent-folder link, file names, sizes, dates, and a
file-picker upload form on folders where the user can write. It has no
previews, search, tags, player, or folder creation.

- Append `?fullui` to any URL to keep the **full browser** for that visit
  (folder creation, search, previews, and the chunked up2k uploader).
- The basic uploader is one non-resumable POST, so files over Cloudflare's
  96 MiB request cap need `?fullui`, `u2c.py`, or WebDAV/rclone instead.
- Remove `js-browser` from `copyparty-config` to make the full browser the
  default again; `theme.css` only styles the full browser and is ignored by the
  basic browser.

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
