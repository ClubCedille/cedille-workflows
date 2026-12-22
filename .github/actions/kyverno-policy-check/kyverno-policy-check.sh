#!/usr/bin/env bash
# Offline dry-run of a repo's Kyverno admission policies.
#
# This is the engine behind the `kyverno-policy-check` composite action and
# reusable workflow. It builds the kustomize overlays Argo CD would apply, then
# evaluates them with the Kyverno CLI against the blocking ValidatingPolicies
# found in the policy directory. It is the offline equivalent of a server-side
# dry-run for those policies and needs no cluster credentials.
#
# Only ValidatingPolicies whose `validationActions` contain `Deny` (or that omit
# the field, whose default is Deny) are enforced. Warn/Audit policies do not
# block a sync. MutatingPolicy / GeneratingPolicy are skipped because they do
# not reject a request.
#
# PolicyException resources found in the policy directory are passed to the CLI
# so existing exceptions are honoured.
#
# Environment:
#   KYVERNO_POLICY_DIR  Policy directory (default: system/kyverno/policies)
#   KYVERNO_ROOTS       Space-separated kustomization roots
#                       (default: apps bases system common)
#   GITHUB_WORKSPACE    Repo root when running in GitHub Actions
#
# Usage:
#   kyverno-policy-check.sh --all        # validate every kustomization
#   kyverno-policy-check.sh <files...>   # validate roots touched by <files>
#
# Requires: kubectl, kyverno (CLI), yq.
#   kyverno: https://kyverno.io/docs/subprojects/kyverno-cli/#installation
#   yq:      https://github.com/mikefarah/yq#install

set -euo pipefail

if [ -n "${GITHUB_WORKSPACE:-}" ]; then
  repo_root="$GITHUB_WORKSPACE"
else
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi
cd "$repo_root"

policy_dir="${KYVERNO_POLICY_DIR:-system/kyverno/policies}"
policy_dir="${policy_dir%/}"
roots_input="${KYVERNO_ROOTS:-apps bases system common}"
read -r -a root_names <<<"$roots_input"

usage() {
  sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

err() {
  if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    echo "::error::$*"
  else
    echo "❌ $*" >&2
  fi
}

warn() {
  if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    echo "::warning::$*"
  else
    echo "⚠️  $*" >&2
  fi
}

is_root() {
  local top="$1" root
  for root in "${root_names[@]}"; do
    [ "$top" = "$root" ] && return 0
  done
  return 1
}

build_all=false
files=()
for arg in "$@"; do
  case "$arg" in
    --all)
      build_all=true
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      files+=("$arg")
      ;;
  esac
done

if [ "$build_all" = false ] && [ "${#files[@]}" -eq 0 ]; then
  echo "kyverno-policy-check: nothing to do (pass --all to validate everything)."
  exit 0
fi

