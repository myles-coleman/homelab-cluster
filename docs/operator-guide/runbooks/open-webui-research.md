# Open WebUI phone research

Open WebUI at `chat.cowlab.org` is the authenticated, PWA-installable research
surface for phone use: a plain chat backed by the local Strata model (default)
or the hosted DeepSeek V4.1 Flash model through OpenCode Go, with web search
through the self-hosted SearXNG. It has no workspace tools, functions, tool
servers, code interpreter, shell, filesystem writes, git credentials or repo
access; the agent sandbox keeps its closed egress and is not used for web
research.

## What is enabled

- **Web search** (`ENABLE_WEB_SEARCH=True`, `WEB_SEARCH_ENGINE=searxng`) against
  the in-cluster Service
  `http://searxng.searxng.svc.cluster.local/search?q=<query>`.
- **Built-in web tools only**: in Native function-calling mode the model may
  call `search_web` (SearXNG snippets/links) and `fetch_url` (extracts a public
  page). Result count 5, search concurrency 1, page-load concurrency 2, 15 s
  loader timeout, 20,000-character fetched-page cap. New chats start with web
  search on; it can still be toggled per chat.
- **Models** (`OPENAI_API_BASE_URLS`, `OPENAI_API_KEYS`, `OPENAI_API_CONFIGS`):
  - **Index 0 — Strata (default, local)**: `http://100.127.170.8:8080/v1`,
    `qwen3.8-flash-next` on `bee-gpu-server`; chat prompts stay on your hardware.
  - **Index 1 — DeepSeek V4.1 Flash via OpenCode Go (hosted, opt-in)**:
    `https://opencode.ai/zen/go/v1`, model ID pinned to
    `deepseek-v4.1-flash` through `model_ids` (Open WebUI never calls the
    provider's `/models`, so no other hosted model can appear under this key).
    **Selecting DeepSeek sends the conversation and any web-search snippets or
    fetched pages in context to `opencode.ai`/DeepSeek.** Strata remains the
    default; see "DeepSeek key and data flow" below.
  - **Keys**: `open-webui-openai-keys` ExternalSecret templates
    `STRATA_KEY;OPENCODE_KEY` (semicolon-separated, same order as the URLs)
    from Vaultwarden notes `d7fae6eb-9ce4-46f5-a0bf-3585692fe49d` (Strata) and
    `69c92627-426a-4f02-8051-8abbf5fa01ee` (`opencode-go-api-key`, the same
    spend-limited OpenCode Go key the agent sandbox uses).
- Queries do leave the network through SearXNG's upstream engines, and the
  web loader fetches result pages from the public internet, but both paths now
  egress through the Mullvad-backed `web-egress` proxy (see "Privacy boundary"
  below).
- **Admin chat access off**: `ENABLE_ADMIN_CHAT_ACCESS=False` and
  `ENABLE_ADMIN_EXPORT=False` (both required — the all-chats and raw-DB
  download endpoints check `ENABLE_ADMIN_EXPORT`). Admins keep user/settings
  management; other users' chats are hidden in the app. Both are read from the
  environment at startup, not persisted in `webui.db`, so changing the
  Deployment and restarting the pod is enough (no config re-seed). Cluster
  admins with `kubectl`/PVC access can still read the database directly.

## What is disabled

- `ENABLE_PLUGINS=False` — workspace Tools, Functions (filters/actions/pipes),
  OpenAPI/MCP tool servers, Open Terminal and Tether. Read at startup only.
- `ENABLE_CODE_INTERPRETER=False`, `ENABLE_CODE_EXECUTION=False` — no Python
  code tool or Run button.
- `ENABLE_SUBAGENTS=False`, `ENABLE_MEMORIES=False`, `ENABLE_AUTOMATIONS=False`,
  `ENABLE_CALENDAR=False`, `ENABLE_NOTES=False`, `ENABLE_CHANNELS=False`,
  `ENABLE_USER_WEBHOOKS=False`, `ENABLE_COMMUNITY_SHARING=False`.
- `DEFAULT_MODEL_METADATA` applies to every model: Builtin Tools + web search
  capabilities are on, code interpreter/image generation/memory/terminal are
  off, and only `time`, `user_input` and `web_search` built-in tool categories
  stay enabled. `skills` is also false so no `create_skill`/`update_skill_files`
  write tools appear; selected workspace skills are still injected into the
  system prompt (see "Skills (instruction-only)"). All write/code/agent
  categories (`code_interpreter`, `memory`, `chats`, `notes`, `knowledge`,
  `files`, `channels`, `notifications`, `image_generation`, `tasks`,
  `automations`, `calendar`, `subagents`, `skills`) are explicitly false.
- **Non-admin permissions**: web search allowed; code interpreter, image
  generation, memories, automations, calendar, webhooks, Tools workspace and
  Skills workspace denied.

Admins are exempt from per-user permissions. For the admin account the
enforcement is the instance-wide switches above, the disabled plugins master
switch, and `DEFAULT_MODEL_METADATA`. If you later add a workspace tool,
function, server, Open Terminal or another model, review this boundary first.

## Network fence and privacy boundary

- `open-webui` pod egress: DNS to `kube-system`, Strata `100.127.170.8:8080`,
  `searxng` namespace on TCP/8080 (Service port 80 targets container 8080),
  llama.cpp namespace TCP/8080, and the `web-egress` namespace on TCP/3128.
  There is **no direct public egress**; the pod's `HTTP_PROXY`/`HTTPS_PROXY`
  point at `http://web-egress.web-egress.svc.cluster.local:3128`, with
  `NO_PROXY` keeping `searxng.searxng.svc.cluster.local` and Strata
  `100.127.170.8` direct. `WEB_SEARCH_TRUST_ENV=True` makes the safe-web loader
  honor the proxy. This covers page fetches, `fetch_url`, and the hosted
  OpenCode Go model.
- `searxng` is default-deny ingress and egress. Ingress only from the
  `open-webui` namespace (TCP/8080) and `traefik` (the LAN-only
  `searxng.cowlab.org` UI). Egress only DNS to `kube-system` and the
  `web-egress` namespace on TCP/3128; `outgoing.proxies` in the ConfigMap sends
  every upstream engine scrape through the proxy. No direct public egress.
- `web-egress` runs Squid plus the same native Tailscale sidecar/killswitch
  pattern as qBittorrent and Prowlarr (`tag:media-egress`, Vaultwarden
  `tailscale-auth` note `5b6cea36-2a29-4d7c-971d-c3e98f845c08`). Its public egress
  is pod -> tailnet -> `protecli-vault` exit node (`100.112.185.27`) -> Mullvad,
  so the home ISP sees only WireGuard to the Mullvad relay and upstream search
  engines see the Mullvad IP. Only `open-webui` and `searxng` pods may reach
  port 3128 (NetworkPolicy). Squid denies cluster/LAN/link-local/tailnet
  destinations itself (proxied requests skip Open WebUI's connect-time SSRF
  check), allows only TCP 80/443, disables caching, and **disables access
  logging** so query strings and URLs never reach container logs or SigNoz.
- **SigNoz redaction**: the `searxng` namespace is excluded from container-log
  collection (engine warnings quote upstream URLs with `?q=`), and the OTel
  transform processor redacts `q=`/`query=` values in `open-webui` log bodies
  before ClickHouse. SearXNG pod logs (`kubectl -n searxng logs`) can still
  contain a query on engine warnings; treat node/pod logs as sensitive.
- The killswitch init container drops non-root egress to everything except
  loopback, `tailscale0`, and established replies, so if the sidecar dies the
  proxy cannot fall back to the home ISP.

`searxng.cowlab.org` is deliberately **not** tunnelled to the internet (no
Cloudflare CNAME) and SearXNG has no authentication and runs with the limiter
disabled. Keep it that way; do not add a tunnel record or expose it publicly.

## DeepSeek key and data flow

- The Open WebUI deployment consumes the **same Vaultwarden note** as the
  agent sandbox's opt-in `opencode-go/deepseek-v4.1-flash` model:
  `opencode-go-api-key`, note UUID
  `69c92627-426a-4f02-8051-8abbf5fa01ee`. Create/rotate it with a spend cap;
  rotating that one note updates both consumers after ESO's hourly refresh and
  a pod restart (the sandbox pod must also be recreated to pick up its env).
- `open-webui-openai-keys` joins the Strata and OpenCode Go notes into one
  `api-keys` value. If either note body contains a trailing newline the template
  strips it; keep the note body as exactly the key anyway.
- **Protocol headers:** OpenCode Go rejects generic HTTP-library user agents and
  requires a stable `x-opencode-session` header on chat requests (otherwise
  `403`/`400 MissingSessionID`). `OPENAI_API_CONFIGS` index 1 sets
  `User-Agent: open-webui/0.12.3` and
  `x-opencode-session: openwebui-{{CHAT_ID}}` through Open WebUI's per-connection
  custom headers; `{{CHAT_ID}}` is substituted per conversation so routing and
  prompt caching stay stable within a chat.
- **Data flow:** Strata is local; DeepSeek is `opencode.ai`'s hosted gateway.
  Choosing the DeepSeek model sends the prompt and whatever web-search context
  or fetched page text was gathered into that request off-network. It uses
  OpenCode Go plan allowance and is attributed to the shared limited key.
- The tool fence applies to DeepSeek too: `DEFAULT_MODEL_METADATA` is the
  default for every model, so it only gets `search_web`/`fetch_url` plus
  time/ask_user, no code/write/plugin tools. `open-webui` reaches
  `https://opencode.ai` only through the `web-egress` proxy (the same path used
  for web page fetching), exiting via the Vault's Mullvad tunnel.

## Skills (instruction-only)

Two curated skills ship in this repo for import into Open WebUI:

- `manifests/cluster/open-webui/skills/research/SKILL.md` — chat-adapted
  primary-source research: `search_web` + `fetch_url`, cite each claim, answer
  in chat, no shell/vault/background agents.
- `manifests/cluster/open-webui/skills/grilling/SKILL.md` — pure conversation
  design-tree interview, adapted to look up public facts with web search rather
  than spawning sub-agents.

The model's Skills built-in category stays **off** (`builtinTools.skills:false`
in `DEFAULT_MODEL_METADATA`). That is deliberate: enabling the category would
also expose `create_skill` to admins and `update_skill_files` for selected
workspace skills, i.e. write tools, and the automatic skill list/view tools.
Instead Open WebUI's injection path is used: a selected skill is appended to the
system prompt when the model's skill tools are off. There is no automatic skill
list; the user picks skills per chat.

