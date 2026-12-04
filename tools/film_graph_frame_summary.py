"""Summarize graph Profile phase timings without treating them as presents."""

import argparse
import csv
import json
import math
import sys
from pathlib import Path


def durations(frames, field, budget):
    values = sorted(frame[field] for frame in frames)
    result = {
        f"{field}_{label}_ms": round(values[math.ceil(len(values) * fraction) - 1] / 1000, 3)
        for label, fraction in (("p50", .5), ("p95", .95), ("p99", .99), ("max", 1))
    }
    result[f"{field}_over_pct"] = round(100 * sum(value > budget for value in values) / len(values), 3)
    return result


def summarize(path, hz):
    payload = json.loads(path.read_text(encoding="utf-8-sig"))
    if payload.get("overflow"):
        raise ValueError(f"Incomplete timing buffer in {path.name}")
    budget = 1_000_000 / hz
    for phase in payload["phases"]:
        frames = sorted(
            (frame for frame in payload["frames"] if phase["begin"] <= frame["start"] < phase["end"]),
            key=lambda frame: frame["start"],
        )
        row = dict(
            run=payload["run"], mode=payload.get("mode", "production"),
            phase=phase["name"], fixture=payload["count"],
            mounted_cards=phase.get("mountedCards", ""), frames=len(frames),
            seconds=round((phase["end"] - phase["begin"]) / 1_000_000, 3),
            width=payload["size"][0], height=payload["size"][1], dpr=payload["dpr"],
            texture_bytes=payload.get("textureBytes", ""), image_bytes=phase.get("cacheBytes", ""),
            rss_bytes=phase.get("rss", ""), generation_us=payload.get("generationMicros", ""),
        )
        for field in ("build", "raster", "total"):
            if frames:
                row.update(durations(frames, field, budget))
            else:
                row.update({f"{field}_{key}": "" for key in ("p50_ms", "p95_ms", "p99_ms", "max_ms", "over_pct")})
        longest = streak = slow = 0
        for frame in frames:
            if max(frame["build"], frame["raster"]) > budget:
                streak += 1
                slow += 1
                longest = max(longest, streak)
            else:
                streak = 0
        row.update(
            either_over_pct=round(slow * 100 / len(frames), 3) if frames else "",
            consecutive_slow=longest if frames else "",
        )
        yield row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--hz", type=float, required=True)
    parser.add_argument("inputs", nargs="+", type=Path)
    args = parser.parse_args()
    if args.hz <= 0:
        parser.error("--hz must be positive")
    paths = [item for path in args.inputs for item in (sorted(path.glob("*.json")) if path.is_dir() else [path])]
    rows = [row for path in paths for row in summarize(path, args.hz)]
    if not rows:
        parser.error("no phase timings found")
    writer = csv.DictWriter(sys.stdout, fieldnames=list(rows[0]), lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)


if __name__ == "__main__":
    main()
