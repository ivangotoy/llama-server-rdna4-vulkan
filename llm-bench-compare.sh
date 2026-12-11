#!/usr/bin/env bash
# Compare two llm-bench.sh result files (.jsonl) by tokens per second.
set -euo pipefail

usage() {
  cat <<EOF
Usage: $0 A.jsonl B.jsonl
       $0 -h | --help

Prints the runs, average and median tokens per second of two llm-bench.sh
result files and how much faster A is than B, in percent of B.
EOF
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac
if [[ $# -ne 2 ]]; then
  usage >&2
  exit 1
fi
for f in "$1" "$2"; do
  if [[ ! -r $f || ! -f $f ]]; then
    echo "ERROR: cannot read $f" >&2
    exit 1
  fi
done

python3 -I - "$1" "$2" <<'PYEOF'
import json, math, statistics, sys

def load(path):
    tps, names = [], set()
    with open(path, encoding="utf-8", errors="replace") as fh:
        for n, line in enumerate(fh, 1):
            if not line.strip():
                continue
            try:
                r = json.loads(line)
                v = r["tps"]
            except Exception:
                sys.exit(f"ERROR: {path}:{n}: not an llm-bench.sh result line")
            if type(v) not in (int, float) or not math.isfinite(v) or v < 0:
                sys.exit(f"ERROR: {path}:{n}: tps is not a number")
            tps.append(float(v))
            names.add(str(r.get("backend", "?")))
    if not tps:
        sys.exit(f"ERROR: {path}: no result lines")
    name = "".join(c for c in "/".join(sorted(names)) if c.isprintable())[:40] or "?"
    return name, tps

rows = [load(p) for p in sys.argv[1:3]]
for tag, (name, tps) in zip("AB", rows):
    print(f"{tag}: {name:<12} runs={len(tps):<3} avg tok/s={statistics.mean(tps):.1f}  median={statistics.median(tps):.1f}")
(a_name, a), (b_name, b) = rows
am, bm = statistics.mean(a), statistics.mean(b)
if bm == 0:
    sys.exit("ERROR: B has an average of 0 tok/s")
d = (am / bm - 1) * 100
word = "faster" if d >= 0 else "slower"
print(f"A ({a_name}) is {abs(d):.1f}% {word} than B ({b_name}) by average tok/s")
PYEOF
