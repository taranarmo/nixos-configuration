#!/usr/bin/env bash
set -euo pipefail

NEJ="${NEJ:-/tmp/nej-link/bin/nix-eval-jobs}"

trap 'git worktree remove --force /tmp/base 2>/dev/null || true; rm -f /tmp/diff-base* /tmp/diff-head* /tmp/head-root* /tmp/tack-patched-base*' EXIT
mapfile -t hosts < /tmp/built-hosts.txt

git fetch --depth=1 origin "$BASE_SHA"
git worktree add --detach /tmp/base "$BASE_SHA"
bash .github/scripts/materialize-tack.sh /tmp/base /tmp/tack-patched-base

wanted_attrset=$(jq -Rrs 'split("\n") | map(select(length > 0)) | map("\(tojson | gsub("\\$\\{"; "\\${")) = null;") | "{ " + join(" ") + " }"' /tmp/built-hosts.txt)
base_select_expr="cfgs: builtins.mapAttrs (_: c: c.config.system.build.toplevel) (builtins.intersectAttrs (${wanted_attrset}) cfgs)"

mkdir -p /tmp/base-eval-gcroots
base_eval_rc=0
"$NEJ" --workers 3 --max-memory-size 4096 \
  --gc-roots-dir /tmp/base-eval-gcroots \
  --flake "path:/tmp/base#nixosConfigurations" \
  --select "$base_select_expr" \
  > /tmp/base-eval.jsonl || base_eval_rc=$?

if [ -s /tmp/base-eval.jsonl ]; then
  base_eval_errs=$(jq -rs 'map(select(.error != null) | "\(.attrPath // [] | join(".")): \(.error)") | join("\n")' /tmp/base-eval.jsonl)
  if [ -n "$base_eval_errs" ]; then
    printf 'Base evaluation errors:\n%s\n' "$base_eval_errs" >&2
    exit 1
  fi
fi
if [ "$base_eval_rc" -ne 0 ]; then
  echo "Base nix-eval-jobs exited with status $base_eval_rc" >&2
  exit "$base_eval_rc"
fi

if [ -s /tmp/base-eval.jsonl ]; then
  jq -es '
    all(.[]; (.attrPath | type == "array" and length == 1)
      and (.attrPath[0] | type == "string" and length > 0)
      and (.drvPath | type == "string" and length > 0)
      and (.outputs.out | type == "string" and length > 0))
  ' /tmp/base-eval.jsonl >/dev/null || {
    echo "Unexpected base nix-eval-jobs output schema:" >&2
    cat /tmp/base-eval.jsonl >&2
    exit 1
  }
fi

max_per_host=$(( 60000 / ${#hosts[@]} ))
if [ "$max_per_host" -gt 16000 ]; then
  max_per_host=16000
fi

DIX=""
{
  printf '@%s All NixOS configurations built and cached for `%s`. Marking PR ready for review.\n\n' "$REPO_OWNER" "${HEAD_SHA:0:7}"
  printf '### Package changes (`dix diff`)\n\n'
  for h in "${hosts[@]}"; do
    head_drv=$(jq -rs --arg h "$h" 'map(select(.attrPath[0] == $h)) | .[0].drvPath // ""' /tmp/head-eval.jsonl)
    head_out=$(jq -rs --arg h "$h" 'map(select(.attrPath[0] == $h)) | .[0].outputs.out // ""' /tmp/head-eval.jsonl)
    if [ -s /tmp/base-eval.jsonl ]; then
      base_drv=$(jq -rs --arg h "$h" 'map(select(.attrPath[0] == $h)) | .[0].drvPath // ""' /tmp/base-eval.jsonl)
      base_out=$(jq -rs --arg h "$h" 'map(select(.attrPath[0] == $h)) | .[0].outputs.out // ""' /tmp/base-eval.jsonl)
    else
      base_drv=""
      base_out=""
    fi

    if [ -z "$base_out" ]; then
      printf -- '- **%s**: new host added in this PR.\n\n' "$h"
      continue
    fi

    if [ "$base_out" = "$head_out" ]; then
      diff_out="No package changes."
    else
      if [ -z "$DIX" ]; then
        /tmp/wait-free-disk.sh
        nix build .#ci.dix --out-link /tmp/dix-link
        DIX="/tmp/dix-link/bin/dix"
      fi
      nix build "${head_drv}^out" --out-link /tmp/diff-head
      if nix build "${base_drv}^out" --max-jobs 0 --out-link /tmp/diff-base; then
        diff_out=$("$DIX" --color=never diff "$base_out" "$head_out")
        if [ -z "$diff_out" ]; then
          diff_out="No package changes."
        fi
      else
        diff_out="Skipped: base closure (${BASE_SHA:0:7}) is not cached (base branch may have failed to build)."
      fi
      rm -f /tmp/diff-base* /tmp/diff-head*
    fi

    size_line=$(printf '%s\n' "$diff_out" | grep -E '^SIZE:' | tail -n1 || true)
    if [ "${#diff_out}" -gt "$max_per_host" ]; then
      diff_out="${diff_out:0:$max_per_host}"$'\n... (truncated)'
    fi
    if [ -n "$size_line" ]; then
      printf '<details>\n<summary><strong>%s</strong> — <code>%s</code></summary>\n\n' "$h" "$size_line"
    else
      printf '<details>\n<summary><strong>%s</strong></summary>\n\n' "$h"
    fi
    printf '```text\n%s\n```\n\n</details>\n\n' "$diff_out"
  done
} > /tmp/pr-comment.md

GH_TOKEN="$BOT_TOKEN" gh pr comment "$PR_NUMBER" --body-file /tmp/pr-comment.md

if [ "$(GH_TOKEN="$PR_READY_TOKEN" gh pr view "$PR_NUMBER" --json isDraft -q .isDraft)" = "true" ]; then
  GH_TOKEN="$PR_READY_TOKEN" gh pr ready "$PR_NUMBER"
fi
