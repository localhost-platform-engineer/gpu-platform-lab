# Findings: LLM inference on a laptop GPU vs. Kubernetes CPU

**Question:** for one small LLM, where does throughput stop improving as concurrent users grow, how fast does latency degrade, and what does quantization change?

**Answer (Qwen2.5-1.5B-Instruct on an Apple M5):** throughput levels off at **concurrency 8** for every quantization tested (~310–380 output tokens/s). Beyond that, extra users only wait longer. The p95 time-to-first-token SLO (< 2 s) holds up to concurrency 16 and breaks at 32. **Q4_K_M with 8 parallel slots** is the best setting here: about 377 tokens/s in total, about 66 tokens/s per user, p95 TTFT 0.78 s. CPU inside the cluster delivers 4× less throughput with one user (10× less at four) and misses the SLO even with a single user.

## Setup

| | |
|---|---|
| Model | Qwen2.5-1.5B-Instruct, GGUF: Q4_K_M (1.12 GB), Q6_K (1.46 GB), Q8_0 (1.89 GB) |
| Native backend | `llama-server` (llama.cpp 1.1.1) on the Mac, Metal GPU, all layers offloaded, 32 slots |
| In-cluster backend | llama.cpp `server-v1.1.1` in kind, CPU only, 2 cores, 2 slots (lean mode) |
| Hardware | Apple M5 (6E+4S CPU cores, 10-core GPU), 24 GB unified memory; Docker VM 11.7 GB |
| Load generator | [inference-perf](https://github.com/kubernetes-sigs/inference-perf) v0.7.1 as a Kubernetes Job (`loadtest/`) |
| Workload | Chat API, streaming, random prompts of **285 input tokens** (256 + chat template), **exactly 128 output tokens** (`ignore_eos`), fixed seed 12345 |
| Load pattern | Closed loop: N requests always in flight, N = 1, 2, 4, 8, 16, 32 (one stage each) |
| Runs | 5 runs, 1,040 requests, **0 failures** (`results/`) |

Metrics: **TTFT** = time to first token (dominated by reading the prompt). **TPOT** = time per output token after the first (how fast text streams to one user). **Output tokens/s** = all users together.

## Results

### Throughput: output tokens/s (all users together)

| Concurrency | Q4_K_M | Q6_K | Q8_0 | CPU in-cluster (Q4_K_M) |
|---:|---:|---:|---:|---:|
| 1 | 85 | 69 | 63 | 22 |
| 2 | 147 | 122 | 107 | 25 |
| 4 | 254 | 234 | 195 | 24 |
| **8** | **377** | **365** | **313** | — |
| 16 | 375 | 351 | 335 | — |
| 32 | 405 | 404 | 413 | — |

### Latency

| Concurrency | TTFT p95 Q4 / Q6 / Q8 | TPOT p50 Q4 / Q6 / Q8 | Request p95 Q4 / Q6 / Q8 |
|---:|---|---|---|
| 1 | 0.14 / 0.15 / 0.18 s | 10.5 / 13.6 / 14.9 ms | 1.7 / 2.0 / 2.2 s |
| 2 | 0.25 / 0.25 / 0.23 s | 12.0 / 13.5 / 17.5 ms | 1.8 / 2.8 / 2.4 s |
| 4 | 0.42 / 0.44 / 0.44 s | 12.7 / 13.9 / 17.5 ms | 2.1 / 2.3 / 2.7 s |
| **8** | **0.78 / 0.79 / 0.78 s** | **15.2 / 16.0 / 20.1 ms** | **3.0 / 2.9 / 3.4 s** |
| 16 | 1.59 / 1.63 / 1.54 s | 34.7 / 35.5 / 40.5 ms | 6.1 / 6.6 / 7.3 s |
| 32 | **3.03 / 3.03 / 2.91 s ❌** | 67.8 / 67.3 / 65.7 ms | 11.4 / 11.4 / 11.0 s |

❌ = breaks the SLO (p95 TTFT < 2 s).

**CPU in-cluster (Q4_K_M, 2 slots):** p95 TTFT 2.9 s at concurrency 1, 4.8 s at 2, 15.6 s at 4. Throughput is flat at ~22–25 tokens/s from the start: two CPU cores are saturated by one request, and at concurrency 4 half the requests queue for a free slot.

## What this shows

1. **The knee is at concurrency 8, for every quantization.** From 1 → 8 throughput grows 4–5×; from 8 → 16 it doesn't grow at all (0.96–1.07×), while TPOT roughly doubles (15–20 ms → 35–40 ms). Past the knee the GPU is fully busy, and more concurrency just splits it more ways.
2. **Per-user speed vs. total throughput is the real trade-off.** At concurrency 1, one user gets ~95 tokens/s (Q4). At 8, each of 8 users still gets ~66 tokens/s (faster than anyone reads). At 32, each gets ~15 tokens/s and waits ~3 s for the first word.
3. **Quantization matters most for a single user, least under load.** At concurrency 1, Q8_0 needs 42% more time per token than Q4_K_M (14.9 vs 10.5 ms): generating one token at a time is limited by how fast the weights can be read from memory, and Q4 weights are 40% smaller. At concurrency 32 all three converge (~405–413 tokens/s): with many requests batched together, the GPU's compute becomes the limit, not the weight size.
4. **TTFT barely depends on quantization** (p95 within ~0.05 s up to concurrency 8, ~0.1 s above). Reading a 285-token prompt is a large batched computation, so it's compute-bound for all three; it grows with concurrency because prompts queue behind each other.
5. **The GPU is ~20× faster than 2 CPU cores at reading prompts** (p95 TTFT 0.14 s vs 2.9 s at concurrency 1) but only ~2.3× faster at generating a single stream (10.5 vs 24.8 ms per token). On CPU, long prompts are what hurt.

## Recommendation

For this model on this machine: **Q4_K_M, 8 parallel slots** (`make native-up NATIVE_SLOTS=8`).

- Highest throughput at the knee (377 tokens/s), best per-user speed, smallest memory footprint (1.1 GB + KV cache).
- p95 TTFT 0.78 s leaves 2.5× headroom under the 2 s SLO.
- Choose **Q8_0** only if a quality evaluation shows Q4_K_M answers are noticeably worse: it costs ~17% throughput at the knee and ~30% per-user speed at low load. *(Quality was not measured here.)*
- Beyond 8 concurrent users, add a **second server** rather than more slots: slots past the knee only trade per-user speed for queueing.

## Limits of these numbers

- **One run per configuration** (except Q4_K_M, run twice). The two Q4_K_M runs differ by up to ~20% at the same concurrency (e.g. 304 vs 377 tokens/s at 8; the first run had 16 slots, the second 32, and laptop background load varies). Treat differences under ~15% as noise; repeat 3× and take the median before drawing fine-grained conclusions.
- **Laptop, not production.** Unified memory, thermal limits and background apps all affect results. Absolute numbers don't transfer to datacenter GPUs; the method and the shape of the curves do.
- **One model, one prompt/output shape** (285 in / 128 out). Long prompts would shift the bottleneck toward TTFT; long outputs toward TPOT.
- **No quality measurement** for the quantizations.
- **llama.cpp, not vLLM.** inference-perf officially supports vLLM/SGLang/TGI; llama.cpp works through its OpenAI-compatible API with the `vllm` server type. Production stacks usually use vLLM with continuous batching, which shifts the knee.

## Reproduce

```bash
make bench-image                                   # once: inference-perf v0.7.1 for arm64
make native-model MODEL_QUANT=q4_k_m               # also q6_k, q8_0
make native-up MODEL_QUANT=q4_k_m NATIVE_SLOTS=32  # terminal A
make bench BACKEND=native                          # terminal B; quantization is detected
make bench BACKEND=in-cluster
make bench-results                                 # reports -> results/<backend>-<quant>-<timestamp>/
```

Live view: Grafana → **Inference benchmark lab** (`http://grafana.localtest.me`). Raw data for every table above: `results/*/stage_*_lifecycle_metrics.json`.

| Run | Folder |
|---|---|
| CPU in-cluster, Q4_K_M | `results/in-cluster-q4_k_m-20261210-111310` |
| Native Q4_K_M, 16 slots (first run) | `results/native-q4_k_m-20261210-112019` |
| Native Q4_K_M, 32 slots (used above) | `results/native-q4_k_m-20261210-113529` |
| Native Q6_K, 32 slots | `results/native-q6_k-20261210-114546` |
| Native Q8_0, 32 slots | `results/native-q8_0-20261210-115654` |
