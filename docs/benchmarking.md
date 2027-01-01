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

Measured on 2027-01-01 with a 1.0.0 development build on a MacBook Air (Apple M2,
8 cores, 24 GiB, no fan), macOS 27.0.1, Zig 0.17.1, ReleaseFast client and server.
Unless stated otherwise: localhost TCP, 8 server workers, 32 clients, 20-byte
values, TLS off, payload logging off, `.memory = .{ .limit = 0 }`, AOF `.no`.

Throughput and latency are medians of five runs in random order, 426 million
operations in total. Each run used a new server and an excluded warmup, and started
once at least 78% of the CPU was idle. The load generator uses the same CPU, so the
numbers describe client and server together. The fastest and slowest run differ by at
most 20% of the median in 56 of the 57 measured cases, and by 24% in the other one.

**Throughput in operations per second**

| Workload | Value | Pipeline 1 | Pipeline 16 | Pipeline 64 |
| --- | ---: | ---: | ---: | ---: |
| GET | 20 B | 208 k | 2.55 M | 10.85 M |
| SET | 20 B | 208 k | 2.55 M | 10.50 M |
| Mixed | 20 B | 208 k | 2.54 M | 10.43 M |
| GET | 1 KiB | 208 k | 2.36 M | 6.71 M |
| SET | 1 KiB | 206 k | 2.33 M | 4.10 M |
| Mixed | 1 KiB | 207 k | 2.48 M | 7.35 M |
| GET | 16 KiB | 181 k | 832 k | 1.08 M |
| SET | 16 KiB | 181 k | 527 k | 515 k |
| Mixed | 16 KiB | 179 k | 640 k | 706 k |

For 20-byte values the server spends 15.4, 1.0, and 0.3 µs of CPU time per
operation at these depths. Deeper pipelines help small values most: with 16 KiB
values, copying the data dominates.

**Latency of a whole batch in milliseconds, P50 / P95 / P99**

| Workload | Value | Pipeline 1 | Pipeline 16 | Pipeline 64 |
| --- | ---: | ---: | ---: | ---: |
| GET | 20 B | 0.15 / 0.20 / 0.28 | 0.11 / 0.41 / 1.15 | 0.08 / 0.26 / 1.28 |
| SET | 20 B | 0.15 / 0.20 / 0.29 | 0.09 / 0.38 / 1.23 | 0.08 / 0.31 / 1.40 |
| Mixed | 20 B | 0.15 / 0.20 / 0.26 | 0.09 / 0.39 / 1.20 | 0.08 / 0.36 / 1.42 |
| GET | 1 KiB | 0.15 / 0.20 / 0.31 | 0.11 / 0.42 / 1.33 | 0.18 / 0.46 / 1.51 |
| SET | 1 KiB | 0.15 / 0.20 / 0.28 | 0.10 / 0.46 / 1.44 | 0.48 / 0.58 / 0.68 |
| Mixed | 1 KiB | 0.15 / 0.20 / 0.28 | 0.08 / 0.39 / 1.31 | 0.14 / 0.62 / 1.79 |
| GET | 16 KiB | 0.17 / 0.22 / 0.26 | 0.55 / 0.85 / 1.78 | 0.85 / 3.69 / 22.4 |
| SET | 16 KiB | 0.17 / 0.22 / 0.29 | 0.96 / 1.08 / 1.17 | 3.95 / 4.26 / 4.58 |
| Mixed | 16 KiB | 0.17 / 0.22 / 0.28 | 0.76 / 0.97 / 1.13 | 2.85 / 3.27 / 4.06 |

A batch at depth 64 with 16 KiB values carries 1 MiB. Depth 16 reaches at
least 77% of that throughput with a P99 that is 4 to 13 times lower.

**Clients and workers: operations per second at pipeline 16**

| Setup | GET | SET | Mixed |
| --- | ---: | ---: | ---: |
| 8 workers, 1 client | 641 k | 645 k | 644 k |
| 8 workers, 8 clients | 2.18 M | 2.18 M | 2.15 M |
| 8 workers, 32 clients | 2.55 M | 2.55 M | 2.54 M |
| 8 workers, 128 clients | 2.95 M | 2.92 M | 2.94 M |
| 4 workers, 32 clients | 2.74 M | 2.85 M | 2.82 M |
| 2 workers, 32 clients | 2.51 M | 2.51 M | 2.41 M |
| 1 worker, 32 clients | 2.30 M | 2.39 M | 2.33 M |

