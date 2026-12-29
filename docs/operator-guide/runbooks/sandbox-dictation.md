# Sandbox dictation and local Whisper transcription

How the OpenCode Web composer on a phone or computer sends recorded audio to the
local `transcript-tool` Whisper service on `bee-gpu-server`, and how to verify and
recover the path. The transcriber stays tailnet-only; the sandbox gets one
narrow egress allowance to `100.127.170.8:443` and no general internet.

## Release order (required)

This repository's manifests assume upstream artifacts are built and digest-pinned:

1. `~/transcript-tool` adds `POST /v1/audio/transcriptions`. After it merges,
   wait for its `build-image.yaml` workflow, then pin the new digest in
   `~/nixos` `hosts/bee-gpu-server/modules/transcriber.nix` and deploy
   `bee-gpu-server` (auto-deploys on merge to `main`).
2. `~/nixos` bumps `images/opencode-sandbox/Dockerfile` to OpenCode 2.6.7.
   After it merges, wait for `build-images.yaml` and pin the new digest in
   `manifests/cluster/agent-sandbox/sandbox.yaml`. Recreate the Sandbox Pod
   (delete it and let the controller recreate it) when the plugin ConfigMap or
   sandbox template changes, because the controller does not replace an existing
   Pod on template/config changes.
3. Merge the `homelab-cluster` change and let ArgoCD sync. The static dictation
   page is a separate Deployment in `agent-sandbox`, so it rolls on its own; the
   sandbox Pod still needs the delete-recreate step after a plugin change.

## Why web dictation uses a page instead of plugin microphone capture

OpenCode 2.6.7's plugin `Audio.StartCaptureAsync` is desktop-only: on `wasm32`
(the browser/Web build) it completes with `null` (see
`packages/desktop/crates/opencode-plugin-runtime/src/audio/microphone.rs`), so a
plugin calling it from a phone or browser gets the plugin's "Microphone
unavailable or permission denied" error before the browser ever prompts for
microphone access. There is no DOM or `getUserMedia` bridge in the Rune plugin
runtime on web.

The GUI plugin therefore checks `App.Platform === "web"`:

- **Web (phone and computer browsers):** the composer pill opens the
  authenticated same-origin page `https://sandbox.cowlab.org/dictation/`. That
  static page records with the browser's `MediaRecorder`, posts base64 audio to
  OpenCode's `POST /api/experimental/generate/transcription`, and writes the text
  to `.local/share/opencode/dictation-result.json` via OpenCode's own
  `/api/experimental/fs/write`. The OpenCode tab's plugin polls
  `Workspace.ReadFileAsync` (only while focused) and inserts the text with
  `Composer.InsertText` when the user switches back. The page also shows Copy and
  the transcript for manual paste if the handoff fails.
- **OpenCode Desktop (native):** the existing native path still calls
  `Audio.StartCaptureAsync` and `Server.RequestAsync` POST. `plugin.toml`
  declares `capabilities = ["microphone", "server-write"]`; `server-write` is
  required for the POST to the transcription endpoint.

The page is a separate static nginx Deployment in `agent-sandbox` with no
credentials, no writable mounts, no egress, and ingress only from Traefik. Its
`/dictation` HTTPRoute carries the same Authentik forward-auth middleware as `/`,
so it sits behind the existing sandbox gate. The page makes no direct call to the
tailnet transcriber: OpenCode server remains the only client.

## Topology

```text
phone/computer browser (OpenCode Web, https://sandbox.cowlab.org/)
  ├─ composer pill (GUI plugin `whisper-dictation`)
  │    └─ opens same-origin /dictation/ (Authentik-gated static page)
  │         ├─ MediaRecorder -> POST /api/experimental/generate/transcription
  │         │    └─ OpenCode server provider `whisper-local`
  │         │         └─ HTTPS POST https://bee-gpu-server.tail6d2e9b.ts.net/v1/audio/transcriptions
  │         │              └─ tailscale serve -> 127.0.0.1:8090 transcript-tool
  │         │                   └─ ffmpeg 16 kHz mono -> whisper.cpp (single GPU worker)
  │         └─ POST /api/experimental/fs/write -> ~/.local/share/opencode/dictation-result.json
  └─ plugin polls Workspace.ReadFileAsync -> Composer.InsertText when focused
```

- `manifests/cluster/agent-sandbox/sandbox.yaml` maps
  `bee-gpu-server.tail6d2e9b.ts.net` to `100.127.170.8` via `hostAliases`
  (the pod has no DNS) and lists the hostname in `NO_PROXY` so the HTTPS
  request bypasses squid.