# A policy change can affect every workload, so rebuild everything.
if [ "$build_all" = false ]; then
  for f in "${files[@]}"; do
    if [[ "$f" == "$policy_dir"/* ]] ||
      [[ "$f" == "$(dirname "$policy_dir")"/kustomization.y*ml ]]; then
      build_all=true
      break
    fi
  done
fi

changed_root_for() {
  local path="$1"
  local -a parts
  IFS=/ read -r -a parts <<<"$path"

  is_root "${parts[0]:-}" || return 0

  if [ "${parts[0]}" = "apps" ] && [ "${parts[1]:-}" = "clubs" ]; then
    # apps/clubs/<club>/<app>/... -> build every overlay of <app>.
    # apps/clubs/<club>/<file>    -> the app is <club> itself.
    if [ "${#parts[@]}" -ge 5 ] && [ -d "${parts[0]}/${parts[1]}/${parts[2]}/${parts[3]}" ]; then
      printf '%s/%s/%s/%s\n' "${parts[0]}" "${parts[1]}" "${parts[2]}" "${parts[3]}"
    elif [ "${#parts[@]}" -ge 4 ]; then
      printf '%s/%s/%s\n' "${parts[0]}" "${parts[1]}" "${parts[2]}"
    fi
  else
    printf '%s/%s\n' "${parts[0]}" "${parts[1]}"
  fi
}

roots_to_build=""
if [ "$build_all" = false ]; then
  roots_to_build=$(
    for f in "${files[@]}"; do changed_root_for "$f"; done |
      sed 's:/$::' | sort -u
  )
  if [ -z "$roots_to_build" ]; then
    echo "kyverno-policy-check: nothing to validate (no file under ${roots_input})."
    exit 0
  fi
fi

for bin in kubectl kyverno yq; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    err "required command not found: $bin"
    exit 1
  fi
done

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/policies" "$tmp/exceptions" "$tmp/rendered"

# Extract just the blocking ValidatingPolicy documents. Keeping this generic
# means new deny policies are picked up automatically. PolicyExceptions found
# alongside them are passed to the CLI so they are honoured.
found_policy=false
while IFS= read -r -d '' f; do
  name="${f#"$policy_dir"/}"
  name="${name//\//_}"
  if ! yq eval \
    'select(.kind == "ValidatingPolicy" and (((.spec.validationActions // ["Deny"]) | contains(["Deny"]))))' \
    "$f" >"$tmp/policies/$name"; then
    err "failed to parse policy: $f"
    exit 1
  fi
  if [ -s "$tmp/policies/$name" ]; then
    found_policy=true
  else
    rm -f "$tmp/policies/$name"
  fi

  if ! yq eval 'select(.kind == "PolicyException")' "$f" >"$tmp/exceptions/$name"; then
    err "failed to parse policy exception: $f"
    exit 1
  fi
  [ -s "$tmp/exceptions/$name" ] || rm -f "$tmp/exceptions/$name"
done < <(find "$policy_dir" -type f \( -name '*.yaml' -o -name '*.yml' \) -print0 2>/dev/null || true)

if [ "$found_policy" = false ]; then
  echo "kyverno-policy-check: no blocking ValidatingPolicy found in $policy_dir."
  exit 0
fi

exception_args=()
while IFS= read -r -d '' e; do
  exception_args+=(--exception "$e")
done < <(find "$tmp/exceptions" -type f -print0)

dirs=()
roots=()
for d in "${root_names[@]}"; do
  [ -d "$d" ] && roots+=("./$d")
done
if [ "${#roots[@]}" -eq 0 ]; then
  echo "kyverno-policy-check: none of the configured roots exist: $roots_input"
  exit 0
fi

while IFS= read -r -d '' kustom; do
  dir="$(dirname "$kustom")"
  rel="${dir#./}"

  if [ "$build_all" = false ]; then
    should_build=false
    while IFS= read -r root_key; do
      [ -z "$root_key" ] && continue
      if [[ "$rel" == "$root_key" || "$rel" == "$root_key"/* ]]; then
        should_build=true
        break
      fi
    done <<<"$roots_to_build"
    [ "$should_build" = true ] || continue
  fi

  dirs+=("$rel")
done < <(find "${roots[@]}" -type f \( -name kustomization.yaml -o -name kustomization.yml \) -not -path '*/base/*' -print0)

if [ "${#dirs[@]}" -eq 0 ]; then
  echo "kyverno-policy-check: no buildable kustomization found."
  exit 0
fi

failures=0
build_skipped=0
checked=0
for rel in "${dirs[@]}"; do
  out="$tmp/rendered/${rel//\//_}.yaml"

  echo "▶ building $rel"
  if ! kubectl kustomize --enable-helm --load-restrictor LoadRestrictionsNone "$rel" \
    >"$out" 2>"$tmp/build.err"; then
    if [ "$build_all" = true ]; then
      # A repo-wide policy sweep should not be blocked by an unrelated
      # kustomization that needs registry credentials or a removed chart.
      warn "kustomize build failed, skipping: $rel"
      sed 's/^/    /' "$tmp/build.err" >&2
      build_skipped=$((build_skipped + 1))
    else
      err "kustomize build failed: $rel"
      sed 's/^/    /' "$tmp/build.err" >&2
      failures=$((failures + 1))
    fi
    continue
  fi

  if [ ! -s "$out" ]; then
    continue
  fi

  echo "▶ validating $rel against Kyverno deny policies"
  set +e
  output=$(kyverno apply "$tmp/policies" --resource "$out" --continue-on-fail \
    "${exception_args[@]}" 2>&1)
  status=$?
  set -e

  if [ "$status" -ne 0 ]; then
    printf '%s\n' "$output"
    err "Kyverno policy validation failed: $rel"
    failures=$((failures + 1))
  fi
  checked=$((checked + 1))
done

if [ "$failures" -ne 0 ]; then
  err "$failures kustomization(s) failed to build or violated a Kyverno deny policy."
  exit 1
fi

if [ "$build_skipped" -ne 0 ]; then
  warn "$build_skipped kustomization(s) could not be built and were skipped."
fi

echo "✅ Kyverno deny policies passed for $checked kustomization(s)."
