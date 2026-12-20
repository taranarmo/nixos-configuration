#!/usr/bin/env python3
"""Analyze uncached NixOS derivations and plan conflict-free CI fan-out shards."""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from collections import defaultdict
from pathlib import Path
from typing import Any

ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
DRY_RUN_HEADER_RE = re.compile(
    r"^(?:this derivation|these (\d+) derivations) will be built:$"
)
STORE_DRV_RE = re.compile(r"^/nix/store/[^/\s]+\.drv$")
HASH_PREFIX_RE = re.compile(r"^[0-9a-df-np-sv-z]{32}-(.+)$")
BUILD_TOOL_RE = re.compile(
    r"^(?:cmake|meson|ninja|rustc|cargo|go(?!-md2man)|zig|ghc|ocaml|bazel|scons|"
    r"autoconf|automake|clang-wrapper|nvcc|cuda_nvcc|maturin|cython|"
    r"bison|flex|kmod|nasm|yasm)(?:-|\d|\.|$)"
)
CHUNK_SIZE = 200


def norm_store(path: str) -> str:
    return path if path.startswith("/nix/store/") else f"/nix/store/{path}"


def strip_hash(path: str) -> str:
    base = os.path.basename(path)
    m = HASH_PREFIX_RE.match(base)
    return m.group(1) if m else base


def drv_display_name(path: str) -> str:
    name = strip_hash(path)
    return name[:-4] if name.endswith(".drv") else name


def is_truthy(val: Any) -> bool:
    if val is True:
        return True
    if isinstance(val, str):
        return val.lower() in ("1", "true")
    return False


def is_disallowed_substitutes(val: Any) -> bool:
    if val is None:
        return False
    if val is False:
        return True
    if isinstance(val, str):
        return val.lower() in ("", "0", "false")
    return False


def parse_dry_run_log(log_text: str) -> list[str]:
    expected_count: int | None = None
    drvs: list[str] = []
    seen: set[str] = set()
    in_block = False

    for raw_line in log_text.splitlines():
        line = ANSI_RE.sub("", raw_line)
        stripped = line.strip()
        if not in_block:
            m = DRY_RUN_HEADER_RE.match(stripped)
            if m:
                expected_count = int(m.group(1)) if m.group(1) is not None else 1
                in_block = True
            continue
        if line[:1].isspace() and STORE_DRV_RE.match(stripped):
            if stripped not in seen:
                seen.add(stripped)
                drvs.append(stripped)
        else:
            break

    if expected_count is not None and len(drvs) != expected_count:
        raise ValueError(
            f"dry-run parse mismatch: header advertised {expected_count} "
            f"derivations, parsed {len(drvs)}"
        )
    return drvs


