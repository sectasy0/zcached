<p align="center">
  <img src="website/logo-mark.svg" width="360" alt="zcached">
</p>

# A Lightweight In-Memory Cache System

Welcome to `zcached`, a nimble and efficient in-memory caching system resembling databases like Redis. This README acts as a comprehensive guide, aiding in comprehension, setup, and optimal utilization.

![zig](https://img.shields.io/badge/Zig-v0.17.1-0074C1?logo=zig&logoColor=white&color=%230074C1)
![build and tests](https://github.com/sectasy0/zcached/actions/workflows/zcached-tests.yml/badge.svg)

## Introduction
`zcached` aims to offer rapid, in-memory caching akin to widely-used databases such as Redis. Its focus lies in user-friendliness, efficiency, and agility, making it suitable for various applications requiring swift data retrieval and storage.

Two differences from Redis matter before you choose zcached:

- **There is no eviction policy.** When `.memory.limit` is reached and no expired
  keys can be reclaimed, writes fail with `MEMORY_LIMIT_EXCEEDED` until keys expire
  or are deleted. Existing keys are never removed to make room. Without a limit,
  which is the default, memory use is unbounded.
- **Redis clients do not work.** The [wire protocol](docs/internals/protocol.md)
  resembles RESP, but every frame ends with an additional `0x03` byte and some types
  and commands differ. Use `zcached-cli` or the bundled Zig and C clients.

Crafted using Zig, a versatile, modern, compiled programming language, `zcached` prides itself on a zero-dependency architecture. This unique feature enables seamless compilation and execution across systems equipped with a Zig compiler, ensuring exceptional portability and deployment ease.

## Features
- **Zero-Dependency Architecture**: The server is built with Zig and has no
  package dependencies for plaintext use. OpenSSL is required for the
  TLS-enabled server and for the client libraries.
- **Lightweight Design**: Engineered for efficiency, `zcached` boasts a small memory footprint and minimal CPU usage, optimizing performance while conserving resources.
- **Optimized Efficiency**: Prioritizing swift data handling, `zcached` ensures prompt operations to cater to diverse application needs.
- **Protocol Value Support**: Stores scalar and compound values, including strings, integers, floats, booleans, nulls, arrays, string-keyed maps, and ordered or unordered sets. Set values are supported, but there are no set-specific member commands.
- **Concurrent I/O**: Networking uses Zig's `std.Io.net` interface with cancellable connection tasks and backpressure. TLS uses OpenSSL memory BIOs, so encrypted socket traffic also goes through `std.Io`.
- **TLS Support**: Ensures secure data transmission with encryption, protecting data integrity and confidentiality during client-server communication.

The runtime uses a custom Zig 0.17.1 `std.Io` reactor: kqueue on macOS,
io_uring on Linux, and IOCP/overlapped WinSock I/O on Windows. Each `workers` entry creates an OS thread with its own
reactor; its connections run as cooperative fibers, not individual OS threads.
`max_clients` limits accepted connections globally. Filesystem/platform services
remain synchronous; see [network architecture](docs/internals/network_architecture.md)
for ownership, copying, cancellation, and platform requirements.

`zcached-cli` is installed alongside the server. It executes one-shot protocol
commands and manages the local `auth.zon` principals file:

```sh
zig-out/bin/zcached-cli PING
ZCACHED_CLI_TOKEN=secret zig-out/bin/zcached-cli SET app:key value
zig-out/bin/zcached-cli --host 192.0.2.10 --tls --ca ./ca.pem PING
zig-out/bin/zcached-cli auth list --file ./auth.zon
```

See the [operations guide](docs/operations.md) for principal add/remove/rotate
and remote `AUTH RELOAD` usage.

The C and native Zig clients are available from the same build. They support
plaintext/TLS, authentication, reconnect with capped exponential backoff,
pipelines, and every public command. Build the versioned static/shared
libraries and public header with:

```sh
zig build client
```

The outputs are installed under `zig-out/include/` and `zig-out/lib/`. See the
[client design and C API guide](docs/internals/client.md) for ownership,
thread-safety, TLS settings, and examples.

For production deployment and day-to-day operation, see the
[operations guide](docs/operations.md), including resource limits, persistence,
logs, Docker, systemd, monitoring, and recovery checks.

Storage uses `Memory -> Fabric -> Shard`. Fabric hashes keys onto
`.memory.shard_count` shards (default 16); each shard owns a separate heap,
debug-allocator-backed buddy pool, map, and reader/writer lock.
`.memory.default_capacity` (default 64) is the initial number of entries per
shard. `.memory.allocator_pool_size` reserves a reusable power-of-two pool per
shard (default 512 KiB). `.memory.pool_growth_chunk` adds another backing chunk
when an individual shard exhausts its pool (default 128 KiB); zero disables
growth. Requests larger than a chunk fall back to that shard's debug allocator.
After the configured 30-second cooldown, empty growth chunks can be reclaimed
when pool utilization falls below 25%; one pass removes at most 50% of capacity.
The shard count must be positive and is fixed for the lifetime of the store.

`.memory.limit` limits live requested bytes across all shards, including
map capacities but excluding allocator metadata. Zero falls back to the legacy
`.max_memory`; both default to zero (unlimited). Shard allocations reserve
against a shared atomic budget; temporary staging can require extra headroom.
AOF recovery temporarily bypasses the limit to replay historical writes without
dropping data. The limit applies again to new writes after recovery.
COPY and RENAME lock both shards in index order and copy data into the
destination's allocator before committing. FLUSH, key enumeration, snapshots,
and AOF rewrites coordinate all shards for a consistent view. Iterators hold
shared shard locks and must be released with `deinit()`, even on early exit.

### Operational settings

- `.network.idle_timeout_ms` limits the wait for incoming bytes (and for a TLS
  handshake). `.network.request_timeout_ms` limits how long an incomplete frame
  can take to arrive, even if the client keeps sending fragments. `0` disables
  either timeout.
- `.auth.timeout_ms` limits the whole time from accepting a connection to a
  successful `AUTH`, including the TLS handshake and writes.
- `.max_request_size` bounds unread request bytes per connection. It protects
  both fragmented and pipelined input; `0` disables the limit. With
  authentication on, a client may send at most 16 KiB before it authenticates.
- `.network.max_pipeline_commands` and `.network.max_pending_response_bytes`
  split a pipeline into batches by command count or queued response bytes.
  Reaching either boundary flushes the completed replies before processing the
  rest. `0` disables the corresponding batch boundary.
- `.network.max_response_bytes` rejects one encoded response that is too large
  with `RESPONSE_TOO_LARGE`, before serializing the reply. A finite response cap,
  together with the queued-response batch boundary, bounds response allocation
  per connection. `0` disables the single-response cap.
- `.snapshot.path` defaults to `./persist`. `.snapshot.interval_secs = 0` leaves
  snapshots manual (`SAVE`); a positive value schedules periodic saves.
  `.snapshot.keep_last = 0` keeps all files; a positive value keeps the newest
  timestamped snapshots after every successful manual or scheduled save. A
  just-completed save is always retained, even if the system clock moved
  backwards or an existing filename has a future timestamp. Use a dedicated
  directory. On startup, the newest valid snapshot is restored first. When
  AOF is enabled, its complete-state baseline takes precedence over that
  snapshot. Legacy journals without a baseline are replayed with a warning
  before a baseline is installed. AOF disabled means snapshot-only recovery.
- `.log.level` filters operational messages (`.debug`, `.info`, `.warning`,
  `.@"error"`). `log_network_payloads` separately controls payload logs and is
  disabled by default because request and response data may contain secrets.
- `--config-path` must name an existing file. Without it, a missing
  `./zcached.conf.zon` means built-in defaults and a warning.
- TLS is disabled by default. Build with `zig build -Dtls-enabled=true`, then
  set `.tls.enabled = true`, `.tls.cert_path` to a PEM certificate chain
  (server certificate first), and `.tls.key_path` to its matching private key.
  Client-certificate verification is optional: `.peer` verifies a supplied
  certificate, while `.fail_if_no_peer_cert` also requires one. Either mode
  requires `.ca_path` to a PEM CA bundle. `.none` remains the default, so
  ordinary TLS clients do not need client certificates.

## Usage
Use `zcached-cli` for one-shot command execution, or send framed requests
over TCP as shown below. zcached uses its own protocol and is not wire-compatible
with standard Redis clients.

The examples work in bash and zsh. `nc` variants differ: with GNU netcat, `-w` does not
end the command while the server keeps the connection open; stop it with Ctrl+C.

#### SET
Set a key to hold a value of any supported type. If the key already holds a value, it is overwritten, regardless of its type.
```bash
printf '*3\r\n$3\r\nSET\r\n$9\r\nmycounter\r\n:42\r\n\003' | nc -w 1 127.0.0.1 7556
```

A map with two entries (`printf` needs `%%` for a literal `%`):
```bash
printf '*3\r\n$3\r\nSET\r\n$5\r\nmymap\r\n%%2\r\n+first\r\n:1\r\n+second\r\n:2\r\n\003' | nc -w 1 127.0.0.1 7556
```

#### Command Breakdown:
- `*3\r\n` - number of elements in the array (commands are always arrays)
- `$3\r\nSET\r\n` - `$3` denotes the following string as 3 bytes long, SET is the command
- `$9\r\nmycounter\r\n` - `$9` means that the next string is 9 bytes long, `mycounter` is the key
- `:42\r\n` - `:` indicates the next string is a number, `42` is the value
- `\003` - the byte `0x03` in octal, which ends every frame

#### GET
Retrieve the value of a key. If the key doesn’t exist, `-NOT_FOUND` is returned. GET only accepts strings as keys.
```bash
printf '*2\r\n$3\r\nGET\r\n$9\r\nmycounter\r\n\003' | nc -w 1 127.0.0.1 7556
```

#### PING
Returns `PONG`. This command is often used to test if a connection is still alive, or to measure latency.
```bash
printf '*1\r\n$4\r\nPING\r\n\003' | nc -w 1 127.0.0.1 7556
```

#### Key expiration

Use `SET key value EX 60` for a 60-second lifetime or `SET key value PX 500`
for 500 ms. For an existing key, use `EXPIRE key 60` to set its lifetime,
`TTL key` to read the remaining seconds, or `PERSIST key` to remove its expiry.
`TTL` returns `-1` for a key without expiry and `-2` for a missing or expired
key. Expiration deadlines survive snapshot and AOF restores.

## Running Tests
Test cases live under [`src/tests/`](src/tests/), grouped by subsystem and
kept separate from implementation files.

Run the tests using `zig` in the root directory of the project:
```bash
zig build test
```
This runs the server, native I/O, benchmark, and profiler tests in one suite
with a single final summary. A failing test makes the command exit with a
non-zero status. Use `zig build test-io` to run only the native I/O tests.
Test-runner arguments can be passed after `--`, for example
`zig build test -- --seed=0x1234`. Zig 0.17's build run steps forward these
arguments directly.

Run `zig build e2e` to exercise the wire protocol on port 7556 over plaintext
and TLS, including key expiry and snapshot/AOF recovery across server restarts.

## Benchmark

The benchmark runs GET-only, SET-only, and alternating GET/SET 50:50 workloads
in RAM mode, or SET-only in persistence mode. By default, each workload is run
with 1, 2, 4, 8, and 16 concurrent clients, 20-byte values, and one request in
flight. Each client uses its own preloaded key. The reported
throughput is total completed requests divided by the time from the start
signal to the last client finishing. P50/P95/P99 are nearest-rank percentiles
of client-observed **whole-batch completion latencies** in microseconds:
at pipeline depth 1 these are individual round trips, but a pipelined batch's
latency is **not divided by its request count**. The final partial batch is
included as one sample. Connection setup and preloading are excluded.

To compare network payload logging on and off, set `.log_network_payloads` in
the server config to `true` or `false` (the default is `false`). Restart the
server and run the exact same benchmark for each setting. Keep the workload,
build mode, worker count, AOF strategy, and storage paths the same; use a fresh
log/data directory for each run. This setting only controls per-request and
per-response payload logs; operational messages and errors remain enabled.

Run against a **dedicated, plaintext** instance: the benchmark overwrites keys
named `__zcached_benchmark_<client>__` and does not remove them. It does not
configure or verify the server's AOF strategy; selecting `--mode` only selects
the workloads. Use separate empty working directories so existing snapshots,
AOF files, and logs cannot affect the run. For example:

1. Build the server with `zig build -Doptimize=ReleaseFast`.
2. In an empty directory, create `config.zon` with the following content,
   choosing an unused port. Use `.no` for the RAM run and `.always` for the
   persistence run:

   ```zig
   .{
       .address = "127.0.0.1",
       .port = 17556,
       .workers = 8,
       .log_network_payloads = true, // repeat with false for the comparison
       .tls = .{ .enabled = false },
       .aof = .{
           .flush_strategy = .no, // or .always for persistence
           .path = "./data/appendonly.aof",
           .rewrite_min_size = 1000000000,
       },
   }
   ```

3. From that directory, start the built server in a separate terminal with
   `/path/to/zcached/zig-out/bin/zcached --config-path config.zon --log-path log/zcached.log`.
   From the repository root, run the matching benchmark:

   ```bash
   zig build benchmark -Doptimize=ReleaseFast -- --mode ram --port 17556 --requests 20000
   # For a separate instance configured with .always:
   zig build benchmark -Doptimize=ReleaseFast -- --mode persistence --port 17556 --requests 20000
   ```

`--host` accepts an IP address (default `127.0.0.1`), `--port` defaults to
7556, and `--requests` is an even number of requests per client (default
10,000). Results are printed to stderr. Unexpected responses or connection
errors fail the run rather than being included in results.

Additional workload options:

- `--clients N`: run only this concurrency, from 1 to 128.
- `--pipeline N`: requests per batch, from 1 to 4096 (default 1). Each client
  sends a batch, validates every ordered response, then starts the next batch.
  Concurrent sending and receiving prevent bidirectional TCP buffer deadlock
  for large mixed workloads. Pipelined clients use two additional I/O tasks,
  so their scheduling overhead is included in the measurements.
- `--value-size N`: value bytes, from 1 to 1,048,576 (default 20). Ensure the
  server's request-size and memory limits accommodate the chosen workload.

`Value MiB/s` counts one value per operation (received for GET, sent for SET),
not full wire traffic or memory bandwidth. Protocol/key overhead is excluded.
For pipelining, compare throughput and batch tail latency together.

For a heavier matrix, use the dedicated 8-worker RAM instance described above
with `.log_network_payloads = false` and `.memory = .{ .limit = 0 }`:

```bash
for size in 20 1024 16384; do
  for depth in 1 16 64; do
    zig build benchmark -Doptimize=ReleaseFast -- \
      --mode ram --port 17556 --requests 20000 \
      --clients 32 --value-size "$size" --pipeline "$depth"
  done
done
```

Repeat the matrix at least three times, varying order, and compare medians.
The load generator runs on the same host and competes with the server for CPU;
this measures local end-to-end capacity, not isolated server capacity.

### Profiling on macOS

[tools/profile.zig](tools/profile.zig) runs the benchmark together with
Apple Instruments **Time Profiler**. It requires macOS and Xcode with a working
`xcrun xctrace` (check with `xcrun xctrace list templates`).

```bash
zig build profile -Doptimize=ReleaseFast -- --duration 30 --clients 32 --requests 2000000 --pipeline 64 --value-size 20
```

The build step compiles the server, benchmark, and profiling tool before
recording. The tool starts its own isolated RAM server: 8 workers by default,
an automatically selected localhost port, unlimited memory, TLS off, payload
logging off, and AOF `.no`. It waits for server readiness, attaches to that
server's PID, and waits for the profiler's Darwin recording-start notification
before launching the benchmark. It never attaches to an existing server.

Results are retained in a new `zig-out/profile-<timestamp>/` directory:

- `profile.trace`: open with `open /path/to/profile.trace` in Instruments.
- `benchmark.txt`: throughput and whole-batch latency results.
- `profiler.log`, `server.log`, `server-output.log`: diagnostic logs.
- `config.zon`: the generated server configuration.

After both profiling and benchmarking finish successfully, the profiler
automatically opens `profile.trace` in Instruments.

Use `--output /path/to/new-directory` to choose another destination; existing
directories are rejected, not overwritten. `--workers` and `--port` override
server settings; an occupied port fails without stopping its existing owner.
`--timeout` sets the whole-run deadline in seconds (default 600, must exceed
`--duration`). Run `zig build profile -- --help` for all options.
The tool cleans up only its own child processes on completion, failure,
timeout, or handled SIGINT/SIGTERM; diagnostic files are retained.

`--duration` controls recording time, not benchmark duration. The tool waits
for both to finish; short workloads can leave an idle recording tail, while
long workloads can continue after profiling stops. The benchmark runs GET,
SET, then mixed: select the corresponding active time interval in Instruments
rather than treating the entire trace as a GET-only profile. In Call Tree,
enable **Separate by Thread** and **Invert Call Tree**; initially leave system
libraries visible to see `recvmsg`, `sendmsg`, and `kevent`. Profiler overhead
can affect throughput, so compare clean benchmark runs separately.

### Benchmark results

Measured on 2026-12-30 with a 1.0.0 development build on a MacBook Air (Apple M2,
8 cores, 24 GiB, no fan), macOS 27.0.1, Zig 0.17.1, ReleaseFast client and server.
Unless stated otherwise: localhost TCP, 8 server workers, 32 clients, 20-byte
values, TLS off, payload logging off, `.memory = .{ .limit = 0 }`, AOF `.no`.

Throughput and latency are medians of five runs in random order, 426 million
operations in total. Each run used a new server and an excluded warmup, and started
once at least 78% of the CPU was idle. The load generator uses the same CPU, so the
numbers describe client and server together. The fastest and slowest run differ by at
most 20% of the median in 43 of the 57 measured cases, and by up to 54% in the others.

**Throughput in operations per second**

| Workload | Value | Pipeline 1 | Pipeline 16 | Pipeline 64 |
| --- | ---: | ---: | ---: | ---: |
| GET | 20 B | 199 k | 2.45 M | 7.40 M |
| SET | 20 B | 199 k | 2.52 M | 7.90 M |
| Mixed | 20 B | 195 k | 2.41 M | 8.10 M |
| GET | 1 KiB | 201 k | 2.32 M | 5.95 M |
| SET | 1 KiB | 201 k | 2.21 M | 4.08 M |
| Mixed | 1 KiB | 200 k | 2.32 M | 6.01 M |
| GET | 16 KiB | 169 k | 628 k | 727 k |
| SET | 16 KiB | 170 k | 518 k | 509 k |
| Mixed | 16 KiB | 168 k | 622 k | 657 k |

For 20-byte values the server spends 18.5, 1.3, and 0.5 µs of CPU time per
operation at these depths. Deeper pipelines help small values most: with 16 KiB
values, copying the data dominates.

**Latency of a whole batch in milliseconds, P50 / P99**

| Workload | Value | Pipeline 1 | Pipeline 16 | Pipeline 64 |
| --- | ---: | ---: | ---: | ---: |
| GET | 20 B | 0.10 / 1.05 | 0.09 / 1.40 | 0.15 / 1.52 |
| SET | 20 B | 0.10 / 1.08 | 0.09 / 1.74 | 0.17 / 1.50 |
| Mixed | 20 B | 0.10 / 1.15 | 0.09 / 1.67 | 0.15 / 1.58 |
| GET | 1 KiB | 0.10 / 1.03 | 0.11 / 1.75 | 0.20 / 2.61 |
| SET | 1 KiB | 0.10 / 0.98 | 0.10 / 1.91 | 0.31 / 3.05 |
| Mixed | 1 KiB | 0.10 / 1.06 | 0.10 / 1.62 | 0.19 / 2.58 |
| GET | 16 KiB | 0.13 / 1.17 | 0.34 / 7.82 | 0.93 / 42.5 |
| SET | 16 KiB | 0.13 / 1.00 | 0.86 / 4.20 | 2.67 / 30.7 |
| Mixed | 16 KiB | 0.14 / 1.09 | 0.59 / 4.07 | 1.32 / 34.0 |

A batch at depth 64 with 16 KiB values carries 1 MiB. Depth 16 reaches at
least 86% of that throughput with a P99 that is 5 to 8 times lower.

**Clients and workers: operations per second at pipeline 16**

| Setup | GET | SET | Mixed |
| --- | ---: | ---: | ---: |
| 8 workers, 1 client | 572 k | 559 k | 558 k |
| 8 workers, 8 clients | 1.77 M | 1.89 M | 1.87 M |
| 8 workers, 32 clients | 2.45 M | 2.52 M | 2.41 M |
| 8 workers, 128 clients | 2.37 M | 2.36 M | 2.42 M |
| 4 workers, 32 clients | 2.15 M | 2.18 M | 2.29 M |
| 2 workers, 32 clients | 2.09 M | 1.91 M | 1.97 M |
| 1 worker, 32 clients | 1.53 M | 1.58 M | 1.67 M |

**AOF strategies: SET operations per second and batch P99**

| Strategy | Pipeline 1 | Pipeline 16 | Pipeline 64 | P99 ms, 1 | P99 ms, 16 | P99 ms, 64 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `.no` | 201 k | 2.33 M | 7.86 M | 1.04 | 1.41 | 1.26 |
| `.everysec` | 197 k | 1.74 M | 2.60 M | 1.04 | 1.57 | 3.76 |
| `.auto` | 200 k | 1.62 M | 2.57 M | 1.02 | 1.85 | 3.31 |
| `.always` | 5.5 k | 86.5 k | 352 k | 8.17 | 7.99 | 7.59 |

`.always` waits for the drive, which takes about 6 ms per sync here, and shares each
sync between clients: about 16, 256, and 1000 commands per sync at these depths.

**System calls per operation, server process**

| Workload | Pipeline 1 | Pipeline 16 | Pipeline 64 |
| --- | ---: | ---: | ---: |
| GET, SET, and mixed; AOF `.no` | 4.40 | 0.28 | 0.069 |
| SET, AOF `.everysec` | 4.42 | 0.33 | 0.29 |
| SET, AOF `.auto` | 4.42 | 0.40 | 0.30 |
| SET, AOF `.always` | 7.56 | 0.51 | 0.20 |

These are medians of three runs of the kernel's own counter for the process. Without
pipelining, an operation takes about 1.95 `recvmsg` (half of them find no data yet),
1.00 `sendmsg`, and 1.53 `kevent` calls.

**Memory, physical footprint of the server process**

| State | Memory |
| --- | ---: |
| Idle, 8 workers | 4.4 MiB |
| Each connection, before its first request | 19 KiB |
| Each connection, after its first request | 27 KiB |
| Each key with a 20-byte value | 246 to 316 B |
| Each key with a 1 KiB value | 1217 to 1256 B |
| Each key with a 16 KiB value | 16.4 KiB |
| 1,000,000 keys with 20-byte values | 306 MiB |
| The same server after `FLUSH` | 128 MiB |
| Peak, 32 clients, 20-byte values, pipeline 16 | 5.7 MiB |
| Peak, 32 clients, 16 KiB values, pipeline 64 | 41 MiB |

These are medians of three new servers, with 10-byte keys. The cost of a small key
depends on how full the hash tables are, because they grow by doubling. Memory freed
by `FLUSH` is partly kept for new keys. With `.everysec`, records wait in memory for
up to a second: loading 100,000 values of 1 KiB at full speed peaked at 235 MiB
instead of 120 MiB.

## Project Layout
- `src/runtime/`: shared I/O, filesystem, and synchronization adapters.
- `src/protocol/`: protocol types, parsing, and serialization.
- `src/server/context.zig`: shared references to server resources, independent of the network supervisor.
- `src/server/network/`: server supervision, accepting connections, socket I/O, and TLS transport.
- `src/server/processing/`: request framing, command execution, and protocol errors.
- `src/server/background/`: background task scheduling and its FIFO queue.
- `src/server/storage/`: memory storage, snapshots, and AOF persistence.
- `src/tests/`: protocol, network, background, server, and E2E tests.

Startup and shutdown are coordinated in `src/main.zig`. Resource cleanup is
scoped with `defer`; background tasks stop before the resources they reference
are released. The socket transport is shared by plaintext and TLS, and buffered
stream reading uses `std.Io.Reader`.

The main evented runtime owns the sole accept loop. Accepted sockets are
distributed round-robin through bounded worker inboxes, after which TLS and
request handling run only on the selected worker's reactor. The main acceptor keeps one global `max_clients` semaphore, so accepted,
queued, handshaking, and active connections share one aggregate limit. Socket
listening and TLS setup remain in the reusable `StreamServer` transport, while
access checks are a stateless function.
The runtime manages worker threads and backend lifetimes. Network tasks receive
`std.Io` explicitly, and accepted streams retain it for plaintext/TLS operations.

AOF's `everysec` flush is a recurring task on the database's background queue,
not a dedicated flush thread. Due recurring work runs before the ready FIFO;
shutdown cancels the recurring task and flushes the remaining buffer.
Network payload logs are disabled by default. If `.log_network_payloads` enables
them, they are written in batches; shutdown writes the remaining records.

Socket reads go directly into the receive accumulator, with chunks growing
from `client_buffer` (4 KiB by default) to 64 KiB after full reads. Partial frames retain an unread offset;
consumed prefixes are reclaimed only when the next read needs tail space.

Responses are encoded directly into the transmit buffer, and command arenas
are reset after each request. Network reads copy storage values under the read
lock before encoding, so concurrent mutations cannot invalidate their payloads.
ReleaseFast/ReleaseSmall use Zig's SMP allocator; Debug/ReleaseSafe retain debug
allocation and leak checks.
With no memory limit, writes skip Fabric's limit check and its mutex. Each
shard still uses its own allocator.

## Release verification

Versioned Git tags trigger the unit, end-to-end, and Docker tests, and then
release archives for Linux x86_64/aarch64, macOS aarch64, and Windows
x86_64/aarch64. There is no archive for Intel Macs; build from source there. Each
archive contains the plaintext and TLS servers, `zcached-cli`, and the C client
libraries.

Verify a downloaded archive against the release manifest:

```bash
sha256sum --ignore-missing -c SHA256SUMS
# macOS
shasum -a 256 --ignore-missing -c SHA256SUMS
```

Always verify `SHA256SUMS` itself through the GitHub Release UI or another
trusted source before trusting the individual archive hashes.

## Documentation
- Start with the [user guide](docs/user_guide.md) and the
  [operations guide](docs/operations.md).
- For supported operating systems and build requirements, see
  [platforms.md](docs/platforms.md).
- For pre-1.0 to 1.0 migration, see [migration.md](docs/migration.md).
- For benchmark methodology and regression limits, see
  [benchmarking.md](docs/benchmarking.md).
- For the 1.0.0 development roadmap, see the [roadmap](docs/roadmap.md).
- For compatibility guarantees, see the
  [backward-compatibility policy](docs/compatibility.md).
- For release notes, see [CHANGELOG.md](CHANGELOG.md) and the
  [release history](docs/release_history.md).
- For building/installation process please refer to the [installation.md](docs/installation.md)
- For supported types and their encodings, see the [types.md](docs/internals/types.md)
- For supported commands, see the [commands.md](docs/internals/commands.md)
- For snapshot and AOF format guarantees, see the
  [persistence format policy](docs/internals/persistence_formats.md).
- For network tasks, buffer ownership, copy paths, TLS, and shutdown behavior,
  see the [network architecture](docs/internals/network_architecture.md).

## Contributing
Pull requests are welcome. For major changes, please open an issue first to discuss what you would like to change.