**AOF strategies: SET operations per second**

| Strategy | Pipeline 1 | Pipeline 16 | Pipeline 64 |
| --- | ---: | ---: | ---: |
| `.no` | 208 k | 2.56 M | 10.34 M |
| `.everysec` | 207 k | 2.51 M | 7.90 M |
| `.auto` | 206 k | 2.37 M | 2.93 M |
| `.always` | 5.4 k | 81.4 k | 321 k |

**AOF strategies: latency of a whole SET batch in milliseconds, P50 / P95 / P99**

| Strategy | Pipeline 1 | Pipeline 16 | Pipeline 64 |
| --- | ---: | ---: | ---: |
| `.no` | 0.15 / 0.20 / 0.26 | 0.10 / 0.36 / 1.15 | 0.09 / 0.34 / 1.15 |
| `.everysec` | 0.15 / 0.20 / 0.28 | 0.11 / 0.33 / 0.91 | 0.17 / 0.35 / 1.02 |
| `.auto` | 0.15 / 0.22 / 0.36 | 0.10 / 0.39 / 1.39 | 0.46 / 2.04 / 2.41 |
| `.always` | 5.99 / 7.10 / 7.76 | 5.95 / 7.91 / 8.53 | 5.97 / 8.04 / 8.83 |

`.always` waits for the drive, which takes about 6 ms per sync here, and shares each
sync between clients: about 16, 256, and 1000 commands per sync at these depths.

**System calls per operation, server process**

| Workload | Pipeline 1 | Pipeline 16 | Pipeline 64 |
| --- | ---: | ---: | ---: |
| GET, SET, and mixed; AOF `.no` | 2.76 | 0.16 | 0.040 |
| SET, AOF `.everysec` | 2.72 | 0.17 | 0.047 |
| SET, AOF `.auto` | 2.73 | 0.17 | 0.053 |
| SET, AOF `.always` | 5.91 | 0.36 | 0.091 |

These are medians of three runs of the kernel's own counter for the process. Without
pipelining, an operation takes one `recvfrom`, one `sendto`, and about 0.74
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
by `FLUSH` is partly kept for new keys. With `.everysec`, records no longer wait in
memory for up to a second: loading 100,000 values of 1 KiB at full speed peaks at
112 MiB, compared to 111 MiB without the AOF.

## Comparison with memcached, Redis, and Valkey

Measured on 2027-01-01 on the same MacBook Air, in Docker on Linux 6.12, with
memcached 1.6.47, Redis 8.12.2, and Valkey 9.2.2. These numbers cannot be compared
with the macOS results above: the system, the load generator, and the workload differ.

- Servers use CPUs 0 to 3 and the load generator uses CPUs 4 to 7, over localhost TCP
  without TLS. Each server ran in its own container, one at a time.
- 32 clients pick random keys out of 1,000,000 (20 B), 500,000 (1 KiB), or
  30,000 (16 KiB). Keys have 10 bytes. Mixed is 90% GET and 10% SET.
- zcached has 4 workers and AOF `.no`. The others do not persist anything.
- memcached has 4 threads and `-R 1000`. Each of its results is the best of three
  protocol variants. Each Redis and Valkey result is the best of 1 and 4 I/O threads.
- Throughput and latency are medians of five runs of 0.5 seconds in random order.
  Treat differences below about 10% as noise. Memory was measured on two new servers.
- Docker's own daemons interrupt the servers every ten seconds. Each container therefore
  started after a random delay, so that this does not always hit the same workload.
- Latency percentiles belong to the variant with the highest throughput.

**Operations per second**

