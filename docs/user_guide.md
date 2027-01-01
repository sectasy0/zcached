# zcached user guide

## Start a server

Copy the supplied configuration and select explicit runtime paths:

```sh
mkdir -p ./run/data ./run/persist
zig-out/bin/zcached \
  --config-path ./zcached.conf.zon \
  --log-path ./run/zcached.log
```

For a one-time environment:

```zon
.{
    .address = "127.0.0.1",
    .port = 7556,
    .workers = 4,
    .max_clients = 512,
    .snapshot = .{
        .path = "./run/persist",
        .interval_secs = 300,
        .keep_last = 4,
    },
    .aof = .{
        .flush_strategy = .everysec,
        .path = "./run/data/appendonly.aof",
    },
    .memory = .{ .limit = 1073741824 },
    .whitelist = .{ "127.0.0.1" },
}
```

Create the directories before starting and do not share snapshot/AOF paths
between multiple server instances.

`.io.fiber_stack_pool_capacity` sets the number of completed fiber stacks retained
per runtime backend (default 2); set it to 0 to disable reuse. The main backend
and each worker have separate pool allocators. Each pooled stack reserves 4 MiB
plus a guard page, may retain resident memory, and retains commit charge on
Windows. `.io.fiber_stack_size` controls the fiber stack size in bytes (default
4 MiB); it must be page-aligned.

`.io.busy_poll_us` (default 0, which disables it) makes a worker poll for requests for
that many microseconds before its thread sleeps. Waking a sleeping thread often takes
longer than serving a small request, so 20 to 50 can lower the latency of clients that
send one request at a time. Workers then occupy their CPUs even under moderate load,
and nothing is gained if they are busy anyway, or if requests arrive less often than
the configured time. The effect was large on Linux and hardly measurable on macOS. It
is not certain to lower the P99 latency. Use fewer `.workers` than there are CPUs, and
measure with your own traffic. Fewer workers alone can also lower the latency of a few
dozen clients, because each worker sleeps less often.

Byte-size configuration fields accept either an integer or a quoted value with a
binary unit, for example `"4KiB"`, `"64 MiB"`, or `"1GiB"`. Supported units are
`B`, `KiB`, `MiB`, `GiB`, and `TiB`.

## Basic use

Use the official CLI so command encoding and response framing are handled
consistently:

```sh
zig-out/bin/zcached-cli --host 127.0.0.1 --port 7556 PING
zig-out/bin/zcached-cli SET app:counter 42
zig-out/bin/zcached-cli INCR app:counter
zig-out/bin/zcached-cli GET app:counter
zig-out/bin/zcached-cli SET app:session token EX 60
zig-out/bin/zcached-cli TTL app:session
```

See [commands.md](internals/commands.md) for the complete command contract and
[types.md](internals/types.md) for scalar and compound values.

## Persistence

`SAVE` writes a timestamped snapshot; `ASAVE` schedules the same operation
without blocking the command connection. `LASTSAVE` reports completion time.
An AOF that starts with a baseline supersedes snapshots. Otherwise the newest
valid snapshot is restored first and the AOF is replayed afterward. Legacy journals without a baseline
can replay mutations already present in a snapshot; heed the startup warning
and verify restored data.

Choose an AOF durability policy:

- `.always`: sync before acknowledging writes;
- `.everysec`: sync periodically;
- `.auto`: sync in the background once enough data is pending;
- `.no`: disable AOF writes and replay.

Run `SAVE` before controlled maintenance, then stop the server with SIGTERM and
verify the returned process status is zero.

## TLS

Build the TLS variant and configure a PEM certificate and matching key:

```sh
zig build -Dtls-enabled=true -Doptimize=safe
```

```zon
.tls = .{
    .enabled = true,
    .cert_path = "/etc/zcached/tls/server.pem",
    .key_path = "/etc/zcached/tls/server-key.pem",
    .ca_path = null,
    .verify_mode = .none,
}
```

Run `zig-out/bin/zcached_tls`. For mutual TLS, provide `.ca_path` and select
`.peer` or `.fail_if_no_peer_cert`.

## Authentication

Create a principal hash with:

```sh
zig-out/bin/zcached-cli token generate --bytes 32 --hash
```

The first output line is the token and the second, prefixed with `sha256=`, is
the value stored in `auth.zon`.

For administration, prefer the CLI's `auth add`, `auth rotate`, and
`auth remove` commands described in [operations.md](operations.md). Pass a token
through `ZCACHED_CLI_TOKEN` instead of a command-line argument. After updating
an auth file remotely, an authorized admin calls `AUTH RELOAD`.

## C and Zig clients

Build both client libraries:

```sh
zig build client
```

Link a C program with the installed header and static library:

```sh
cc -std=c11 -Izig-out/include examples/capi.c \
  zig-out/lib/libzcached-1.0.0.a -lssl -lcrypto -o capi-example
```

On macOS with Homebrew, add `-L"$(brew --prefix openssl)/lib"` so that the linker
finds OpenSSL.

Use one client per OS thread: a C handle works only on the thread that created
it, and calls from another thread return `ZCACHED_RESULT_WRONG_THREAD`. Responses and pipelines have
explicit caller-owned lifetimes documented in [client.md](internals/client.md).

## Monitoring and shutdown

`INFO` exposes connection, traffic, error, persistence, keyspace, and memory
metrics. Poll it from a restricted diagnostic client; do not enable network
payload logging in normal production use.

Send SIGTERM or SIGINT for graceful shutdown. A successful shutdown flushes
pending AOF state and exits zero. The `-`/restart and backup runbook is in
[operations.md](operations.md).
