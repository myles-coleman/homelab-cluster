# Sandbox dictation and local Whisper transcription

How the OpenCode Web composer on a phone sends recorded audio to the local
`transcript-tool` Whisper service on `bee-gpu-server`, and how to verify and
recover the path. The transcriber stays tailnet-only; the sandbox gets one
narrow egress allowance to `100.127.170.8:443` and no general internet.

## Topology

```text
phone browser (OpenCode Web)
  └─ GUI plugin `whisper-dictation`, capability ["microphone"]
       └─ POST /api/experimental/generate/transcription (JSON base64 audio)
            └─ OpenCode server provider `whisper-local`
                 └─ HTTPS POST https://bee-gpu-server.tail6d2e9b.ts.net/v1/audio/transcriptions
                      └─ TLS terminated by tailscale serve → 127.0.0.1:8090 transcript-tool
                           └─ ffmpeg 16 kHz mono → whisper.cpp (single GPU worker)
```

- `manifests/cluster/agent-sandbox/sandbox.yaml` maps
  `bee-gpu-server.tail6d2e9b.ts.net` to `100.127.170.8` via `hostAliases`
  (the pod has no DNS) and lists the hostname in `NO_PROXY` so the HTTPS
  request bypasses squid.
- `manifests/cluster/agent-sandbox/networkpolicy.yaml` allows TCP/443 to
  `100.127.170.8/32` in addition to the existing Strata port `8080`. No public
  ingress is added; `transcript-tool` is still reached only over the tailnet.
- `manifests/cluster/agent-sandbox/configmap.yaml` defines the transcription
  provider/model (`type: "transcription"`,
  `@opencode/ai/protocols/openai-transcription`) and mounts the read-only GUI
  plugin under `~/.config/opencode/plugins/whisper-dictation/`. No secret is
  required: the endpoint is tailnet-only and `transcript-tool` has no bearer
  token configured.
- The plugin requests only `capabilities = ["microphone"]` and uses
  `Server.RequestAsync` to call the active server's transcription endpoint;
  it does not change model selection, so it works with Strata and DeepSeek.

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

Confirm the negative egress case: a request from the pod to an arbitrary public
host through squid still fails, and the new NetworkPolicy rule is only
`100.127.170.8/32:443`.

## Phone-side manual verification

1. Open `https://sandbox.cowlab.org` in the phone browser and complete Authentik
   plus OpenCode Basic auth.
2. Open **Settings → Extensions → Plugins** and confirm `whisper-dictation` is
   listed; approve the microphone capability/trust prompt when it first runs
   (approval is bound to the plugin file SHA-256).
3. In a session composer (with either Strata or `opencode-go/deepseek-v4.1-flash`
   selected), tap the Whisper mic pill, allow browser microphone access, speak,
   then stop recording. The pill shows recording/transcribing/error state and
   inserts the transcript at the caret without replacing existing text.
4. Deny microphone permission once and confirm a visible error state rather than
   a stuck recording pill; cancel a recording and confirm nothing is inserted;
   confirm an empty response inserts nothing.

## Rollback

Revert the `homelab-cluster` change and let ArgoCD reconcile. The old
`opencode-sandbox` image remains runnable and the transcriber host service is
unchanged. To remove only the UI, disable `whisper-dictation` in the config or
delete its ConfigMap volume; the provider config is inert without the plugin.
