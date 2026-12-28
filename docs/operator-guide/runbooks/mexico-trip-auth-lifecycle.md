# Mexico Trip Auth Lifecycle and Companion Onboarding

Operator runbook for `mexico.cowlab.org` access (spec 15).

## Access model and honest timing bounds

- **Gate:** Traefik forward-auth to Authentik; the application is bound only to the fixed
  `mexico-trip` group. There is no `any_authenticated` or open-enrollment access and no app login
  screen or app-issued cookie.
- **Identity check:** the app reads `X-authentik-name`, `X-authentik-email`, `X-authentik-uid`,
  and `X-authentik-jwt`. Authentik proxy providers have no `signing_key` and `/jwks/` is empty;
  the outpost JWT is HS256 signed with the provider `client_secret`. The app verifies that
  signature, issuer, audience/client id, and expiry and rejects missing/invalid identity with
  401/403. (RS/ES JWKS verification remains supported as a fallback.)
- **Secret flow:** the provider `client_secret` is stored in Vaultwarden item
  `Mexico Trip - Authentik provider` UUID `08bc1713-5f6b-43df-8cd9-c2831e6b8784` (fields
  `issuer`, `client-id`, `client-secret`) and synced to the `mexico-secrets` ExternalSecret as
  `AUTHENTIK_ISSUER`, `AUTHENTIK_CLIENT_ID`, and `AUTHENTIK_CLIENT_SECRET`. Never commit the
  values. Rotate by updating Vaultwarden, waiting for ESO refresh, and restarting the `mexico`
  Deployment; keep the old value until login succeeds.
- **WebSocket cap:** every WebSocket connection is closed after 15 minutes
  (`WS_MAX_AGE_MS=900000`), forcing re-authentication through Traefik forward-auth on reconnect.
  This cap does **not** make the underlying Authentik session shorter.
- **Session/token bound:** the existing proxy provider has
  `access_token_validity = 8h` in `homelab-terraform`. Removing a user from `mexico-trip` stops
  new forward-auth admissions immediately, but an already-issued browser/Authentik session can
  continue until that session/token validity (up to ~8 hours) or until an operator revokes the
  user's sessions in Authentik. Treat this as the security bound; do not claim instant removal.

## Group membership ownership

- The `mexico-trip` group and `mexico` application are declared in
  `homelab-terraform/modules/authentik/terragrunt.hcl`.
- Memberships are managed **manually in the Authentik UI** so companion accounts stay out of the
  public repository. `authentik_group.users` is optional+computed; the Terraform state does not
  own UI-added members.
- **Warning:** if the Terraform group resource is destroyed and recreated, all UI-added members
  are lost. Re-add companions after any recreate; do not `terragrunt destroy` the Authentik unit
  casually.

## Live auth-removal / expiry test procedure

Run after the first deployment and record the observed timing below.

1. Create or use a test companion in the `mexico-trip` group; sign in at
   <https://mexico.cowlab.org> in a private browser window and confirm the itinerary loads.
2. Remove that user from `mexico-trip` in the Authentik UI.
3. From a fresh browser context (no existing session), request `https://mexico.cowlab.org` and
   confirm Authentik refuses/forbids access (the outpost should not admit a new session).
4. In the existing signed-in browser, wait for or trigger the next request/WebSocket reconnect
   (at most 15 minutes) and record whether access continues until the 8-hour proxy token/session
   validity. Use an operator session revocation in Authentik to confirm immediate blocking.
5. Record the exact behavior and timing honestly; do not shorten the documented 8-hour bound
   unless the provider config is changed and re-verified.

## Companion onboarding

1. Confirm each companion has an Authentik account (operator creates/enrolls them; there is no
   public signup for this app).
2. Add them to the `mexico-trip` group in the Authentik UI. Membership in `homelab` is not enough
   and grants nothing for this app.
3. Share the URL <https://mexico.cowlab.org> and ask iPhone users to use Share → **Add to Home
   Screen** before travelling, so offline storage is in the home-screen app container rather than
   a tab that Safari may evict after inactivity.
4. Ask them to open the installed app once while online so the service worker and IndexedDB mirror
   populate before any offline use.
5. Remind companions: public-safe stay fields only (no exact address, door/access codes,
   confirmation numbers, or guest personal data).

## After-trip lifecycle

- Keep the `mexico` namespace running at least through trip end and the backup retention window
  (`mexico-backup-job` retains 90 days).
- Export backups with the in-app `Download .ics` and `Export JSON` buttons before retiring or
  deleting anything; those are private trip data and must not be posted publicly.
- After the retention window the operator decides whether to retire the namespace (argocd prune,
  then archive/delete PVC/backs per the restore runbook) or keep it as a memories archive. Update
  this runbook with the decision.

## Live test record

| Date | Operator | Test performed | Observed removal/expiry bound | Notes |
| --- | --- | --- | --- | --- |
| _pending first deployment_ | — | Auth-removal/session-expiry live test | — | Application token-expiry and re-login-gate behavior is covered by automated tests; complete after deployment. |
