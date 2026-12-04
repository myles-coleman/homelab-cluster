## Summary

<!-- What changes, and why. Link the issue or spec. -->

## Testing

<!-- Commands run and their result, e.g. `task check`, `task test`, or a kubectl check
     against the live cluster. Say which one proves the change. -->

## Risk

<!-- Blast radius: which namespaces or volumes change, whether ArgoCD self-heal could
     revert it, and how to roll back (git revert the promotion commit, delete a binding,
     restore a volume). -->

## Checklist

- [ ] `task check` passes (`manifests/dist/` re-rendered, not hand-edited)
- [ ] Generated trees (`manifests/dist/`, `manifests/bootstrap/`, `helm-chart.yaml`) were regenerated, not edited
- [ ] Docs updated, including `AGENTS.md` if conventions changed