- `manifests/cluster/agent-sandbox/networkpolicy.yaml` allows TCP/443 to
  `100.127.170.8/32` in addition to the existing Strata port `8080`. No public
  ingress is added; `transcript-tool` is still reached only over the tailnet.
  It also admits only Traefik -> port 8080 for `sandbox-dictation`; the page has
  no egress rule and inherits `default-deny`.
- `manifests/cluster/agent-sandbox/configmap.yaml` defines the transcription
  provider/model (`type: "transcription"`,
  `@opencode/ai/protocols/openai-transcription`) and mounts the read-only GUI
  plugin under `~/.config/opencode/plugins/whisper-dictation/`. No secret is
  required: the endpoint is tailnet-only and `transcript-tool` has no bearer
  token configured.
- `manifests/cluster/agent-sandbox/dictation/` holds the static page, its
  nginx config, and its HTTPRoute; `dictation/kustomization.yaml` generates the
  ConfigMap so editing the page rolls the Deployment. The route sends
  `sandbox.cowlab.org/dictation` through the namespace-local `authentik`
  middleware.
- The plugin does not change model selection, so dictation works with both
  Strata and `opencode-go/deepseek-v4.1-flash`.

## Verify from the sandbox pod

```bash
POD="$(kubectl -n agent-sandbox get pod -l app=opencode-sandbox -o name | head -1)"
kubectl -n agent-sandbox exec "$POD" -- curl -fsS --max-time 15 \
  https://bee-gpu-server.tail6d2e9b.ts.net/healthz
kubectl -n agent-sandbox exec "$POD" -- sh -c '
  printf "RIFF....WAVEfmt " > /tmp/test.wav
  curl -fsS --max-time 60 -F file=@/tmp/test.wav -F model=large-v3-turbo \
    https://bee-gpu-server.tail6d2e9b.ts.net/v1/audio/transcriptions
'
```

For a real speech sample, generate a short WAV/WebM on the operator host and
copy it into the pod; expect `{"text":"<local Whisper transcript>"}`.

Server-side OpenCode API check (requires the `OPENCODE_SERVER_PASSWORD` in the
pod, never print it):

```bash
kubectl -n agent-sandbox exec "$POD" -- sh -c '
  curl -fsS -u "opencode:$OPENCODE_SERVER_PASSWORD" \
    -H "content-type: application/json" \
    -d "{\"model\":{\"providerID\":\"whisper-local\",\"id\":\"large-v3-turbo\"},\"audio\":{\"data\":\"<base64-wav>\",\"mime\":\"audio/wav\"}}" \
    http://127.0.0.1:4096/api/experimental/generate/transcription
'
```

Check the static page and its route are rendered/healthy:

```bash
kubectl -n agent-sandbox get deploy,svc sandbox-dictation
kubectl -n agent-sandbox get httproute sandbox-dictation
# After sync, the unauthenticated request should redirect to auth.cowlab.org:
curl -sSI https://sandbox.cowlab.org/dictation/ | head -5
```

Confirm the negative egress case: a request from the pod to an arbitrary public
host through squid still fails, and the new NetworkPolicy rules are only
`100.127.170.8/32:443` for the sandbox and Traefik -> `8080` for the page.

## Phone/computer manual verification

1. Open `https://sandbox.cowlab.org` in the phone or computer browser and
   complete Authentik plus OpenCode Basic auth.
2. Open **Settings → Extensions → Plugins** and confirm `whisper-dictation` is
   listed. The plugin version is `1.1.0` and declares the `microphone` and
   `server-write` capabilities; approve the trust/capability prompt after the
   plugin file changes (approval is bound to the file SHA-256).
3. In a session composer (with either Strata or
   `opencode-go/deepseek-v4.1-flash` selected), tap the **Dictate** pill. On web
   it opens `/dictation/` in a new tab (desktop app uses local microphone capture
   instead).
4. On the dictation page, tap **Record**, allow browser microphone access, speak,
   then tap **Stop & transcribe**. Expect a transcript and status "Transcribed".
   If browser microphone permission was denied, the page shows the error; grant
   microphone permission for `https://sandbox.cowlab.org` and retry.
5. Switch back to the OpenCode tab. The plugin inserts the transcript at the
   caret in the active composer without replacing existing text. If auto-insert
   did not run (for example the tab was closed), use **Copy** on the dictation
   page and paste into the composer.
6. Confirm the transcript is not sent as a new message automatically, and verify
   the page shows "No speech detected" for silence and recovers after denying
   microphone permission once.

## Rollback

Revert the `homelab-cluster` change and let ArgoCD reconcile; recreate the
sandbox pod if the plugin ConfigMap changed. The old `opencode-sandbox` image
remains runnable and the transcriber host service is unchanged. To remove only
the UI, disable `whisper-dictation` in the config or delete its ConfigMap volume;
the provider config is inert without the plugin.