### Import (admin, one-time per skill or after edits)

Open <https://chat.cowlab.org> as an admin, go to **Workspace > Skills**, and
choose **Import folder** with the checked-out
`homelab-cluster/manifests/cluster/open-webui/skills` directory (or import each
`research/` and `grilling/` folder separately). Preview should show skill name
`research` and `grilling`; create them. Files in Git are the source of truth;
re-import/replace a skill after editing its `SKILL.md`. Scripts are never
executed by Open WebUI; these skills have no scripts.

### Use from the phone

In a chat, open the **+** menu → **Skills** and switch on `research` or
`grilling`, or type `$research` / `$grilling` in the composer. The selected
skill's instructions load into that chat's system prompt for the next answers.
Skills are private to the admin by default; to let a household member use one,
share it with read access (their workspace creation permission stays off, so
only the admin authors/imports). Binding a skill to a model is not required.

## Why a re-seed is required

Every setting above is a `ConfigVar`: Open WebUI writes it to the `config` table
of `/app/backend/data/webui.db` on first start and reads the database after
that. Editing the Deployment's environment alone changes nothing on the existing
volume. Deleting only the affected rows and restarting lets the new environment
re-seed them; all other rows (`ui.*` signup/branding, chats, users) are
untouched. The provider rows (`openai.api_base_urls`, `openai.api_keys`,
`openai.api_configs`) are included because the existing volume currently has
only the single Strata connection; re-seeding adds index 1 and the pinned
DeepSeek model list.

