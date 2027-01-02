# Operations guide

This guide covers production configuration and day-to-day operation of
zcached. Build and platform prerequisites are documented in
[installation.md](installation.md).

## Start with an explicit configuration

Run the server with absolute paths outside ad-hoc development directories:

```sh
/usr/bin/zcached \
  --config-path /etc/zcached/zcached.conf.zon \
  --log-path /var/log/zcached/zcached.log
```

`--config-path` (alias `--config`) selects the ZON configuration file.
`--log-path` selects the operational log. `--sout` additionally mirrors logs to
standard error, which is useful under a service manager or container. Do not
use `--daemon` when a supervisor such as systemd or Docker already manages the
process. `--help` and `--version` do not read the configuration.

Configuration is strict: a missing file named with `--config-path`, unknown
fields, invalid field types, unrepresentable numbers, empty required values, and
malformed ZON abort startup with exit status 1. Unknown command-line options and
missing option values end with status 2. Service managers can therefore rely on
the process result.

Only without `--config-path` is the file optional: if `./zcached.conf.zon` does
not exist, the server logs `event=config_missing` as a warning and starts with
built-in defaults, which listen on loopback without authentication or TLS.

## Production tuning sections

The configuration exposes dedicated sections for network writes, maintenance,
logging, and daemon process metadata:

```zon
.network = .{
    .request_timeout_ms = 30000,
    .write_timeout_ms = 30000,
    .accept_backlog = 1024,
}

.maintenance = .{
    .expired_key_purge_interval_ms = 1000,
    .shutdown_timeout_ms = 10000,
    .save_on_shutdown = true,
    .flush_aof_on_shutdown = true,
}

.log = .{
    .level = .info,
    .path = "/var/log/zcached/zcached.log",
    .stdout = false,
    .flush_interval_ms = 1000,
    .buffer_size = "4KiB",
    .batch_size = "64KiB",
    .max_buffer_size = "256KiB",
}

.daemon = .{
    .enabled = false,
    .pid_path = "/run/zcached/zcached.pid",
    .working_directory = "/var/lib/zcached",
}
```

`request_timeout_ms` (default 30000) limits the time from the first bytes of a request
until all of it has arrived, and the time of a TLS handshake. Otherwise a few bytes
per client would be enough to keep connections and buffers for good. The largest
request, 10 MiB by default, fits at 2.8 Mbit/s; raise the limit for slower networks.
`0` disables it.

`idle_timeout_ms` (default 0, disabled) closes connections that send nothing. Clients
with a connection pool keep idle connections on purpose, so it is off by default. Set
it if clients that you do not trust can connect, because idle connections count
towards `max_clients`.

`write_timeout_ms` (default 30000) limits the time to send one batch of replies. A
client that does not read them in that time is disconnected, because it would keep
its connection and the memory of the replies. A batch has up to
`.max_pending_response_bytes` plus one reply, 9 MiB by default, which takes 30
seconds at 2.5 Mbit/s. Raise the limit for larger replies or slower networks; `0`
disables it.

`accept_backlog` (default 1024) is the number of new connections that the kernel
queues until the server accepts them. If more clients connect at once, the attempts
of the others are dropped and repeated by their system after a second or more. The
operating system applies its own limit: `net.core.somaxconn` on Linux and
`kern.ipc.somaxconn` on macOS, where it is only 128 by default. Raise that limit too
if you need a longer queue.

`expired_key_purge_interval_ms` controls background reclamation of expired keys.
`save_on_shutdown` writes a snapshot during graceful shutdown.
`flush_aof_on_shutdown` controls the final AOF flush; it is enabled by default
for durable shutdowns.

`shutdown_timeout_ms` (default 10000, `0` disables it) limits the time spent on
snapshots during shutdown, but never at the cost of data. The AOF is flushed
first. If it then holds all data, a snapshot that is unfinished when the time is
up is abandoned with a warning, and the exit status stays 0. Older snapshots are
kept. From then on only the AOF holds the latest data: run `SAVE` before you
disable it. Without the AOF, or if its flush is disabled or fails, the snapshot is the
only copy and is completed however long it takes; the server then logs that
shutdown exceeded the limit. Give the service manager enough time for this, for
example with `TimeoutStopSec` or `docker stop --time`.

