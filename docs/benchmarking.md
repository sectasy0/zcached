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
most 20% of the median in 55 of the 57 measured cases, and by up to 21% in the others.

**Throughput in operations per second**

| Workload | Value | Pipeline 1 | Pipeline 16 | Pipeline 64 |
| --- | ---: | ---: | ---: | ---: |
| GET | 20 B | 209 k | 2.57 M | 10.66 M |
| SET | 20 B | 207 k | 2.78 M | 8.45 M |
| Mixed | 20 B | 207 k | 2.66 M | 9.42 M |
| GET | 1 KiB | 206 k | 2.36 M | 6.69 M |
| SET | 1 KiB | 205 k | 2.47 M | 4.23 M |
| Mixed | 1 KiB | 205 k | 2.59 M | 6.95 M |
| GET | 16 KiB | 181 k | 830 k | 1.08 M |
| SET | 16 KiB | 179 k | 523 k | 510 k |
| Mixed | 16 KiB | 178 k | 642 k | 709 k |

For 20-byte values the server spends 15.6, 1.1, and 0.4 µs of CPU time per
operation at these depths. Deeper pipelines help small values most: with 16 KiB
values, copying the data dominates.

**Latency of a whole batch in milliseconds, P50 / P99**

| Workload | Value | Pipeline 1 | Pipeline 16 | Pipeline 64 |
| --- | ---: | ---: | ---: | ---: |
| GET | 20 B | 0.15 / 0.28 | 0.09 / 1.25 | 0.09 / 1.18 |
| SET | 20 B | 0.15 / 0.29 | 0.08 / 1.22 | 0.17 / 1.29 |
| Mixed | 20 B | 0.15 / 0.27 | 0.08 / 1.28 | 0.12 / 1.61 |
| GET | 1 KiB | 0.15 / 0.28 | 0.11 / 1.34 | 0.18 / 1.87 |
| SET | 1 KiB | 0.15 / 0.30 | 0.09 / 1.59 | 0.43 / 1.10 |
| Mixed | 1 KiB | 0.15 / 0.28 | 0.08 / 1.44 | 0.17 / 2.26 |
| GET | 16 KiB | 0.17 / 0.26 | 0.54 / 1.92 | 0.89 / 25.7 |
| SET | 16 KiB | 0.17 / 0.29 | 0.96 / 1.21 | 3.98 / 4.51 |
| Mixed | 16 KiB | 0.17 / 0.30 | 0.76 / 1.21 | 2.87 / 4.77 |

A batch at depth 64 with 16 KiB values carries 1 MiB. Depth 16 reaches at
least 77% of that throughput with a P99 that is 4 to 13 times lower.

**Clients and workers: operations per second at pipeline 16**

| Setup | GET | SET | Mixed |
| --- | ---: | ---: | ---: |
| 8 workers, 1 client | 638 k | 587 k | 619 k |
| 8 workers, 8 clients | 2.16 M | 2.09 M | 2.09 M |
| 8 workers, 32 clients | 2.57 M | 2.78 M | 2.66 M |
| 8 workers, 128 clients | 2.93 M | 3.02 M | 3.08 M |
| 4 workers, 32 clients | 2.79 M | 2.57 M | 2.71 M |
| 2 workers, 32 clients | 2.43 M | 2.22 M | 2.32 M |
| 1 worker, 32 clients | 2.23 M | 2.15 M | 2.29 M |

**AOF strategies: SET operations per second and batch P99**

| Strategy | Pipeline 1 | Pipeline 16 | Pipeline 64 | P99 ms, 1 | P99 ms, 16 | P99 ms, 64 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `.no` | 208 k | 2.74 M | 8.40 M | 0.29 | 1.02 | 1.00 |
| `.everysec` | 207 k | 1.78 M | 2.69 M | 0.35 | 1.41 | 3.69 |
| `.auto` | 205 k | 1.69 M | 2.68 M | 0.41 | 1.45 | 3.01 |
| `.always` | 5.4 k | 81.9 k | 341 k | 7.75 | 8.58 | 8.65 |

