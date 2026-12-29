# Loopback benchmarks

On 2026-12-29 (Africa/Cairo), k6, Ferrum and a Go stub ran on the same Lenovo LOQ 15ARP9 (83JC), AMD Ryzen 5 7235HS, 4 cores / 8 threads, 11,917,736 KiB OS-visible RAM, Linux x86_64. Ferrum used the optimized Cargo release profile with rustc 1.95.0. The stub used Go 1.22.2. The harness is in commit `de73c18`.

## Reproduce

From the repository root on Linux with Docker, Rust, Go, Bash and curl installed, run the following command.

```bash
GOCACHE=/tmp/ferrum-go-cache bash k6/run.sh
```

The [runner](../k6/run.sh) pulls Grafana k6 1.0.0 pinned by SHA-256 digest, runs `cargo build --locked --release` and `go build -o target/release/k6-stub k6/stub.go`, and starts fresh servers for each workload. It checks one completion before starting k6. The manual **Loopback benchmarks** workflow runs the same harness and uploads the two JSON summaries.

The [benchmark config](../k6/benchmark.toml) keeps the 60-second sliding window and raises the limit to 10,000,000 requests per window. Ferrum listens on 127.0.0.1:18081 and forwards non-streaming chat requests to a fixed OpenAI-compatible response on 127.0.0.1:18080. No external provider or real API key is involved.

## Results

These are gateway plus stub measurements on loopback. They include local HTTP and stub processing, so they cannot isolate gateway overhead or predict provider latency.

| Workload | Run | Requests | Mean RPS | p50 (ms) | p95 (ms) | p99 (ms) | Mean (ms) | Max (ms) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| [Steady-state](2026-12-29/steady_state.json) | 1 | 1,750,669 | 972.545 | 1.665 | 3.353 | 4.865 | 2.037 | 5325.574 |
| [Steady-state](2026-12-29/repeat/steady_state.json) | 2 | 1,760,042 | 977.750 | 1.556 | 3.243 | 4.559 | 1.720 | 19.402 |
| [Spike](2026-12-29/spike.json) | 1 | 379,364 | 3160.501 | 781.775 | 3002.270 | 4558.084 | 1102.482 | 5269.843 |
| [Spike](2026-12-29/repeat/spike.json) | 2 | 388,591 | 3237.273 | 790.461 | 2984.078 | 4314.553 | 1075.148 | 5244.411 |

**Both spike runs failed** the 1,000 ms p99 threshold (k6 exit 99). Both steady-state runs passed. All four runs returned HTTP 200 on every request.

**Steady-state is limited by the script.** With 100 users sleeping 100 ms after each response, even zero latency would allow only 100 / 0.1 = 1,000 RPS. The spike shows achieved throughput under heavier load, averaged across ramps and the hold. It does not establish sustainable capacity at the latency target.

### Repeatability

Run 2 started at 05:20:48 for steady-state and 05:50:50 for spike. Both runs used the same command and hardware. Archive `k6-results/*.json` between runs because the runner reuses those filenames. Values above are displayed to three decimals. Changes below use the raw summaries and are relative to run 1.

| Workload | RPS | p50 | p95 | p99 | Mean latency | Max latency |
|---|---:|---:|---:|---:|---:|---:|
| Steady-state | +0.54% | -6.51% | -3.29% | -6.30% | -15.54% | -99.64% |
| Spike | +2.43% | +1.11% | -0.61% | -5.34% | -2.48% | -0.48% |

**Variation above 15%** occurred in steady-state mean and maximum latency. The maximum fell from 5,325.574 ms to 19.402 ms. The summaries cannot identify the cause. Throughput and all three percentiles stayed within 15% for each workload.

The workload links above open the original k6 summary JSON. In run 1, steady-state began at 04:36:12 local time with 100 virtual users for 30 minutes. Spike began at 05:06:14, reached 500 users at 10 seconds and 5,000 at 40 seconds, held for 60 seconds and ramped down for 20 seconds. The 72-hour soak was not run.

RPS is k6's `http_reqs.rate` across the whole workload, including ramps for spike. Latencies are `http_req_duration` in milliseconds, with `med` as p50. The scripts sleep after each response (100 ms steady, 50 ms spike). Neither workload measures maximum throughput or holds the arrival rate at 500 RPS. Memory usage was not measured.