## Preconditions

- The PR is merged and ArgoCD has synced the `open-webui` and `searxng`
  Applications.
- The pod is Running with the new environment:
  `kubectl -n open-webui get deploy open-webui -o jsonpath='{range .spec.template.spec.containers[0].env[*]}{.name}={.value}{"\n"}{end}' | grep -E 'ENABLE_WEB_SEARCH|SEARXNG_QUERY_URL|OPENAI_API_BASE_URLS|OPENAI_API_CONFIGS|ENABLE_PLUGINS'`
- The combined key Secret synced from **both** Vaultwarden notes before you
  delete `openai.api_keys` (a missing second note would make both providers
  fail after re-seed). Check Ready and value count/lengths only, never print
  the values:

  ```bash
  kubectl -n open-webui get externalsecret open-webui-openai-keys \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}{"\n"}'
  kubectl -n open-webui get secret open-webui-openai-keys \
    -o jsonpath='{.data.api-keys}' | base64 -d | tr ';' '\n' | \
    awk '{print NR": chars="length($0)}'
  ```

  Expected: `True`, two lines, both non-zero (line 1 Strata, line 2 OpenCode Go).
- You can `exec` into the pod (LAN or tailnet `kubectl` access).

## Procedure

### 1. Record the "before" state (read-only)

