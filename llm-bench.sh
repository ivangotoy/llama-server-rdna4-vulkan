#!/usr/bin/env bash
set -euo pipefail

HOST="${LLM_BENCH_HOST:-localhost}"
PORT="${LLM_BENCH_PORT:-8081}"
BACKEND="${1:-}"
RUNS="${2:-10}"
WARMUP="${LLM_BENCH_WARMUP:-2}"
OUT_DIR="${HOME}/llm-bench-results"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
MODEL="${LLM_BENCH_MODEL:-qwen3}"
MAX_TOKENS="${LLM_BENCH_MAX_TOKENS:-512}"

DEFAULT_PROMPT="You are a senior Linux systems engineer. Explain in detail how the Linux kernel manages memory pressure: describe the roles of kswapd, direct reclaim, OOM killer, and memory cgroups, and how they interact when a system approaches memory exhaustion. Include specific kernel tunable parameters relevant to each mechanism."
PROMPT="${LLM_BENCH_PROMPT:-$DEFAULT_PROMPT}"

usage() {
  cat <<EOF
Usage: $0 <llama|vllm|NAME> [runs=10]
       $0 -h | --help

Sends warmup requests and then RUNS measured chat requests to an
OpenAI-compatible server and writes the results to
${OUT_DIR}/NAME_<timestamp>.jsonl plus a summary file.
Start the server before running this.

Settings (environment variables, default in brackets):
  LLM_BENCH_HOST        server host name or address [localhost]
  LLM_BENCH_PORT        server port [8081]
  LLM_BENCH_MODEL       model name sent in each request [qwen3]
  LLM_BENCH_MAX_TOKENS  max tokens per reply [512]
  LLM_BENCH_WARMUP      warmup requests, not recorded [2]
  LLM_BENCH_PROMPT      prompt text [built-in Linux memory question]
EOF
}

case "$BACKEND" in
  -h|--help) usage; exit 0 ;;
  -*) echo "ERROR: unknown option: $BACKEND" >&2; usage >&2; exit 2 ;;
  "") usage; exit 1 ;;
esac

