# Game Panel Credentials Runbook

How the game panel and game servers obtain, rotate and revoke secrets. All
values live in Vaultwarden and reach the cluster through External Secrets
Operator; nothing is committed to Git or baked into images.

## Vaultwarden items and fields

Create secure-note items with these custom fields (field names, never values):

| Item (purpose) | Fields | Used by |
| --- | --- | --- |
| Palworld credentials | `admin-password`, `server-password` | `games/palworld-secrets` (game) and `games-panel/games-panel-secrets` (`palworld-admin-password`) |
| Minecraft credentials | `rcon-password` | `games/minecraft-secrets` (game) and `games-panel` (`minecraft-rcon-password`) |
| Authentik games provider | `issuer`, `client-id`, `client-secret` | `games-panel` (`AUTHENTIK_*`) |
| SigNoz viewer key | `api-key` | `games-panel` (`SIGNOZ_API_KEY`) |
| EC2 proxy control | `access-key-id`, `secret-access-key` | `games-panel` (`AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`) |

The Vaultwarden items are named `Game Panel - Palworld credentials`, `Game Panel - Minecraft credentials`, `Game Panel - Authentik provider`, `Game Panel - SigNoz viewer` and `Game Panel - EC2 proxy control`; their item UUIDs are recorded in `manifests/cluster/games/external-secrets.yaml` and `manifests/cluster/games-panel/external-secret.yaml`. Record only UUIDs, item names and field names in proofs — never secret values.

## Bootstrap

1. Apply `homelab-terraform/modules/authentik` so the `games-admins` group and
   `games` application/provider exist. Read the provider credentials:

   ```bash
   cd modules/authentik
   DISCORD_WEBHOOK_URL='https://discord.com/api/webhooks/1/placeholder' \
   TF_VAR_authentik_token='placeholder' \
   terragrunt output -json games_panel_authentik_credentials
   ```

   Copy `client_id` and `issuer` from the output and the provider
   `client_secret` from the Authentik provider UI (`Game Panel` / slug `games`)
   into the Authentik item in Vaultwarden (never paste them into a shell history
   or proof artifact). `tofu output` does not work at the repo root because the
   unit state is managed by Terragrunt in S3.
2. Create the dedicated SigNoz service-account API key (viewer role, not the
   exporter/admin key), put it in the SigNoz viewer item, and rotate it on the
   same cadence as the dashboard key.
3. Create the EC2 IAM access key for the `game-panel-ec2-control` user in
   `game-proxies/panel-access` (the access key itself is created manually in
   AWS, never in Terraform). Put it in the EC2 proxy control item.
4. Create the Palworld and Minecraft credential items (use the same passwords in
   both the game item and the panel item/fields where shared).
5. Replace placeholder UUIDs in both ExternalSecret manifests, open a PR, and
   verify `kubectl -n games get externalsecret` and `kubectl -n games-panel get
   externalsecret` show `SecretSynced`.

## Rotation

- **Authentik provider secret:** in Sensitive Terraform output form, rotate or
  regenerate the provider secret as supported by the Authentik provider, update
  the Vaultwarden item, wait for ESO refresh (or restart the panel), then test
  the admin login and `/readyz`. Keep the old value until the new login works.
- **SigNoz viewer key:** create a new service-account key, update the
  Vaultwarden item, wait for sync, confirm history/metrics load, then revoke the
  old key. The `game_panel_signoz_credential_error` alert fires on a failing key.
- **EC2 IAM key:** create a second access key for `game-panel-ec2-control`,
  update the Vaultwarden item, wait for sync, confirm proxy describe/start/stop
  works, then deactivate and delete the old key.
- **Game passwords:** update the Vaultwarden item(s), wait for sync, then
  restart the affected game and panel pod (Palworld reads the password at
  startup; Minecraft RCON reads it at startup).

## Revocation and rollback

- Revoke any exposed key immediately (SigNoz key, EC2 key, Authentik secret) and
  update the Vaultwarden item; the panel fails closed on invalid credentials.
- If the EC2 key is compromised, disable it in IAM; the IAM policy is scoped to
  DescribeInstances plus Start/Stop on the single `game-reverse-proxy` instance.
- Roll back a bad credential change by restoring the previous Vaultwarden value
  and waiting for the next ESO refresh.

## Future path

Replace the static EC2 IAM key with IAM Roles Anywhere (or another short-lived
credential source) in a later change; the panel's EC2 interface already isolates
the credential source.
