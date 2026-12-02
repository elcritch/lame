#!/usr/bin/env python3
"""Summarize realized flips recorded on one CRTC at a fixed mode."""

import argparse
import json
import math
from pathlib import Path
import statistics


def summarize(lines):
  samples = [tuple(map(int, line.split())) for line in lines if line.strip()]
  if len(samples) < 3:
    raise ValueError("at least three completed page flips are required")
  intervals = []
  missed = 0
  for (sequence, timestamp), (next_sequence, next_timestamp) in zip(samples, samples[1:]):
    delta = (next_sequence - sequence) & 0xFFFFFFFF
    if not 0 < delta < (1 << 31) or next_timestamp <= timestamp:
      raise ValueError("timestamps and vblank sequence numbers must advance on one CRTC")
    missed += delta - 1
    intervals.append((next_timestamp - timestamp) / 1000)
  intervals.sort()
  return dict(completed_flips=len(samples), missed_vblanks=missed,
              median_ms=statistics.median(intervals), p95_ms=intervals[math.ceil(.95 * len(intervals)) - 1],
              p99_ms=intervals[math.ceil(.99 * len(intervals)) - 1], max_ms=intervals[-1])


if __name__ == "__main__":
  parser = argparse.ArgumentParser(description=__doc__)
  parser.add_argument("trace", type=Path, help="sequence and kernel timestamp in microseconds per line")
  args = parser.parse_args()
  try:
    with args.trace.open() as trace:
      print(json.dumps(summarize(trace), indent=2))
  except (OSError, ValueError) as error:
    parser.exit(1, f"Could not summarize page flips: {error}\n")
