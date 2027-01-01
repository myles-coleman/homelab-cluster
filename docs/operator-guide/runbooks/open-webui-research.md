# Open WebUI phone research

Open WebUI at `chat.cowlab.org` is the authenticated, PWA-installable research
surface for phone use: a plain chat backed by the local Strata model with
web search through the self-hosted SearXNG. It has no workspace tools,
functions, tool servers, code interpreter, shell, filesystem writes, git
credentials or repo access; the agent sandbox keeps its closed egress and is
not used for web research.

## What is enabled

- **Web search** (`ENABLE_WEB_SEARCH=True`, `WEB_SEARCH_ENGINE=searxng`) against
  the in-cluster Service
  `http://searxng.searxng.svc.cluster.local/search?q=<query>`.
- **Built-in web tools only**: in Native function-calling mode the model may
  call `search_web` (SearXNG snippets/links) and `fetch_url` (extracts a public
  page). Result count 5, search concurrency 1, page-load concurrency 2, 15 s
  loader timeout, 20,000-character fetched-page cap. New chats start with web
  search on; it can still be toggled per chat.
- **Local model**: Strata on `bee-gpu-server`; chat prompts do not go to a
  hosted API. Queries do leave the network through SearXNG's upstream engines.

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
  stay enabled. All write/code/agent categories (`code_interpreter`, `memory`,
  `chats`, `notes`, `knowledge`, `files`, `channels`, `notifications`,
  `image_generation`, `tasks`, `automations`, `calendar`, `subagents`, `skills`)
  are explicitly false.
- **Non-admin permissions**: web search allowed; code interpreter, image
  generation, memories, automations, calendar, webhooks, Tools workspace and
  Skills workspace denied.

Admins are exempt from per-user permissions. For the admin account the
enforcement is the instance-wide switches above, the disabled plugins master
switch, and `DEFAULT_MODEL_METADATA`. If you later add a workspace tool,
function, server, Open Terminal or another model, review this boundary first.

## Network fence

- `open-webui` pod egress: DNS to `kube-system` only, Strata
  `100.127.170.8:8080`, `searxng` namespace on TCP/8080 (Service port 80
  targets container 8080), llama.cpp namespace TCP/8080, and public `80`/`443`
  with `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `169.254.0.0/16` and
  `100.64.0.0/10` excluded. Page fetching therefore cannot reach cluster, LAN
  or tailnet addresses even if the app-level SSRF shield is bypassed.
- `searxng` is default-deny ingress and egress. Ingress only from the
  `open-webui` namespace (TCP/8080) and `traefik` (the LAN-only
  `searxng.cowlab.org` UI). Egress only DNS to `kube-system` and public
  `80`/`443` with the same private-range exclusions.

`searxng.cowlab.org` is deliberately **not** tunnelled to the internet (no
Cloudflare CNAME) and SearXNG has no authentication and runs with the limiter
disabled. Keep it that way; do not add a tunnel record or expose it publicly.

## Why a re-seed is required

Every setting above is a `ConfigVar`: Open WebUI writes it to the `config` table
of `/app/backend/data/webui.db` on first start and reads the database after
that. Editing the Deployment's environment alone changes nothing on the existing
volume. Deleting only the affected rows and restarting lets the new environment
re-seed them; all other rows (`openai.*`, `ui.*`, chats, users) are untouched.

## Preconditions

- The PR is merged and ArgoCD has synced the `open-webui` and `searxng`
  Applications.
- The pod is Running with the new environment:
  `kubectl -n open-webui get deploy open-webui -o jsonpath='{range .spec.template.spec.containers[0].env[*]}{.name}={.value}{"\n"}{end}' | grep -E 'ENABLE_WEB_SEARCH|SEARXNG_QUERY_URL|ENABLE_PLUGINS'`
- You can `exec` into the pod (LAN or tailnet `kubectl` access).

## Procedure

### 1. Record the "before" state (read-only)

```bash
kubectl -n open-webui exec deploy/open-webui -- python3 -c '
import sqlite3
db = sqlite3.connect("/app/backend/data/webui.db")
keys = (
    "web.search.enable", "web.search.engine", "web.search.searxng_query_url",
    "models.default_metadata", "code_interpreter.enable",
    "code_execution.enable", "memories.enable", "user.permissions",
    "ui.enable_signup",
)
for k in keys:
    row = db.execute("select value from config where key = ?", (k,)).fetchone()
    print(k, "=>", row[0] if row else "(unset)")
'
```

Expected before: web search disabled/empty, `models.default_metadata` `{}`,
`code_interpreter.enable`/`code_execution.enable`/`memories.enable` true, and
`ui.enable_signup` `false`.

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
import sqlite3
db = sqlite3.connect("/app/backend/data/webui.db")
for k in (
    "web.search.enable", "web.search.engine", "web.search.searxng_query_url",
    "web.search.result_count", "web.search.concurrent_requests",
    "models.default_metadata", "code_interpreter.enable",
    "code_execution.enable", "memories.enable", "notes.enable",
    "ui.enable_community_sharing", "user.permissions",
):
    row = db.execute("select value from config where key = ?", (k,)).fetchone()
    print(k, "=>", row[0] if row else "(unset)")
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

## Rollback

- **NetworkPolicy / env revert**: `git revert <merge-commit>` and let ArgoCD
  sync. To restore the old saved config from the backup, run the SQLite restore
  from the spec 24 re-seed runbook against `webui.db.bak-*` and restart the pod.
- **After reverting only the manifest** (keeping the new volume state): delete
  the same key set again and restart so defaults are re-seeded from the reverted
  environment. `ENABLE_PERSISTENT_CONFIG=False` is still not the fix — it would
  also make `ui.enable_signup` and other UI-saved settings revert on restart.

## Notes and limits

- This is a research chat, not an agent. Web results and fetched pages are
  untrusted content: prompt injection can produce misleading answers or put text
  in a later search query. There is no shell, filesystem write or credential for
  an injection to use, and the model's search/fetch tools are the only outbound
  path.
- Open WebUI's native SearXNG integration sends the query as typed (plus the
  model's generated tool query) to SearXNG and its upstream engines; it does not
  use `~/agent-websearch`'s sanitizer. Keep secrets and private identifiers out
  of research chats. The `agent-websearch` tool remains available outside this
  cluster for redacted searches.
- `searxng.cowlab.org` is LAN-only and unauthenticated by design. Never add a
  Cloudflare tunnel CNAME for it; the namespace NetworkPolicy is what keeps other
  cluster pods from reaching it.
- SearXNG config keeps `limiter: false`, `max_page: 5` and shortened engine
  ban/suspension times; Open WebUI's sequential requests (concurrency 1) avoid
  tripping the upstream engines.
