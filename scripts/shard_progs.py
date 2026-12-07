#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Plan LPT-balanced test_progs shards, record per-test timings, and merge history."""

import argparse
import fnmatch
import glob
import heapq
import json
import os
import re
import statistics
import sys
import time
from pathlib import Path

DEFINE_TEST_RE = re.compile(r"^DEFINE_TEST\(([^)]+)\)")
ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
TEST_RESULT_RE = re.compile(r"^#(\d+)\s+([^:/\s]+):(OK|FAIL|SKIP)\b")


def parse_tests_h(tests_h_path: Path) -> list[tuple[int, str]]:
    tests = []
    with tests_h_path.open("r", encoding="utf-8") as f:
        for line in f:
            m = DEFINE_TEST_RE.match(line.strip())
            if m:
                tests.append((len(tests) + 1, m.group(1).strip()))
    return tests


def parse_denylist(denylist_path: Path | None) -> list[str]:
    if not denylist_path or not denylist_path.is_file():
        return []
    raw = denylist_path.read_text(encoding="utf-8").strip()
    if not raw:
        return []
    # Only whole-test patterns (without '/') skip the entire top-level test.
    return [tok.strip() for tok in raw.split(",") if tok.strip() and "/" not in tok]


def is_whole_test_denied(name: str, patterns: list[str]) -> bool:
    return any(fnmatch.fnmatchcase(name, pat) for pat in patterns)


def load_timings(path: Path | None) -> dict[str, float]:
    if not path or not path.is_file():
        return {}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(data, dict):
            return {
                str(k): max(0.0, float(v))
                for k, v in data.items()
                if isinstance(v, (int, float))
            }
    except (OSError, ValueError, TypeError):
        pass
    return {}


def cmd_plan(args: argparse.Namespace) -> int:
    tests = parse_tests_h(Path(args.tests_h))
    if not tests:
        print(f"::error::No DEFINE_TEST entries found in {args.tests_h}", file=sys.stderr)
        return 1

    num_shards = max(1, min(args.shards, len(tests)))
    denylist = parse_denylist(Path(args.denylist) if args.denylist else None)
    timings = load_timings(Path(args.timings) if args.timings else None)

    buckets: list[list[int]] = [[] for _ in range(num_shards)]
    bucket_est = [0.0] * num_shards

    if timings:
        known_vals = [v for v in timings.values() if v > 0.0]
        default_est = statistics.median(known_vals) if known_vals else 1.0

        weighted = []
        for num, name in tests:
            if is_whole_test_denied(name, denylist):
                est = 0.0
            else:
                est = timings.get(name, default_est)
            weighted.append((est, num, name))

        # LPT (Longest Processing Time first): assign slowest tests first to the
        # currently lightest shard.
        weighted.sort(key=lambda item: (-item[0], item[1]))
        heap = [(0.0, 0, idx) for idx in range(num_shards)]
        heapq.heapify(heap)

        for est, num, _ in weighted:
            cur_est, cur_cnt, idx = heapq.heappop(heap)
            buckets[idx].append(num)
            new_est = cur_est + est
            bucket_est[idx] = new_est
            heapq.heappush(heap, (new_est, cur_cnt + 1, idx))

        # Order shards heaviest-first (LJF) so GitHub Actions max-parallel queue
        # dispatches the slowest chunks immediately while fast runners drain the tail.
        ordered = sorted(
            zip(bucket_est, buckets),
            key=lambda pair: (-pair[0], -len(pair[1])),
        )
        bucket_est = [pair[0] for pair in ordered]
        buckets = [pair[1] for pair in ordered]

        mode = f"LPT+LJF ({len(timings)} historical timings, default={default_est:.2f}s)"
    else:
        # Cold start without historical timings: deterministic round-robin.
        for num, _ in tests:
            idx = (num - 1) % num_shards
            buckets[idx].append(num)
        mode = "round-robin (no historical timings yet)"

    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    for old in out_dir.glob("shard_*.nums"):
        old.unlink()

    print(f"Planned {len(tests)} top-level tests into {num_shards} shards via {mode}:")
    if timings:
        top_slow = [item for item in weighted if item[0] > 0.0][:10]
        if top_slow:
            print("Top 10 slowest tests:")
            for est, num, name in top_slow:
                print(f"  #{num:<4d} {name}: {est:.1f}s")
    for idx in range(num_shards):
        nums = sorted(buckets[idx])
        shard_id = idx + 1
        (out_dir / f"shard_{shard_id}.nums").write_text(
            ",".join(str(n) for n in nums) + "\n", encoding="utf-8"
        )
        est_info = f", est={bucket_est[idx]:.1f}s" if timings else ""
        print(f"  shard {shard_id:2d}: {len(nums):3d} tests{est_info}")

    shards_json = json.dumps(list(range(1, num_shards + 1)), separators=(",", ":"))
    if args.github_output:
        with open(args.github_output, "a", encoding="utf-8") as gh:
            gh.write(f"test_total={len(tests)}\n")
            gh.write(f"shard_total={num_shards}\n")
            gh.write(f"shards_json={shards_json}\n")
    return 0