# need_int NAME VALUE MIN MAX: a setting must be a plain integer in range.
need_int() {
  if [[ ! $2 =~ ^[0-9]{1,9}$ ]] || (( 10#$2 < $3 || 10#$2 > $4 )); then
    echo "ERROR: $1 must be an integer from $3 to $4 (got '$2')" >&2
    exit 2
  fi
}
need_int LLM_BENCH_PORT "$PORT" 1 65535
need_int LLM_BENCH_MAX_TOKENS "$MAX_TOKENS" 1 1000000
need_int LLM_BENCH_WARMUP "$WARMUP" 0 1000
PORT=$((10#$PORT)) MAX_TOKENS=$((10#$MAX_TOKENS)) WARMUP=$((10#$WARMUP))
if [[ ! $HOST =~ ^[A-Za-z0-9._-]+$ && ! $HOST =~ ^\[[0-9A-Fa-f:.]+\]$ ]]; then
  echo "ERROR: LLM_BENCH_HOST must be a host name, an IPv4 address or a bracketed IPv6 address (got '$HOST')" >&2
  exit 2
fi
if [[ -z ${PROMPT//[[:space:]]/} ]]; then
  echo "ERROR: LLM_BENCH_PROMPT is empty" >&2
  exit 2
fi
BASE_URL="http://${HOST}:${PORT}"

# The request body is built once, before any timing, with json.dumps.
BODY=$(python3 -I -c '
import json, sys
model, prompt, max_tokens = sys.argv[1:]
print(json.dumps({"model": model,
                  "messages": [{"role": "user", "content": prompt.strip()}],
                  "max_tokens": int(max_tokens), "stream": False,
                  "temperature": 0, "seed": 42}))
' "$MODEL" "$PROMPT" "$MAX_TOKENS")

mkdir -p "$OUT_DIR"
RESULT_FILE="${OUT_DIR}/${BACKEND}_${TIMESTAMP}.jsonl"
SUMMARY_FILE="${OUT_DIR}/${BACKEND}_${TIMESTAMP}_summary.txt"

wait_for_ready() {
  local retries=30
  echo "Waiting for service at ${BASE_URL}..."
  for ((i=1; i<=retries; i++)); do
    if curl -sf "${BASE_URL}/v1/models" >/dev/null 2>&1; then
      echo "Service ready."
      return 0
    fi
    sleep 2
  done
  echo "ERROR: Service not ready after $((retries * 2))s" >&2
  exit 1
}

do_request() {
  local label="$1"
  local run_num="$2"

  local t_start t_end
  t_start=$(date +%s%3N)

  local response rc=0
  response=$(curl -sS -f \
    -X POST "${BASE_URL}/v1/chat/completions" \
    -H "Content-Type: application/json" \
    --data-binary "$BODY") || rc=$?
  if (( rc != 0 )); then
    echo "ERROR: ${label} request ${run_num} to ${BASE_URL}/v1/chat/completions failed (curl exit ${rc})" >&2
    exit "$rc"
  fi

  t_end=$(date +%s%3N)

  local elapsed_ms=$(( t_end - t_start ))
  local elapsed_s
  elapsed_s=$(echo "scale=3; $elapsed_ms / 1000" | bc)

  # The response is untrusted server output: token counts must be plain
  # integers (they reach shell arithmetic), finish_reason is reduced to
  # printable characters for the terminal line, the server-reported speed
  # (llama-server timings.predicted_per_second) must be a finite number.
  local prompt_tokens completion_tokens finish_reason server_tps tps
  read -r prompt_tokens completion_tokens finish_reason server_tps < <(printf '%s' "$response" | python3 -I -c '
import json, math, sys

def count(v):
    return v if type(v) is int and 0 <= v < 10**9 else 0

def rate(v):
    ok = type(v) in (int, float) and math.isfinite(v) and 0 <= v < 10**7
    return round(v, 2) if ok else None

try:
    d = json.load(sys.stdin)
except Exception:
    d = {}
u = d.get("usage") if isinstance(d, dict) else None
u = u if isinstance(u, dict) else {}
try:
    fr = str(d["choices"][0]["finish_reason"])
except Exception:
    fr = "unknown"
fr = "".join(c for c in fr if c.isprintable() and not c.isspace())[:40] or "unknown"
t = d.get("timings") if isinstance(d, dict) else None
st = rate(t.get("predicted_per_second")) if isinstance(t, dict) else None
print(count(u.get("prompt_tokens")), count(u.get("completion_tokens")), fr,
      "null" if st is None else st)
')

  tps=0
  if [[ "$completion_tokens" -gt 0 ]]; then
    tps=$(echo "scale=2; $completion_tokens / $elapsed_s" | bc)
  fi

  printf "  [%s %2d/%d]  in=%-4s out=%-4s tok  elapsed=%-7s s  tps=%-8s  finish=%s  server_tps=%s\n" \
    "$label" "$run_num" "$RUNS" "$prompt_tokens" "$completion_tokens" "$elapsed_s" "$tps" "$finish_reason" "$server_tps"

  if [[ "$label" != "warmup" ]]; then
    python3 -I -c '
import json, sys
b, run, pt, ct, ms, tps, fr, st = sys.argv[1:]
print(json.dumps({"backend": b, "run": int(run), "prompt_tokens": int(pt),
                  "completion_tokens": int(ct), "elapsed_ms": int(ms),
                  "tps": float(tps), "finish_reason": fr,
                  "server_tps": None if st == "null" else float(st)},
                 separators=(",", ":")))
' "$BACKEND" "$run_num" "$prompt_tokens" "$completion_tokens" "$elapsed_ms" "$tps" "$finish_reason" "$server_tps" \
      >> "$RESULT_FILE"
  fi
}

print_summary() {
  python3 -I - "$RESULT_FILE" "$BACKEND" <<'PYEOF'
import json, sys, statistics

f, backend = sys.argv[1], sys.argv[2]
rows = [json.loads(l) for l in open(f)]

tps  = [float(r["tps"])          for r in rows]
ela  = [r["elapsed_ms"] / 1000.0 for r in rows]
ctok = [r["completion_tokens"]   for r in rows]

w = 52
print(f"\n{'='*w}")
print(f"  SUMMARY  {backend.upper()}  ({len(rows)} runs, warmup excluded)")
print(f"{'='*w}")
print(f"  Output tokens  min={min(ctok)}  max={max(ctok)}  avg={statistics.mean(ctok):.1f}")
print(f"  Elapsed   (s)  min={min(ela):.2f}  max={max(ela):.2f}  avg={statistics.mean(ela):.2f}  stdev={statistics.stdev(ela):.3f}")
print(f"  Tok/s          min={min(tps):.1f}  max={max(tps):.1f}  avg={statistics.mean(tps):.1f}  median={statistics.median(tps):.1f}  stdev={statistics.stdev(tps):.2f}")
st = [r["server_tps"] for r in rows if isinstance(r.get("server_tps"), (int, float))]
if st:
    print(f"  Server tok/s   min={min(st):.1f}  max={max(st):.1f}  avg={statistics.mean(st):.1f}  median={statistics.median(st):.1f}  ({len(st)} of {len(rows)} runs reported)")
finishes = {}
for r in rows:
    finishes[r["finish_reason"]] = finishes.get(r["finish_reason"], 0) + 1
print(f"  Finish reasons {finishes}")
print(f"{'='*w}\n")
PYEOF
}

echo "============================================================"
echo "  Backend  : ${BACKEND}"
echo "  Server   : ${BASE_URL}"
echo "  Runs     : ${RUNS}  (+ ${WARMUP} warmup discarded)"
echo "  Model    : ${MODEL}"
echo "  MaxTok   : ${MAX_TOKENS}  |  Temp: 0  |  Seed: 42"
echo "  Output   : ${RESULT_FILE}"
echo "============================================================"

wait_for_ready

echo ""
echo "── Warmup (discarded) ──────────────────────────────────────"
for ((w=1; w<=WARMUP; w++)); do
  do_request "warmup" "$w"
  sleep 1
done

echo ""
echo "── Measured runs ───────────────────────────────────────────"
for ((r=1; r<=RUNS; r++)); do
  do_request "run" "$r"
  sleep 1
done

print_summary | tee "$SUMMARY_FILE"
echo "Raw    : ${RESULT_FILE}"
echo "Summary: ${SUMMARY_FILE}"