`.always` waits for the drive, which takes about 6 ms per sync here, and shares each
sync between clients: about 16, 256, and 1000 commands per sync at these depths.

**System calls per operation, server process**

| Workload | Pipeline 1 | Pipeline 16 | Pipeline 64 |
| --- | ---: | ---: | ---: |
| GET, SET, and mixed; AOF `.no` | 2.76 | 0.16 | 0.040 |
| SET, AOF `.everysec` | 2.78 | 0.32 | 0.32 |
| SET, AOF `.auto` | 2.75 | 0.36 | 0.27 |
| SET, AOF `.always` | 5.70 | 0.42 | 0.19 |

These are medians of three runs of the kernel's own counter for the process. Without
pipelining, an operation takes one `recvfrom`, one `sendto`, and about 0.72
`kevent` calls.

**Memory, physical footprint of the server process**

| State | Memory |
| --- | ---: |
| Idle, 8 workers | 4.5 MiB |
| Each connection, before its first request | 19 KiB |
| Each connection, after its first request | 27 KiB |
| Each key with a 20-byte value | 76 to 83 B |
| Each key with a 1 KiB value | 1113 to 1118 B |
| Each key with a 16 KiB value | 16.3 KiB |
| 1,000,000 keys with 20-byte values | 84 MiB |
| The same server after `FLUSH` | 66 MiB |
| Peak, 32 clients, 20-byte values, pipeline 16 | 5.9 MiB |
| Peak, 32 clients, 16 KiB values, pipeline 64 | 12 MiB |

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
  Treat differences below about 10% as noise. Memory was measured on two new servers.

**Operations per second**

| Workload | Value | Pipeline | zcached | memcached | Redis | Valkey |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| GET | 20 B | 1 | 762 k | 732 k | 315 k | 731 k |
| GET | 20 B | 16 | 6.87 M | 4.08 M | 3.72 M | 4.16 M |
| GET | 20 B | 64 | 10.97 M | 5.32 M | 3.49 M | 4.79 M |
| SET | 20 B | 1 | 731 k | 471 k | 306 k | 742 k |
| SET | 20 B | 16 | 5.19 M | 1.51 M | 3.19 M | 3.10 M |
| SET | 20 B | 64 | 7.40 M | 1.74 M | 2.76 M | 3.42 M |
| Mixed | 20 B | 1 | 725 k | 724 k | 312 k | 704 k |
| Mixed | 20 B | 16 | 5.59 M | 3.49 M | 3.43 M | 3.93 M |
| Mixed | 20 B | 64 | 9.64 M | 4.89 M | 3.29 M | 4.55 M |
| GET | 1 KiB | 1 | 728 k | 728 k | 293 k | 737 k |
| GET | 1 KiB | 16 | 4.29 M | 2.98 M | 2.41 M | 2.37 M |
| GET | 1 KiB | 64 | 5.52 M | 3.40 M | 2.06 M | 2.55 M |
| SET | 1 KiB | 1 | 708 k | 435 k | 296 k | 692 k |
| SET | 1 KiB | 16 | 3.58 M | 1.23 M | 2.73 M | 2.93 M |
| SET | 1 KiB | 64 | 4.06 M | 1.38 M | 2.74 M | 2.87 M |
| Mixed | 1 KiB | 1 | 716 k | 723 k | 289 k | 715 k |
| Mixed | 1 KiB | 16 | 3.37 M | 2.64 M | 2.49 M | 2.39 M |
| Mixed | 1 KiB | 64 | 5.25 M | 3.33 M | 2.02 M | 2.53 M |
| GET | 16 KiB | 1 | 549 k | 450 k | 248 k | 507 k |
| GET | 16 KiB | 16 | 959 k | 669 k | 637 k | 588 k |
| SET | 16 KiB | 1 | 519 k | 383 k | 268 k | 466 k |
| SET | 16 KiB | 16 | 905 k | 676 k | 590 k | 641 k |

**P99 latency of a whole batch in milliseconds**

