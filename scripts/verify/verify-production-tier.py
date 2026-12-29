#!/usr/bin/env python3
"""Verify the production tier invariants against the rendered dist/ tree.

A workload is in the production tier when its Deployment metadata and pod
template both carry `cowlab.org/tier: production`. Every production workload
must have:

  1. at least two replicas;
  2. a hard per-hostname topology spread constraint (maxSkew 1, DoNotSchedule)
     whose selector matches the pod template;
  3. a PodDisruptionBudget in the same namespace selecting the workload with
     minAvailable >= 1.

The production set is intentionally explicit so adding or dropping a workload
requires updating this script, the reference doc, and the SigNoz availability
alert together. `manifests/dist/` is checked because `task check` renders it
fresh before invoking this script.
"""

import os
import sys

try:
    import yaml
except ImportError:
    print("verify-production-tier: PyYAML is required (see scripts/tools.env)", file=sys.stderr)
    raise SystemExit(2)

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
DIST = os.path.join(ROOT, "manifests", "dist")
LABEL_KEY = "cowlab.org/tier"
LABEL_VALUE = "production"

# Production-intended apps that do not yet meet the bar are documented in
# docs/reference/production-tier.md and are not labelled. Do not add a label
# or this entry without the replicas, spread, PDB, and alert coverage.
EXPECTED_PRODUCTION = {
    ("authentik", "authentik-outpost"),
    ("external-proxy", "external-proxy"),
    ("home-remote", "home-remote"),
    ("mexico", "mexico"),
}