```bash
kubectl -n open-webui exec deploy/open-webui -- python3 -c '
import json, sqlite3
db = sqlite3.connect("/app/backend/data/webui.db")
keys = (
    "web.search.enable", "web.search.engine", "web.search.searxng_query_url",
    "models.default_metadata", "code_interpreter.enable",
    "code_execution.enable", "memories.enable", "user.permissions",
    "openai.api_base_urls", "openai.api_configs", "ui.enable_signup",
)
for k in keys:
    row = db.execute("select value from config where key = ?", (k,)).fetchone()
    print(k, "=>", row[0] if row else "(unset)")
row = db.execute("select value from config where key = ?", ("openai.api_keys",)).fetchone()
print("openai.api_keys entries =>", len(json.loads(row[0])) if row else "(unset)")
'
```

Expected before: web search disabled/empty, `models.default_metadata` `{}`,
`code_interpreter.enable`/`code_execution.enable`/`memories.enable` true,
`openai.api_base_urls` contains only the Strata URL, `openai.api_keys` entries
`1`, and `ui.enable_signup` `false`.

### 2. Back up the database (SQLite backup API, not `cp`)

```bash
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
kubectl -n open-webui exec deploy/open-webui -- python3 -c "
import sqlite3
stamp = '${STAMP}'
src = sqlite3.connect('/app/backend/data/webui.db')
dst = sqlite3.connect(f'/app/backend/data/webui.db.bak-{stamp}')
with dst:
    src.backup(dst)
dst.close(); src.close()
print('backup written:', f'/app/backend/data/webui.db.bak-{stamp}')
"
kubectl -n open-webui exec deploy/open-webui -- ls -l /app/backend/data/webui.db.bak-*
```

Open the copy and confirm it has the config rows before continuing; stop if it
does not.

### 3. Delete only the affected config rows

`user.permissions` is one JSON row. Deleting it re-seeds the global defaults
from the Deployment's environment; group overrides and per-user grants live in
other tables and are untouched. If you customised unrelated default
permissions, merge them back in the UI afterwards. `models.default_metadata`
is the same kind of single row: deleting it re-seeds the reviewable defaults
above, so if your "before" output shows custom model metadata you want to keep,
merge it back in after step 5.

```bash
kubectl -n open-webui exec deploy/open-webui -- python3 -c '
import sqlite3
keys = (
    "web.search.enable",
    "web.search.engine",
    "web.search.searxng_query_url",
    "web.search.searxng_language",
    "web.search.result_count",
    "web.search.concurrent_requests",
    "web.loader.engine",
    "web.loader.concurrent_requests",
    "web.loader.timeout",
    "web.fetch.max_content_length",
    "models.default_metadata",
    "code_interpreter.enable",
    "code_execution.enable",
    "memories.enable",
    "automations.enable",
    "calendar.enable",
    "notes.enable",
    "ui.enable_community_sharing",
    "openai.api_base_urls",
    "openai.api_keys",
    "openai.api_configs",
    "user.permissions",
)
db = sqlite3.connect("/app/backend/data/webui.db")
with db:
    cur = db.execute(
        "delete from config where key in (%s)" % ",".join("?" * len(keys)), keys
    )
print("rows deleted:", cur.rowcount)
print("signup row untouched:", db.execute(
    "select value from config where key = ?", ("ui.enable_signup",)
).fetchone())
'
```

Expected: rows deleted, `ui.enable_signup` still `('false',)`.

### 4. Restart the pod so the environment re-seeds

```bash
kubectl -n open-webui rollout restart deploy/open-webui
kubectl -n open-webui rollout status deploy/open-webui --timeout=180s
```

This is a short single-replica outage (`maxSurge: 0` removes the old pod before
starting the replacement).

### 5. Verify the "after" state