`.client_buffer` (default 4 KiB, at most 16 MiB) is the initial size of the
receive and send buffer of each connection. Larger values save reads and
reallocations for clients that send large requests or pipelines, and cost twice
that much memory per connection. Both buffers grow on demand.

`.agent` tunes the background scheduler: `.default_capacity` reserves queue
space, and `.reschedule_retries` (at least one attempt is made) and
`.reschedule_retry_delay_ms` (at most one minute) control how a recurring task
is queued again after a failure. A task that still cannot be queued runs again after
short pauses; it is never dropped.

### Daemon mode

`--daemon` or `.daemon.enabled = true` detaches the server on Linux and macOS. A
PID file is required, from `--pid` or `.daemon.pid_path`. The launching command
returns status 0 once the server accepts connections, and a non-zero status with
the reason on standard error if startup fails.

The daemon runs in `.daemon.working_directory`, or in `/` if it is unset. The
directory must exist. Relative paths inside the configuration file, including
`.log.path`, `.daemon.pid_path`, and the AOF, snapshot, authentication, and TLS
paths, resolve against it. `--config-path`, `--log-path`, `--pid`, and a relative
`.daemon.working_directory` resolve against the directory of the launching
command. Outside daemon mode, `.daemon.working_directory` is not used.

The daemon holds a lock on the PID file while it runs. A second instance with the
same PID file fails to start and leaves the file unchanged. The file remains after
shutdown, so check the process and not only the file.

Log CLI options take precedence over `.log.path` and `.log.stdout`.

## Reliability tests

Long-running tests are kept outside the default test step so routine builds
stay fast. Run the Zig reliability runner with:

```sh
zig build test-stress
zig build test-soak
```

The stress test starts an isolated server, coordinates 128 clients, pipelines
mixed read/write operations, and verifies the final atomic counter value. The
soak test runs 16 clients for five minutes and periodically reconnects them.
Both use an append-only file with `.everysec`; `--aof` selects another strategy.
Unless it is `no`, the test restarts the server and checks that the counter was
recovered (not on Windows, where the server is not stopped gracefully).

During both workloads a monitor samples the server's `used_memory` metric from
`INFO` and, except on Windows, the resident memory of the process. The tests fail
if stored data grows by more than 16 MiB or resident memory by more than 64 MiB
after all clients are connected. Both tests require a clean server shutdown and
therefore also exercise the debug allocator's leak detection. A scheduled workflow
runs a one-hour soak test every week.

Override individual workloads through passthrough arguments:

```sh
zig build test-stress -- --stress-clients 256 --requests 5000 --max-memory-growth-mib 32
zig build test-stress -- --stress-duration-secs 3600 --stress-clients 128 --max-memory-growth-mib 32
zig build test-soak -- --duration-secs 1800 --soak-clients 32 --reconnect-every 500 --max-rss-growth-mib 128
zig build test-stress -- --aof always --stress-clients 64
```

`--stress-duration-secs` switches the stress workload from the fixed request
count to a time limit. The option accepts positive seconds, so `3600` runs the
stress workload for one hour.

Review these security-sensitive settings before exposing a listener:

- Bind to a specific interface with `.address`; `0.0.0.0` is appropriate only
  behind an external access policy.
- Restrict `.whitelist` to trusted source addresses. An empty whitelist must
  not be treated as authentication. IPv4 clients of an IPv6 listener match
  their plain IPv4 address.
