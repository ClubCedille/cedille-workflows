# CEDILLE Github Workflows Repository

This repository is a collection of Github workflows that can be used to automate
various tasks in a CEDILLE project. The workflows are written in YAML and are
stored in the `.github/workflows` directory. The workflows are triggered by
various Github events, such as pushes to the repository, pull requests, etc.

## kube-score gate (`kube-score-validator.yml`)

`kube-score-validator.yml` builds every changed kustomization root (`kubectl
kustomize --enable-helm`) and runs `kube-score` on the result. Any
`[CRITICAL]` finding fails the job unless it's explicitly skipped with a
`/kube-score skip <object> <apiVersion>/<kind>` (or
`/kube-score probe-skip ...` for probe-related findings) PR comment.

The gate reads kube-score's JSON output (`--output-format json`) so each
finding is matched to its `check_id`; the `ci` text format does not include
the check ID and cannot be used to apply the downgrade list below.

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

## OpenTofu plan summary (`tofu-plan-summary`)

`tofu-plan-summary` posts one consolidated PR comment for a matrix of OpenTofu
plan jobs. Each plan job uploads its `plan.txt`, `plan.json` and `plan.log`
artifacts; a final workflow job downloads all of them and the action parses
the plans directly. It renders:

- one table with add/change/destroy/import counts and status per module;
- missing or failed plans;
- warnings;
- collapsible resource-level diffs;
- links to the workflow run and plan artifacts.

This replaces the older per-module `tofu-plan-comment` action for matrix-based
plan workflows.

## Omni Kubernetes kubeconfig (`setup-omni-kubeconfig`)

`setup-omni-kubeconfig` downloads `omnictl` from the Omni endpoint, generates a
short-lived service-account kubeconfig, and exports `KUBE_CONFIG_PATH` and
`KUBECONFIG` for subsequent steps. Its `post` step removes the temporary
kubeconfig and binary from the runner.

It expects `OMNI_ENDPOINT` and `OMNI_SERVICE_ACCOUNT_KEY` in the environment,
typically exported by `hashicorp/vault-action`:

```yaml
- uses: hashicorp/vault-action@v4
  with:
    # ...
    exportEnv: true
    secrets: |
      kv/kubernetes/terraform OMNI_ENDPOINT | OMNI_ENDPOINT ;
      kv/kubernetes/terraform OMNI_SERVICE_ACCOUNT_KEY | OMNI_SERVICE_ACCOUNT_KEY ;

- uses: clubcedille/cedille-workflows/.github/actions/setup-omni-kubeconfig@master
  with:
    cluster: k8s-shared
```

