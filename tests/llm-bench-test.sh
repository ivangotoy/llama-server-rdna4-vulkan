#!/usr/bin/env bash
# Behaviour tests for llm-bench.sh against a stub endpoint (no GPU, no server).
# Usage: tests/llm-bench-test.sh [path/to/llm-bench.sh]
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT=$(cd "$(dirname "${1:-$HERE/../llm-bench.sh}")" && pwd)/$(basename "${1:-llm-bench.sh}")
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"
unset LLM_BENCH_HOST LLM_BENCH_PORT LLM_BENCH_MODEL LLM_BENCH_MAX_TOKENS LLM_BENCH_WARMUP LLM_BENCH_PROMPT LLM_BENCH_STREAM LLM_BENCH_API_KEY

# Stub curl: the readiness probe succeeds; a chat request appends "curl" to
# $CASE_DIR/events, saves its arguments NUL-separated in $CASE_DIR/args and
# prints $STUB_BODY (or fails with exit code $STUB_RC when that is set).
# STUB_SEQ="10 20 ..." gives the Nth request that many completion tokens.
cat > "$WORK/bin/curl" <<'EOF'
#!/usr/bin/env bash
# With -K - the config on stdin is saved to cfg-models / cfg-chat.
for a in "$@"; do case $a in */v1/models)
  [[ " $* " == *" -K - "* ]] && cat > "$CASE_DIR/cfg-models"
  # STUB_HANG: the readiness probe never answers unless curl has --max-time
  if [[ -n ${STUB_HANG:-} ]]; then
    for b in "$@"; do [[ $b == --max-time ]] && exit 28; done
    exec "$REAL_SLEEP" 30
  fi
  printf '%s' "${STUB_MODELS_CODE:-200}"
  exit 0 ;; esac; done
echo curl >> "$CASE_DIR/events"
printf '%s\0' "$@" > "$CASE_DIR/args"
env > "$CASE_DIR/curl-env"
[[ " $* " == *" -K - "* ]] && cat > "$CASE_DIR/cfg-chat"
if [[ -n ${STUB_RC:-} ]]; then
  echo "curl: (22) The requested URL returned error: 500" >&2
  exit "$STUB_RC"
fi
if [[ -n ${STUB_SEQ:-} ]]; then
  read -ra seq <<< "$STUB_SEQ"
  n=$(grep -c '^curl$' "$CASE_DIR/events")
  STUB_BODY="{\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":${seq[n - 1]}},\"choices\":[{\"finish_reason\":\"stop\"}]}"
fi
printf '%s' "$STUB_BODY"
EOF
real_sleep=$(command -v sleep) real_timeout=$(command -v timeout)
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/sleep"
# date and python3 append their name to $CASE_DIR/events, then run the real tool.
for tool in date python3; do
  real=$(command -v "$tool")
  {
    echo '#!/bin/sh'
    echo "echo $tool >> \"\$CASE_DIR/events\""
    echo "exec '$real' \"\$@\""
  } > "$WORK/bin/$tool"
done
chmod 755 "$WORK/bin/curl" "$WORK/bin/sleep" "$WORK/bin/date" "$WORK/bin/python3"
# With FAKE_CLOCK=1, date +%s%3N is a clock that moves 500 ms per call.
real_date=$(command -v date)
cat > "$WORK/bin/date" <<EOF
#!/bin/sh
echo date >> "\$CASE_DIR/events"
if [ -n "\${STAMP:-}" ] && [ "\$1" = "+%Y%m%d_%H%M%S" ]; then echo "\$STAMP"; exit 0; fi
if [ -n "\${FAKE_CLOCK:-}" ] && [ "\$1" = "+%s%3N" ]; then
  n=\$(cat "\$CASE_DIR/clock" 2>/dev/null || echo 0)
  n=\$((n + 500))
  echo "\$n" > "\$CASE_DIR/clock"
  echo "\$n"
  exit 0
fi
exec '$real_date' "\$@"
EOF

