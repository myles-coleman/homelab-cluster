# Game Panel Operations Runbook

Operator guide for `games.cowlab.org` and the `games` namespace (spec 14).

## Access and identity

- The panel is admin-only and gated by Authentik forward-auth. Membership is the
  `games-admins` group; the broader `homelab` group is deliberately not enough.
- The panel also verifies the forwarded `X-authentik-jwt` (HS256 with the
  provider client secret, `iss`/`aud`/`exp` and the `games-admins` group). A
  missing or invalid credential fails closed (`/readyz` returns 503 and logs a
  structured `credential_error`).
- `games.cowlab.org` is LAN/tailnet only. Do not add a Cloudflare Tunnel record
  or Access policy for it.

## Normal operation

1. Start a game from the panel. The panel first ensures the shared EC2
   `game-reverse-proxy` is running, then writes desired state and scales the
   game StatefulSet to 1. Only one heavy game can be desired running at a time;
   a conflicting start returns 409 naming the running game.
2. Stop/restart saves first (Palworld REST `/save`, Minecraft RCON `save-all`).
   If the save fails the panel returns `force_required` and does not scale.
   Confirm the warning in the UI only when data loss is acceptable.
3. Stop stops the EC2 proxy only after no game is desired running. The proxy
   toggle is also available directly; stopping it while a game is desired
   running is refused.
4. Save/announce/kick are allowlisted commands; Minecraft RCON uses exact
   command templates and rejects control characters.

## Runtime state and ArgoCD

- Git owns the StatefulSets with `replicas: 0`. The `games` ArgoCD Application
  ignores `/spec/replicas` with `RespectIgnoreDifferences=true`, so self-heal
  does not revert panel scaling.
- Desired state and the last 100 operations live in the ConfigMap
  `games/games-runtime`, outside Git. The panel is its only writer and uses
  resourceVersion checks; conflicts are retried once then surfaced.
- The panel reconciles replicas toward the ConfigMap on startup and
  periodically when no operation is active.
- **Reset to all stopped:** edit `games-runtime` (or delete it) and restart the
  panel; a missing ConfigMap means all games stopped. Never add
  `games-runtime` to `manifests/cluster/`.

## Emergency stop without the panel

If the panel is unavailable, use the runbook operator path (not a permanent
GitOps implementation): scale the StatefulSets to 0 and then stop the EC2
instance. ArgoCD will not revert the replicas because the Application ignores
`/spec/replicas`; once the panel is back it reconciles to the ConfigMap (set
desired stopped first or delete the ConfigMap).

```bash
kubectl -n games scale statefulset palworld --replicas=0
kubectl -n games scale statefulset minecraft --replicas=0
aws ec2 stop-instances --region us-west-1 --instance-ids <instance-id>
```

## Minecraft (Cobblemon) server

The `minecraft` StatefulSet runs Fabric 1.21.1 with the Cobblemon official
modpack plus curated performance, content and QoL addons. Mods are pinned by
Modrinth version ID in `manifests/cluster/games/minecraft.yaml` under
`MODRINTH_PROJECTS` and downloaded by itzg on startup; the matching client
pack is the `.mrpack` kept at `~/modpacks/cobblemon-fabric-1.21.1/` (not in
Git). The whitelist is pinned to `BeeBecomeBigBee` via `WHITELIST` in the same
manifest. The image is pinned to the `itzg/minecraft-server:java21` digest
because Cobblemon 1.8.4 requires Java 21 (the `latest` tag moved to Java 25).
Chipped requires Athena, so `athena` is included in the server
`MODRINTH_PROJECTS` list. `LEVEL=cobblemon` starts a fresh world in its own
directory and leaves the previous vanilla 1.21.11 `world` directory on the
`minecraft` PVC untouched for rollback. The first start after a mod-list change
downloads the pinned jars and can take a few minutes before Query/RCON answer.

## Old host Docker Compose games

The legacy containers on the former game host are retired. Their save/config
directories (`~/palworld-server-docker/palworld`, `~/minecraft-server`) are left
untouched for rollback and are not mounted by the Kubernetes servers. Do not
delete them as part of routine operations.

## Troubleshooting

- `kubectl -n games-panel logs deploy/games-panel` — structured JSON events
  (`game_operation`, `reconcile_scale`, `proxy_toggle`, `credential_error`).
- `kubectl -n games get sts,pods,pvc,svc` — pending/crash/unschedulable state is
  surfaced in the panel and pod conditions.
- `argocd app get games` should be `Synced` during normal scaling.
- Missing SigNoz data: check the panel's SigNoz viewer key and the SigNoz alert
  rules in `homelab-terraform/modules/signoz-alerts`.