```bash
kubectl -n open-webui exec deploy/open-webui -- python3 -c '
import json, sqlite3
db = sqlite3.connect("/app/backend/data/webui.db")
for k in (
    "web.search.enable", "web.search.engine", "web.search.searxng_query_url",
    "web.search.result_count", "web.search.concurrent_requests",
    "models.default_metadata", "code_interpreter.enable",
    "code_execution.enable", "memories.enable", "notes.enable",
    "ui.enable_community_sharing", "openai.api_base_urls",
    "openai.api_configs", "user.permissions",
):
    row = db.execute("select value from config where key = ?", (k,)).fetchone()
    print(k, "=>", row[0] if row else "(unset)")
row = db.execute("select value from config where key = ?", ("openai.api_keys",)).fetchone()
keys = json.loads(row[0]) if row else []
print("openai.api_keys entries =>", len(keys), "lengths =>", [len(k) for k in keys])
'
```

Expected:

- `web.search.enable` true; engine `searxng`; query URL
  `http://searxng.searxng.svc.cluster.local/search?q=<query>`.
- `models.default_metadata` contains `defaultFeatureIds: ["web_search"]`, only
  `time`/`user_input`/`web_search` built-ins enabled, and `code_interpreter`,
  `image_generation`, `memory`, `terminal` capabilities false.
- `code_interpreter.enable`, `code_execution.enable`, `memories.enable`,
  `notes.enable` all false; `user.permissions` features show code interpreter
  and memories false with web search true.
- `openai.api_base_urls` is exactly
  `["http://100.127.170.8:8080/v1", "https://opencode.ai/zen/go/v1"]`;
  `openai.api_configs` enables index 1 with
  `model_ids: ["deepseek-v4.1-flash"]` and headers
  `User-Agent: open-webui/0.12.3` and
  `x-opencode-session: openwebui-{{CHAT_ID}}`; `openai.api_keys entries => 2`
  with two non-zero lengths (do not print the values). If only the headers are
  being added to an already re-seeded volume, delete just `openai.api_configs`
  and restart instead of running the full list.

Test the in-cluster SearXNG path from the pod:

```bash
kubectl -n open-webui exec deploy/open-webui -- python3 -c '
import json, urllib.parse, urllib.request
url = "http://searxng.searxng.svc.cluster.local/search?" + urllib.parse.urlencode(
    {"q": "kubernetes gateway api", "format": "json"}
)
with urllib.request.urlopen(url, timeout=20) as r:
    data = json.load(r)
results = data.get("results", [])
print("results:", len(results), "first:", results[0].get("url") if results else None)
'
```

A JSON response with results proves the Service and NetworkPolicy path. An
empty result list usually means SearXNG's upstream engines are rate-limiting;
check `kubectl -n searxng logs deploy/searxng`.

Finally, from the phone PWA at <https://chat.cowlab.org>, start a new chat and
ask a question that needs fresh information. Web Search should already be on in
the composer; the answer should carry citations, and `kubectl -n open-webui logs
deploy/open-webui` should show no search errors. Confirm the model cannot run
code (no code interpreter toggle) and that the Tools/workspace pages are gone.

Select **DeepSeek V4.1 Flash** from the model picker (it should appear beside
the existing Strata model), send a short prompt, and confirm a reply arrives
with no provider error in the pod logs (and usage shows against OpenCode Go).
If it fails, check the OpenCode Go key/allowance first, then the
`open-webui-openai-keys` Secret Ready state; the Strata connection should be
unaffected.

## Web-egress proxy rollout

The proxy lives in `manifests/cluster/web-egress/` and is registered in
`manifests/cluster/kustomization.yaml`; its ArgoCD Application is generated by
`task bootstrap`. On the first sync:

1. Confirm the `web-egress` ExternalSecret is Ready (same Vaultwarden note as
   qBittorrent/Prowlarr) and the pod is Running:
   `kubectl -n web-egress get pods,externalsecret`.
2. Confirm the sidecar is on the exit node:
   `kubectl -n web-egress logs deploy/web-egress -c tailscale | tail -20`.
3. Restart SearXNG so it reloads the ConfigMap (`outgoing.proxies`) — ArgoCD
   updates the ConfigMap but does not restart the single-replica Deployment:
   `kubectl -n searxng rollout restart deploy/searxng`.
