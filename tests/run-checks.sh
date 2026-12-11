#!/usr/bin/env bash
# Every check of this repo: bash syntax, shellcheck and the behaviour tests.
# Usage: bash tests/run-checks.sh   (needs bash, python3 and bc; shellcheck if installed)
set -u
cd "$(dirname "$0")/.." || exit 1
rc=0
sh_files=(*.sh tests/*.sh)
for f in "${sh_files[@]}"; do
  bash -n "$f" || { echo "FAIL - bash -n $f"; rc=1; }
done
echo "-- bash -n: ${#sh_files[@]} files"
if command -v shellcheck >/dev/null 2>&1; then
  echo "-- shellcheck"
  shellcheck "${sh_files[@]}" || rc=1
else
  echo "-- shellcheck not installed: skipped"
fi
for t in tests/*-test.sh; do
  echo "-- $t"
  bash "$t" || rc=1
done
echo "checks rc=$rc"
exit "$rc"