def cmd_record(args: argparse.Namespace) -> int:
    log_path = Path(args.log)
    log_path.parent.mkdir(parents=True, exist_ok=True)
    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)

    timings: dict[str, float] = {}
    last_ts: float | None = None

    with log_path.open("w", encoding="utf-8", errors="replace") as log_f:
        for line in sys.stdin:
            sys.stdout.write(line)
            sys.stdout.flush()
            log_f.write(line)

            clean = ANSI_RE.sub("", line).replace("\r", "").strip()
            if not clean:
                continue

            now = time.monotonic()
            if last_ts is None and "./test_progs" in clean:
                last_ts = now
                continue

            m = TEST_RESULT_RE.match(clean)
            if m:
                name = m.group(2)
                if last_ts is not None:
                    timings[name] = round(max(0.0, now - last_ts), 3)
                last_ts = now

    out_path.write_text(
        json.dumps(timings, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    return 0


def cmd_merge(args: argparse.Namespace) -> int:
    merged = load_timings(Path(args.base) if args.base else None)
    alpha = args.alpha

    input_files = sorted(glob.glob(args.inputs, recursive=True))
    updated = 0
    for file_path in input_files:
        shard_timings = load_timings(Path(file_path))
        for name, dur in shard_timings.items():
            if name in merged:
                merged[name] = round(alpha * dur + (1.0 - alpha) * merged[name], 3)
            else:
                merged[name] = round(dur, 3)
            updated += 1

    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(
        json.dumps(merged, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    print(
        f"Merged {len(input_files)} timing file(s) ({updated} samples) -> "
        f"{len(merged)} tracked tests in {out_path}"
    )
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="LPT test_progs sharding helper")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_plan = sub.add_parser("plan", help="Compute LPT-balanced shard test lists")
    p_plan.add_argument("--tests-h", required=True)
    p_plan.add_argument("--denylist", default="")
    p_plan.add_argument("--timings", default="")
    p_plan.add_argument("--shards", type=int, default=10)
    p_plan.add_argument("--out-dir", required=True)
    p_plan.add_argument("--github-output", default=os.environ.get("GITHUB_OUTPUT", ""))
    p_plan.set_defaults(func=cmd_plan)

    p_rec = sub.add_parser("record", help="Tee stdin to log and record per-test timings")
    p_rec.add_argument("--log", required=True)
    p_rec.add_argument("--out", required=True)
    p_rec.set_defaults(func=cmd_record)

    p_merge = sub.add_parser("merge", help="Merge shard timing JSON files with EMA")
    p_merge.add_argument("--base", default="")
    p_merge.add_argument("--inputs", required=True)
    p_merge.add_argument("--out", required=True)
    p_merge.add_argument("--alpha", type=float, default=0.7)
    p_merge.set_defaults(func=cmd_merge)

    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