| Workload | Value | Pipeline | zcached | memcached | Redis | Valkey |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| GET | 20 B | 1 | 749 k | 734 k | 319 k | 749 k |
| GET | 20 B | 16 | 7.31 M | 3.99 M | 3.57 M | 4.14 M |
| GET | 20 B | 64 | 11.64 M | 5.37 M | 3.51 M | 4.76 M |
| SET | 20 B | 1 | 750 k | 483 k | 304 k | 744 k |
| SET | 20 B | 16 | 6.93 M | 1.51 M | 3.18 M | 3.11 M |
| SET | 20 B | 64 | 10.47 M | 1.72 M | 2.74 M | 3.45 M |
| Mixed | 20 B | 1 | 748 k | 750 k | 316 k | 752 k |
| Mixed | 20 B | 16 | 7.20 M | 3.62 M | 3.47 M | 3.97 M |
| Mixed | 20 B | 64 | 11.82 M | 5.16 M | 3.34 M | 4.55 M |
| GET | 1 KiB | 1 | 729 k | 732 k | 293 k | 719 k |
| GET | 1 KiB | 16 | 4.27 M | 2.92 M | 2.42 M | 2.40 M |
| GET | 1 KiB | 64 | 5.52 M | 3.47 M | 2.06 M | 2.54 M |
| SET | 1 KiB | 1 | 724 k | 449 k | 291 k | 686 k |
| SET | 1 KiB | 16 | 4.32 M | 1.25 M | 2.74 M | 3.01 M |
| SET | 1 KiB | 64 | 4.87 M | 1.38 M | 2.78 M | 2.96 M |
| Mixed | 1 KiB | 1 | 714 k | 710 k | 301 k | 723 k |
| Mixed | 1 KiB | 16 | 4.23 M | 2.68 M | 2.51 M | 2.42 M |
| Mixed | 1 KiB | 64 | 5.33 M | 3.33 M | 2.02 M | 2.54 M |
| GET | 16 KiB | 1 | 543 k | 450 k | 249 k | 510 k |
| GET | 16 KiB | 16 | 980 k | 675 k | 649 k | 582 k |
| SET | 16 KiB | 1 | 539 k | 377 k | 270 k | 453 k |
| SET | 16 KiB | 16 | 940 k | 703 k | 588 k | 646 k |

**P95 latency of a whole batch in milliseconds**

| Workload | Value | Pipeline | zcached | memcached | Redis | Valkey |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| GET | 20 B | 1 | 0.09 | 0.10 | 0.13 | 0.07 |
| GET | 20 B | 16 | 0.13 | 0.19 | 0.24 | 0.15 |
| GET | 20 B | 64 | 0.30 | 0.58 | 0.63 | 0.46 |
| SET | 20 B | 1 | 0.09 | 0.15 | 0.14 | 0.07 |
| SET | 20 B | 16 | 0.14 | 0.64 | 0.25 | 0.19 |
| SET | 20 B | 64 | 0.33 | 2.15 | 0.80 | 0.61 |
| Mixed | 20 B | 1 | 0.09 | 0.10 | 0.13 | 0.07 |
| Mixed | 20 B | 16 | 0.13 | 0.31 | 0.25 | 0.16 |
| Mixed | 20 B | 64 | 0.30 | 0.84 | 0.66 | 0.47 |
| GET | 1 KiB | 1 | 0.09 | 0.10 | 0.19 | 0.07 |
| GET | 1 KiB | 16 | 0.21 | 0.26 | 0.26 | 0.22 |
| GET | 1 KiB | 64 | 0.61 | 1.12 | 1.07 | 0.83 |
| SET | 1 KiB | 1 | 0.09 | 0.16 | 0.19 | 0.08 |
| SET | 1 KiB | 16 | 0.22 | 0.70 | 0.31 | 0.22 |
| SET | 1 KiB | 64 | 0.57 | 1.99 | 0.95 | 0.83 |
| Mixed | 1 KiB | 1 | 0.09 | 0.10 | 0.19 | 0.07 |
| Mixed | 1 KiB | 16 | 0.20 | 0.41 | 0.25 | 0.23 |
| Mixed | 1 KiB | 64 | 0.61 | 1.25 | 1.09 | 0.84 |
| GET | 16 KiB | 1 | 0.12 | 0.15 | 0.23 | 0.10 |
| GET | 16 KiB | 16 | 1.34 | 1.55 | 1.08 | 1.10 |
| SET | 16 KiB | 1 | 0.12 | 0.19 | 0.21 | 0.11 |
| SET | 16 KiB | 16 | 1.39 | 1.15 | 1.09 | 1.06 |

**P99 latency of a whole batch in milliseconds**

