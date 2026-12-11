#!/usr/bin/env bash
set -euo pipefail

HOST="${LLM_BENCH_HOST:-localhost}"
PORT="${LLM_BENCH_PORT:-8081}"
BACKEND="${1:-}"
RUNS="${2:-10}"
WARMUP="${LLM_BENCH_WARMUP:-2}"
OUT_DIR="${HOME}/llm-bench-results"
MODEL="${LLM_BENCH_MODEL:-qwen3}"
MAX_TOKENS="${LLM_BENCH_MAX_TOKENS:-512}"

DEFAULT_PROMPT="You are a senior Linux systems engineer. Explain in detail how the Linux kernel manages memory pressure: describe the roles of kswapd, direct reclaim, OOM killer, and memory cgroups, and how they interact when a system approaches memory exhaustion. Include specific kernel tunable parameters relevant to each mechanism."
PROMPT="${LLM_BENCH_PROMPT:-$DEFAULT_PROMPT}"
STREAM="${LLM_BENCH_STREAM:-0}"
# The key stays a shell variable: it is not passed on in the environment
# of curl or python3, and reaches curl only as a config on stdin.
# A variable inherited from the environment keeps its export flag on a new
# assignment, so drop these names first.
unset API_KEY CURL_CFG CURL_AUTH
API_KEY="${LLM_BENCH_API_KEY:-}"
unset LLM_BENCH_API_KEY