4. Open WebUI's Deployment env changes trigger its own rollout. From the pod,
   verify the proxy reaches the web and that cluster names bypass it:
   `kubectl -n open-webui exec deploy/open-webui -- python3 -c` with a request
   to `https://example.com` and to `http://searxng.searxng.svc.cluster.local/search?format=json&q=test`.
5. Run a chat with web search and confirm citations work and the
   `open-webui`/`searxng` logs show no proxy errors.

## Rollback

- **NetworkPolicy / env revert**: `git revert <merge-commit>` and let ArgoCD
  sync. To restore the old saved config from the backup, run the SQLite restore
  from the spec 24 re-seed runbook against `webui.db.bak-*` and restart the pod.
- **After reverting only the manifest** (keeping the new volume state): delete
  the same key set again and restart so defaults are re-seeded from the reverted
  environment. `ENABLE_PERSISTENT_CONFIG=False` is still not the fix — it would
  also make `ui.enable_signup` and other UI-saved settings revert on restart.

## Per-model metadata overrides

`models.default_metadata` is not a hard floor. In `utils/models.py` the global
defaults are applied to each model by filling missing/`null` keys and merging
`capabilities` key-by-key with per-model wins. A custom model row that stores
its own `meta.builtinTools` (even a partial dict) replaces the entire global
`builtinTools` object, and omitted builtin-tool categories default to **true**
in `utils/tools.py`.

Observed 2026-12-21 on the visible Strata model
(`orcarouter-qwen3.8-flash-next-uncensored-iq3_xxs`): its stored meta had
`capabilities.web_search=false` and `builtinTools={"web_search": false}`. Open
WebUI therefore omitted `search_web`/`fetch_url` and injected the knowledge-base
tools (omitted categories default true), so chats searched knowledge bases
instead of the web. Fix by resetting the model's meta in Workspace -> Models (or
setting `capabilities.web_search=true` and `builtinTools`/`knowledge` to `null`
so the global `DEFAULT_MODEL_METADATA` applies), then reload the UI / restart
the pod so `app.state.MODELS` is rebuilt. Confirm the merged model has
`builtinTools.web_search` and `capabilities.web_search` true and
`builtinTools.knowledge` false before testing web search.

## Notes and limits

- This is a research chat, not an agent. Web results and fetched pages are
  untrusted content: prompt injection can produce misleading answers or put text
  in a later search query. There is no shell or file read/write tool for an
  injection to use; the pod holds provider keys in its environment, but the
  model has no enabled tool that can read them, so search/fetch are the only
  model-driven outbound path.
- DeepSeek is hosted: selecting it sends the chat and any web-search context to
  `opencode.ai`/DeepSeek, unlike Strata which stays local. Keep the OpenCode Go
  key spend-limited and shared (sandbox + Open WebUI) so usage is attributable
  and capped.
- Open WebUI's native SearXNG integration sends the query as typed (plus the
  model's generated tool query) to SearXNG and its upstream engines; it does not
  use `~/agent-websearch`'s sanitizer. Keep secrets and private identifiers out
  of research chats. The `agent-websearch` tool remains available outside this
  cluster for redacted searches. Upstream engines see the query and the Mullvad
  exit IP; the home ISP sees only WireGuard.
- Admin chat visibility is off in the app (`ENABLE_ADMIN_CHAT_ACCESS=False`,
  `ENABLE_ADMIN_EXPORT=False`), but cluster/root access to `webui.db` and its
  Longhorn backups still exposes chats; this is not end-to-end encryption.
- Chat traffic still transits the Cloudflare Tunnel (Cloudflare terminates TLS)
  until the public path is changed; the proxy only hides server-side search and
  page-fetch egress from the home ISP.
- Skills are instruction-only text and selected skills are appended to the
  system prompt. They do not execute scripts and cannot read files or environment
  variables. Import only skills you have reviewed; a skill can still steer the
  model's answers or search queries, so treat it like any other prompt.
- `searxng.cowlab.org` is LAN-only and unauthenticated by design. Never add a
  Cloudflare tunnel CNAME for it; the namespace NetworkPolicy is what keeps other
  cluster pods from reaching it.
- SearXNG config keeps `limiter: false`, `max_page: 5` and shortened engine
  ban/suspension times; Open WebUI's sequential requests (concurrency 1) avoid
  tripping the upstream engines.