| Workload | Value | Pipeline | zcached | memcached | Redis | Valkey |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| GET | 20 B | 1 | 0.12 | 0.15 | 0.15 | 0.10 |
| GET | 20 B | 16 | 0.16 | 1.26 | 0.30 | 0.17 |
| GET | 20 B | 64 | 0.35 | 3.59 | 0.65 | 0.50 |
| SET | 20 B | 1 | 0.12 | 0.21 | 0.16 | 0.10 |
| SET | 20 B | 16 | 0.17 | 0.88 | 0.30 | 0.22 |
| SET | 20 B | 64 | 0.39 | 2.83 | 0.84 | 0.64 |
| Mixed | 20 B | 1 | 0.12 | 0.16 | 0.16 | 0.10 |
| Mixed | 20 B | 16 | 0.17 | 0.77 | 0.30 | 0.18 |
| Mixed | 20 B | 64 | 0.35 | 1.65 | 0.69 | 0.51 |
| GET | 1 KiB | 1 | 0.12 | 0.14 | 0.24 | 0.11 |
| GET | 1 KiB | 16 | 0.25 | 1.35 | 0.32 | 0.25 |
| GET | 1 KiB | 64 | 0.67 | 4.09 | 1.15 | 0.88 |
| SET | 1 KiB | 1 | 0.13 | 0.24 | 0.24 | 0.11 |
| SET | 1 KiB | 16 | 0.27 | 0.91 | 0.39 | 0.25 |
| SET | 1 KiB | 64 | 0.75 | 2.82 | 1.09 | 0.91 |
| Mixed | 1 KiB | 1 | 0.13 | 0.14 | 0.23 | 0.11 |
| Mixed | 1 KiB | 16 | 0.24 | 0.95 | 0.31 | 0.25 |
| Mixed | 1 KiB | 64 | 0.72 | 2.18 | 1.17 | 0.91 |
| GET | 16 KiB | 1 | 0.16 | 0.24 | 0.28 | 0.15 |
| GET | 16 KiB | 16 | 1.89 | 2.41 | 1.36 | 1.53 |
| SET | 16 KiB | 1 | 0.16 | 0.27 | 0.26 | 0.15 |
| SET | 16 KiB | 16 | 1.80 | 1.45 | 1.24 | 1.43 |

**Resident memory**

| State | zcached | memcached | Redis | Valkey |
| --- | ---: | ---: | ---: | ---: |
| Idle | 6 to 8 MiB | 5 MiB | 18 MiB | 17 to 18 MiB |
| Each connection, before its first request | 8.7 KiB | 0.6 KiB | 1.4 KiB | 0.7 KiB |
| Each connection, after its first request | 16.7 KiB | 3.5 KiB | 5.4 to 6.6 KiB | 4.9 KiB |
| Each key, 20-byte value, 800,000 keys | 76 B | 98 B | 75 B | 61 B |
| Each key, 20-byte value, 1,000,000 keys | 83 B | 98 B | 69 B | 68 B |
| Each key, 100-byte value | 148 B | 194 B | 157 B | 149 to 150 B |
| Each key, 1 KiB value | 1125 B | 1191 B | 1329 to 1331 B | 1335 B |
| Each key, 16 KiB value | 16.4 KiB | 17.2 KiB | 20.1 to 20.2 KiB | 20.1 KiB |

With pipelining, zcached is the fastest in all 14 cases: it serves 1.3 to 3.0 times as
many operations as the best other server. Other servers match or beat it in these cases:

- **Single requests:** with 20-byte and 1 KiB values, memcached is level for GET and mixed
  traffic, and Valkey is within 6% for all three workloads.
- **P95 and P99 latency:** Valkey is lower in all eight single-request cases, by about a
  fifth in most of them. All three have a lower P95 and P99 for SET with 16 KiB values at
  pipeline 16, and Redis and Valkey also for GET. Valkey has a slightly lower P99 for SET
  with 1 KiB values at pipeline 16.
- **Memory per connection:** zcached uses the most, about 5 times as much as memcached.
- **Memory per small key:** Redis and Valkey use less with 20-byte values.

This is one laptop and a virtual machine. A real network, TLS, more CPU cores, and
other key distributions can change the order.
