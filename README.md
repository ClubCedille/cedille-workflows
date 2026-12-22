# CEDILLE Github Workflows Repository

This repository is a collection of Github workflows that can be used to automate
various tasks in a CEDILLE project. The workflows are written in YAML and are
stored in the `.github/workflows` directory. The workflows are triggered by
various Github events, such as pushes to the repository, pull requests, etc.

## kube-score gate (`kube-score-validator.yml`)

`kube-score-validator.yml` builds every changed kustomization root (`kubectl
kustomize --enable-helm`) and runs `kube-score` on the result. Any
`[CRITICAL]` finding fails the job unless it's explicitly skipped with a
`/kube-score skip <object> <check>` (or `/kube-score probe-skip ...` for
probe-related findings) PR comment.

**Blocking checks** (all repos, all resources): missing liveness/readiness/
startup probes, privileged containers, and any check not explicitly
downgraded below.

**Downgraded to `::warning::` (non-blocking) on resources built from a
kustomization tree that uses `helmCharts:`** — consuming repos don't control
upstream chart templates, so these checks are informational there instead of
gating:

- `container-resources`
- `container-ephemeral-storage-request-and-limit`
- `container-security-context-user-group-id`
- `pod-networkpolicy`
- `container-image-tag`
- `container-image-pull-policy`

This is a backstop, not a replacement for fixing findings at the source:
consuming repos are still expected to inject a `kube-score/ignore: <checks>`
annotation via a kustomize `patches:` block on resources they know are noisy
(see `k8s-shared/README.md#politique-kube-score` in `ClubCedille/k8s-shared`
for the pattern and worked examples). The gate-level downgrade above exists
for findings that show up before someone gets around to adding that patch —
e.g. right after a chart version bump.

## Kyverno policy dry-run (`kyverno-policy-check.yml`)

`kyverno-policy-check.yml` builds the kustomization roots touched by a PR and
evaluates the rendered manifests with the Kyverno CLI against the repo's
blocking `ValidatingPolicy` resources. It catches manifests that pass
`kubeconform` / `kube-score` but would be rejected by the Kyverno admission
webhook during an Argo CD sync.

Repos that call `kubernetes-repo-standards.yml` get this job automatically; it
skips successfully when the policy directory is absent (or when no change
touches the configured roots). The engine is also available as a composite
action (`.github/actions/kyverno-policy-check`) for custom workflows:

```yaml
- uses: clubcedille/cedille-workflows/.github/actions/kyverno-policy-check@master
  with:
    changed-files: ${{ steps.changed-files.outputs.all_changed_files }}
    # all: "true"   # full sweep instead of changed roots
```

- Policies are read from `system/kyverno/policies` by default (`policy-dir`
  input).
- Roots are `apps bases system common` by default (`roots` input).
- Only `ValidatingPolicy` resources whose `validationActions` contain `Deny`
  are enforced. `Warn` / `Audit` policies and
  `MutatingPolicy` / `GeneratingPolicy` do not reject requests and are
  skipped.
- `PolicyException` resources found in the policy directory are applied, so
  existing exceptions are honoured.
- If a policy file changes, the workflow sweeps every kustomization. Build
  failures during that sweep are warnings, so an unrelated broken chart does
  not block the policy result; build failures for roots touched by a normal PR
  are errors.
- Repos without a policy directory or without a blocking policy skip the check
  successfully.

This is deliberately an offline CLI check rather than a server-side
`kubectl apply --dry-run=server`: it needs no cluster credentials, is
deterministic, and cannot mutate cluster state. A true webhook dry-run is
possible with a dedicated kubeconfig and a ServiceAccount, but it requires
network access to the API server and is better suited to a manual or scheduled
job against a staging cluster.

## OpenTofu plan summary (`tofu-plan-summary`)

`tofu-plan-summary` posts one consolidated PR comment for a matrix of OpenTofu
plan jobs. Each plan job uploads an artifact containing `plan.json`,
`plan.log` and optionally `plan.txt`; a final workflow job downloads all
artifacts and the action renders:

- one table with add/change/destroy/import counts and status per module;
- missing or failed plans;
- warnings;
- collapsible resource-level diffs;
- links to the workflow run and plan artifacts.

This replaces the older per-module `tofu-plan-comment` action for matrix-based
plan workflows.
