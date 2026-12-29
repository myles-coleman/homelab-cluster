# scripts/

Tooling is grouped by what it does. Run it from the repository root, normally
through `task`; the paths below are the direct entry points.

| Directory | Purpose | Entry points |
| --- | --- | --- |
| `render/` | Generate committed artifacts from source manifests | `generate-apps.sh`, `render-dist.sh`, `render-helm-charts.sh`, `split-manifests.py` |
| `verify/` | Read-only checks, dry-runs, and their fixtures | `verify-dist.py`, `verify-admission-policy.sh`, `audit-pss.py`, `check-netpol-components.sh`, `verify-agent-broker.sh`, `verify-app-installation-scope.sh`, `verify-github-settings.sh`, `verify-runbooks.sh`, `verify-sandbox-config.sh`, `verify-service-worker-guard.sh`, `verify-workflows.sh`, `test-alert-relay.py`, `test-conftest.sh`, `test-report-new-unpinned-images.sh`, `test-install-tool.sh`, `test-generate-apps-changes.sh`, `test-generate-apps.sh`, `test-pr-comment.sh`, `test-seed-workspace.sh`, `test-verify-workflows.sh` |
| `ops/` | Operator-run maintenance commands | `apply-rulesets.sh`, `measure-broker-bundles.sh`, `onboard-user.sh`, `pin-digests.sh`, `report-new-unpinned-images.sh`, `seed-sandbox-workspace.sh` |
| `ci/` | Workflow-only helpers | `install-tool.sh`, `generate-apps-changes.sh`, `pr-comment.sh`, `conftest-summary.py` |
| `rulesets/` | Canonical ruleset JSON applied by `ops/apply-rulesets.sh` | `homelab-cluster-main.json`, `homelab-terraform-main.json`, `nixos-main.json` |

Shared configuration stays at this level:

- `tools.env` — pinned kustomize, helm, helmfile, conftest, kubeconform, and PyYAML versions.
  Every script that needs one sources this file.
- `dist-allowlist.txt` — exact image references allowed to remain unpinned in `dist/`.

`render-dist.sh`, `generate-apps.sh`, and the verification scripts resolve the repository root
from their own location, so they work from any working directory. `task` remains the supported
interface and is what CI calls.

The workflows keep their bash here rather than inline in the YAML, because a `run:` block can
only be tested by pushing a branch. `task ci` runs the fixtures for `ci/` offline: it builds
local release archives for `install-tool.sh`, pipes strings into `generate-apps-changes.sh`, and
answers `gh api` for `pr-comment.sh` from a fake `gh` on `PATH`. A new `run:` block with logic
worth asserting belongs in one of these scripts, with a case in its test.

`verify-workflows.sh` guards the YAML itself: a plain `run:` scalar folds its continuation lines
into spaces, so `./tool.sh \` + newline + `--flag` reaches the shell as one mangled argument. A
multi-line command must use `run: |`, and `task ci` fails otherwise.