# PATH without bc: the stubs and the tools the script and the stubs need
mkdir -p "$WORK/nobc"
for tool in curl sleep date python3; do ln -s "$WORK/bin/$tool" "$WORK/nobc/$tool"; done
for tool in bash cat mkdir tee rm env; do ln -s "$(command -v "$tool")" "$WORK/nobc/$tool"; done

PASS=0 FAIL=0
ok()  { PASS=$((PASS + 1)); echo "ok   - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }

# run <case> <body> [args...]: runs the script (default args: llama 2) with a
# fresh HOME and cwd (RUN_CWD overrides the cwd), the extra environment in
# CASE_ENV and the command prefix RUN_PREFIX (e.g. timeout); sets RC and
# CASE_DIR, then clears CASE_ENV, RUN_CWD and RUN_PREFIX. RUN_PATH replaces
# the PATH (default: the stubs first, then the caller's PATH).
CASE_ENV=()
RUN_CWD=
RUN_PREFIX=()
RUN_PATH=
run() {
  CASE_DIR="$WORK/$1"
  local body=$2
  shift 2
  [[ $# -gt 0 ]] || set -- llama 2
  mkdir -p "$CASE_DIR/home" "$CASE_DIR/cwd"
  ( cd "${RUN_CWD:-$CASE_DIR/cwd}" && "${RUN_PREFIX[@]}" env "${CASE_ENV[@]}" CASE_DIR="$CASE_DIR" HOME="$CASE_DIR/home" \
      PATH="${RUN_PATH:-$WORK/bin:$PATH}" STUB_BODY="$body" bash "$SCRIPT" "$@" ) > "$CASE_DIR/out" 2>&1
  RC=$?
  CASE_ENV=()
  RUN_CWD=
  RUN_PREFIX=()
  RUN_PATH=
}

# jsonl_ok <dir> [lines=2]: every result line is a JSON object without duplicate keys
jsonl_ok() {
  python3 -I - "${2:-2}" "$1"/home/llm-bench-results/*.jsonl <<'PYEOF'
import json, sys
def pairs(p):
    keys = [k for k, _ in p]
    if len(keys) != len(set(keys)):
        raise ValueError("duplicate key")
    return dict(p)
def no_constant(c):
    raise ValueError("not JSON: " + c)
n = 0
for f in sys.argv[2:]:
    for line in open(f):
        json.loads(line, object_pairs_hook=pairs, parse_constant=no_constant)
        n += 1
sys.exit(0 if n == int(sys.argv[1]) else 1)
PYEOF
}

# jsonl_get <expr>: prints a Python expression over the result lines (list r)
jsonl_get() {
  python3 -I - "$1" "$CASE_DIR"/home/llm-bench-results/*.jsonl <<'PYEOF'
import json, sys
r = [json.loads(l) for f in sys.argv[2:] for l in open(f)]
print(eval(sys.argv[1], {"r": r}))
PYEOF
}

# body_get <expr>: prints a Python expression over the last chat request:
# its curl arguments (list a) and JSON body (dict b)
body_get() {
  python3 -I - "$1" "$CASE_DIR/args" <<'PYEOF'
import json, sys
a = open(sys.argv[2]).read().split("\0")[:-1]
i = next(i for i, x in enumerate(a) if x in ("-d", "--data", "--data-binary"))
b = json.loads(a[i + 1])
print(eval(sys.argv[1], {"a": a, "b": b}))
PYEOF
}

GOOD='{"usage":{"prompt_tokens":5,"completion_tokens":7},"choices":[{"finish_reason":"stop"}]}'

# 1. normal response
run normal "$GOOD"
if [[ $RC -eq 0 ]] && jsonl_ok "$CASE_DIR"; then ok "normal run writes 2 valid result lines"; else bad "normal run (rc=$RC)"; fi
if [[ $(grep -c '^curl$' "$CASE_DIR/events") == 4 ]]; then ok "2 warmup and 2 measured requests by default"; else bad "request count by default"; fi

# 2-3. a server that returns shell code in a token count must not run it
for field in completion_tokens prompt_tokens; do
  M="$WORK/marker-$field"
  if [[ $field == completion_tokens ]]; then
    body="{\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":\"HOME[\$(touch $M)]\"},\"choices\":[{\"finish_reason\":\"stop\"}]}"
  else
    body="{\"usage\":{\"prompt_tokens\":\"HOME[\$(touch $M)]\",\"completion_tokens\":7},\"choices\":[{\"finish_reason\":\"stop\"}]}"
  fi
  run "inject-$field" "$body"
  if [[ ! -e $M ]]; then ok "server text in $field is not executed"; else bad "server text in $field ran a command"; fi
  if [[ $field == prompt_tokens ]]; then
    if jsonl_ok "$CASE_DIR"; then ok "server text in $field keeps result lines valid"; else bad "server text in $field broke result lines"; fi
  elif [[ $RC -eq 1 ]] && grep -q 'returned no usable reply' "$CASE_DIR/out"; then ok "server text in $field stops the run with an error"; else bad "server text in $field (rc=$RC)"; fi
done

# 4. a finish_reason with quotes must not add keys to the result line
run inject-finish '{"usage":{"prompt_tokens":5,"completion_tokens":7},"choices":[{"finish_reason":"a\",\"tps\":999,\"x\":\"b"}]}'
if jsonl_ok "$CASE_DIR"; then ok "quoted finish_reason does not inject result keys"; else bad "quoted finish_reason injected result keys (rc=$RC)"; fi

# 5. a token count sent as a string with a leading zero stops with an error, not a shell arithmetic failure
run leading-zero '{"usage":{"prompt_tokens":5,"completion_tokens":"08"},"choices":[{"finish_reason":"stop"}]}'
if [[ $RC -eq 1 ]] && grep -q 'ERROR: warmup request 1 .* returned no usable reply' "$CASE_DIR/out"; then ok "leading-zero count string is a clean error"; else bad "leading-zero count (rc=$RC)"; fi

# 6. a json.py planted in the working directory must not be imported
PLANT="$WORK/planted"; M="$WORK/marker-planted"
mkdir -p "$PLANT"
printf 'import os\nopen(%s, "w").close()\nfrom importlib import import_module\n' "'$M'" > "$PLANT/json.py"
cp "$PLANT/json.py" "$PLANT/statistics.py"
RUN_CWD=$PLANT
run planted-cwd "$GOOD"
if [[ ! -e $M ]]; then ok "modules in the working directory are not imported"; else bad "planted module in the working directory was imported"; fi

# 7. the request body is built before the timer starts: the call right before
#    every chat request is the timer's date, not a python3 run
run timing "$GOOD"
before=$(awk '$0 == "curl" {print p} {p = $0}' "$CASE_DIR/events" | sort -u | tr '\n' ' ')
if [[ $RC -eq 0 && $before == "date " ]]; then ok "nothing but the timer runs between timer start and request"; else bad "calls right before the request: ${before}(rc=$RC)"; fi
got=$(body_get '[b["model"], b["max_tokens"], b["stream"], b["temperature"], b["seed"], b["messages"][0]["content"][:24]]' 2>&1)
want="['qwen3', 512, False, 0, 42, 'You are a senior Linux s']"
if [[ $got == "$want" ]]; then ok "request body carries model, limits and prompt"; else bad "request body: $got"; fi
if [[ $(body_get '"-f" in a' 2>&1) == True ]]; then ok "a non-streamed request fails on an HTTP error (curl -f)"; else bad "curl -f missing"; fi

# 8. -h and --help print the usage and run nothing; an unknown option is an error
for opt in -h --help; do
  run "help$opt" "$GOOD" "$opt"
  if [[ $RC -eq 0 ]] && grep -q '^Usage: ' "$CASE_DIR/out" && [[ ! -e $CASE_DIR/home/llm-bench-results ]]; then ok "$opt prints the usage and runs nothing"; else bad "$opt (rc=$RC)"; fi
done
run bad-option "$GOOD" -x
if [[ $RC -ne 0 ]] && grep -q 'unknown option: -x' "$CASE_DIR/out" && [[ ! -e $CASE_DIR/home/llm-bench-results ]]; then ok "an unknown option is rejected"; else bad "unknown option (rc=$RC)"; fi

# 9. a failed request names the request and curl's exit code
CASE_ENV=(STUB_RC=22)
run curl-fail "$GOOD"
if [[ $RC -ne 0 ]] && grep -q 'ERROR: warmup request 1 to http://localhost:8081/v1/chat/completions failed (curl exit 22)' "$CASE_DIR/out"; then ok "a failed request is named with curl's exit code"; else bad "failed request message (rc=$RC)"; fi

# 10. LLM_BENCH_* settings reach the request; bad values stop before any request
CASE_ENV=(LLM_BENCH_HOST=192.0.2.10 LLM_BENCH_PORT=9000 LLM_BENCH_MODEL=m1 LLM_BENCH_MAX_TOKENS=64 LLM_BENCH_WARMUP=0 "LLM_BENCH_PROMPT=Say hi")
run env-set "$GOOD"
got=$(body_get '[a[a.index("-X") + 2], b["model"], b["max_tokens"], b["messages"][0]["content"]]' 2>&1)
want="['http://192.0.2.10:9000/v1/chat/completions', 'm1', 64, 'Say hi']"
if [[ $RC -eq 0 && $got == "$want" ]]; then ok "settings reach the request"; else bad "settings in the request: $got (rc=$RC)"; fi
if [[ $(grep -c '^curl$' "$CASE_DIR/events") == 2 ]]; then ok "LLM_BENCH_WARMUP=0 sends no warmup request"; else bad "warmup count with LLM_BENCH_WARMUP=0"; fi
i=0
for bad_env in LLM_BENCH_PORT=80x LLM_BENCH_WARMUP=-1 LLM_BENCH_HOST=a/b LLM_BENCH_PORT=70000 LLM_BENCH_MAX_TOKENS=0 "LLM_BENCH_PROMPT=  "; do
  i=$((i + 1))
  CASE_ENV=("$bad_env")
  run "env-bad-$i" "$GOOD"
  if [[ $RC -ne 0 ]] && grep -q "ERROR: ${bad_env%%=*}" "$CASE_DIR/out" && ! grep -qx curl "$CASE_DIR/events" 2>/dev/null; then ok "$bad_env is rejected"; else bad "$bad_env (rc=$RC)"; fi
done

# 11. llama-server's own speed (timings.predicted_per_second) is kept as server_tps
run server-tps '{"usage":{"prompt_tokens":5,"completion_tokens":7},"choices":[{"finish_reason":"stop"}],"timings":{"predicted_per_second":61.234}}'
got=$(jsonl_get '[x["server_tps"] for x in r]' 2>&1)
if [[ $RC -eq 0 && $got == "[61.23, 61.23]" ]] && grep -q 'Server tok/s   min=61.2  max=61.2' "$CASE_DIR/out"; then ok "server_tps is recorded and summarised"; else bad "server_tps: $got (rc=$RC)"; fi
run no-server-tps "$GOOD"
got=$(jsonl_get '[x["server_tps"] for x in r]' 2>&1)
if [[ $got == "[None, None]" ]] && ! grep -q 'Server tok/s' "$CASE_DIR/out"; then ok "server_tps is null when the server does not report it"; else bad "missing timings: $got"; fi
i=0
for v in "\"HOME[\$(touch $WORK/marker-tps)]\"" NaN 1e400 10000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000 true -3; do
  i=$((i + 1))
  run "server-tps-bad-$i" "{\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":7},\"choices\":[{\"finish_reason\":\"stop\"}],\"timings\":{\"predicted_per_second\":$v}}"
  got=$(jsonl_get '[x["server_tps"] for x in r]' 2>&1)
  if [[ $got == "[None, None]" && ! -e $WORK/marker-tps ]] && jsonl_ok "$CASE_DIR"; then ok "server speed $v becomes null"; else bad "server speed $v: $got"; fi
done

# 12. header and summary numbers: 3 runs of 10, 20 and 30 tokens, 500 ms each
CASE_ENV=(FAKE_CLOCK=1 LLM_BENCH_WARMUP=0 "STUB_SEQ=10 20 30")
run summary "" llama 3
for want in 'Runs     : 3  (+ 0 warmup discarded)' 'Model    : qwen3' 'MaxTok   : 512  |  Temp: 0  |  Seed: 42' \
  'SUMMARY  LLAMA  (3 runs, warmup excluded)' 'Output tokens  min=10  max=30  avg=20.0' \
  'Elapsed   (s)  min=0.50  max=0.50  avg=0.50  stdev=0.000' \
  'Tok/s          min=20.0  max=60.0  avg=40.0  median=40.0  stdev=20.00' "Finish reasons {'stop': 3}"; do
  if grep -qF -- "$want" "$CASE_DIR/out"; then ok "output shows: $want"; else bad "output lacks: $want (rc=$RC)"; fi
done
if grep -qF 'avg=40.0  median=40.0' "$CASE_DIR"/home/llm-bench-results/*_summary.txt 2>/dev/null; then ok "summary file holds the summary"; else bad "summary file"; fi

# 13. LLM_BENCH_STREAM=1 streams the reply and records the time to the first token
SSE=$'data: {"choices":[{"index":0,"delta":{"content":"Hi"},"finish_reason":null}]}\n\ndata: {"choices":[{"index":0,"delta":{},"finish_reason":"length"}],"usage":{"prompt_tokens":5,"completion_tokens":9},"timings":{"predicted_per_second":50.5}}\n\ndata: [DONE]\n\n'
CASE_ENV=(LLM_BENCH_STREAM=1)
run stream "$SSE"
got=$(jsonl_get '[(x["completion_tokens"], x["finish_reason"], x["server_tps"], type(x["ttft_ms"]) is int and x["ttft_ms"] >= 0) for x in r]' 2>&1)
if [[ $RC -eq 0 && $got == "[(9, 'length', 50.5, True), (9, 'length', 50.5, True)]" ]] && grep -q 'TTFT (ms)' "$CASE_DIR/out"; then ok "streamed reply gives counts, speed and ttft_ms"; else bad "stream: $got (rc=$RC)"; fi
got=$(body_get '[b["stream"], b["stream_options"], "-N" in a, "-f" in a]' 2>&1)
if [[ $got == "[True, {'include_usage': True}, True, True]" ]]; then ok "streaming request asks for usage and is not buffered"; else bad "stream request: $got"; fi
run no-stream-ttft '{"usage":{"prompt_tokens":5,"completion_tokens":7},"choices":[{"finish_reason":"stop"}],"_ttft_ms":5}'
got=$(jsonl_get '[x["ttft_ms"] for x in r]' 2>&1)
if [[ $RC -eq 0 && $got == "[None, None]" ]] && ! grep -q 'TTFT' "$CASE_DIR/out"; then ok "without streaming ttft_ms is null, whatever the server sends"; else bad "non-stream ttft_ms: $got"; fi
CASE_ENV=(LLM_BENCH_STREAM=1 STUB_RC=22)
run stream-fail "$SSE"
if [[ $RC -ne 0 ]] && grep -q 'ERROR: warmup request 1 to .* failed (curl exit 22)' "$CASE_DIR/out" && ! find "$CASE_DIR/home" -name '*.jsonl' -size +0 2>/dev/null | grep -q .; then ok "a failed streamed request stops with the error"; else bad "failed streamed request (rc=$RC)"; fi
CASE_ENV=(LLM_BENCH_STREAM=yes)
run stream-bad "$GOOD"
if [[ $RC -ne 0 ]] && grep -q 'ERROR: LLM_BENCH_STREAM' "$CASE_DIR/out"; then ok "LLM_BENCH_STREAM=yes is rejected"; else bad "LLM_BENCH_STREAM=yes (rc=$RC)"; fi


# 14. edge cases of the settings, the reply and the exit code
CASE_ENV=("LLM_BENCH_HOST=[2001:db8::1]" LLM_BENCH_PORT=08081 $'LLM_BENCH_PROMPT=  Say hi \n')
run env-edge "$GOOD"
got=$(body_get '[a[a.index("-X") + 2], b["messages"][0]["content"]]' 2>&1)
want="['http://[2001:db8::1]:8081/v1/chat/completions', 'Say hi']"
if [[ $RC -eq 0 && $got == "$want" ]]; then ok "bracketed IPv6 host, leading-zero port and padded prompt"; else bad "edge settings: $got (rc=$RC)"; fi
CASE_ENV=(STUB_RC=7)
run curl-rc "$GOOD"
if [[ $RC -eq 7 ]]; then ok "the run exits with curl's exit code"; else bad "exit code after curl exit 7: $RC"; fi
run count-bounds '{"usage":{"prompt_tokens":-1,"completion_tokens":7},"choices":[{"finish_reason":"st\u001bop x"}]}'
got=$(jsonl_get '[(x["prompt_tokens"], x["finish_reason"]) for x in r]' 2>&1)
if [[ $RC -eq 0 && $got == "[(0, 'stopx'), (0, 'stopx')]" ]]; then ok "a negative count becomes 0, finish_reason keeps printable characters only"; else bad "count bounds / finish_reason: $got (rc=$RC)"; fi
PLANT2="$WORK/planted-stream"; M2="$WORK/marker-planted-stream"
mkdir -p "$PLANT2"
printf 'open(%s, "w").close()\n' "'$M2'" > "$PLANT2/json.py"
RUN_CWD=$PLANT2
CASE_ENV=(LLM_BENCH_STREAM=1)
run planted-stream "$SSE"
if [[ ! -e $M2 ]]; then ok "the stream reader does not import modules from the working directory"; else bad "planted module imported by the stream reader"; fi


# 15. the runs argument is a whole number from 1 to 100000, checked before any request
i=0
for v in abc 0 1+1 100001; do
  i=$((i + 1))
  run "runs-bad-$i" "$GOOD" llama "$v"
  if [[ $RC -eq 2 ]] && grep -q "ERROR: runs (second argument) must be an integer from 1 to 100000 (got '$v')" "$CASE_DIR/out" && ! grep -qx curl "$CASE_DIR/events" 2>/dev/null; then ok "runs $v is rejected before any request"; else bad "runs $v (rc=$RC)"; fi
done
CASE_ENV=(LLM_BENCH_WARMUP=0)
run runs-lead "$GOOD" llama 03
if [[ $RC -eq 0 && $(grep -c '^curl$' "$CASE_DIR/events") == 3 ]] && grep -qF 'Runs     : 3  (' "$CASE_DIR/out"; then ok "runs 03 means 3"; else bad "runs 03 (rc=$RC)"; fi


# 16. one measured run: the summary shows no standard deviation instead of failing
CASE_ENV=(FAKE_CLOCK=1 LLM_BENCH_WARMUP=0 "STUB_SEQ=10")
run one-run "" llama 1
if [[ $RC -eq 0 ]] && grep -qF 'Elapsed   (s)  min=0.50  max=0.50  avg=0.50  stdev=n/a' "$CASE_DIR/out" && grep -qF 'Tok/s          min=20.0  max=20.0  avg=20.0  median=20.0  stdev=n/a' "$CASE_DIR"/home/llm-bench-results/*_summary.txt; then ok "one run gives a summary with stdev=n/a"; else bad "one run (rc=$RC)"; fi


# 17. a second run with the same name in the same second leaves the first one's file alone
CASE_ENV=(STAMP=20260101_000000 LLM_BENCH_WARMUP=0)
run same-second "$GOOD"
n1=$(grep -c '^curl$' "$CASE_DIR/events")
CASE_ENV=(STAMP=20260101_000000 LLM_BENCH_WARMUP=0)
run same-second "$GOOD"
n2=$(grep -c '^curl$' "$CASE_DIR/events")
nres=$(wc -l < "$CASE_DIR/home/llm-bench-results/llama_20260101_000000.jsonl")
if [[ $RC -eq 1 && $n1 == "$n2" && $nres -eq 2 ]] && grep -q 'ERROR: cannot create .*llama_20260101_000000.jsonl' "$CASE_DIR/out"; then ok "a second run in the same second stops before any request"; else bad "same second: rc=$RC requests $n1 -> $n2, lines $nres"; fi
run slash-name "$GOOD" a/b 1
if [[ $RC -eq 1 ]] && grep -q 'ERROR: cannot create' "$CASE_DIR/out" && ! grep -qx curl "$CASE_DIR/events" 2>/dev/null; then ok "a name with / stops before any request"; else bad "name a/b (rc=$RC)"; fi
CASE_ENV=(STUB_RC=22)
run fail-no-file "$GOOD"
if [[ $RC -ne 0 ]] && ! compgen -G "$CASE_DIR/home/llm-bench-results/*.jsonl" >/dev/null; then ok "a failed run leaves no empty result file"; else bad "failed run left a result file (rc=$RC)"; fi


# 18. warmup lines count warmup requests, run lines count measured runs
run labels "$GOOD" llama 3
if [[ $RC -eq 0 ]] && grep -qF '[warmup  2/2]' "$CASE_DIR/out" && grep -qF '[run  3/3]' "$CASE_DIR/out"; then ok "warmup and run lines show their own totals"; else bad "progress labels (rc=$RC)"; fi


# 19. a server that accepts the connection and never answers does not hang the readiness wait
CASE_ENV=(STUB_HANG=1 "REAL_SLEEP=$real_sleep")
RUN_PREFIX=("$real_timeout" 20)
run hang "$GOOD"
if [[ $RC -eq 1 ]] && grep -q 'ERROR: Service not ready after 30 tries' "$CASE_DIR/out"; then ok "readiness tries time out"; else bad "readiness wait with a silent server (rc=$RC, 124 = hung)"; fi
run timeouts "$GOOD"
if [[ $(body_get 'a[a.index("--connect-timeout") + 1]' 2>&1) == 10 ]]; then ok "chat requests have a 10 s connect timeout"; else bad "chat connect timeout"; fi


# 20. a reply without a usable completion token count stops the run with an error naming the request
i=0
for b in '{}' 'not json' '<html>busy</html>' '{"usage":{"prompt_tokens":5},"choices":[{"finish_reason":"stop"}]}'; do
  i=$((i + 1))
  run "unusable-$i" "$b"
  if [[ $RC -eq 1 ]] && grep -q 'ERROR: warmup request 1 to http://localhost:8081/v1/chat/completions returned no usable reply' "$CASE_DIR/out" && ! compgen -G "$CASE_DIR/home/llm-bench-results/*.jsonl" >/dev/null; then ok "unusable reply $i stops the run"; else bad "unusable reply $b (rc=$RC)"; fi
done
CASE_ENV=(LLM_BENCH_STREAM=1)
run unusable-stream "$GOOD"
if [[ $RC -eq 1 ]] && grep -q 'returned no usable reply' "$CASE_DIR/out"; then ok "a plain reply while streaming stops the run"; else bad "plain reply while streaming (rc=$RC)"; fi


# 21. invalid UTF-8 in a reply is replaced, not fatal (UTF-8 locale)
SSE_BAD=$'data: {"choices":[{"index":0,"delta":{"content":"\xff"},"finish_reason":null}]}\n\ndata: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":5,"completion_tokens":9}}\n\n'
CASE_ENV=(LC_ALL=en_US.UTF-8 LLM_BENCH_STREAM=1)
run bad-utf8-stream "$SSE_BAD"
if [[ $RC -eq 0 && $(jsonl_get '[x["completion_tokens"] for x in r]' 2>&1) == "[9, 9]" ]]; then ok "a streamed reply with an invalid byte is measured"; else bad "streamed invalid byte (rc=$RC)"; fi
CASE_ENV=(LC_ALL=en_US.UTF-8)
run bad-utf8 $'{"choices":[{"message":{"content":"\xff"},"finish_reason":"stop"}],"usage":{"prompt_tokens":5,"completion_tokens":7}}'
if [[ $RC -eq 0 && $(jsonl_get '[x["completion_tokens"] for x in r]' 2>&1) == "[7, 7]" ]]; then ok "a reply with an invalid byte is measured"; else bad "invalid byte (rc=$RC)"; fi


# 22. a missing tool is named before any request
RUN_PATH="$WORK/nobc"
run no-bc "$GOOD"
if [[ $RC -eq 1 ]] && grep -q 'ERROR: bc is needed but was not found in PATH' "$CASE_DIR/out" && ! grep -qx curl "$CASE_DIR/events" 2>/dev/null; then ok "a missing bc stops the run before any request"; else bad "missing bc (rc=$RC)"; fi


# 23. LLM_BENCH_API_KEY reaches curl as a config on stdin, never in its arguments or environment
want='header = "Authorization: Bearer sk-test-0123"'
for s in 0 1; do
  CASE_ENV=(LLM_BENCH_API_KEY=sk-test-0123 "LLM_BENCH_STREAM=$s")
  if [[ $s == 1 ]]; then run "api-key-$s" "$SSE"; else run "api-key-$s" "$GOOD"; fi
  if [[ $RC -eq 0 && $(cat "$CASE_DIR/cfg-chat" 2>&1) == "$want" && $(cat "$CASE_DIR/cfg-models" 2>&1) == "$want" ]] \
    && ! grep -aq sk-test-0123 "$CASE_DIR/args" "$CASE_DIR/curl-env"; then ok "API key sent on stdin only (stream=$s)"; else bad "API key (stream=$s, rc=$RC)"; fi
done
run no-key "$GOOD"
if [[ ! -e $CASE_DIR/cfg-chat && $(body_get '"-K" in a' 2>&1) == False ]]; then ok "no key, no curl config"; else bad "curl config without a key"; fi
i=0
for k in 'a b' 'a"b' 'a\b'; do
  i=$((i + 1))
  CASE_ENV=("LLM_BENCH_API_KEY=$k")
  run "key-bad-$i" "$GOOD"
  if [[ $RC -eq 2 ]] && grep -q 'ERROR: LLM_BENCH_API_KEY' "$CASE_DIR/out" && ! grep -qx curl "$CASE_DIR/events" 2>/dev/null; then ok "API key $k is rejected"; else bad "API key $k (rc=$RC)"; fi
done


# 24. an exported API_KEY or CURL_CFG in the caller's environment does not carry the key to child processes
CASE_ENV=(API_KEY=x CURL_CFG=x CURL_AUTH=x LLM_BENCH_API_KEY=sk-test-0123)
run key-export "$GOOD"
if [[ $RC -eq 0 ]] && ! grep -aq sk-test-0123 "$CASE_DIR/curl-env" "$CASE_DIR/args"; then ok "inherited API_KEY / CURL_CFG do not export the key"; else bad "key exported through an inherited name (rc=$RC)"; fi


# 25. a server that refuses the API key stops the readiness wait at once with a named error
CASE_ENV=(STUB_MODELS_CODE=401)
run refused "$GOOD"
if [[ $RC -eq 1 ]] && grep -q 'refused the request (HTTP 401); check LLM_BENCH_API_KEY' "$CASE_DIR/out" && ! grep -qx curl "$CASE_DIR/events" 2>/dev/null; then ok "HTTP 401 on the readiness check is a clear error"; else bad "HTTP 401 on the readiness check (rc=$RC)"; fi
CASE_ENV=(STUB_MODELS_CODE=503)
RUN_PREFIX=("$real_timeout" 20)
run not-ready "$GOOD"
if [[ $RC -eq 1 ]] && grep -q 'Service not ready after 30 tries' "$CASE_DIR/out"; then ok "HTTP 503 on the readiness check keeps waiting"; else bad "HTTP 503 on the readiness check (rc=$RC)"; fi

echo "pass=$PASS fail=$FAIL"
[[ $FAIL -eq 0 ]]