usage() {
  cat <<EOF
Usage: $0 <llama|vllm|NAME> [runs=10]
       $0 -h | --help

Sends warmup requests and then RUNS measured chat requests (a whole
number from 1 to 100000) to an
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
  LLM_BENCH_STREAM      1 = stream the reply and record the time to the first token [0]
  LLM_BENCH_API_KEY     API key, sent as an Authorization: Bearer header [none]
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
need_int "runs (second argument)" "$RUNS" 1 100000
PORT=$((10#$PORT)) MAX_TOKENS=$((10#$MAX_TOKENS)) WARMUP=$((10#$WARMUP)) RUNS=$((10#$RUNS))
if [[ ! $HOST =~ ^[A-Za-z0-9._-]+$ && ! $HOST =~ ^\[[0-9A-Fa-f:.]+\]$ ]]; then
  echo "ERROR: LLM_BENCH_HOST must be a host name, an IPv4 address or a bracketed IPv6 address (got '$HOST')" >&2
  exit 2
fi
if [[ -z ${PROMPT//[[:space:]]/} ]]; then
  echo "ERROR: LLM_BENCH_PROMPT is empty" >&2
  exit 2
fi
if [[ $STREAM != 0 && $STREAM != 1 ]]; then
  echo "ERROR: LLM_BENCH_STREAM must be 0 or 1 (got '$STREAM')" >&2
  exit 2
fi
for tool in curl python3 bc date; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "ERROR: $tool is needed but was not found in PATH" >&2
    exit 1
  fi
done
if [[ $API_KEY == *[![:graph:]]* || $API_KEY == *[\"\\]* ]]; then
  echo "ERROR: LLM_BENCH_API_KEY must be printable characters without spaces, quotes or backslashes" >&2
  exit 2
fi
# curl reads the header from a config on stdin (-K -), so the key is not in
# its arguments; with no key curl gets no -K and ignores stdin.
CURL_AUTH=() CURL_CFG=
if [[ -n $API_KEY ]]; then
  CURL_AUTH=(-K -)
  CURL_CFG="header = \"Authorization: Bearer ${API_KEY}\""
fi
BASE_URL="http://${HOST}:${PORT}"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)

# The request body is built once, before any timing, with json.dumps.
BODY=$(python3 -I -c '
import json, sys
model, prompt, max_tokens, stream = sys.argv[1:]
body = {"model": model,
        "messages": [{"role": "user", "content": prompt.strip()}],
        "max_tokens": int(max_tokens), "stream": stream == "1",
        "temperature": 0, "seed": 42}
if stream == "1":
    body["stream_options"] = {"include_usage": True}
print(json.dumps(body))
' "$MODEL" "$PROMPT" "$MAX_TOKENS" "$STREAM")

# Streaming mode: reads the server-sent events and prints them as one JSON
# object shaped like a non-streamed reply, plus _ttft_ms: milliseconds from
# argv[1] (request start, epoch ms) to the first chunk with content.
SSE_READER='
import json, sys, time
t0 = int(sys.argv[1])
first = usage = timings = None
fr = "unknown"
for raw in sys.stdin.buffer:
    line = raw.decode("utf-8", "replace").strip()
    if not line.startswith("data:"):
        continue
    data = line[5:].strip()
    if data == "[DONE]":
        continue
    try:
        c = json.loads(data)
    except Exception:
        continue
    if not isinstance(c, dict):
        continue
    ch = c.get("choices")
    if isinstance(ch, list) and ch and isinstance(ch[0], dict):
        delta = ch[0].get("delta")
        if first is None and isinstance(delta, dict) and (delta.get("content") or delta.get("reasoning_content")):
            first = int(time.time() * 1000)
        if ch[0].get("finish_reason") is not None:
            fr = ch[0]["finish_reason"]
    if isinstance(c.get("usage"), dict):
        usage = c["usage"]
    if isinstance(c.get("timings"), dict):
        timings = c["timings"]
out = {"usage": usage or {}, "choices": [{"finish_reason": fr}],
       "_ttft_ms": None if first is None else max(0, first - t0)}
if timings is not None:
    out["timings"] = timings
print(json.dumps(out))
'

mkdir -p "$OUT_DIR"
RESULT_FILE="${OUT_DIR}/${BACKEND}_${TIMESTAMP}.jsonl"
SUMMARY_FILE="${OUT_DIR}/${BACKEND}_${TIMESTAMP}_summary.txt"
# Create the result file before any request and refuse an existing one
# (noclobber): a second run with the same name in the same second must not
# append to the first one's file. A run that fails leaves no empty file.
if ! ( set -C; : > "$RESULT_FILE" ) 2>/dev/null; then
  echo "ERROR: cannot create ${RESULT_FILE} (it exists, or NAME is not usable in a file name)" >&2
  exit 1
fi
trap '[[ -s $RESULT_FILE ]] || rm -f -- "$RESULT_FILE"' EXIT

wait_for_ready() {
  local retries=30
  echo "Waiting for service at ${BASE_URL}..."
  local code
  for ((i=1; i<=retries; i++)); do
    code=$(curl "${CURL_AUTH[@]}" -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 5 "${BASE_URL}/v1/models" <<<"$CURL_CFG" 2>/dev/null) || :
    case $code in
      2??) echo "Service ready."; return 0 ;;
      401|403)
        echo "ERROR: ${BASE_URL}/v1/models refused the request (HTTP ${code}); check LLM_BENCH_API_KEY" >&2
        exit 1 ;;
    esac
    sleep 2
  done
  echo "ERROR: Service not ready after ${retries} tries" >&2
  exit 1
}

do_request() {
  local label="$1"
  local run_num="$2"
  local total="$3"

  local t_start t_end
  t_start=$(date +%s%3N)

  local response rc=0
  if [[ $STREAM == 1 ]]; then
    # -N hands each event on at once so the reader sees the first token when it arrives.
    response=$(curl "${CURL_AUTH[@]}" -sS -f -N --connect-timeout 10 \
      -X POST "${BASE_URL}/v1/chat/completions" \
      -H "Content-Type: application/json" \
      --data-binary "$BODY" <<<"$CURL_CFG" | python3 -I -c "$SSE_READER" "$t_start") || rc=$?
  else
    response=$(curl "${CURL_AUTH[@]}" -sS -f --connect-timeout 10 \
      -X POST "${BASE_URL}/v1/chat/completions" \
      -H "Content-Type: application/json" \
      --data-binary "$BODY" <<<"$CURL_CFG") || rc=$?
  fi
  if (( rc != 0 )); then
    echo "ERROR: ${label} request ${run_num} to ${BASE_URL}/v1/chat/completions failed (curl exit ${rc})" >&2
    exit "$rc"
  fi

  t_end=$(date +%s%3N)

  local elapsed_ms=$(( t_end - t_start ))
  local elapsed_s
  elapsed_s=$(echo "scale=3; $elapsed_ms / 1000" | bc)

  # The response is untrusted server output: token counts must be plain
  # integers (they reach shell arithmetic; a reply without a usable
  # usage.completion_tokens stops the run instead of counting as 0 tok/s), finish_reason is reduced to
  # printable characters for the terminal line, the server-reported speed
  # (llama-server timings.predicted_per_second) must be a finite number;
  # _ttft_ms comes from the stream reader and is read only in streaming mode.
  local usable prompt_tokens completion_tokens finish_reason server_tps ttft_ms tps
  read -r usable prompt_tokens completion_tokens finish_reason server_tps ttft_ms < <(printf '%s' "$response" | python3 -I -c '
import json, math, sys

def count(v):
    return v if type(v) is int and 0 <= v < 10**9 else 0

def rate(v):
    ok = type(v) in (int, float) and math.isfinite(v) and 0 <= v < 10**7
    return round(v, 2) if ok else None

def ms(v):
    return v if type(v) is int and 0 <= v < 10**9 else None

try:
    d = json.loads(sys.stdin.buffer.read().decode("utf-8", "replace"))
except Exception:
    d = {}
u = d.get("usage") if isinstance(d, dict) else None
u = u if isinstance(u, dict) else {}
ct = u.get("completion_tokens")
usable = type(ct) is int and 0 <= ct < 10**9
try:
    fr = str(d["choices"][0]["finish_reason"])
except Exception:
    fr = "unknown"
fr = "".join(c for c in fr if c.isprintable() and not c.isspace())[:40] or "unknown"
t = d.get("timings") if isinstance(d, dict) else None
st = rate(t.get("predicted_per_second")) if isinstance(t, dict) else None
tt = ms(d.get("_ttft_ms")) if sys.argv[1:] == ["1"] and isinstance(d, dict) else None
print("ok" if usable else "bad", count(u.get("prompt_tokens")), count(ct), fr,
      "null" if st is None else st, "null" if tt is None else tt)
' "$STREAM")
  if [[ $usable != ok ]]; then
    echo "ERROR: ${label} request ${run_num} to ${BASE_URL}/v1/chat/completions returned no usable reply (no usage.completion_tokens count)" >&2
    exit 1
  fi

  tps=0
  if [[ "$completion_tokens" -gt 0 ]]; then
    tps=$(echo "scale=2; $completion_tokens / $elapsed_s" | bc)
  fi

  printf "  [%s %2d/%d]  in=%-4s out=%-4s tok  elapsed=%-7s s  tps=%-8s  finish=%s  server_tps=%s  ttft_ms=%s\n" \
    "$label" "$run_num" "$total" "$prompt_tokens" "$completion_tokens" "$elapsed_s" "$tps" "$finish_reason" "$server_tps" "$ttft_ms"

  if [[ "$label" != "warmup" ]]; then
    python3 -I -c '
import json, sys
b, run, pt, ct, ms, tps, fr, st, tt = sys.argv[1:]
print(json.dumps({"backend": b, "run": int(run), "prompt_tokens": int(pt),
                  "completion_tokens": int(ct), "elapsed_ms": int(ms),
                  "tps": float(tps), "finish_reason": fr,
                  "server_tps": None if st == "null" else float(st),
                  "ttft_ms": None if tt == "null" else int(tt)},
                 separators=(",", ":")))
' "$BACKEND" "$run_num" "$prompt_tokens" "$completion_tokens" "$elapsed_ms" "$tps" "$finish_reason" "$server_tps" "$ttft_ms" \
      >> "$RESULT_FILE"
  fi
}

print_summary() {
  python3 -I - "$RESULT_FILE" "$BACKEND" <<'PYEOF'
import json, sys, statistics

f, backend = sys.argv[1], sys.argv[2]
rows = [json.loads(l) for l in open(f)]

def sd(xs, spec):
    # the sample standard deviation needs two runs
    return format(statistics.stdev(xs), spec) if len(xs) > 1 else "n/a"

tps  = [float(r["tps"])          for r in rows]
ela  = [r["elapsed_ms"] / 1000.0 for r in rows]
ctok = [r["completion_tokens"]   for r in rows]

w = 52
print(f"\n{'='*w}")
print(f"  SUMMARY  {backend.upper()}  ({len(rows)} runs, warmup excluded)")
print(f"{'='*w}")
print(f"  Output tokens  min={min(ctok)}  max={max(ctok)}  avg={statistics.mean(ctok):.1f}")
print(f"  Elapsed   (s)  min={min(ela):.2f}  max={max(ela):.2f}  avg={statistics.mean(ela):.2f}  stdev={sd(ela, '.3f')}")
print(f"  Tok/s          min={min(tps):.1f}  max={max(tps):.1f}  avg={statistics.mean(tps):.1f}  median={statistics.median(tps):.1f}  stdev={sd(tps, '.2f')}")
st = [r["server_tps"] for r in rows if isinstance(r.get("server_tps"), (int, float))]
if st:
    print(f"  Server tok/s   min={min(st):.1f}  max={max(st):.1f}  avg={statistics.mean(st):.1f}  median={statistics.median(st):.1f}  ({len(st)} of {len(rows)} runs reported)")
tt = [r["ttft_ms"] for r in rows if isinstance(r.get("ttft_ms"), int)]
if tt:
    print(f"  TTFT (ms)      min={min(tt)}  max={max(tt)}  avg={statistics.mean(tt):.0f}  median={statistics.median(tt):.0f}")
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
echo "  MaxTok   : ${MAX_TOKENS}  |  Temp: 0  |  Seed: 42  |  Stream: ${STREAM}"
echo "  Output   : ${RESULT_FILE}"
echo "============================================================"

wait_for_ready

echo ""
echo "── Warmup (discarded) ──────────────────────────────────────"
for ((w=1; w<=WARMUP; w++)); do
  do_request "warmup" "$w" "$WARMUP"
  sleep 1
done

echo ""
echo "── Measured runs ───────────────────────────────────────────"
for ((r=1; r<=RUNS; r++)); do
  do_request "run" "$r" "$RUNS"
  sleep 1
done

print_summary | tee "$SUMMARY_FILE"
echo "Raw    : ${RESULT_FILE}"
echo "Summary: ${SUMMARY_FILE}"
