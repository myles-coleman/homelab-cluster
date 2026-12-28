# Sandbox OpenCode Go Hosted Model Key

Operator runbook for the opt-in `opencode-go/deepseek-v4.1-flash` model in the
OpenCode sandbox (spec 35 FR-35..FR-41). Strata remains the default model; this
key is used only when the operator selects the hosted model for a session.

## Create the dedicated key

1. In the OpenCode Go console, create a **dedicated** API key with a spend cap.
   Do not reuse the operator's personal key.
2. In Vaultwarden, create a new secure note whose body is **exactly** the key:
   no label, no blank line, no trailing newline. Record the note UUID.
3. Replace `REPLACE_WITH_OPENCODE_GO_VAULTWARDEN_NOTE_UUID` in
   `manifests/cluster/agent-sandbox/external-secret.yaml` with that UUID and merge the
   reviewed change. Do this before the sandbox pod rolls: ESO syncs the whole
   `opencode-sandbox-secrets` secret, so a missing note breaks the server password and
   Strata key too.

## Roll and verify

```bash
kubectl -n agent-sandbox annotate externalsecret opencode-sandbox-secrets \
  force-sync="$(date +%s)" --overwrite
kubectl -n agent-sandbox get externalsecret opencode-sandbox-secrets \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}{"\n"}'
```

Expect `True`. Confirm the pod has the env variable name without printing the value,
then delete and let the controller recreate the pod (the Agent Sandbox controller does
not replace an existing pod on a template/env change):

```bash
kubectl -n agent-sandbox get pod -l app=opencode-sandbox \
  -o jsonpath='{range .items[0].spec.containers[0].env[*]}{.name}{"\n"}{end}' | grep OPENCODE_API_KEY
kubectl -n agent-sandbox delete pod -l app=opencode-sandbox
kubectl -n agent-sandbox rollout status sandbox/opencode --timeout=120s
```

Run the live spike from inside the sandbox pod (`kubectl -n agent-sandbox get pod -l
app=opencode-sandbox`) before treating the config as deployed. Verify `HTTPS_PROXY` with
`dnsPolicy: None` resolves the declared offline provider/model
(`OPENCODE_DISABLE_MODELS_FETCH=1`) and completes a request visible in squid's access log
as `CONNECT opencode.ai:443`. Record the exact base URL and proof in the vault. If the
spike fails, stop the rollout and record the chosen fallback (in-cluster credential
gateway or explicit `hostAlias`) before proceeding.

## Positive and negative egress checks

```bash
kubectl -n agent-sandbox exec <pod> -- sh -c \
  'curl -sS --max-time 10 -x "$HTTPS_PROXY" -o /dev/null -w "%{http_code}\n" https://opencode.ai/'
kubectl -n agent-sandbox exec <pod> -- sh -c \
  'curl -sS --max-time 10 -x "$HTTPS_PROXY" -o /dev/null -w "%{http_code}\n" https://github.com/ || true'
kubectl -n squid logs deploy/squid --tail=50 | grep -E 'CONNECT|opencode|github'
```

Only the `opencode.ai` request should succeed; every other host must be denied and logged.

## Rotation

1. Create a replacement spend-limited key in the OpenCode Go console.
2. Update the existing Vaultwarden note with the new key (exact body only).
3. Annotate the ExternalSecret `force-sync`, confirm `Ready=True`, and compare a hash of
   the mounted secret without printing the value.
4. Delete/recreate the sandbox pod so the new env value loads.
5. Verify a real DeepSeek request appears in squid's access log as
   `CONNECT opencode.ai:443`.
6. Revoke the old key in the OpenCode Go console only after the new key works.

## Accepted residual risks

- **Model data flow:** selecting DeepSeek sends workspace and prompt content to
  `opencode.ai`; the workspace also contains private repositories.
- **Key readable by the agent:** `OPENCODE_API_KEY` is an environment variable in the
  agent container; a prompt-injected agent can read it. A credential-injecting gateway is
  the documented later upgrade.
- **Standing egress channel:** once `opencode.ai` is allowlisted in squid, anything in the
  sandbox can reach arbitrary paths/methods on that host even while Strata is selected.
  Squid cannot restrict path or method; this is an explicitly accepted egress change.
- **No decryption:** squid keeps `ssl_bump peek step1` and `ssl_bump splice all`; TLS is
  not intercepted.