def fetch_derivations(nix_bin: str, drvs: list[str]) -> dict[str, dict[str, Any]]:
    result: dict[str, dict[str, Any]] = {}
    for i in range(0, len(drvs), CHUNK_SIZE):
        chunk = drvs[i : i + CHUNK_SIZE]
        proc = subprocess.run(
            [nix_bin, "derivation", "show", *chunk],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            raise RuntimeError(
                f"nix derivation show failed (rc={proc.returncode}): "
                f"{proc.stderr.strip()}"
            )
        raw = json.loads(proc.stdout)
        derivs = raw.get("derivations", raw) if isinstance(raw, dict) else {}
        if not isinstance(derivs, dict):
            raise ValueError("unexpected nix derivation show JSON structure")
        for key, drv in derivs.items():
            full = norm_store(key)
            result[full] = normalize_derivation(drv)
    return result


def normalize_derivation(drv: dict[str, Any]) -> dict[str, Any]:
    env = drv.get("env") or {}
    if not isinstance(env, dict):
        env = {}
    structured = drv.get("structuredAttrs")
    if isinstance(structured, dict):
        attrs = {**env, **structured}
    elif "__json" in env and isinstance(env["__json"], str):
        parsed_json = json.loads(env["__json"])
        attrs = {**env, **parsed_json} if isinstance(parsed_json, dict) else env
    else:
        attrs = env

    # Normalize inputDrvs across Nix v4 (inputs.drvs.<basename>.outputs)
    # and Nix/Lix v1 (inputDrvs.<fullpath>: [outputs])
    inputs_obj = drv.get("inputs")
    if isinstance(inputs_obj, dict) and isinstance(inputs_obj.get("drvs"), dict):
        raw_in_drvs = inputs_obj["drvs"]
    else:
        raw_in_drvs = drv.get("inputDrvs") or {}

    input_drvs: dict[str, set[str]] = {}
    if isinstance(raw_in_drvs, dict):
        for dep_key, dep_val in raw_in_drvs.items():
            dep_path = norm_store(dep_key)
            if isinstance(dep_val, dict):
                outs = set(dep_val.get("outputs") or [])
            elif isinstance(dep_val, list):
                outs = set(dep_val)
            else:
                outs = set()
            input_drvs[dep_path] = outs

    outputs = drv.get("outputs") or {}
    if not isinstance(outputs, dict):
        outputs = {}

    return {
        "attrs": attrs,
        "outputs": outputs,
        "input_drvs": input_drvs,
    }


def is_heavy(norm_drv: dict[str, Any]) -> bool:
    attrs = norm_drv["attrs"]
    outputs = norm_drv["outputs"]
    input_drvs = norm_drv["input_drvs"]

    is_fod = any(
        isinstance(o, dict) and (bool(o.get("hash")) or bool(o.get("hashAlgo")))
        for o in outputs.values()
    )
    if is_fod:
        return False
    if is_truthy(attrs.get("preferLocalBuild")):
        return False
    if is_disallowed_substitutes(attrs.get("allowSubstitutes")):
        return False
    if is_truthy(attrs.get("dontBuild")):
        return False
    if attrs.get("buildCommand") or attrs.get("buildCommandPath"):
        return False

    has_src = bool(
        attrs.get("src")
        or attrs.get("srcs")
        or attrs.get("cargoDeps")
        or attrs.get("goModules")
    )
    if not has_src:
        return False

    has_build_tool = any(BUILD_TOOL_RE.match(strip_hash(dep)) for dep in input_drvs)
    stdenv_val = attrs.get("stdenv")
    stdenv_base = os.path.basename(stdenv_val) if isinstance(stdenv_val, str) and stdenv_val else ""
    has_compiling_stdenv = bool(stdenv_base) and "-no-cc" not in stdenv_base
    par_build = is_truthy(attrs.get("enableParallelBuilding"))
    return has_build_tool or (has_compiling_stdenv and par_build)


def compute_heavy_deps(
    uncached_set: set[str],
    heavy_set: set[str],
    derivs: dict[str, dict[str, Any]],
) -> dict[str, set[str]]:
    # Iterative post-order DFS; memoizes only heavy_set members (including self if heavy)
    # while still traversing through non-heavy uncached nodes.
    memo: dict[str, set[str]] = {}
    for root in sorted(uncached_set):
        if root in memo:
            continue
        stack: list[tuple[str, bool]] = [(root, False)]
        in_stack: set[str] = {root}
        while stack:
            node, expanded = stack.pop()
            if node in memo:
                in_stack.discard(node)
                continue
            drv = derivs.get(node)
            children = (
                [dep for dep in drv["input_drvs"] if dep in uncached_set]
                if drv is not None
                else []
            )
            if not expanded:
                stack.append((node, True))
                for dep in children:
                    if dep not in memo and dep not in in_stack:
                        stack.append((dep, False))
                        in_stack.add(dep)
            else:
                deps: set[str] = {node} if node in heavy_set else set()
                for dep in children:
                    dep_set = memo.get(dep)
                    if dep_set:
                        deps.update(dep_set)
                memo[node] = deps
                in_stack.discard(node)
    return memo


def compute_components(
    maximal: list[str],
    heavy_deps: dict[str, set[str]],
) -> list[list[str]]:
    # Union-find over maximal heavy derivations sharing any uncached heavy dep
    parent = {m: m for m in maximal}

    def find(x: str) -> str:
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    def union(a: str, b: str) -> None:
        ra, rb = find(a), find(b)
        if ra != rb:
            if ra < rb:
                parent[rb] = ra
            else:
                parent[ra] = rb

    heavy_dep_to_max: dict[str, list[str]] = defaultdict(list)
    for m in maximal:
        for h in heavy_deps[m]:
            heavy_dep_to_max[h].append(m)

    for group in heavy_dep_to_max.values():
        first = group[0]
        for other in group[1:]:
            union(first, other)

    buckets: dict[str, list[str]] = defaultdict(list)
    for m in maximal:
        buckets[find(m)].append(m)

    return [sorted(c) for _, c in sorted(buckets.items(), key=lambda kv: sorted(kv[1])[0])]


def load_eval_hosts(eval_jsonl: Path) -> list[tuple[str, str]]:
    hosts: list[tuple[str, str]] = []
    for raw_line in eval_jsonl.read_text().splitlines():
        line = raw_line.strip()
        if not line:
            continue
        row = json.loads(line)
        attr_path = row.get("attrPath")
        drv_path = row.get("drvPath")
        if (
            isinstance(attr_path, list)
            and len(attr_path) == 1
            and isinstance(attr_path[0], str)
            and isinstance(drv_path, str)
            and drv_path
        ):
            hosts.append((attr_path[0], norm_store(drv_path)))
    return sorted(hosts)


def compute_ownership_and_outputs(
    hosts: list[tuple[str, str]],
    uncached_set: set[str],
    derivs: dict[str, dict[str, Any]],
) -> tuple[dict[str, set[str]], dict[str, set[str]]]:
    owners: dict[str, set[str]] = defaultdict(set)
    demanded_outputs: dict[str, set[str]] = defaultdict(set)

    for host, top_drv in hosts:
        if top_drv not in uncached_set:
            continue
        demanded_outputs[top_drv].add("out")
        visited: set[str] = set()
        stack: list[str] = [top_drv]
        while stack:
            cur = stack.pop()
            if cur in visited:
                continue
            visited.add(cur)
            owners[cur].add(host)
            drv = derivs.get(cur)
            if drv is None:
                continue
            for dep, outs in drv["input_drvs"].items():
                if dep in uncached_set:
                    if outs:
                        demanded_outputs[dep].update(outs)
                    if dep not in visited:
                        stack.append(dep)
    return owners, demanded_outputs


def minimal_host_cover(
    target_drvs: list[str], owners: dict[str, set[str]]
) -> list[str]:
    uncovered = set(target_drvs)
    chosen: list[str] = []
    candidate_hosts = sorted(set().union(*(owners[d] for d in target_drvs)))

    while uncovered:
        best_host = min(
            candidate_hosts,
            key=lambda h: (-sum(1 for d in uncovered if h in owners[d]), h),
        )
        if not any(best_host in owners[d] for d in uncovered):
            break
        chosen.append(best_host)
        uncovered = {d for d in uncovered if best_host not in owners[d]}
        candidate_hosts.remove(best_host)
    return sorted(chosen)


def format_label(drvs: list[str]) -> str:
    names = [drv_display_name(d) for d in drvs]
    if len(names) <= 2:
        label = ", ".join(names)
    else:
        label = f"{names[0]}, {names[1]} (+{len(names) - 2} more)"
    if len(label) > 60:
        label = label[:57] + "..."
    return label


def plan_fanout(
    eval_jsonl: Path,
    dry_run_log: Path,
    max_workers: int,
    min_components: int,
    nix_bin: str,
) -> dict[str, Any]:
    if max_workers < 2:
        return {
            "fanout": False,
            "matrix": {"include": []},
            "reason": f"max_workers ({max_workers}) < 2",
        }

    uncached = parse_dry_run_log(dry_run_log.read_text())
    if len(uncached) < 2:
        return {
            "fanout": False,
            "matrix": {"include": []},
            "reason": f"fewer than 2 uncached derivations ({len(uncached)})",
        }

    uncached_set = set(uncached)
    derivs = fetch_derivations(nix_bin, uncached)
    missing = sorted(uncached_set - set(derivs.keys()))
    if missing:
        raise ValueError(
            f"nix derivation show omitted {len(missing)} derivations (e.g. {missing[0]})"
        )

    heavy_set = {d for d in uncached if is_heavy(derivs[d])}
    if len(heavy_set) < 2:
        return {
            "fanout": False,
            "matrix": {"include": []},
            "reason": f"only {len(heavy_set)} heavy uncached derivation(s)",
        }

    heavy_deps = compute_heavy_deps(uncached_set, heavy_set, derivs)
    maximal = sorted(
        h
        for h in heavy_set
        if not any(h != other and h in heavy_deps[other] for other in heavy_set)
    )
    components = compute_components(maximal, heavy_deps)
    if len(components) < min_components:
        return {
            "fanout": False,
            "matrix": {"include": []},
            "reason": (
                f"only {len(components)} independent heavy component(s) "
                f"(need >= {min_components})"
            ),
        }

    hosts = load_eval_hosts(eval_jsonl)
    owners, demanded_outputs = compute_ownership_and_outputs(
        hosts, uncached_set, derivs
    )
    unowned = [m for m in maximal if not owners[m]]
    if unowned:
        raise ValueError(
            f"maximal heavy derivation(s) unreachable from evaluated uncached hosts: "
            f"{[drv_display_name(m) for m in unowned]}"
        )

    comp_entries = []
    for comp in components:
        heavy_closure = set().union(*(heavy_deps[m] for m in comp))
        comp_hosts = set().union(*(owners[m] for m in comp))
        comp_entries.append(
            {
                "drvs": comp,
                "weight": len(heavy_closure),
                "hosts": comp_hosts,
            }
        )
    # Longest-processing-time (largest heavy closure) first
    comp_entries.sort(key=lambda e: (-e["weight"], -len(e["drvs"]), e["drvs"][0]))

    num_workers = min(len(comp_entries), max_workers)
    bins: list[dict[str, Any]] = [
        {"weight": 0, "drvs": [], "hosts": set()} for _ in range(num_workers)
    ]
    for entry in comp_entries:
        best_idx = min(
            range(num_workers),
            key=lambda i: (
                bins[i]["weight"],
                -len(bins[i]["hosts"] & entry["hosts"]),
                i,
            ),
        )
        bins[best_idx]["weight"] += entry["weight"]
        bins[best_idx]["drvs"].extend(entry["drvs"])
        bins[best_idx]["hosts"].update(entry["hosts"])

    include = []
    weights: dict[str, int] = {}
    for idx, b in enumerate(bins, start=1):
        worker_drvs = sorted(b["drvs"])
        worker_hosts = minimal_host_cover(worker_drvs, owners)
        targets = [
            f"{m}^{','.join(sorted(demanded_outputs[m] or {'out'}))}"
            for m in worker_drvs
        ]
        worker_id = f"worker-{idx}"
        weights[worker_id] = b["weight"]
        include.append(
            {
                "id": worker_id,
                "label": format_label(worker_drvs),
                "hosts": worker_hosts,
                "targets": targets,
            }
        )

    return {
        "fanout": True,
        "matrix": {"include": include},
        "reason": f"{len(components)} independent heavy components packed into {num_workers} workers",
        "stats": {
            "uncached": len(uncached),
            "heavy": len(heavy_set),
            "maximal": len(maximal),
            "components": len(components),
            "worker_weights": weights,
        },
    }


def write_summary(summary_path: Path, plan: dict[str, Any]) -> None:
    lines = ["### Fan-out plan\n"]
    if not plan["fanout"]:
        lines.append(f"Fan-out disabled: {plan['reason']}.\n")
    else:
        stats = plan.get("stats", {})
        weights = stats.get("worker_weights", {})
        lines.append(f"{plan['reason']} ({stats.get('heavy', 0)} heavy / {stats.get('uncached', 0)} uncached derivations).\n")
        lines.append("| Worker | Heavy Targets | Weight | Hosts |")
        lines.append("| --- | --- | --- | --- |")
        for item in plan["matrix"]["include"]:
            target_names = ", ".join(
                f"`{drv_display_name(t.split('^', 1)[0])}`" for t in item["targets"]
            )
            host_names = ", ".join(f"`{h}`" for h in item["hosts"])
            lines.append(
                f"| `{item['id']}` | {target_names} | {weights.get(item['id'], 0)} | {host_names} |"
            )
        lines.append("")
    with summary_path.open("a") as f:
        f.write("\n".join(lines) + "\n")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--eval-jsonl", type=Path, required=True)
    parser.add_argument("--dry-run-log", type=Path, required=True)
    parser.add_argument("--max-workers", type=int, default=4)
    parser.add_argument("--min-components", type=int, default=2)
    parser.add_argument("--out-json", type=Path, required=True)
    parser.add_argument("--summary-file", type=Path, default=None)
    parser.add_argument("--nix-bin", default="nix")
    parser.add_argument("--strict", action="store_true")
    args = parser.parse_args()

    try:
        plan = plan_fanout(
            eval_jsonl=args.eval_jsonl,
            dry_run_log=args.dry_run_log,
            max_workers=args.max_workers,
            min_components=args.min_components,
            nix_bin=args.nix_bin,
        )
    except Exception as exc:
        if args.strict:
            raise
        print(f"::warning::plan-fanout.py falling back to single runner: {exc}", file=sys.stderr)
        plan = {
            "fanout": False,
            "matrix": {"include": []},
            "reason": f"fallback due to error: {exc}",
        }

    compact = json.dumps(plan, separators=(",", ":"))
    assert "\n" not in compact, "plan JSON must be single-line"
    args.out_json.write_text(compact + "\n")

    if args.summary_file is not None:
        write_summary(args.summary_file, plan)

    print(f"fanout={str(plan['fanout']).lower()}: {plan['reason']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