| Workload | Value | Pipeline | zcached | memcached | Redis | Valkey |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| GET | 20 B | 1 | 0.12 | 0.15 | 0.15 | 0.11 |
| GET | 20 B | 16 | 0.17 | 0.78 | 0.28 | 0.17 |
| GET | 20 B | 64 | 0.36 | 3.51 | 0.66 | 0.48 |
| SET | 20 B | 1 | 0.13 | 0.22 | 0.17 | 0.10 |
| SET | 20 B | 16 | 0.22 | 0.89 | 0.30 | 0.26 |
| SET | 20 B | 64 | 0.56 | 2.83 | 0.82 | 0.64 |
| Mixed | 20 B | 1 | 0.13 | 0.14 | 0.16 | 0.12 |
| Mixed | 20 B | 16 | 0.35 | 0.79 | 0.31 | 0.20 |
| Mixed | 20 B | 64 | 0.66 | 1.77 | 0.70 | 0.50 |
| GET | 1 KiB | 1 | 0.12 | 0.14 | 0.24 | 0.10 |
| GET | 1 KiB | 16 | 0.24 | 1.18 | 0.30 | 0.25 |
| GET | 1 KiB | 64 | 0.67 | 3.94 | 1.23 | 0.87 |
| SET | 1 KiB | 1 | 0.13 | 0.25 | 0.24 | 0.11 |
| SET | 1 KiB | 16 | 0.31 | 1.03 | 0.39 | 0.27 |
| SET | 1 KiB | 64 | 0.86 | 2.76 | 1.19 | 0.93 |
| Mixed | 1 KiB | 1 | 0.13 | 0.15 | 0.24 | 0.11 |
| Mixed | 1 KiB | 16 | 0.68 | 1.04 | 0.32 | 0.26 |
| Mixed | 1 KiB | 64 | 1.00 | 2.07 | 1.21 | 0.87 |
| GET | 16 KiB | 1 | 0.16 | 0.23 | 0.29 | 0.16 |
| GET | 16 KiB | 16 | 1.83 | 2.36 | 1.40 | 1.17 |
| SET | 16 KiB | 1 | 0.17 | 0.26 | 0.26 | 0.14 |
| SET | 16 KiB | 16 | 1.82 | 1.57 | 1.27 | 1.41 |

**Resident memory**

| State | zcached | memcached | Redis | Valkey |
| --- | ---: | ---: | ---: | ---: |
| Idle | 6 MiB | 5 MiB | 18 MiB | 17 to 18 MiB |
| Each connection, before its first request | 8.8 KiB | 0.6 KiB | 1.4 KiB | 0.7 KiB |
| Each connection, after its first request | 17.2 KiB | 3.5 KiB | 5.4 to 6.6 KiB | 4.9 KiB |
| Each key, 20-byte value, 800,000 keys | 76 B | 98 B | 75 B | 61 B |
| Each key, 20-byte value, 1,000,000 keys | 83 B | 98 B | 69 B | 68 B |
| Each key, 100-byte value | 148 B | 194 B | 157 B | 149 to 150 B |
| Each key, 1 KiB value | 1125 B | 1191 B | 1329 to 1331 B | 1335 B |
| Each key, 16 KiB value | 16.4 KiB | 17.2 KiB | 20.1 to 20.2 KiB | 20.1 KiB |

zcached gains most from pipelining: it is the fastest in all 14 pipelined cases, by 1.2
to 4.3 times. Other servers match or beat it in these cases:

- **Single requests:** with 20-byte and 1 KiB values, memcached is within 4% for GET and
  mixed traffic, and Valkey is within 4% for all three workloads.
- **P99 latency:** Valkey is lower in 15 of the 22 cases, including seven of the eight
  single-request cases. Redis is lower in 4 and memcached in 1, all at pipeline 16.
- **Memory per connection:** zcached uses the most, about 5 times as much as memcached.
- **Memory per small key:** Redis and Valkey use less with 20-byte values.

This is one laptop and a virtual machine. A real network, TLS, more CPU cores, and
other key distributions can change the order.
