# ferrum — High-Performance Rust AI Gateway

> A pure-Rust, OpenAI-compatible API gateway for routing and streaming model requests.
> Built on `axum` + `tokio` — no Python, no GC pauses, no GIL.

---

## Measured performance

The 2026-12-29 run used `GOCACHE=/tmp/ferrum-go-cache bash k6/run.sh` on a Lenovo LOQ 15ARP9 with an AMD Ryzen 5 7235HS (4 cores, 8 threads) and 11.4 GiB of OS-visible RAM. Ferrum used the release build.

These results measure **gateway plus local stub on loopback**, not provider latency. See the [run details and raw k6 summaries](bench/RESULTS.md).

| Workload | Run | Requests | Mean RPS | p50 (ms) | p95 (ms) | p99 (ms) | Mean (ms) | Max (ms) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| [Steady-state](bench/RESULTS.md#results) | 1 | 1,750,669 | 972.545 | 1.665 | 3.353 | 4.865 | 2.037 | 5325.574 |
| [Steady-state](bench/RESULTS.md#results) | 2 | 1,760,042 | 977.750 | 1.556 | 3.243 | 4.559 | 1.720 | 19.402 |
| [Spike](bench/RESULTS.md#results) | 1 | 379,364 | 3160.501 | 781.775 | 3002.270 | 4558.084 | 1102.482 | 5269.843 |
| [Spike](bench/RESULTS.md#results) | 2 | 388,591 | 3237.273 | 790.461 | 2984.078 | 4314.553 | 1075.148 | 5244.411 |

**Both spike runs failed** the 1,000 ms p99 threshold (k6 exit 99). Both steady-state runs passed. All four runs returned HTTP 200 on every request.

**Steady-state is limited by the script.** With 100 users sleeping 100 ms after each response, even zero latency would allow only 100 / 0.1 = 1,000 RPS. The spike shows achieved throughput under heavier load, averaged across ramps and the hold. It does not establish sustainable capacity at the latency target.

Isolated gateway overhead, maximum sustained throughput, peak RSS and p99 at a fixed 500 RPS are **not yet measured on this code**.

---

## What It Does

`ferrum` sits between your application and AI provider APIs. It:

1. **Accepts** standard OpenAI-format requests (`/v1/chat/completions`, `/v1/messages`)
2. **Routes** to the correct provider based on the model prefix in the request body
3. **Translates** headers and request/response format where needed (Anthropic uses a different API shape)
4. **Streams** the response back chunk-by-chunk — the instant a byte arrives from the provider, it goes to the client
5. **Rate limits** each API key with a sliding window
6. **Retries** on 429/5xx with exponential backoff + jitter, then fails over to a secondary provider
7. **Exposes** Prometheus metrics at `/metrics` for real-time observability

---

## Architecture

```
┌──────────────────────────────────────────────────────────────┐
│                          CLIENT                              │
│          (curl / Python SDK / Agent Framework)               │
└────────────────────────┬─────────────────────────────────────┘
                         │  HTTP/1.1 or HTTP/2
                         ▼
┌──────────────────────────────────────────────────────────────┐
│                   FERRUM DATA PLANE (Rust)                   │
│                                                              │
│  ┌─────────────┐   ┌──────────────────┐   ┌──────────────┐  │
│  │ axum Router │──▶│  Auth Extractor  │──▶│  DashMap     │  │
│  │             │   │  Bearer / x-api  │   │  Rate Limiter│  │
│  │ /v1/chat/   │   └──────────────────┘   │  (sharded)   │  │
│  │ completions │                          └──────────────┘  │
│  │ /v1/messages│   ┌──────────────────┐                     │
│  │ /health/*   │   │ Provider Router  │                     │
│  │ /metrics    │──▶│ groq / cerebras  │                     │
│  └─────────────┘   │ gemini / openai  │                     │
│                    │ anthropic (xlate)│                     │
│                    └────────┬─────────┘                     │
│                             │                               │
│                    ┌────────▼─────────┐                     │
│                    │  reqwest Pool    │                     │
│                    │  keepalive pool  │                     │
│                    │  SSE passthrough │                     │
│                    └────────┬─────────┘                     │
│                             │  retry + jitter backoff       │
│              ┌──────────────┼──────────────┐                │
│              ▼              ▼              ▼                │
│         Groq API      Gemini API     Anthropic API          │
│         Cerebras      OpenAI         (+ any future)         │
└──────────────────────────────────────────────────────────────┘
```

### Key Design Decisions

**No Python in the hot path.** The Rust binary owns the full request lifecycle: socket accept → auth → rate limit → upstream forward → stream passthrough → metric record. Zero interpreter overhead.

**Streaming passthrough.** SSE chunks from upstream are piped directly into the downstream response via `axum::Body::from_stream(reqwest::bytes_stream())`. No buffering, no collecting — TTFT (time-to-first-token) is within milliseconds of the raw provider.

**Low-contention rate limiting.** `DashMap` is a sharded concurrent hashmap — reads and writes to different keys never block each other. The sliding window tracks per-key timestamps with a `Mutex<Vec<Instant>>` per bucket. A background tokio task cleans up expired buckets every 60 seconds to prevent memory growth.

**Memory.** Memory behavior under sustained load has not been measured yet. Peak RSS is also unmeasured.

---

## Provider Support

Ferrum authenticates upstream requests with the API key configured for the selected provider. The client supplies a credential in `Authorization: Bearer <key>` for per-client rate limiting.

All five providers are routed. Ferrum translates text chat for Anthropic and passes through the other four OpenAI-compatible endpoints. Groq has a live integration test, and the integration suite also exercises mock providers.

| Prefix | Provider | Free Tier | Works with paid key | Protocol |
|---|---|---|---|---|
| `groq/` | [Groq](https://groq.com) | ✅ Free | ✅ Yes | OpenAI-compatible |
| `cerebras/` | [Cerebras](https://cerebras.ai) | ✅ Free | ✅ Yes | OpenAI-compatible |
| `gemini/` | [Google Gemini](https://ai.google.dev) | ✅ Free | ✅ Yes | OpenAI-compatible endpoint |
| `openai/` | [OpenAI](https://openai.com) | ❌ Requires credits | ✅ Yes | Native OpenAI |
| `anthropic/` | [Anthropic](https://anthropic.com) | ❌ Requires credits | ✅ Yes — **auto-translated** ↔ OpenAI | Anthropic Messages API |

### How Routing Works

The provider is inferred from the `model` field prefix in the JSON body. `ferrum` strips the prefix before forwarding:

```
Request body:  { "model": "groq/llama-3.1-8b-instant", ... }
                         ↓
ferrum routes to:  https://api.groq.com/openai/v1/chat/completions
                         ↓
Forwarded body:  { "model": "llama-3.1-8b-instant", ... }   ← prefix stripped
```

### Anthropic Translation (Automatic)

Anthropic uses a different API shape. `ferrum` translates text chat requests and responses (including streaming) in both directions. Tool calls, images and other parameters are not translated yet:

```
Client sends:  POST /v1/chat/completions  (OpenAI format)
                         ↓
ferrum translates:  POST /v1/messages  (Anthropic format, x-api-key header)
                         ↓
Anthropic streams:  event: content_block_delta  (Anthropic SSE)
                         ↓
ferrum translates:  data: {"choices":[...]}  (OpenAI SSE chunks)
                         ↓
Client receives:  standard OpenAI stream — no special handling needed
```

---

## Quickstart

### Prerequisites

- Rust stable (`curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh`)
- A free API key from [Groq](https://console.groq.com) or [Cerebras](https://cloud.cerebras.ai) for local testing

### Run Locally

```bash
git clone https://github.com/ahmed-145/ferrum-ai-gateway
cd ferrum-ai-gateway

# Copy the env template and fill in your key(s)
cp .env.example .env
# Edit .env and set your provider keys, then export them
set -a
source .env
set +a

# Run tests first
cargo test

# Start the gateway
cargo run --release
# → Server listening on http://0.0.0.0:8080
```

### Test with curl

```bash
# Non-streaming (Groq — free)
curl http://localhost:8080/v1/chat/completions \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer <gateway-client-key>" \
  -d '{
    "model": "groq/llama-3.1-8b-instant",
    "messages": [{"role": "user", "content": "What is Rust?"}]
  }'

# Streaming (Cerebras — free)
curl http://localhost:8080/v1/chat/completions \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer <gateway-client-key>" \
  -d '{
    "model": "cerebras/llama3.1-8b",
    "messages": [{"role": "user", "content": "Count to 5."}],
    "stream": true
  }'

# Anthropic via OpenAI format (auto-translated)
curl http://localhost:8080/v1/chat/completions \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer <gateway-client-key>" \
  -d '{
    "model": "anthropic/claude-3-5-sonnet-20241022",
    "messages": [{"role": "user", "content": "Hello."}],
    "stream": true
  }'

# Health check
curl http://localhost:8080/health/liveness    # → 200 OK

# Prometheus metrics
curl http://localhost:8080/metrics
```

### Use with any OpenAI SDK

Because ferrum is fully OpenAI-compatible, just point the SDK's base URL at the gateway:

```python
from openai import OpenAI

client = OpenAI(
    api_key="your-gateway-client-key",
    base_url="http://localhost:8080/v1",
)

response = client.chat.completions.create(
    model="groq/llama-3.1-8b-instant",
    messages=[{"role": "user", "content": "Hello from Python!"}],
    stream=True,
)

for chunk in response:
    print(chunk.choices[0].delta.content or "", end="", flush=True)
```

---

## Configuration

`ferrum.toml` lives in the project root. Keep secrets out of this checked-in file. Set `GROQ_API_KEY`, `CEREBRAS_API_KEY`, `GEMINI_API_KEY`, `ANTHROPIC_API_KEY`, or `OPENAI_API_KEY` in the gateway environment. A private config can also set `api_key` under each provider. A nonempty environment value takes precedence.

```toml
[server]
host = "0.0.0.0"
port = 8080
max_connections = 10000        # reqwest connection pool size

[providers.groq]
base_url = "https://api.groq.com/openai/v1"
timeout_secs = 30
max_retries = 3                # retries on 429 / 5xx before fallback

[providers.cerebras]
base_url = "https://api.cerebras.ai/v1"
timeout_secs = 30
max_retries = 3

[providers.gemini]
base_url = "https://generativelanguage.googleapis.com/v1beta/openai"
timeout_secs = 30
max_retries = 3

[providers.anthropic]
base_url = "https://api.anthropic.com/v1"
timeout_secs = 60
max_retries = 2
header_style = "anthropic"     # triggers auto request/response translation

[providers.openai]
base_url = "https://api.openai.com/v1"
timeout_secs = 60
max_retries = 3

[rate_limit]
requests_per_minute = 1000     # per API key, sliding window
window_secs = 60

[fallback]
enabled = true
default_fallback_model = "gemini/gemini-2.0-flash"   # used after all retries exhausted
additional_fallback_models = []  # optional, tried in order after the default
max_attempts = 3                # maximum eligible fallback models to try
backoff_ms = 500               # base delay; doubles per retry + ±25% jitter

[metrics]
enabled = true
path = "/metrics"
```

### Environment Variable Overrides

```bash
FERRUM_PORT=8080
FERRUM_LOG_LEVEL=info          # debug | info | warn | error
FERRUM_CONFIG_PATH=ferrum.toml
```

---

## Observability

### Prometheus Metrics (`/metrics`)

```
# Request rate by provider and model
ferrum_requests_total{provider="groq",model="llama-3.1-8b-instant",route="/v1/chat/completions",status="200"} 1042

# Error rate
ferrum_requests_total{provider="anthropic",status="429"} 3

# Latency histograms (P50 / P95 / P99)
ferrum_request_duration_seconds_bucket{le="0.001"} 891
ferrum_request_duration_seconds_bucket{le="0.005"} 1038
ferrum_request_duration_seconds_sum 1.24
ferrum_request_duration_seconds_count 1042
```

### Grafana Dashboard

Import `deploy/prometheus/ferrum-dashboard.json` into Grafana for a pre-built dashboard showing:
- Requests/sec by provider
- P50 / P95 / P99 latency heatmap
- Error rate by upstream status code
- Rate-limited request count

### Health Endpoints

| Endpoint | What it checks | Used by |
|---|---|---|
| `GET /health/liveness` | process is up and answering | K8s `livenessProbe` |
| `GET /health/readiness` | always returns 200 (no dependency checks yet) | K8s `readinessProbe` |

---

## Resilience: Retry + Fallback

When an upstream provider returns **HTTP 429** (rate limited) or **5xx** (server error), ferrum:

1. **Retries** the same provider up to `max_retries` times
2. Each retry waits `backoff_ms × 2^attempt` milliseconds, **±25% jitter** (prevents thundering herd)
3. If all retries are exhausted, **tries** `default_fallback_model` followed by `additional_fallback_models` in order. Ferrum skips providers without usable configured keys and returns HTTP 503 if no eligible fallback is available.
4. Non-retryable errors (400 Bad Request, 401 Unauthorized, 403 Forbidden) are returned immediately — no retries

```
Request → groq/llama-3.1-8b
  ↓ 429 rate limited
  Wait 500ms + jitter → retry 1
  ↓ 429 again
  Wait 1000ms + jitter → retry 2
  ↓ 429 again
  Wait 2000ms + jitter → retry 3
  ↓ still failing
  → Fallback to gemini/gemini-2.0-flash
  ↓ 200 OK
  → Response to client
```

---

## Deployment

### Docker (Production)

The Dockerfile uses a 4-stage `cargo-chef` build:

1. **Planner** — fingerprints dependencies from `Cargo.toml`
2. **Builder** — compiles all dependencies (cached layer — only rebuilds when deps change)
3. **Compiler** — compiles only the application source
4. **Runtime** — copies the static binary into `FROM scratch` (no OS or shell in the final image, so a much smaller attack surface)

```bash
docker build -f deploy/Dockerfile -t ferrum:latest .

docker run -p 8080:8080 \
  -e FERRUM_LOG_LEVEL=info \
  -v $(pwd)/ferrum.toml:/ferrum.toml \
  ferrum:latest
```

Expected image size: a few tens of MB (statically linked musl binary + CA certificates only). Not measured yet.

### Kubernetes

```bash
kubectl apply -f deploy/kubernetes/deployment.yaml   # 3-replica Deployment
kubectl apply -f deploy/kubernetes/service.yaml      # ClusterIP Service
kubectl apply -f deploy/kubernetes/hpa.yaml          # HPA: 3–10 replicas at 80% CPU
kubectl apply -f deploy/kubernetes/pdb.yaml          # PodDisruptionBudget: minAvailable=2
```

The Deployment includes K8s-native probe config matching ferrum's health endpoints:

```yaml
livenessProbe:
  httpGet: { path: /health/liveness, port: 8080 }
  initialDelaySeconds: 5
  periodSeconds: 10

readinessProbe:
  httpGet: { path: /health/readiness, port: 8080 }
  initialDelaySeconds: 3
  periodSeconds: 5
```

---

## Load Testing

Run both local workloads with `bash k6/run.sh` on Linux with Docker, Bash, curl, Rust and Go. The runner builds Ferrum in release mode, starts a fresh local stub and gateway per workload, and exports k6 JSON summaries to `k6-results/`. The **Loopback benchmarks** workflow runs only on manual dispatch.

| Script | Load | Sleep after each response | Passing thresholds |
|---|---|---|---|
| [Steady-state](k6/steady_state.js) | 100 virtual users for 30 minutes | 100 ms | p99 < 500 ms and failures < 1% |
| [Spike](k6/spike.js) | Ramp to 500 users in 10 s, then 5,000 over 30 s, hold for 60 s and ramp down over 20 s | 50 ms | p99 < 1,000 ms and failures < 5% |
| [Soak](k6/soak.js) | 50 users for 72 hours, excluded from the runner | 500 ms | p95 < 300 ms and failures < 0.1% |

The scripts check HTTP 200. Steady-state also checks for `choices` or `error` in the body. None collects RSS.

---

## CI/CD

### On Every Pull Request → `main`

```
fmt check → clippy (zero warnings) → cargo test → musl build (amd64 + arm64)
```

### On Tag Push (e.g. `v0.2.0`)

```
musl binary build → Docker multi-arch image → push to ghcr.io/ahmed-145/ferrum-ai-gateway
```

Both pipelines are defined in [`.github/workflows/`](.github/workflows/).

---

## Repository Structure

```
ferrum/
├── src/
│   ├── main.rs              # Entry point: load config, build state, bind axum
│   ├── config.rs            # Deserializes ferrum.toml + env var overrides
│   ├── router.rs            # axum Router: all route registrations
│   ├── proxy.rs             # Core: SSE passthrough, retry loop, fallback
│   ├── health.rs            # /health/liveness + /health/readiness
│   ├── providers/
│   │   ├── mod.rs           # ProviderKind enum + model prefix extraction
│   │   ├── anthropic.rs     # OpenAI↔Anthropic translator (text chat only)
│   │   ├── groq.rs          # Header mapping for Groq
│   │   ├── cerebras.rs      # Header mapping for Cerebras
│   │   ├── gemini.rs        # Header mapping for Gemini
│   │   └── openai.rs        # OpenAI passthrough (reference implementation)
│   └── middleware/
│       ├── auth.rs          # Bearer / x-api-key extractor (axum FromRequestParts)
│       ├── rate_limit.rs    # DashMap sliding-window rate limiter
│       └── metrics.rs       # Prometheus RED metrics collector
│
├── tests/
│   ├── unit/
│   │   ├── test_config.rs       # Config parsing + env overrides
│   │   └── test_rate_limit.rs   # Sliding window correctness + cleanup
│   └── integration/
│       ├── test_streaming.rs    # OpenAI SSE passthrough + Anthropic SSE translation
│       ├── test_fallback.rs     # Failover routing using mock HTTP servers
│       └── test_groq.rs         # Live Groq test (skips automatically if no key set)
│
├── k6/
│   ├── steady_state.js      # 100 VUs × 30 min
│   ├── spike.js             # 500 VUs at 10 s, 5,000 at 40 s
│   └── soak.js              # 50 VUs × 72 hours
│
├── deploy/
│   ├── Dockerfile           # 4-stage cargo-chef → musl → FROM scratch
│   ├── kubernetes/
│   │   ├── deployment.yaml  # 3-replica Deployment with probes
│   │   ├── service.yaml     # ClusterIP Service
│   │   ├── hpa.yaml         # HorizontalPodAutoscaler (3–10 pods)
│   │   └── pdb.yaml         # PodDisruptionBudget (minAvailable: 2)
│   └── prometheus/
│       └── ferrum-dashboard.json   # Grafana dashboard export
│
├── .github/workflows/
│   ├── ci.yml               # PR pipeline: fmt → clippy → test → musl matrix build
│   └── release.yml          # Tag pipeline: Docker multi-arch → GHCR push
│
├── ferrum.toml              # Default config (no secrets — safe to commit)
├── .env.example             # API key template (copy to .env, never commit .env)
└── Cargo.toml               # Dependencies + test targets
```

---

## Tech Stack

| Layer | Crate | Why |
|---|---|---|
| Async runtime | `tokio` | Multi-threaded work-stealing scheduler — no GIL equivalent |
| HTTP server | `axum` | Built on `hyper`; Tower-native middleware; macro-free routing |
| HTTP client | `reqwest` | Connection pooling, TCP keepalive, native SSE byte streaming |
| Rate limiting | `dashmap` | Sharded concurrent hashmap; less contention than one `Mutex<HashMap>` |
| JSON | `serde_json` | Typed and dynamic JSON parsing |
| Metrics | hand-written (atomics + `DashMap`) | Prometheus text exposition format |
| Tracing | `tracing` + `tracing-subscriber` | Structured async-aware logging |
| Docker caching | `cargo-chef` | Layer-split builds — deps cached, only app source recompiles |
| Static linking | musl (`x86_64-unknown-linux-musl`) | Static binary; no host OS dependencies in the final image |

---

## License

MIT