WORKLOAD_KINDS = {"Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "Job", "CronJob", "Pod"}


def load_objects():
    objects = []
    for root, _, files in os.walk(DIST):
        for name in sorted(files):
            if not name.endswith((".yaml", ".yml")):
                continue
            path = os.path.join(root, name)
            with open(path, encoding="utf-8") as handle:
                for obj in yaml.safe_load_all(handle):
                    if isinstance(obj, dict) and obj.get("kind"):
                        objects.append((os.path.relpath(path, ROOT), obj))
    return objects


def labels_of(obj):
    metadata = obj.get("metadata") or {}
    labels = metadata.get("labels") or {}
    return labels if isinstance(labels, dict) else {}


def pod_template(obj):
    spec = obj.get("spec") or {}
    if obj.get("kind") == "CronJob":
        spec = ((spec.get("jobTemplate") or {}).get("spec") or {})
    template = spec.get("template") or {}
    return template if isinstance(template, dict) else {}


def pod_labels(obj):
    template = pod_template(obj)
    metadata = template.get("metadata") or {}
    labels = metadata.get("labels") or {}
    return labels if isinstance(labels, dict) else {}


def selector_matches(selector, labels):
    if not isinstance(selector, dict):
        return False
    match_labels = selector.get("matchLabels")
    expressions = selector.get("matchExpressions")
    if not match_labels and not expressions:
        return False
    if isinstance(match_labels, dict):
        for key, value in match_labels.items():
            if labels.get(str(key)) != str(value):
                return False
    if isinstance(expressions, list):
        for expression in expressions:
            if not isinstance(expression, dict):
                return False
            key = expression.get("key")
            operator = expression.get("operator")
            values = [str(v) for v in (expression.get("values") or [])]
            if operator == "In":
                if str(labels.get(key)) not in values:
                    return False
            elif operator == "NotIn":
                if str(labels.get(key)) in values:
                    return False
            elif operator == "Exists":
                if key not in labels:
                    return False
            elif operator == "DoesNotExist":
                if key in labels:
                    return False
            else:
                return False
    return True


def has_hard_spread(obj):
    template = pod_template(obj)
    labels = pod_labels(obj)
    constraints = (template.get("spec") or {}).get("topologySpreadConstraints") or []
    for constraint in constraints:
        if not isinstance(constraint, dict):
            continue
        if constraint.get("maxSkew") != 1:
            continue
        if constraint.get("topologyKey") != "kubernetes.io/hostname":
            continue
        if constraint.get("whenUnsatisfiable") != "DoNotSchedule":
            continue
        if selector_matches(constraint.get("labelSelector"), labels):
            return True
    return False


def main():
    objects = load_objects()
    if not objects:
        print("verify-production-tier: no rendered objects found in manifests/dist", file=sys.stderr)
        return 1

    pdbs = [
        obj for _, obj in objects if obj.get("kind") == "PodDisruptionBudget"
    ]

    failures = []
    seen = set()

    for path, obj in objects:
        metadata = obj.get("metadata") or {}
        labels = labels_of(obj)
        template_labels = pod_labels(obj)
        labelled = labels.get(LABEL_KEY) == LABEL_VALUE or template_labels.get(LABEL_KEY) == LABEL_VALUE
        if not labelled:
            continue

        kind = obj.get("kind")
        namespace = metadata.get("namespace") or ""
        name = metadata.get("name") or "?"
        identity = (namespace, name)
        seen.add(identity)
        failure_count = len(failures)

        if kind not in WORKLOAD_KINDS:
            failures.append(f"{path}: {kind}/{namespace}/{name} carries {LABEL_KEY}={LABEL_VALUE} but is not a workload")
            continue
        if kind not in {"Deployment", "StatefulSet"}:
            failures.append(f"{path}: {kind}/{namespace}/{name} is not a Deployment or StatefulSet")
            continue
        if labels.get(LABEL_KEY) != LABEL_VALUE:
            failures.append(f"{path}: {kind}/{namespace}/{name} metadata is missing {LABEL_KEY}={LABEL_VALUE}")
        if template_labels.get(LABEL_KEY) != LABEL_VALUE:
            failures.append(f"{path}: {kind}/{namespace}/{name} pod template is missing {LABEL_KEY}={LABEL_VALUE}")

        spec = obj.get("spec") or {}
        replicas = spec.get("replicas")
        if not isinstance(replicas, int) or replicas < 2:
            failures.append(f"{path}: {kind}/{namespace}/{name} has replicas={replicas!r}; production requires at least 2")

        if not has_hard_spread(obj):
            failures.append(
                f"{path}: {kind}/{namespace}/{name} lacks a hard hostname topologySpreadConstraint "
                "(maxSkew 1, topologyKey kubernetes.io/hostname, whenUnsatisfiable DoNotSchedule, "
                "selector matching the pod labels)"
            )

        matching_pdbs = []
        for pdb in pdbs:
            pdb_meta = pdb.get("metadata") or {}
            if pdb_meta.get("namespace") != namespace:
                continue
            pdb_spec = pdb.get("spec") or {}
            min_available = pdb_spec.get("minAvailable")
            if not isinstance(min_available, int) or min_available < 1:
                continue
            if selector_matches(pdb_spec.get("selector"), template_labels):
                matching_pdbs.append(pdb_meta.get("name", "?"))
        if not matching_pdbs:
            failures.append(
                f"{path}: {kind}/{namespace}/{name} has no PodDisruptionBudget in namespace {namespace} "
                "with minAvailable >= 1 and a selector matching the pod labels"
            )

        if len(failures) == failure_count:
            print(f"PASS {namespace}/{name}: replicas={replicas}, hard hostname spread, PDB={','.join(matching_pdbs)}")

    expected = set(EXPECTED_PRODUCTION)
    if seen != expected:
        missing = sorted(expected - seen)
        extra = sorted(seen - expected)
        if missing:
            failures.append(f"missing production-labelled workloads: {missing}")
        if extra:
            failures.append(f"unexpected production-labelled workloads: {extra}")
        print(
            "verify-production-tier: expected production set and labelled set differ; "
            "update this script, docs/reference/production-tier.md, and the SigNoz alert together",
            file=sys.stderr,
        )

    if failures:
        print(f"verify-production-tier: {len(failures)} failure(s):", file=sys.stderr)
        for failure in failures:
            print(f"  - {failure}", file=sys.stderr)
        return 1

    print(f"verify-production-tier: {len(seen)} production workloads satisfy the tier invariants")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
