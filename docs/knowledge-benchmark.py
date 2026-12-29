"""Measure private top-five hit rate without recording query text in the repository."""
import json
import statistics
import subprocess
import sys
import time

samples = []
for line in sys.stdin:
    query, expected = line.rstrip("\n").split("\t")
    start = time.monotonic()
    response = subprocess.check_output(["knowledge", "search", query, "--limit", "5"])
    elapsed = time.monotonic() - start
    hits = json.loads(response)
    ids = [entry["id"] for entry in hits["results"]]
    rank = ids.index(expected) + 1 if expected in ids else None
    samples.append((rank, elapsed, len(response)))
    print(json.dumps(dict(rank=rank, seconds=elapsed, size=len(response), warnings=hits["warnings"])))
if not samples:
    sys.exit("Expected one query and ID separated by a tab per line.")
print(json.dumps(dict(
    top5=sum(bool(r) for r, _, _ in samples) / len(samples),
    median_seconds=statistics.median(t for _, t, _ in samples),
    average_bytes=statistics.mean(n for _, _, n in samples),
)))
