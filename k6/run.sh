#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
image=grafana/k6:1.0.0@sha256:f21270290d702cbf0a7d6ba5d7ed100b63bcb233b558b885ed787547b3488279
docker pull "$image"
cargo build --locked --release
export GOCACHE="${GOCACHE:-$PWD/target/go-cache}"
go build -o target/release/k6-stub k6/stub.go
mkdir -p k6-results
ulimit -Sn 32768
unset FERRUM_HOST FERRUM_PORT GROQ_API_KEY
export NO_PROXY=127.0.0.1
status=0
for workload in steady_state spike; do
  target/release/k6-stub &
  stub=$!
  FERRUM_CONFIG_PATH=k6/benchmark.toml RUST_LOG=warn target/release/ferrum &
  gateway=$!
  trap 'kill "$gateway" "$stub" 2>/dev/null || true' EXIT
  sleep 1
  url=http://127.0.0.1:18081/v1/chat/completions
  curl -fsS --retry 5 --retry-connrefused "$url" -H 'Authorization: Bearer local' \
    -H 'Content-Type: application/json' \
    -d '{"model":"groq/llama-3.1-8b-instant","messages":[{"role":"user","content":"ready?"}]}' |
    grep -q 'Local stub response'
  kill -0 "$gateway" "$stub"
  date -Is
  docker run --rm -i --network host --ulimit nofile=32768:32768 \
    --user "$(id -u):$(id -g)" -v "$PWD/k6-results:/results" \
    "$image" run --quiet --no-usage-report -e FERRUM_URL="$url" \
    --summary-trend-stats 'avg,min,med,max,p(95),p(99)' \
    --summary-export "/results/$workload.json" - < "k6/$workload.js" || status=$?
  kill "$gateway" "$stub"
  wait "$gateway" "$stub" || true
  trap - EXIT
done
exit "$status"
