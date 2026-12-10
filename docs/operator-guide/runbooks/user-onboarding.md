# User onboarding (Authentik → Open WebUI)

What happens when a household member signs in with Google for the first time,
how to give them access, and why that is still a deliberate per-user step.

Run `scripts/ops/onboard-user.sh <username-or-email>` to do the whole thing. The
sections below explain the model, the manual checks, and the failure modes.

## How access works

Two independent systems are involved, and only the first one is an allowlist.

1. **Authentik** owns identity and the gate. The Google source enrolls any
   Google account that completes the flow — that is by design, and it is why
   `create_users_group` is deliberately **not** set in
   `manifests/cluster/authentik/configmap.yaml`. Membership of the `homelab`
   group is the opt-in allowlist: the forward-auth outpost admits a user to a
   gated host only when they are in a group the application is bound to.
   Until an admin adds the user to `homelab`, they can authenticate to Authentik
   and reach nothing else.

2. **Open WebUI** owns the chat application. It does not have its own login:
   the forward-auth gate returns `X-Authentik-Email` / `X-Authentik-Name`, and
   Open WebUI signs the user in from those headers on first request
   (`WEBUI_AUTH_TRUSTED_EMAIL_HEADER` in
   `manifests/cluster/open-webui/deployment.yaml`). The account is created with
   role `user`, so once the user is in `homelab`, chat works with no second
   approval.

The username is not the display name. A user named "Tayari Coleman" enrolled
as `Tmoney`; always resolve the account before acting. Pass the email to the
script when unsure.

## Onboard one user

1. Resolve the account. Google enrollment decides the username, so search both
   fields:

   ```bash
   kubectl -n authentik exec deploy/authentik-server -- ak shell -c "
   from authentik.core.models import User
   for u in User.objects.filter(email__icontains='tayari').order_by('-date_joined'):
       print(u.username, u.email, u.name, list(u.groups.values_list('name', flat=True)))
   "
   ```

2. Run the script:

   ```bash
   scripts/ops/onboard-user.sh tayaricoleman22@gmail.com
   ```

   It adds the user to `homelab` in Authentik (idempotent), and if an Open
   WebUI account already exists with a role other than `user` or `admin`, sets
   it to `user`. It never demotes an admin. A missing Open WebUI account is not
   an error: the account is created on their first sign-in, already as `user`.

3. Tell the user to open <https://chat.cowlab.org>. If they still see
   "Account Activation Pending", have them hard-reload: the overlay is rendered
   from the user object fetched when the page loads, so a stale tab keeps
   showing it after the role changes.

## Verify

Authentik membership:

```bash
kubectl -n authentik exec deploy/authentik-server -- ak shell -c "
from authentik.core.models import Group
g = Group.objects.get(name='homelab')
print(list(g.users.values_list('username', 'email')))
"
```

Open WebUI role:

```bash
kubectl -n open-webui exec deploy/open-webui -- python -c "
import sqlite3
con = sqlite3.connect('/app/backend/data/webui.db')
for row in con.execute('select email, role, last_active_at from user order by created_at'):
    print(row)
"
```

Activity, in SigNoz (Logs explorer). The outpost logs one line per gated
request with the Authentik username:

- `k8s.namespace.name = authentik` and body contains `outpost.goauthentik.io/auth/traefik` — the `user` field is the username.
- `k8s.namespace.name = open-webui` — the user's email appears when the account is created or re-authenticated, and the request paths show what the app loaded.

## Revoke

```bash
scripts/ops/onboard-user.sh tayaricoleman22@gmail.com --revoke
```

This removes the user from `homelab` (so the forward-auth gate refuses new
requests) and sets the Open WebUI role back to `pending`, unless the account is
an admin. An already-issued Authentik session is not revoked; if the next
request still succeeds, have the user sign out of Authentik or wait for the
session to expire.

## Why a new user can land in `pending`

Open WebUI's environment variables only **seed** defaults at boot. The live
value is read per request from the SQLite `config` table, and a stored row wins
over the environment. A stale `ui.default_user_role = "pending"` row was found
and removed in December 2026; it had overridden the manifest's
`DEFAULT_USER_ROLE=user`, so every new account was created pending and needed an
admin. With the row gone, `ui.default_user_role` falls back to the boot default
`user` — no per-user approval.

If new users are pending again, check for the row before changing anything:

```bash
kubectl -n open-webui exec deploy/open-webui -- python -c "
import sqlite3
con = sqlite3.connect('/app/backend/data/webui.db')
print(list(con.execute(\"select key, value from config where key='ui.default_user_role'\")))
"
```

- No row: the boot default applies (`user`). Good.
- A row with `"pending"`: something wrote it (an admin in Settings, or a restored
  volume). Delete it, or set it to `"user"`:

  ```bash
  kubectl -n open-webui exec deploy/open-webui -- python -c "
  import sqlite3
  con = sqlite3.connect('/app/backend/data/webui.db', timeout=10)
  con.execute(\"delete from config where key='ui.default_user_role'\")
  con.commit()
  "
  ```

  No restart is needed: `Config.get` reads the table on every request and falls
  back to the env default when the row is absent.

Editing `deployment.yaml` alone does **not** fix an existing volume. The env var
is a seed; it cannot out-vote a stored row. That is why this is a runbook step
and not a manifest change.

## The app loads but there are no models

Model access in Open WebUI is a separate table from the user role. A model is
visible to everyone only when it has a read grant for principal `*`:

```bash
kubectl -n open-webui exec deploy/open-webui -- python -c "
import sqlite3
con = sqlite3.connect('/app/backend/data/webui.db')
for row in con.execute('select resource_type, resource_id, principal_type, principal_id, permission from access_grant'):
    print(row)
"
```

The Strata model (`orcarouter-qwen3.8-flash-next-uncensored-iq3_xxs`) carries a
`user` / `*` / `read` grant, so a new `user` sees it without further work. If a
newly added model is missing from the picker, check that it has a grant rather
than changing the user's role.

## Why this is not fully automated

Adding every Google enrollee to `homelab` would make the source an open door:
any Gmail address could enroll and reach every application bound to the group.
The blueprint comment in `manifests/cluster/authentik/configmap.yaml` says this
explicitly. The automation therefore stops at "one command per approved
person"; the approval itself is the security boundary and stays human.
