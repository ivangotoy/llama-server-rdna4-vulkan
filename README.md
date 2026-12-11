> 🏠 **Home:** [git.digtvbg.com/ivangotoy/llama-server-rdna4-vulkan](https://git.digtvbg.com/ivangotoy/llama-server-rdna4-vulkan)\
> 🔄 **Mirror:** [github.com/ivangotoy/llama-server-rdna4-vulkan](https://github.com/ivangotoy/llama-server-rdna4-vulkan) (read-only)

# llama-server vs vLLM on AMD RX 9070 XT (RDNA4)

Benchmark comparing llama-server (Vulkan backend) vs vLLM (ROCm 7.2) on AMD Radeon RX 9070 XT (gfx1201 / RDNA4 architecture).

**TL;DR:** llama-server Vulkan delivers 62 t/s vs vLLM ROCm 48 t/s on the same hardware — 29% faster — due to missing native RDNA4 kernel support in vLLM at time of testing.

---

## Hardware & Software

| Component | Details |
|---|---|
| GPU | AMD Radeon RX 9070 XT (gfx1201 / RDNA4) |
| Vulkan | 1.4.341.0 |
| Mesa | mesa-git 26.1.0_devel.219852.59fc5ae7c1b-1 (RADV) |
| ROCm | 7.2.0 |
| OS | CachyOS (Arch-based) |

---

## Model

| Backend | Model |
|---|---|
| llama-server | `Qwen3.5-9B-UD-Q6_K_XL.gguf` |
| vLLM | `Qwen3.5-9B-FP8` |

Note: llama-server runs GGUF Q6_K quantization via Vulkan. vLLM runs FP8 quantization via ROCm — theoretically the more optimized path for AI accelerators.

---

## Launch Flags

Both servers below listen on `0.0.0.0` with no API key, so any host that can reach the port can use them. Use `--host 127.0.0.1` (and an API key, which `llm-bench.sh` sends from `LLM_BENCH_API_KEY`) unless other machines need access.

### llama-server (Vulkan)
```bash
llama-server \
  --model ~/models/qwen35-9b/Qwen3.5-9B-UD-Q6_K_XL.gguf \
  --alias "qwen3" \
  --n-gpu-layers 999 \
  -c 65536 \
  --batch-size 2048 \
  --ubatch-size 2048 \
  --parallel 1 \
  --prio 2 \
  --host 0.0.0.0 \
  --port 8081 \
  --reasoning-budget 0 \
  --presence-penalty 1.5 \
  --metrics \
  --cache-reuse 256
```

### vLLM (ROCm 7.2)
```bash
vllm serve ~/models/Qwen3.5-9B-FP8 \
  --served-model-name qwen3 \
  --max-model-len 32768 \
  --max-num-batched-tokens 8192 \
  --max-num-seqs 1 \
  --gpu-memory-utilization 0.90 \
  --kv-cache-dtype fp8_e4m3 \
  --enable-prefix-caching \
  --language-model-only \
  --reasoning-parser qwen3 \
  --default-chat-template-kwargs '{"enable_thinking": false}' \
  --port 8081 \
  --host 0.0.0.0
```

---

## Benchmark Methodology

Benchmark script: [`llm-bench.sh`](llm-bench.sh)

- **Runs:** 10 measured + 2 warmup (warmup discarded)
- **Max tokens:** 512
- **Temperature:** 0
- **Seed:** 42
- **Prompt:** Technical Linux kernel memory management question (consistent across both backends)
- **Metric:** tokens/second (completion tokens / elapsed time)

---

## Usage

```bash
bash llm-bench.sh llama 10   # or: bash llm-bench.sh vllm 10
```

- First argument: a name for the run (`llama`, `vllm` or any label); it names the output files. A run stops before any request when its result file already exists (same name started in the same second).
- Second argument: measured runs, a whole number from 1 to 100000 (default 10). Warmup requests (default 2) run first and are not recorded.
- The script waits for `http://<host>:<port>/v1/models` (30 tries, 5 s each, 2 s apart; an HTTP 401 or 403 stops at once), then sends each request to `/v1/chat/completions` (10 s to connect, no limit on the reply).

Settings (environment variables; the defaults match the benchmark above):

| Variable | Default | Meaning |
|---|---|---|
| `LLM_BENCH_HOST` | `localhost` | server host name or address (IPv6 in brackets) |
| `LLM_BENCH_PORT` | `8081` | server port |
| `LLM_BENCH_MODEL` | `qwen3` | model name sent in each request |
| `LLM_BENCH_MAX_TOKENS` | `512` | max tokens per reply |
| `LLM_BENCH_WARMUP` | `2` | warmup requests, not recorded |
| `LLM_BENCH_PROMPT` | Linux memory question | prompt text |
| `LLM_BENCH_STREAM` | `0` | `1` streams the reply and records the time to the first token |
| `LLM_BENCH_API_KEY` | none | API key of the server (`--api-key`), sent as an `Authorization: Bearer` header; it reaches curl on stdin, not in its arguments |

Example: `LLM_BENCH_HOST=192.0.2.10 LLM_BENCH_PORT=8000 bash llm-bench.sh vllm 5`

- `bash llm-bench.sh --help` prints the usage.
- Needs `bash` 4.4 or newer, `curl`, `python3`, `bc` and GNU `date` (millisecond clock, `date +%s%3N`); the script checks that they are present before the first request.

Output in `~/llm-bench-results/`:

- `<name>_<timestamp>.jsonl`: one JSON object per measured run with `backend`, `run`, `prompt_tokens`, `completion_tokens`, `elapsed_ms`, `tps`, `finish_reason`, `server_tps`, `ttft_ms`. `ttft_ms` is the time from sending the request to the first streamed token, measured by the client (`null` unless `LLM_BENCH_STREAM=1`). `server_tps` is the generation speed the server reports itself (llama-server's `timings.predicted_per_second`); it is `null` when the server does not report it.
- `<name>_<timestamp>_summary.txt`: min/max/average of output tokens, elapsed time and tokens per second, the server-reported speed and time to first token when present, and finish reasons.

A request that fails, or a reply without a usable `usage.completion_tokens` count, stops the run with an error naming the request.

Compare two result files (tokens per second; the difference is stated in percent of the second file, as in the result below):

```bash
bash llm-bench-compare.sh ~/llm-bench-results/llama_<timestamp>.jsonl ~/llm-bench-results/vllm_<timestamp>.jsonl
```

Checks (bash syntax, shellcheck and the stub-server tests; no GPU needed):

```bash
bash tests/run-checks.sh
```

---

## Results

| Backend | Avg t/s | Notes |
|---|---|---|
| llama-server (Vulkan) | **62 t/s** | GGUF Q6_K, Vulkan backend |
| vLLM (ROCm 7.2) | **48 t/s** | FP8, ROCm — missing gfx1201 kernel support |

**llama-server Vulkan is 29% faster on this hardware.**

---

## Root Cause

vLLM on RDNA4 (gfx1201) silently falls back to FP32 dequantization for all FP8 operations — completely bypassing the hardware's 128 AI accelerators. This happens because gfx1201 is not yet in vLLM's platform detection, so it never follows the optimized FP8 Triton kernel path.

The community workaround requires patching `vllm/platforms/rocm.py` to add gfx1201 to the `on_mi3xx()` detection and providing RDNA4-specific FP8 kernel config files.

Open upstream issue: [vllm-project/vllm#28649](https://github.com/vllm-project/vllm/issues/28649)

---

## Conclusion

If you just bought an RX 9070 XT and your vLLM inference feels underperforming — it's not your hardware, it's the backend. Until RDNA4 support lands in vLLM mainline, llama-server with Vulkan is the better choice for local inference on this GPU.

ROCm/vLLM will catch up. The community is actively working on it.

---

## Related

- [vLLM RDNA4 FP8 upstream issue](https://github.com/vllm-project/vllm/issues/28649)
- [llama.cpp](https://github.com/ggml-org/llama.cpp)
- Live homelab AI stack: [digtvbg.com](https://digtvbg.com)
