# Benchmark results, methodology, and regression policy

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

Published 1.0 reference results and their host configuration are in
[Benchmark results](#benchmark-results).

## Benchmark results

Measured on 2026-12-30 with a 1.0.0 development build on a MacBook Air (Apple M2,
8 cores, 24 GiB, no fan), macOS 27.0.1, Zig 0.17.1, ReleaseFast client and server.
Unless stated otherwise: localhost TCP, 8 server workers, 32 clients, 20-byte
values, TLS off, payload logging off, `.memory = .{ .limit = 0 }`, AOF `.no`.

Throughput and latency are medians of five runs in random order, 426 million
operations in total. Each run used a new server and an excluded warmup, and started
once at least 78% of the CPU was idle. The load generator uses the same CPU, so the
numbers describe client and server together. The fastest and slowest run differ by at
most 20% of the median in 55 of the 57 measured cases, and by up to 51% in the others.

**Throughput in operations per second**

| Workload | Value | Pipeline 1 | Pipeline 16 | Pipeline 64 |
| --- | ---: | ---: | ---: | ---: |
| GET | 20 B | 208 k | 2.59 M | 10.62 M |
| SET | 20 B | 206 k | 2.84 M | 8.45 M |
| Mixed | 20 B | 207 k | 2.63 M | 9.69 M |
| GET | 1 KiB | 205 k | 2.35 M | 6.76 M |
| SET | 1 KiB | 205 k | 2.49 M | 4.21 M |
| Mixed | 1 KiB | 205 k | 2.56 M | 7.21 M |
| GET | 16 KiB | 181 k | 761 k | 871 k |
| SET | 16 KiB | 180 k | 516 k | 531 k |
| Mixed | 16 KiB | 178 k | 627 k | 715 k |

For 20-byte values the server spends 15.6, 1.1, and 0.5 µs of CPU time per
operation at these depths. Deeper pipelines help small values most: with 16 KiB
values, copying the data dominates.

**Latency of a whole batch in milliseconds, P50 / P99**

| Workload | Value | Pipeline 1 | Pipeline 16 | Pipeline 64 |
| --- | ---: | ---: | ---: | ---: |
| GET | 20 B | 0.15 / 0.39 | 0.09 / 1.16 | 0.09 / 1.19 |
| SET | 20 B | 0.15 / 0.27 | 0.08 / 1.44 | 0.17 / 1.16 |
| Mixed | 20 B | 0.15 / 0.28 | 0.08 / 1.24 | 0.12 / 1.42 |
| GET | 1 KiB | 0.15 / 0.27 | 0.10 / 1.57 | 0.18 / 2.08 |
| SET | 1 KiB | 0.15 / 0.29 | 0.09 / 1.59 | 0.43 / 1.03 |
| Mixed | 1 KiB | 0.15 / 0.26 | 0.08 / 1.72 | 0.17 / 2.14 |
| GET | 16 KiB | 0.17 / 0.27 | 0.38 / 6.17 | 0.77 / 28.2 |
| SET | 16 KiB | 0.17 / 0.30 | 0.97 / 1.43 | 3.89 / 4.68 |
| Mixed | 16 KiB | 0.17 / 0.29 | 0.73 / 2.51 | 2.70 / 6.55 |

A batch at depth 64 with 16 KiB values carries 1 MiB. Depth 16 reaches at
least 87% of that throughput with a P99 that is 3 to 5 times lower.

**Clients and workers: operations per second at pipeline 16**

| Setup | GET | SET | Mixed |
| --- | ---: | ---: | ---: |
| 8 workers, 1 client | 634 k | 583 k | 625 k |
| 8 workers, 8 clients | 2.13 M | 2.09 M | 2.09 M |
| 8 workers, 32 clients | 2.59 M | 2.84 M | 2.63 M |
| 8 workers, 128 clients | 2.92 M | 3.03 M | 3.10 M |
| 4 workers, 32 clients | 2.79 M | 2.59 M | 2.75 M |
| 2 workers, 32 clients | 2.43 M | 2.23 M | 2.19 M |
| 1 worker, 32 clients | 2.19 M | 2.01 M | 2.08 M |

**AOF strategies: SET operations per second and batch P99**

| Strategy | Pipeline 1 | Pipeline 16 | Pipeline 64 | P99 ms, 1 | P99 ms, 16 | P99 ms, 64 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `.no` | 208 k | 2.74 M | 8.45 M | 0.30 | 1.21 | 1.03 |
| `.everysec` | 207 k | 1.78 M | 2.72 M | 0.33 | 1.45 | 3.74 |
| `.auto` | 205 k | 1.69 M | 2.66 M | 0.38 | 1.40 | 3.09 |
| `.always` | 5.3 k | 82.2 k | 379 k | 8.09 | 8.52 | 8.64 |

`.always` waits for the drive, which takes about 6 ms per sync here, and shares each
sync between clients: about 16, 256, and 1010 commands per sync at these depths.

**System calls per operation, server process**

| Workload | Pipeline 1 | Pipeline 16 | Pipeline 64 |
| --- | ---: | ---: | ---: |
| GET, SET, and mixed; AOF `.no` | 2.75 | 0.16 | 0.040 |
| SET, AOF `.everysec` | 2.73 | 0.31 | 0.31 |
| SET, AOF `.auto` | 2.75 | 0.36 | 0.27 |
| SET, AOF `.always` | 5.72 | 0.43 | 0.18 |

These are medians of three runs of the kernel's own counter for the process. Without
pipelining, an operation takes one `recvfrom`, one `sendto`, and about 0.75
`kevent` calls.

**Memory, physical footprint of the server process**

| State | Memory |
| --- | ---: |
| Idle, 8 workers | 4.5 MiB |
| Each connection, before its first request | 19 KiB |
| Each connection, after its first request | 27 KiB |
| Each key with a 20-byte value | 76 to 83 B |
| Each key with a 1 KiB value | 1112 to 1117 B |
| Each key with a 16 KiB value | 16.3 KiB |
| 1,000,000 keys with 20-byte values | 84 MiB |
| The same server after `FLUSH` | 66 MiB |
| Peak, 32 clients, 20-byte values, pipeline 16 | 5.8 MiB |
| Peak, 32 clients, 16 KiB values, pipeline 64 | 42 MiB |

These are medians of three new servers, with 10-byte keys. The cost of a small key
depends on how full the hash tables are, because they grow by doubling. Memory freed
by `FLUSH` is partly kept for new keys. With `.everysec`, records wait in memory for
up to a second: loading 100,000 values of 1 KiB at full speed peaked at 225 MiB
instead of 111 MiB.

## Comparison with memcached, Redis, and Valkey

Measured on 2026-12-30 on the same MacBook Air, in Docker on Linux 6.12, with
memcached 1.6.47, Redis 8.12.2, and Valkey 9.2.2. These numbers cannot be compared
with the macOS results above: the system, the load generator, and the workload differ.

- Servers use CPUs 0 to 3 and the load generator uses CPUs 4 to 7, over localhost TCP
  without TLS. Each server ran in its own container, one at a time.
- 32 clients pick random keys out of 1,000,000 (20 B), 500,000 (1 KiB), or
  30,000 (16 KiB). Keys have 10 bytes. Mixed is 90% GET and 10% SET.
- zcached has 4 workers and AOF `.no`. The others do not persist anything.
- memcached has 4 threads and `-R 1000`. Each of its results is the best of three
  protocol variants. Each Redis and Valkey result is the best of 1 and 4 I/O threads.
- Throughput and latency are medians of three runs of 0.5 seconds in random order.
  Treat differences of about 5% as noise. Memory was measured on two new servers.

**Operations per second**

| Workload | Value | Pipeline | zcached | memcached | Redis | Valkey |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| GET | 20 B | 1 | 756 k | 760 k | 323 k | 755 k |
| GET | 20 B | 16 | 6.97 M | 4.07 M | 3.56 M | 4.13 M |
| GET | 20 B | 64 | 10.08 M | 5.36 M | 3.50 M | 4.82 M |
| SET | 20 B | 1 | 747 k | 475 k | 309 k | 745 k |
| SET | 20 B | 16 | 5.06 M | 1.53 M | 3.23 M | 3.06 M |
| SET | 20 B | 64 | 7.03 M | 1.78 M | 2.78 M | 3.39 M |
| Mixed | 20 B | 1 | 751 k | 722 k | 315 k | 703 k |
| Mixed | 20 B | 16 | 5.62 M | 3.43 M | 3.46 M | 3.90 M |
| Mixed | 20 B | 64 | 9.47 M | 5.14 M | 3.33 M | 4.24 M |
| GET | 1 KiB | 1 | 730 k | 752 k | 283 k | 722 k |
| GET | 1 KiB | 16 | 4.24 M | 3.04 M | 2.41 M | 2.34 M |
| GET | 1 KiB | 64 | 5.61 M | 3.39 M | 2.10 M | 2.56 M |
| SET | 1 KiB | 1 | 713 k | 454 k | 302 k | 700 k |
| SET | 1 KiB | 16 | 3.46 M | 1.31 M | 2.70 M | 2.92 M |
| SET | 1 KiB | 64 | 3.85 M | 1.36 M | 2.79 M | 2.87 M |
| Mixed | 1 KiB | 1 | 710 k | 716 k | 297 k | 719 k |
| Mixed | 1 KiB | 16 | 3.82 M | 2.68 M | 2.51 M | 2.38 M |
| Mixed | 1 KiB | 64 | 5.28 M | 3.34 M | 2.05 M | 2.56 M |
| GET | 16 KiB | 1 | 535 k | 455 k | 254 k | 510 k |
| GET | 16 KiB | 16 | 892 k | 683 k | 646 k | 596 k |
| SET | 16 KiB | 1 | 528 k | 395 k | 289 k | 450 k |
| SET | 16 KiB | 16 | 710 k | 727 k | 592 k | 616 k |

**P99 latency of a whole batch in milliseconds**

| Workload | Value | Pipeline | zcached | memcached | Redis | Valkey |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| GET | 20 B | 1 | 0.12 | 0.13 | 0.22 | 0.09 |
| GET | 20 B | 16 | 0.16 | 0.37 | 0.30 | 0.17 |
| GET | 20 B | 64 | 0.69 | 3.52 | 0.65 | 0.53 |
| SET | 20 B | 1 | 0.12 | 0.22 | 0.16 | 0.10 |
| SET | 20 B | 16 | 0.21 | 0.89 | 0.29 | 0.22 |
| SET | 20 B | 64 | 0.55 | 2.72 | 0.81 | 0.72 |
| Mixed | 20 B | 1 | 0.12 | 0.14 | 0.15 | 0.12 |
| Mixed | 20 B | 16 | 0.35 | 0.86 | 0.30 | 0.18 |
| Mixed | 20 B | 64 | 0.66 | 1.73 | 0.70 | 0.90 |
| GET | 1 KiB | 1 | 0.12 | 0.14 | 0.17 | 0.11 |
| GET | 1 KiB | 16 | 0.25 | 1.08 | 0.30 | 0.32 |
| GET | 1 KiB | 64 | 0.66 | 3.88 | 1.09 | 0.85 |
| SET | 1 KiB | 1 | 0.12 | 0.23 | 0.23 | 0.11 |
| SET | 1 KiB | 16 | 0.32 | 0.91 | 0.40 | 0.26 |
| SET | 1 KiB | 64 | 0.95 | 2.91 | 1.10 | 1.12 |
| Mixed | 1 KiB | 1 | 0.13 | 0.15 | 0.24 | 0.10 |
| Mixed | 1 KiB | 16 | 0.45 | 0.98 | 0.33 | 0.30 |
| Mixed | 1 KiB | 64 | 1.05 | 2.08 | 1.12 | 0.86 |
| GET | 16 KiB | 1 | 0.16 | 0.23 | 0.28 | 0.14 |
| GET | 16 KiB | 16 | 1.75 | 2.50 | 1.37 | 1.09 |
| SET | 16 KiB | 1 | 0.16 | 0.26 | 0.25 | 0.15 |
| SET | 16 KiB | 16 | 2.00 | 1.40 | 1.21 | 1.18 |

**Resident memory**

| State | zcached | memcached | Redis | Valkey |
| --- | ---: | ---: | ---: | ---: |
| Idle | 4 to 6 MiB | 5 MiB | 18 MiB | 17 to 18 MiB |
| Each connection, before its first request | 8.7 KiB | 0.6 KiB | 1.4 KiB | 0.7 KiB |
| Each connection, after its first request | 17.1 KiB | 3.5 KiB | 5.4 to 6.6 KiB | 4.9 KiB |
| Each key, 20-byte value, 800,000 keys | 76 B | 98 B | 75 B | 61 B |
| Each key, 20-byte value, 1,000,000 keys | 83 B | 98 B | 69 B | 68 B |
| Each key, 100-byte value | 148 B | 194 B | 157 B | 149 to 150 B |
| Each key, 1 KiB value | 1125 B | 1191 B | 1329 to 1331 B | 1335 B |
| Each key, 16 KiB value | 16.4 KiB | 17.2 KiB | 20.1 to 20.2 KiB | 20.1 KiB |

zcached gains most from pipelining. Other servers match or beat it in these cases:

- **Single requests:** with 20-byte and 1 KiB values, memcached is within 4% for GET
  and mixed traffic, and Valkey is within 7% for all three workloads.
- **16 KiB SET at pipeline 16:** memcached is level, and all three have a lower P99.
- **P99 latency:** Valkey is lower in 14 of the 22 cases, including
  every single-request case except 20-byte mixed traffic. Redis is lower in 5.
- **Memory per connection:** zcached uses the most, about 5 times as much as memcached.
- **Memory per small key:** Redis and Valkey use less with 20-byte values.

This is one laptop and a virtual machine. A real network, TLS, more CPU cores, and
other key distributions can change the order.
