# Benchmark methodology and regression policy

## Reproducible run

Benchmark server and load generator in separate process roles on an otherwise
idle host. Record:

- Git revision and dirty-worktree state;
- Zig version, compiler target, and `ReleaseFast`;
- CPU model, logical CPUs, RAM, OS/kernel;
- server worker count, TLS/payload logging/AOF settings;
- client count, value size, pipeline depth, requests per client;
- three runs in randomized configuration order.

Use a dedicated plaintext server on localhost with a fresh data directory.
Prewarm with 2,000 requests per client and exclude warmup results. The
benchmark excludes connection setup and preloading, and reports whole-batch
latency; do not divide a pipelined batch's latency by request count.

```sh
zig build benchmark -Doptimize=ReleaseFast -- \
  --mode ram --host 127.0.0.1 --port 17556 \
  --clients 32 --requests 20000 --pipeline 16 --value-size 1024
```

## Regression gates

Compare medians of at least three runs on the same machine, kernel, compiler,
and configuration. A candidate fails the relative performance gate when any
required metric regresses from the approved baseline by more than:

| Metric | Maximum regression |
| --- | ---: |
| Throughput (ops/s) | 10% |
| P95 whole-batch latency | 15% |
| P99 whole-batch latency | 15% |

An improvement in throughput cannot waive a latency failure. The fixed
workload matrix is GET, SET, and mixed at 32 clients, value sizes 20 B/1 KiB/16
KiB, and pipeline depths 1/16/64.

## Establishing or changing a baseline

Baselines are host-specific and are not comparable across different CPUs or
operating systems. Store the complete raw output and host inventory with the
release. A baseline update requires an explicit review note that explains a
real workload/environment change or a deliberate product tradeoff; a candidate
cannot update its baseline merely to make CI pass.

Published 1.0 reference results and the original host configuration are in the
[README benchmark results](../README.md#pipelining-stress-results).