- Authentication is disabled by default. Enable
  [token authentication and ACLs](#token-authentication-and-acls) before other
  machines can connect, and keep untrusted networks behind a firewall as well.
- Use TLS for traffic crossing an untrusted network. The TLS-enabled binary
  is built with `zig build -Dtls-enabled=true`.

## Token authentication and ACLs

Keep principals outside the main server configuration:

```zon
.auth = .{
    .enabled = true,
    .path = "/etc/zcached/auth.zon",
    .timeout_ms = 5000,
    .max_attempts = 5,
    .rate_window_ms = 60000,
    .rate_block_ms = 60000,
}
```

`auth.zon` contains SHA-256 hashes, command groups, and key prefixes:

```zon
.{
    .principals = .{
        .{
            .id = "app-production",
            .name = "app",
            .token_sha256 = "<64 hexadecimal SHA-256 characters>",
            .permissions = .{
                .groups = .{ .basic, .diagnostic },
                .allow = .{ "COPY", "RENAME" },
                .deny = .{ "FLUSH" },
                .read = .{ "app:", "shared:" },
                .write = .{ "app:" },
                .delete = .{ "app:" },
                .admin = false,
            },
        },
    },
}
```

Generate a hash from a high-entropy token and store only the hash:

```sh
printf '%s' "$TOKEN" | shasum -a 256
chmod 600 /etc/zcached/auth.zon
```

Authenticate once per connection with `AUTH <token>`. The selected principal
then applies to the whole connection and survives pipelining in command order.
Use TLS on untrusted networks because token authentication does not encrypt
the transport. Authentication state is not global and is discarded when the
connection closes.

Command groups are:

- `.read_only`: `PING`, `GET`, `MGET`, `TTL`, `SIZEOF`, `DBSIZE`;
- `.basic`: ordinary read/write commands, excluding diagnostic and maintenance;
- `.diagnostic`: `PING`, `INFO`, `COMMAND`, `CLIENT`, `LASTSAVE`, `DBSIZE`;
- `.maintenance`: `SAVE`, `ASAVE`, `FLUSH`;
- `.all`: every public command.

`deny` takes precedence over `allow` and groups. `*` in an allow list grants
every command, and `*` in a deny list denies every command, which disables the
principal without removing it. Prefix lists grant keys by exact byte prefix; `*` grants every
key. Every key in `MGET`, `MSET`, and `MSETNX` is checked before execution.
`GETEX` requires both read and write access to its key, even without an expiry
option. `COPY` checks source read and destination write; `RENAME` checks source read,
source delete, and destination write. `KEYS` requires unrestricted read.
`FLUSH` additionally requires `.admin = true`.

Commands whose reply depends on what a key held need read as well as write
access: `INCR`, `DECR`, `APPEND`, `EXPIRE`, `PERSIST`, `MSETNX` for every key, and
`COPY` for the destination unless `REPLACE` is given. `EXPIRE` with a lifetime of
zero or less, and `GETEX` with a deadline in the past, delete the key and
therefore also need delete access. A principal with write access alone can
overwrite keys with `SET`, `MSET`, and `COPY ... REPLACE`, whose replies do not
show whether a key existed. `DELETE` needs only delete access and does report
whether there was a key to delete.

Two indirect signs remain. At `.memory.limit`, overwriting a key can succeed where
creating one fails, because replacing a value may need no additional memory. And
the groups that grant `DBSIZE` (`.read_only`, `.diagnostic`) and `INFO`
(`.diagnostic`) show the number of keys and the memory in use, which change with
every write; do not give them to a principal that must not learn about other keys.

Errors are stable:

- `NOAUTH`: the connection has not authenticated;
- `INVALID_CREDENTIALS`: token was not recognized;
- `NO_PERMISSION`: command or key scope is denied;
- `AUTH_RATE_LIMITED`: the connection or its address is temporarily blocked.
- `AUTH_TIMEOUT`: the connection did not authenticate before `timeout_ms`.

`AUTH RELOAD` atomically reloads this file only when the current principal
has `.admin = true` and access to the `.maintenance` group; the file is not read
for anyone else. A successful reload
increments `auth_generation`. Existing connections remain open, but a principal
removed or assigned a different `token_sha256` becomes unauthenticated on its
next command. A parse, duplicate-ID, duplicate-hash, or permission validation
failure leaves the previous configuration active and returns
`AUTH_RELOAD_FAILED`. Changes are persisted because the source file is the
authoritative state; restarting the server reloads the same revocations.

`id` is required, unique, and at most 64 bytes. Treat it as stable for the
lifetime of a credential identity. Principal display `name` is also unique.

`timeout_ms` closes connections that do not authenticate in time. The time runs
from accepting the connection and covers the TLS handshake, reads, and writes.
Until it has authenticated, a client may send at most 16 KiB of unread input.
`max_attempts`, `rate_window_ms`, and `rate_block_ms` control failed-token rate
limiting, both per connection and per source address (per /64 network for IPv6).
Clients that share an address, for example behind NAT or a proxy, therefore share
the limit: while it is blocked, new `AUTH` requests from it fail even with a valid
token. Connections that are already authenticated are not affected. The server
remembers up to 1024 addresses and forgets them on restart. A zero `max_attempts`
disables the rate limiter; a zero `timeout_ms` disables the authentication
deadline. Tokens are never written by the network payload logger.

Failed attempts are logged as `event=auth_failed` with the client address, at most
ten per second; `suppressed` counts the messages left out before that one.

## zcached-cli

Builds install `zcached-cli` next to `zcached`. For one-shot commands:

Generate a 32-byte (64 hexadecimal characters) high-entropy token:

```sh
zcached-cli token generate
zcached-cli token generate --bytes 48 --hash
```

Results go to standard output and diagnostics to standard error. The exit status
is 0 on success, 1 if the operation or the server failed, and 2 for an unusable
command line. `--help` lists all options.

`--hash` additionally prints the SHA-256 expected by `token_sha256`.
Generation uses the platform cryptographically secure entropy source and
rejects token sizes below 16 bytes.

```sh
zcached-cli --host 127.0.0.1 --port 7556 PING
zcached-cli --token "$TOKEN" SET app:key value
ZCACHED_CLI_TOKEN="$TOKEN" zcached-cli GET app:key
```

The CLI encodes every argument as a protocol bulk string and prints the raw
framed response without the terminator. Prefer `ZCACHED_CLI_TOKEN` over
`--token` for normal use because command-line arguments can be visible in the
process list and shell history.

Connect to a TLS listener with the CA that signed the server certificate:

```sh
zcached-cli --host 192.0.2.10 --tls --ca /etc/zcached/ca.pem \
  --server-name cache.example PING
```

`--server-name` is the name expected in the certificate and defaults to the host.
`--cert` and `--key` supply a client certificate. Any of these options implies
`--tls`. The CLI warns when it sends a token without TLS to another machine.

Local principal administration:

```sh
zcached-cli auth list --file /etc/zcached/auth.zon
ZCACHED_CLI_TOKEN="$APP_TOKEN" zcached-cli auth add \
  --file /etc/zcached/auth.zon \
  --id application-production \
  --name application \
  --groups basic,diagnostic \
  --read 'app:,shared:' \
  --write 'app:' \
  --delete 'app:'
ZCACHED_CLI_TOKEN="$NEW_APP_TOKEN" zcached-cli auth rotate \
  --file /etc/zcached/auth.zon \
  --id application-production
zcached-cli auth remove \
  --file /etc/zcached/auth.zon \
  --id application-production
```

Every change is written to a new temporary file, synced, validated by the server
auth loader, then atomically renamed over the original, whose mode and owner are
kept. Invalid data, such as a duplicate name or token, does not replace the active
file. `auth add` creates a missing file with mode 0600. New tokens need at least
16 characters, and `--allow` and `--deny` accept only commands the server has, or
`*`. Simultaneous edits wait for each other for up to 10 seconds, so none is lost;
a text editor does not take part in this. The
last principal cannot be removed, because the server requires at least one.
Plaintext tokens are never stored; only SHA-256 is written.

The server logs `event=auth_file_exposed` at startup if group or other users can
access the file.

Activate changes with a separate admin principal:

```sh
ZCACHED_CLI_TOKEN="$ADMIN_TOKEN" zcached-cli auth reload
```

When rotating the currently connected application's credential, complete the
reload before retiring the old token.

## Resource limits

Configure limits according to process memory, value size, client count, and
worst-case pipeline depth:

```zon
.{
    .workers = 4,
    .max_clients = 1024,
    .memory = .{ .limit = 1073741824 },
    .max_request_size = "10MiB",
    .max_request_elements = 1048576,
    .network = .{
        .idle_timeout_ms = 30000,
        .request_timeout_ms = 5000,
        .max_pipeline_commands = 256,
        .max_pending_response_bytes = "1MiB",
        .max_response_bytes = "8MiB",
    },
}
```

| Setting | Meaning |
| --- | --- |
| `.memory.limit` | Global requested-byte limit across live stored data. `0` falls back to legacy `.max_memory`, which also defaults to `0` (unlimited). See below for the memory it does not count. |
| `.max_request_size` | Unread request bytes allowed per connection, covering incomplete and pipelined input. Also the longest string that `APPEND` can produce. `0` disables this limit. |
| `.max_request_elements` | Elements of all collections in one request, 1048576 by default; a map entry counts as two. Larger requests return `PAYLOAD_EXCEEDED`. `0` disables this limit. |
| `.network.max_pipeline_commands` | Commands processed in one batch before completed replies are flushed. `0` disables the count boundary. |
| `.network.max_pending_response_bytes` | Queued response-byte threshold for a batch flush. One permitted reply can take the batch beyond the threshold. |
| `.network.max_response_bytes` | Maximum encoded size of one response. Oversized replies return `RESPONSE_TOO_LARGE` without first serializing the stored value. |
| `.network.request_timeout_ms` | Deadline to finish an incomplete frame or a TLS handshake, 30 seconds by default. |
| `.network.write_timeout_ms` | Deadline to send one batch of replies, 30 seconds by default. |
| `.network.idle_timeout_ms` | Deadline for incoming bytes and TLS handshake progress. |
| `.max_clients` | Global connection permits owned by the main acceptor. |
| `.workers` | Number of OS worker/reactor threads. |

`.memory.limit` counts the bytes that were requested for keys, values, and maps.
The allocator rounds each allocation up to a power of two, and to at least 64 bytes,
so stored data can take up to about twice the limit, and more if most allocations
are smaller than 32 bytes. Compare `used_memory` in `INFO` with the resident memory of
the process under your load, and set the limit accordingly.

The practical connection ceiling is `max_clients`. Queued, handshaking, and
active sockets all consume one permit. At startup the server raises its soft
open-file limit towards what `max_clients` needs, and logs a warning if the hard
limit is too low; raise `LimitNOFILE` or `ulimit -Hn` in that case. Account for
per-connection receive/response buffers, TLS state, and native allocator
overhead; these are not included in `.memory.limit`. Leave container and host
memory headroom above the configured data limit.

## Behavior under resource pressure and malformed input

The following behavior is the operational contract:

| Condition | Client-visible behavior | State and server behavior |
| --- | --- | --- |
| `.memory.limit` is reached | The storage write returns `MEMORY_LIMIT_EXCEEDED`. | The failed key is not inserted or replaced. Existing keys remain readable, deletions remain available, and expired entries are purged before a write is rejected. |
| An allocation would exceed `.memory.limit` | The write fails. | Shards reserve requested bytes against a shared atomic budget; temporary staging can require additional headroom. The limit does not cover all process memory. |
| All `.max_clients` permits are occupied | `MAX_CLIENTS_REACHED` is sent and the connection is closed. With TLS it is closed without a reply. | The first client above the limit waits up to 100 ms for another to leave. Rejections are counted in `connections_rejected_total` and logged at most once every ten seconds. |
| The process runs out of file descriptors or memory while accepting | New clients wait in the operating-system backlog. | The server logs the error at most once every ten seconds and retries after 10 ms to 1 s. Existing clients are not affected. |
| Input starts with a byte that no request can start with, such as an HTTP request | `UNPROCESSABLE` is sent and the connection is closed. | None of the input is executed, so a web page cannot make a browser send commands. A frame that starts with a line break, or an empty frame, is only malformed. |
| A complete malformed command is received | One stable error response is queued, such as `UNPROCESSABLE` or `INVALID_COMMAND`. | That frame is not executed. If another complete pipeline frame follows, it is processed normally. |
| A frame is incomplete | No response is sent yet. | Bytes remain buffered until the frame finishes or `.network.request_timeout_ms` expires. An incomplete-read timeout closes the connection. |
| Unread input reaches `.max_request_size` | The connection is closed without guessing a response boundary. | Already processed pipeline replies were flushed in earlier batches; the unsafe unread tail is discarded with the connection. |
| The collections of a request exceed `.max_request_elements` | `PAYLOAD_EXCEEDED` is returned. | That frame is not executed, and no memory is reserved for the excess elements. Later pipeline frames continue normally. |
| One response exceeds `.max_response_bytes` | That command returns `RESPONSE_TOO_LARGE`. | The stored value is not serialized into the response buffer. Later complete pipeline frames continue normally. |
| A pipeline reaches a response-byte or command-count boundary | Completed responses are flushed before the next batch. | Mutations in the flushed batch are complete; unread pipeline frames remain owned by the connection and are processed after the flush. |
| The peer is slow to read | The connection stops processing more pipeline input while `writeAll` is blocked. | No additional response bytes are generated for that connection during the blocked write. Other connection tasks remain independent. After `.network.write_timeout_ms` the connection is closed. |

Clients must correlate one response with each command in pipeline order. Limits
do not silently drop complete commands: a complete command either returns a
success/error response or the connection ends because the transport or an
unframed input boundary failed.

`MSET` stages all pairs and reserves capacity before installing any of them.
`MSETNX` inserts all pairs only if every key is absent; failures leave the
previous values unchanged. Neither command creates a general transaction API.

## Snapshots

Snapshots are atomic `.zcpf` files in `.snapshot.path`:

```zon
.snapshot = .{
    .path = "/var/lib/zcached/snapshots",
    .interval_secs = 300,
    .keep_last = 6,
},
```

- `SAVE` creates a snapshot synchronously and returns only after replacement
  and sync succeed. `ASAVE` accepts background work immediately and changes
  `LASTSAVE` only after the snapshot is installed. A concurrent `SAVE` or
  `ASAVE` returns `SAVE_IN_PROGRESS`.
- `interval_secs = 0` leaves snapshots manual; a positive value schedules them.
- `keep_last` (default 5) is the number of snapshots kept after every successful
  manual or scheduled save; older ones are deleted. Copy snapshots that must be kept
  longer to another place: a few quick saves are enough to replace all of them.
- A dedicated snapshot directory is recommended. Keep unrelated files out of
  it.
- Snapshots validate their CRC and entries. Corrupt newer files fall back to
  the newest older valid snapshot. If snapshots exist but none can be restored,
  the server does not start: a later save would replace them with less data.
- Writes continue while a snapshot is written. A write waits only while a shard
  that it changes is being encoded.
- Snapshots and the AOF are created with mode `0600`, new directories with
  `0700`. Rewriting the AOF keeps the mode of the current file.

Snapshots are periodic point-in-time backups, not a substitute for AOF when
recent acknowledged writes must survive a crash. Monitor free disk space and
the time since a successful save.

### Risks of `keep_last = 0`

`0` keeps every snapshot, and nothing else limits their number. Each save writes a full
copy of the data, so 2 GiB of data saved every 5 minutes need about 576 GiB per day.

Clients can cause this as well. Without authentication, every client that can connect
may send `SAVE` in a loop; with it, every principal that is allowed to use `SAVE` or
`ASAVE`, such as one with the `.maintenance` group, may do so.

Once the disk is full:

- with the AOF, the next write to it fails and the server stops. After a restart this
  happens again until there is free space;
- without the AOF, the server continues, but every save fails, also the one during
  shutdown. All changes since the last successful snapshot are then lost;
- logs and other programs on the same disk are affected too.

Use `0` only if something else removes old snapshots. Then also monitor free space, put
the snapshots on a disk of their own, separate from the AOF, and allow `SAVE` only for
trusted clients.

## Append-only file

Configure the journal with a durability strategy:

```zon
.aof = .{
    .flush_strategy = .everysec,
    .path = "/var/lib/zcached/appendonly.aof",
    .rewrite_percentage = 100,
    .rewrite_min_size = "64MiB",
},
```

| Strategy | Behavior |
| --- | --- |
| `.always` | Acknowledges a mutation after it was written and synced; strongest durability and highest I/O cost. Concurrent clients and the commands of a pipeline share syncs. |
| `.everysec` | Writes records in the background in chunks of `buffer_size` (256 KiB by default), and syncs all of them once per second. Up to the pending interval can be lost on abrupt failure. Writers wait only while more than 128 MiB wait to be written. |
| `.auto` | Flushes in the background when `auto_flush_threshold` bytes are pending; fewer bytes stay in memory until then. Writers wait only while more than 1 MiB (or twice the threshold, if larger) is not durable, so up to about that much can be lost on abrupt failure. |
| `.no` | Disables AOF appends and replay. |

A rewrite streams the current state to a separate file, adds the mutations made
meanwhile, syncs, and atomically replaces the journal. Mutations continue during
a rewrite, but the first change to a shard waits until that shard has been written
out, which can take tens to hundreds of milliseconds with millions of keys. With
`.always`, replies also wait while the new file is installed. A rewrite starts once the journal has at least
`rewrite_min_size` and has grown by `rewrite_percentage` since the last rewrite
or since startup. A failed rewrite keeps the current journal and is retried after
a minute at the earliest. Reserve disk space for a second copy of the data.

Records wait for the disk in chunks of `buffer_size`. Up to `buffer_max_size` (1 MiB by
default) of them are kept for reuse. Smaller chunks can slow down pipelined writes, so
remove both options from configurations that still set the former defaults of 8 KiB and
64 KiB.

Startup reads the journal and snapshots in parts, so it needs little more memory than
the restored data. A journal with a command that the server never writes to it, such as
`SAVE`, is rejected.

An interrupted write can leave an incomplete record at the end of the journal. Startup
removes it and logs a warning. If startup instead reports a `damaged record` at an offset,
bytes that had been written were changed or lost, for example by a faulty disk, and the
file is left as it is. Keep a copy of it, then restore a backup, or truncate the file to
that offset to give up this record and all later ones. Offset 0 can also mean that the
file is no journal, or comes from a version before 1.0.0; see [migration.md](migration.md).

If a mutation cannot be journaled, for example because the disk is full, the
server rejects it, stops, and exits with a non-zero status. The status is also
non-zero if the snapshot or AOF flush during shutdown fails.

While the server runs without the AOF, the existing journal becomes outdated.
Move it away before enabling the AOF again, or it will replace the newer state.
Before disabling the AOF, run `SAVE`. At startup without the AOF, the server logs
an error if the journal was written after the newest snapshot, because the journal
then may hold changes that were not loaded.

On startup, recovery order is deterministic:

1. If AOF is enabled and starts with a full-state baseline, rebuild the state
   from it. Snapshots are not read.
2. Otherwise restore the newest valid snapshot, if there is one.
3. If AOF is enabled, replay it over the snapshot, then install a baseline before
   accepting requests.

A baseline AOF is therefore authoritative over snapshots. With an AOF
without a baseline and a snapshot, the server logs a warning: operations already
reflected in the snapshot may be replayed twice. Back up the files and verify the
restored data before use.
Back up snapshot and AOF files with their directory atomically as part of a
consistent backup procedure. Do not copy an actively rewritten file without a
filesystem snapshot or stopping the service.

## Logs

Operational logs are timestamped and severity-filtered by `.log.level`
(`.debug`, `.info`, `.warning`, `.@"error"`; `.info` by default). Log
initialization, lifecycle changes, persistence failures, and whitelist rejection
are useful incident signals. Connection messages contain the client address and
port. Error replies to clients, such as `NOT_FOUND`, are
logged only at `.debug` level and counted by `INFO`; failures inside the server
are warnings.

Each record is one line of printable ASCII. Other bytes are escaped (`\n`,
`\x1b`), and text beyond 4 KiB is cut and followed by its full length.

A dedicated thread writes records in batches. At most 4 MiB or 32768 records wait
in memory; warnings and errors can use all of it, other records half. If the disk
cannot keep up, further records are dropped and
`event=log_records_dropped count=N` reports how many. Shutdown writes what is
queued. A panic is appended to the same file with its stack trace.

New log files are created with mode 0600. An existing file keeps its mode, so
create it beforehand if a log collector needs access.

`log_network_payloads` separately enables request and response payload
logging. Requests are logged only after authorization, and `AUTH` never is. Keep
it `false` in normal production operation: payloads may contain
secrets, significantly increase storage use, and add copying/queue work. Use
it briefly on a dedicated instance while investigating protocol issues.

Use external log rotation. zcached keeps the configured log file open, so copy
then truncate the active file for a `copytruncate` rotation policy, or restart
the service after moving it. Ensure the service account can create and append
to the configured file. Reserve separate disk capacity for AOF, snapshots,
and logs; a full filesystem can affect all three.

## Docker

Start from [docker-compose.yml](../docker-compose.yml) in the repository:

```sh
docker compose up -d
docker compose exec server zcached-cli PING
```

| Path in the container | Content |
| --- | --- |
| `/etc/zcached/zcached.conf.zon` | Configuration, mounted read-only from [docker/zcached.conf.zon](../docker/zcached.conf.zon). The image contains the same file as its default. |
| `/var/lib/zcached` | Volume with the AOF, snapshots, and log. It is the working directory, so relative paths in the configuration resolve here. |

The server runs as the unprivileged user `zcached`. Files that you mount, such as
`auth.zon` or a TLS key, must be readable by it, and directories for state must be
writable. Keep `.snapshot.path`, `.aof.path`, and `.log.path` inside the volume.

**Address.** The container configuration listens on `0.0.0.0`, because a published
port cannot reach a loopback listener in the container. The compose file publishes
the port on `127.0.0.1` of the host. Other containers in the same Docker network can
connect as well. Enable `.auth` and TLS before you publish the port on another
interface. For TLS, set `entrypoint: ["zcached_tls"]` and mount the credentials.
The configuration has no `.whitelist`, which allows all addresses, because Docker can
replace client addresses with its gateway address.

**io_uring.** Docker's default seccomp profile blocks the `io_uring_setup`,
`io_uring_enter`, and `io_uring_register` system calls, and the server does not start
without them. [docker/seccomp.json](../docker/seccomp.json) is the default profile
with these three calls added. Without Compose, pass it explicitly:

```sh
docker run -d --name zcached \
  --security-opt seccomp=docker/seccomp.json \
  -p 127.0.0.1:7556:7556 \
  -v zcached-data:/var/lib/zcached \
  sectasy/zcached:latest
```

The host kernel must provide the features listed in
[platforms.md](platforms.md), and `kernel.io_uring_disabled` must be `0`.

Stop with `docker compose stop`; the entrypoint receives normal termination and
the server performs its shutdown flush. Monitor container exit status and
logs, and test restore from volumes before relying on them as backups.

## systemd

`install.sh` builds the server and installs a hardened unit with the service
account and directories. To write the unit yourself, run zcached as a foreground
service and let systemd own the process lifecycle:

```ini
[Unit]
Description=zcached
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=zcached
Group=zcached
WorkingDirectory=/var/lib/zcached
ExecStart=/usr/bin/zcached --config-path /etc/zcached/zcached.conf.zon --log-path /var/log/zcached/zcached.log --sout
Restart=on-failure
RestartSec=2
TimeoutStopSec=30
LimitNOFILE=65535
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=/var/lib/zcached /var/log/zcached

[Install]
WantedBy=multi-user.target
```

Create the service account and writable state directories before enabling the
unit. Confirm `ProtectSystem` and other sandbox options are compatible with the
distribution's systemd version and TLS certificate paths. Reload with
`systemctl daemon-reload`, then use `systemctl enable --now zcached`.

Inspect failures with:

```sh
systemctl status zcached
journalctl -u zcached --since "30 minutes ago"
tail -n 200 /var/log/zcached/zcached.log
```

`SIGTERM` and `SIGINT` initiate graceful shutdown. The server stops accepting
work, joins worker tasks, flushes the AOF, writes the final snapshot within
`shutdown_timeout_ms`, and then releases state.
Do not use repeated `SIGKILL` as a routine shutdown mechanism.

## Monitoring and recovery checks

`INFO` exposes atomic process counters as a stable `key:value` text report.
It includes active/accepted/closed/rejected connections, commands and command errors,
malformed requests, memory/request/response limit rejections, read timeouts,
request/response bytes, response batches, write errors, AOF enablement,
the `LASTSAVE` timestamp, key count, used memory, and configured memory limit.
The `_total` counters reset when the process starts.

Example scrape:

```sh
printf '*1\r\n$4\r\nINFO\r\n\003' | nc -w 1 127.0.0.1 7556
```

There is not yet a dedicated Prometheus or OpenMetrics endpoint. An external
collector should poll `INFO`, parse the `key:value` lines, and map the process
gauges/counters into its own monitoring system. Monitor at least:

- process liveness and restart count;
- TCP connect and `PING` response checks;
- CPU, resident memory, and open file descriptors;
- disk capacity and inode availability for logs, snapshots, and AOF;
- snapshot modification time and `.keep_last` retention;
- AOF file size/growth and rewrite messages;
- `WARN`/`ERROR` events, especially save, sync, replay, and shutdown-flush
  failures.

A basic plaintext liveness probe sends one complete framed command:

```sh
printf '*1\r\n$4\r\nPING\r\n\003' | nc -w 1 127.0.0.1 7556
```

Treat `+PONG` followed by the frame terminator as healthy. Add a probe that
stores and reads a dedicated health key only if the extra mutation and AOF
growth are acceptable. For TLS deployments, perform the check through a
TLS-aware client.

Test recovery regularly using a copy of the persistence files and a separate
zcached instance on another port. A successful live `PING` does not prove that
restart recovery works. Verify restored keys and their expirations, then
document the measured recovery time and disk requirements.
