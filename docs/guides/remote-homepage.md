# The Remote Homepage

There are two Homepage instances in this cluster, and they are deliberately different pages.

| Instance | Host | Audience | Gate | Tiles |
|---|---|---|---|---|
| `manifests/cluster/homepage` | `portal.cowlab.org` | at home, on the LAN | none | everything this cluster discovers, plus widgets |
| `manifests/cluster/home-remote` | `home.cowlab.org` | anywhere | Authentik forward auth | five plain links, no widgets |

`portal` is a cluster map: it publishes internal hostnames, widget data and service health, and it
is ungated because it is only reachable from the LAN. `home-remote` is a launcher: it lists the
apps that actually work from outside, and it is gated because the internet can reach it.

Do not gate `portal` and do not add widgets to `home-remote`. Both would undo the reason there are
two instances.

The launcher and its apps are intended to be in the cluster's production tier: multiple replicas on
separate nodes, PodDisruptionBudgets, and availability alerts. The current compliant set and the
stateful/off-cluster blockers are tracked in
[`docs/reference/production-tier.md`](../reference/production-tier.md). Adding a tile does not by
itself make the app production-compliant; check that page before promoting one.

## Adding a tile to the remote page

Tiles are ordered media first — Jellyfin, Seerr — then Chat and Copyparty, because a phone is
usually opened for the first two. Descriptions are one short phrase and do not mention sign-in;
`useEqualHeights` on the group keeps the row even when one wraps.

A new tile is four conditions. If any one cannot be met, the app does not belong on this page
(see the documented exception for Mexico Trip below).

1. **The `href` is a public hostname.** It must be `https://<name>.cowlab.org/`. No
   `.svc.cluster.local`, no node IP, no tailnet address, and no bare host without a certificate.
2. **The host has a proxied tunnel CNAME.** Add one `cloudflare_dns_record` in
   `homelab-terraform/modules/cloudflare/records.tf` modelled on `tunnel_home`. The tunnel itself
   has one wildcard ingress rule, so the record is the whole per-host change.
3. **The host has an Authentik application bound to `homelab`.** Add an entry to the
   `applications` map in `homelab-terraform/modules/authentik/terragrunt.hcl` with
   `groups = ["homelab"]`. An application with an empty group list is open to nobody, and an
   application that does not exist at all makes the gate return an error instead of a login.
4. **The tile has no data path.** `config/services.yaml` must carry no `widget`, no `siteMonitor`,
   no `ping`, and no `namespace` or `app` key. A widget is proxied server-side and returns more
   than the tile renders, which would publish data to everyone past the gate; a monitor against a
   forward-auth host only ever sees the login page, and it is an outbound call this pod otherwise
   does not make.

Then: edit `manifests/cluster/home-remote/config/services.yaml`, run `./scripts/render/render-dist.sh` and
`task check`, and open a pull request. The config is a generated ConfigMap, so the pods roll by
themselves — there is no manual restart.

### Documented exception: Mexico Trip

`mexico.cowlab.org` was added as a tile-only exception to condition 3, by explicit operator
decision. Its Authentik application is bound only to the `mexico-trip` group, so household members
in `homelab` who are not in `mexico-trip` can see the tile but the app's own forward-auth gate
still denies them. The tile meets conditions 1, 2 and 4 and carries no widget or other data path.
Do not widen `mexico` to `groups = ["homelab"]` to satisfy the checklist retroactively; the narrow
scope is deliberate (see `docs/operator-guide/runbooks/mexico-trip-auth-lifecycle.md`).

## Keeping the theme

Both instances share one theme, and the two `config/custom.css` files must stay byte-identical:

```sh
diff manifests/cluster/homepage/config/custom.css manifests/cluster/home-remote/config/custom.css
```

The theme maps the personal palette onto Homepage's own `--color-50` … `--color-950` ramp, once for
`.dark` and once for `.light`, because Homepage toggles those classes on `<html>`. Two rules follow:

- **Never set `theme:` in `settings.yaml`.** It configures a fixed theme *and disables the
  switcher*, which is the opposite of what the override is for.
- **Ship every file the image expects, including `proxmox.yaml`.** Homepage copies a skeleton into
  `/app/config` for any file it does not find, and that copy runs as the container user. This pod
  runs as a non-root uid against a root-owned `/app/config`, so a missing file is an `EACCES` and
  the app exits 1 with "Failed to initialize required config". A new Homepage release can add a
  skeleton — when it does, add the file here rather than making the config directory writable.
- **The favicon is the cow mark, served locally.** `config/favicon.png` mounts into
  `/app/public/favicon.png` and `settings.yaml` points `favicon:` at it. It is the same file on both
  instances and it is local on purpose: a favicon URL would be the one third-party request the page
  otherwise does not make.
- **Never add a font.** No `@font-face`, no `@import`, no `font-family`. A webfont means vendoring
  binary files into a ConfigMap and a second mount; the type treatment is size, weight and tracking
  on the image's own font.

If a Homepage upgrade renames a variable, the ramp is the only thing to fix — both files, one
commit.

The stylesheet also hides Homepage's refresh control (the circular arrow beside the theme switch).
It clears the per-page dashboard cache and reloads, which is useful to whoever edits YAML and noise
to everyone else — and a config edit now rolls the pods anyway. The selector targets an unlabelled
Tailwind wrapper, so an upgrade that renames those classes simply brings the button back; nothing
else breaks. Because the file is shared, the LAN dashboard loses it too.

## Known follow-up

The tile list and reality can drift: renaming a hostname leaves a stale tile until someone notices.
A CI check that asserts each `href` host still has a tunnel CNAME and an Authentik application is
tracked in [#259](https://github.com/myles-coleman/homelab-cluster/issues/259) rather than built
here, because it needs Cloudflare and Authentik credentials or a hermetic parse of the Terraform
sources. This page's checklist is the interim control.
