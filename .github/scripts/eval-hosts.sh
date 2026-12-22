#!/usr/bin/env bash
set -euo pipefail

INPUT_HOST="${INPUT_HOST:-}"
FORCE_BUILD="${FORCE_BUILD:-false}"

bash .github/scripts/materialize-tack.sh . /tmp/tack-patched
nix build .#ci.nix-eval-jobs --out-link /tmp/nej-link
NEJ="/tmp/nej-link/bin/nix-eval-jobs"
if [ -n "${GITHUB_ENV:-}" ]; then
  echo "NEJ=$NEJ" >> "$GITHUB_ENV"
fi

all_hosts=$(nix eval .#nixosConfigurations --apply builtins.attrNames --json)
if [ -n "$INPUT_HOST" ]; then
  if ! [[ "$INPUT_HOST" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "Invalid host name '$INPUT_HOST'" >&2
    exit 1
  fi
  if ! echo "$all_hosts" | jq -e --arg h "$INPUT_HOST" 'index($h) != null' >/dev/null; then
    echo "Unknown host '$INPUT_HOST'. Available hosts: $all_hosts" >&2
    exit 1
  fi
  hosts=("$INPUT_HOST")
  select_expr="cfgs: { \"${INPUT_HOST}\" = cfgs.\"${INPUT_HOST}\".config.system.build.toplevel; }"
else
  hosts_nl=$(echo "$all_hosts" | jq -r 'sort | .[]')
  if [ -z "$hosts_nl" ]; then
    echo "No hosts found in nixosConfigurations." >&2
    exit 1
  fi
  mapfile -t hosts <<< "$hosts_nl"
  for h in "${hosts[@]}"; do
    if ! [[ "$h" =~ ^[A-Za-z0-9._-]+$ ]]; then
      echo "Invalid host name '$h' in nixosConfigurations" >&2
      exit 1
    fi
  done
  select_expr='cfgs: builtins.mapAttrs (_: c: c.config.system.build.toplevel) cfgs'
fi

printf '%s\n' "${hosts[@]}" > /tmp/built-hosts.txt
expected_json=$(printf '%s\n' "${hosts[@]}" | jq -Rsc 'split("\n") | map(select(length > 0)) | sort')

echo "Evaluating hosts in parallel: ${hosts[*]}"
mkdir -p /tmp/eval-gcroots
eval_rc=0
cache_flags=(--check-cache-status)
if "$NEJ" --help 2>&1 | grep -q -- '--shallow-cache-status'; then
  cache_flags+=(--shallow-cache-status)
fi

"$NEJ" --workers 3 --max-memory-size 4096 \
  --gc-roots-dir /tmp/eval-gcroots \
  --flake .#nixosConfigurations \
  --select "$select_expr" \
  "${cache_flags[@]}" \
  > /tmp/head-eval.jsonl || eval_rc=$?

if [ -s /tmp/head-eval.jsonl ]; then
  eval_errs=$(jq -rs 'map(select(.error != null) | "\(.attrPath // [] | join(".")): \(.error)") | join("\n")' /tmp/head-eval.jsonl)
  if [ -n "$eval_errs" ]; then
    printf 'Evaluation errors:\n%s\n' "$eval_errs" >&2
    exit 1
  fi
fi
if [ "$eval_rc" -ne 0 ]; then
  echo "nix-eval-jobs exited with status $eval_rc" >&2
  exit "$eval_rc"
fi

jq -es --argjson expected "$expected_json" '
  all(.[]; (.attrPath | type == "array" and length == 1)
    and (.drvPath | type == "string" and length > 0)
    and (.outputs.out | type == "string" and length > 0)
    and (.cacheStatus | IN("cached", "local", "notBuilt")))
  and ([.[].attrPath[0]] | sort) == $expected
' /tmp/head-eval.jsonl >/dev/null || {
  echo "Unexpected nix-eval-jobs output schema or host set:" >&2
  cat /tmp/head-eval.jsonl >&2
  exit 1
}

: > /tmp/build-targets.txt
summary_lines=()
summary_lines+=("### Build plan")
summary_lines+=("")
summary_lines+=("| Host | Status | Out Path |")
summary_lines+=("| --- | --- | --- |")

for h in "${hosts[@]}"; do
  row=$(jq -rs --arg h "$h" 'map(select(.attrPath[0] == $h)) | .[0]' /tmp/head-eval.jsonl)
  drv=$(printf '%s\n' "$row" | jq -r '.drvPath')
  out=$(printf '%s\n' "$row" | jq -r '.outputs.out')
  cache_status=$(printf '%s\n' "$row" | jq -r '.cacheStatus')
  if [ "$FORCE_BUILD" = "true" ]; then
    printf '%s^out\n' "$drv" >> /tmp/build-targets.txt
    status="building (forced, was ${cache_status})"
  elif [ "$cache_status" != "cached" ]; then
    printf '%s^out\n' "$drv" >> /tmp/build-targets.txt
    status="building (${cache_status})"
  else
    status="cached (skipped)"
  fi
  summary_lines+=("| \`${h}\` | ${status} | \`${out}\` |")
done
summary_lines+=("")

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  printf '%s\n' "${summary_lines[@]}" >> "$GITHUB_STEP_SUMMARY"
fi

if [ -s /tmp/build-targets.txt ]; then
  has_builds=true
else
  has_builds=false
fi
# Consumed by steps.plan.outputs.has_builds in build-and-cache.yml (ignored in assemble).
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "has_builds=$has_builds" >> "$GITHUB_OUTPUT"
fi
echo "has_builds=$has_builds"
