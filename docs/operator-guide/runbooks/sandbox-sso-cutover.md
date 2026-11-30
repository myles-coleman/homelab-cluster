# Sandbox SSO cutover (spec 03, unit 2)

The sandbox route `https://sandbox.cowlab.org` exists and fails closed. It returns
Authentik's outpost error until the provider and application below exist:

```json
{ "Message": "no app for hostname",
  "Host": "sandbox.cowlab.org",
  "Detail": "Check the outpost settings and make sure 'sandbox.cowlab.org' is included." }
```

That error is the signal that everything upstream works — the HTTPRoute is
`Accepted=True`, `ResolvedRefs=True`, the namespace-local `authentik` middleware
is attached, and the ReferenceGrant resolved. Only the Authentik objects are
missing.

Everything here is done in the Authentik admin UI **by design** (spec 03
non-goal 3): these objects are not Terraform. The repository side — the route,
the middleware, and the `authorization` auth-response header — is already merged.

## Preconditions

- ArgoCD shows `agent-sandbox` Synced/Healthy, with both `sandbox` and
  `sandbox-outpost` HTTPRoutes present.
- The Authentik Google source exists and is in the default authentication flow
  (added by spec 07).
- You can read the Vaultwarden item `eb0b4bb6-c5d0-4815-ab0b-d2afe6df6444`
  (the OpenCode HTTP Basic password, `opencode-server-password`).

## Step 1 — rotate the shared password first

The old value was reachable over the tailnet path and has no reason to survive
the cutover.

1. Generate a new random password.
2. Replace the **entire note body** of the Vaultwarden item with the new value —
   no label, no blank line, no trailing newline. ESO's `bitwarden-notes` store
   returns `$.data.notes` verbatim, so anything extra becomes part of the secret
   and shows up later as an OpenCode `401`.
3. Wait for the ESO refresh (`refreshInterval: 1h`) or force one, then restart
   the sandbox so the process picks up the new value:

   ```bash
   kubectl -n agent-sandbox rollout restart sandbox/opencode
   ```

   The Agent Sandbox controller recreates the Pod from the template; the
   workspace PVC is untouched.

4. Verify the secret in the pod matches what you stored:

   ```bash
   kubectl -n agent-sandbox exec deploy/opencode -- sh -c 'printf %s "$OPENCODE_SERVER_PASSWORD" | md5sum'
   ```

   Compare against `printf %s '<value>' | md5sum` on your machine. A mismatch
   means step 2 carried a stray character.

## Step 2 — the group and its attributes

1. Create group **`sandbox-users`**.
2. Add only your own account to it.
3. Add custom attributes to the group:
   - `app_username` = `opencode`
   - `app_password` = the value from step 1

Authorization is the group, not the Google identity: a valid Google account
outside this group must be denied.

## Step 3 — the proxy provider

Create a **Proxy provider** in **forward auth (single application)** mode:

- External host: `https://sandbox.cowlab.org`
- Enable **Send HTTP-Basic Authentication**
- Attribute keys: `app_username` and `app_password`
- Leave the outpost on its default (the shared `authentik-outpost` Service on
  port 9000; the `sandbox-outpost` route already points there)

Traefik copies the resulting `Authorization` header upstream because the
namespace-local `authentik` middleware now lists `authorization` in
`authResponseHeaders`. That is what stops OpenCode prompting a second time.

## Step 4 — the application

1. Create an application bound to the provider from step 3.
2. Bind a policy or group to it so that only `sandbox-users` may use it. Do not
   rely on the flow alone: Authentik's default policy engine lets any
   successfully authenticated user through unless a binding says otherwise.
3. Confirm the application's slug/backchannel matches the provider's external
   host. A hostname mismatch reproduces the `no app for hostname` error.

## Step 5 — verify

```bash
# Unauthenticated: a redirect to the Authentik sign-in, never 200.
curl -sS -o /dev/null -w '%{http_code} %{redirect_url}\n' https://sandbox.cowlab.org/

# Unchanged: OpenCode's own Basic auth still rejects a request that bypasses
# the auth path. Expect 401.
kubectl -n default run --rm curl --image=curlimages/curl --restart=Never -- \
  curl -sS -o /dev/null -w '%{http_code}\n' http://10.43.0.251:4096/
```

Then, in a browser: sign in at `https://sandbox.cowlab.org`, complete the Google
consent screen, and confirm the OpenCode UI loads with **one** prompt (the
dashboard, not a Basic-auth dialog).

Finally, confirm the negative case — a Google account outside `sandbox-users`
must be denied, and Authentik's audit log must show one allowed and one denied
sign-in.

## Rollback

The route is additive; nothing else was removed to make it work.

- **SSO broken, need in now**: revert this repository's unit 1 change (the
  ingress policy peer) and let ArgoCD sync, which restores the previous
  tailnet-only path. Do not hand-patch the NetworkPolicy in the cluster —
  self-heal reverts it.
- **Wrong application bound**: delete the Authentik application; the outpost
  returns to `no app for hostname`, which is the fail-closed state.

## Notes

- Specification: vault, `homelab-cluster/docs/specs/03-spec-sandbox-sso-ingress`.
  It predates the IngressRoute → HTTPRoute cutover, so its unit 1 text is stale;
  the implemented route follows `AGENTS.md`, not that text.
- The middleware exists once per protected namespace and the copies stay
  identical apart from `metadata.namespace` and any `authResponseHeaders` entry
  their own application requires. `authorization` is listed **only** in the
  `agent-sandbox` copy: Traefik strips a listed header from the client request
  before setting the auth server's value, so adding it to a namespace whose app
  accepts a client-supplied `Authorization` header would remove that header.
