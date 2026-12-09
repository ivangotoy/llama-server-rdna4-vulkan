#!/usr/bin/env bash
# Behaviour tests for llm-bench.sh against a stub endpoint (no GPU, no server).
# Usage: tests/llm-bench-test.sh [path/to/llm-bench.sh]
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT=$(cd "$(dirname "${1:-$HERE/../llm-bench.sh}")" && pwd)/$(basename "${1:-llm-bench.sh}")
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"

# Stub curl: the readiness probe succeeds, the chat request prints $STUB_BODY.
cat > "$WORK/bin/curl" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do case $a in */v1/models) exit 0 ;; esac; done
printf '%s' "$STUB_BODY"
EOF
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/sleep"
chmod 755 "$WORK/bin/curl" "$WORK/bin/sleep"

PASS=0 FAIL=0
ok()  { PASS=$((PASS + 1)); echo "ok   - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }

# run <case> <body> [cwd] -> runs the script with a fresh HOME, sets RC and CASE_DIR
run() {
  CASE_DIR="$WORK/$1"
  mkdir -p "$CASE_DIR/home" "$CASE_DIR/cwd"
  ( cd "${3:-$CASE_DIR/cwd}" && HOME="$CASE_DIR/home" PATH="$WORK/bin:$PATH" STUB_BODY="$2" \
      bash "$SCRIPT" llama 2 ) > "$CASE_DIR/out" 2>&1
  RC=$?
}

# jsonl_ok <dir>: every result line is a JSON object without duplicate keys
jsonl_ok() {
  python3 -I - "$1"/home/llm-bench-results/*.jsonl <<'PYEOF'
import json, sys
def pairs(p):
    keys = [k for k, _ in p]
    if len(keys) != len(set(keys)):
        raise ValueError("duplicate key")
    return dict(p)
n = 0
for f in sys.argv[1:]:
    for line in open(f):
        json.loads(line, object_pairs_hook=pairs)
        n += 1
sys.exit(0 if n == 2 else 1)
PYEOF
}

GOOD='{"usage":{"prompt_tokens":5,"completion_tokens":7},"choices":[{"finish_reason":"stop"}]}'

# 1. normal response
run normal "$GOOD"
if [[ $RC -eq 0 ]] && jsonl_ok "$CASE_DIR"; then ok "normal run writes 2 valid result lines"; else bad "normal run (rc=$RC)"; fi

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
  if jsonl_ok "$CASE_DIR"; then ok "server text in $field keeps result lines valid"; else bad "server text in $field broke result lines"; fi
done

# 4. a finish_reason with quotes must not add keys to the result line
run inject-finish '{"usage":{"prompt_tokens":5,"completion_tokens":7},"choices":[{"finish_reason":"a\",\"tps\":999,\"x\":\"b"}]}'
if jsonl_ok "$CASE_DIR"; then ok "quoted finish_reason does not inject result keys"; else bad "quoted finish_reason injected result keys (rc=$RC)"; fi

# 5. a token count with a leading zero must not abort the run
run leading-zero '{"usage":{"prompt_tokens":5,"completion_tokens":"08"},"choices":[{"finish_reason":"stop"}]}'
if [[ $RC -eq 0 ]] && jsonl_ok "$CASE_DIR"; then ok "leading-zero count handled"; else bad "leading-zero count (rc=$RC)"; fi

# 6. a json.py planted in the working directory must not be imported
PLANT="$WORK/planted"; M="$WORK/marker-planted"
mkdir -p "$PLANT"
printf 'import os\nopen(%s, "w").close()\nfrom importlib import import_module\n' "'$M'" > "$PLANT/json.py"
cp "$PLANT/json.py" "$PLANT/statistics.py"
run planted-cwd "$GOOD" "$PLANT"
if [[ ! -e $M ]]; then ok "modules in the working directory are not imported"; else bad "planted module in the working directory was imported"; fi

echo "pass=$PASS fail=$FAIL"
[[ $FAIL -eq 0 ]]
