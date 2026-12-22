#!/usr/bin/env bash
set -euo pipefail

repo_dir="${1:-.}"
out_link="${2:-/tmp/tack-patched}"
lock_file="${repo_dir}/.tack/pins.lock.json"

if [ ! -f "$lock_file" ]; then
  exit 0
fi

mapfile -t patched_pins < <(
  jq -r 'to_entries[] | select(.value | type == "object" and has("patched")) | .key' "$lock_file"
)
if [ "${#patched_pins[@]}" -eq 0 ]; then
  exit 0
fi

echo "Materializing patched tack pin(s) for ${repo_dir}: ${patched_pins[*]}"
args=()
for p in "${patched_pins[@]}"; do
  args+=(-A "_patched.${p}")
done
nix-build "${repo_dir}/.tack" "${args[@]}" -o "$out_link"
