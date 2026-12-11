#!/usr/bin/env bash
# Behaviour tests for llm-bench-compare.sh on fixed result files.
# Usage: tests/llm-bench-compare-test.sh [path/to/llm-bench-compare.sh]
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT=$(cd "$(dirname "${1:-$HERE/../llm-bench-compare.sh}")" && pwd)/$(basename "${1:-llm-bench-compare.sh}")
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

PASS=0 FAIL=0
ok()  { PASS=$((PASS + 1)); echo "ok   - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }

# line <backend> <run> <tps>: one llm-bench.sh result line
line() {
  printf '{"backend":"%s","run":%s,"prompt_tokens":5,"completion_tokens":512,"elapsed_ms":8000,"tps":%s,"finish_reason":"length","server_tps":null}\n' "$1" "$2" "$3"
}
{ line llama 1 61.0; line llama 2 63.0; } > "$WORK/a.jsonl"
{ line vllm 1 47.0; line vllm 2 49.0; } > "$WORK/b.jsonl"

# compare <args...>: sets OUT and RC
compare() { OUT=$(bash "$SCRIPT" "$@" 2>&1); RC=$?; }

compare "$WORK/a.jsonl" "$WORK/b.jsonl"
if [[ $RC -eq 0 && $OUT == *"A (llama) is 29.2% faster than B (vllm) by average tok/s"* ]]; then ok "A faster than B in percent of B"; else bad "faster: $OUT"; fi
if [[ $OUT == *"runs=2"*"avg tok/s=62.0  median=62.0"* && $OUT == *"avg tok/s=48.0  median=48.0"* ]]; then ok "runs, average and median per file"; else bad "per-file lines: $OUT"; fi
compare "$WORK/b.jsonl" "$WORK/a.jsonl"
if [[ $RC -eq 0 && $OUT == *"A (vllm) is 22.6% slower than B (llama)"* ]]; then ok "A slower than B"; else bad "slower: $OUT"; fi
compare "$WORK/a.jsonl" "$WORK/missing.jsonl"
if [[ $RC -ne 0 && $OUT == *"cannot read"* ]]; then ok "a missing file is an error"; else bad "missing file: $OUT"; fi
printf '{"tps":"x"}\n' > "$WORK/bad.jsonl"
compare "$WORK/a.jsonl" "$WORK/bad.jsonl"
if [[ $RC -ne 0 && $OUT == *"bad.jsonl:1: tps is not a number"* ]]; then ok "a bad tps value is an error"; else bad "bad tps: $OUT"; fi
: > "$WORK/empty.jsonl"
compare "$WORK/a.jsonl" "$WORK/empty.jsonl"
if [[ $RC -ne 0 && $OUT == *"no result lines"* ]]; then ok "an empty file is an error"; else bad "empty file: $OUT"; fi
compare --help
if [[ $RC -eq 0 && $OUT == Usage:* ]]; then ok "--help prints the usage"; else bad "--help: $OUT"; fi

echo "pass=$PASS fail=$FAIL"
[[ $FAIL -eq 0 ]]
