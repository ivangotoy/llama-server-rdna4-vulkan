# Changelog

Notable changes to `llm-bench.sh`, its tests and this write-up. The project has no releases or tags, so entries are grouped by date; the newest work is under Unreleased.

## Unreleased

- Added: `CHANGELOG.md`.
- Docs: README Usage section (arguments, output files, result fields, tests).
- Changed: `llm-bench.sh` builds the request body once with `json.dumps` before the runs; the timed window no longer includes a `python3` start per request.
- Added: `llm-bench.sh -h` / `--help` prints the usage; an unknown option is an error (before, `-h` ran a benchmark named `-h`).
- Changed: when a request fails, `llm-bench.sh` prints which request failed, the URL and curl's error and exit code (before, it stopped with no message).
- Added: settings `LLM_BENCH_HOST`, `LLM_BENCH_PORT`, `LLM_BENCH_MODEL`, `LLM_BENCH_MAX_TOKENS`, `LLM_BENCH_WARMUP`, `LLM_BENCH_PROMPT`; numbers are checked to be integers in range; the defaults are the values used before.
- Added: result field `server_tps`, the generation speed the server reports itself (llama-server `timings.predicted_per_second`), `null` when absent or not a finite number; summary line `Server tok/s`.
- Tests: header and summary numbers checked on a fake clock.
- Added: `llm-bench-compare.sh A.jsonl B.jsonl` prints runs, average and median tokens per second of two result files and how much faster A is than B.
- Added: `LLM_BENCH_STREAM=1` streams each reply and records `ttft_ms` (time to the first token, measured by the client) in the result line and the summary; every result line now has a `ttft_ms` key (`null` without streaming). The default stays non-streamed, as in the measured run.
- Added: `tests/run-checks.sh` runs every check (bash syntax, shellcheck, tests).
- Fixed: `llm-bench.sh` checks the runs argument (1 to 100000) before any request; before, `abc` or `0` sent the warmup requests and then failed.
- Fixed: with one measured run the summary shows `stdev=n/a`; before, `llm-bench.sh NAME 1` ended with a Python error after the run and wrote no summary.
- Fixed: `llm-bench.sh` creates its result file before the first request and stops if it exists; before, two runs with the same name started in the same second wrote into one file, and a name with `/` failed only after the requests.
- Fixed: warmup lines count up to the number of warmup requests (`[warmup 2/2]`); before, they showed the number of measured runs.
- Fixed: the readiness check gives up on a try after 5 s and a chat request after 10 s without a connection; before, a server that accepted the connection and never answered made the readiness wait hang.
- Changed: a reply without a usable `usage.completion_tokens` count (empty, not JSON, HTML, a plain reply while streaming) stops the run with an error naming the request; before, it was recorded as 0 tokens and 0 tok/s and pulled the averages down.
- Fixed: invalid UTF-8 in a server reply is replaced instead of failing; before, a streamed reply with such a byte ended the run with a Python error reported as a curl failure under a UTF-8 locale.
- Fixed: `llm-bench.sh` checks for `curl`, `python3`, `bc` and `date` before the first request; before, a missing `bc` stopped the run after the first request and a missing `curl` looked like a server that was not ready.
- Added: setting `LLM_BENCH_API_KEY`, sent as an `Authorization: Bearer` header to the readiness check and every request; curl reads it from a config on stdin, so it is not in the process list.
- Fixed: `llm-bench-compare.sh` reports a file with invalid UTF-8 as a bad result line; before, it ended with a Python error.
- Fixed: `LLM_BENCH_API_KEY` is not passed on to curl or python3 when the caller has `API_KEY`, `CURL_CFG` or `CURL_AUTH` in its environment.
- Fixed: an HTTP 401 or 403 from the readiness check stops the run at once and points to `LLM_BENCH_API_KEY`; before, a missing or wrong key looked like a server that was not ready.
- Fixed: a speed value written as a very long integer (about 400 digits) in a server reply or a result file no longer stops `llm-bench.sh` or `llm-bench-compare.sh` with a Python OverflowError; it is treated like any other out-of-range value. `llm-bench-compare.sh` now also rejects a tps of 10^9 or more.

## 2026-12-09

- Security: `llm-bench.sh` runs every inline `python3` call in isolated mode (`-I`), so a `json.py` or `statistics.py` in the current directory is not imported.
- Security: `llm-bench.sh` treats the server response as untrusted: token counts must be plain integers, `finish_reason` is reduced to printable characters, and the result line is written with `json.dumps`.
- Security: README cautions that the launch flags listen on all interfaces with no API key.
- Added: `tests/llm-bench-test.sh`, behaviour tests against a stub endpoint (no server, no GPU).

## 2026-03-22

- Added: `llm-bench.sh` and the llama-server vs vLLM write-up.
