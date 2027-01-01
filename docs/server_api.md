# Server implementation API

This page documents the public and semi-public Zig surfaces that compose the
zcached server. It is an implementation guide for contributors embedding,
extending, or testing server components, not the network command protocol.

For client-visible requests and responses, use the
[wire protocol](internals/protocol.md) and
[command reference](internals/commands.md).

## API layers

```mermaid
flowchart TD
    Main["process main"] --> Config["Config.load"]
    Main --> Runtime["runtime_io.Evented / Worker"]
    Main --> Services["Logger + Agent + Memory + Auth + persistence"]
    Config --> Context["Context"]
    Services --> Context
    Context --> Server["network.Server"]
    Server --> Stream["StreamServer + Stream"]
    Server --> Processor["processing.Processor"]
    Processor --> Handler["processing.commands.Handler"]
    Handler --> Memory["storage.Memory -> Fabric -> Shard"]
    Handler --> AOF["AOFWriter"]
```

The server has one deliberately thin public re-export module at
`src/server/server.zig`:

```zig
/// Exposes the concrete plaintext/TLS stream contract to embedding and server modules.
pub const Stream = @import("./network/stream.zig");
/// Exposes TLS context and upgrade helpers used by StreamServer.
pub const secure = @import("./network/secure.zig");
/// Exposes typed server configuration and strict ZON loading.
pub const Config = @import("./config.zig");
```

Most remaining modules are imported by relative path because they are internal
composition pieces rather than a stable embedding SDK.

## Startup lifecycle

The process entry point owns resources in strict reverse-deconstruction order.

```zig
// Load owned, strictly validated configuration from ZON.
var config = try Config.load(allocator, config_path, log_path);
defer config.deinit(); // Releases owned paths and whitelist entries.

// Construct the sharded store after persistence dependencies exist.
var memory = try Memory.init(allocator, config, &snapshot_handler);
defer memory.deinit(); // Releases all shard maps, values, and heaps.

// Compose the transport without opening the listener yet.
var server = try NetworkServer.init(allocator, io, context);
defer server.deinit(); // Closes the listener and shared TLS context.

// Bind, start workers, accept, dispatch, and wait for shutdown.
try server.run(io);
```

The production startup sequence is:

1. Parse CLI and initialize the root evented runtime.
2. Load and validate `Config`, and detach in daemon mode.
3. Initialize logger and `Agent`.
4. Restore snapshots and construct `Memory`.
5. Initialize and replay AOF, then install a full-state baseline if necessary.
6. Start expiry, AOF, and snapshot scheduling.
7. Initialize `NetworkServer`.
8. Bind, start worker runtimes, and enter the single main acceptor loop.

Any startup error is propagated. `main` translates bootstrap failures into a
nonzero process exit.

## `Config`

Source: `src/server/config.zig`

`Config.load` returns an owned configuration object:

```zig
/// Loads defaults, parses the supplied ZON file, validates it, and returns owned config state.
/// Without `file_path` the default file is optional; a named file must exist.
/// Release the result with `deinit`.
pub fn load(
    allocator: std.mem.Allocator,
    file_path: ?[]const u8,
    log_path: ?[]const u8,
) !Config
```

### Ownership

- The returned `Config` owns its whitelist storage.
- TLS, AOF, snapshot, and auth paths are allocator-owned copies.
- Call `config.deinit()` exactly once.
- A missing default file returns defaults and sets `missing_file`; a missing named
  file and malformed or unknown ZON fields fail.
- Do not mutate owned path slices without respecting the stored allocator.

### Validation

Validation happens before networking opens a listener. Important nested types:

| Type | Responsibility |
| --- | --- |
| `NetworkConfig` | Idle/request deadlines and response batching limits. |
| `SnapshotConfig` | Snapshot path, interval, and retention. |
| `TLSConfig` | TLS credentials and client verification mode. |
| `AuthConfig` | Principal file, timeout, and rate limiting. |
| `AOFConfig` | Flush strategy, path, and rewrite thresholds. |
| `Memory` | Shard count, initial capacity, and storage byte limit. |
| `AgentConfig` | Background queue capacity and recurring retry policy. |

`TLSConfig.validate()` is a focused validation entry point for TLS callers.

## `Context`

Source: `src/server/context.zig`

`Context` is a non-owning dependency bundle passed by value to request
processing:

```zig
// Construct a non-owning dependency bundle; every target must outlive the server.
const context = Context{
    .resources = .{
        .memory = &memory,
        .aof = .{ .ptr = &aof, .append_bytes = appendAOFBytes, .commit = commitAOF },
        .logger = &logger,
        .agent = &agent,
        .metrics = &metrics,
        .auth = &auth,
    },
    .config = &config,
    .running = &running,
};
```

Copying a `Context` copies pointers, not resources. Every referenced object
must outlive the network server and all worker fibers.

`AOFWriter` is a type-erased callback adapter. `ptr` and the referenced AOF
object must have the same lifetime as the `Context`.

## `network.Server`

Source: `src/server/network/server.zig`

The network server owns:

- one `StreamServer` listener,
- one global `admission` semaphore,
- bounded worker inboxes,
- stable worker thread/runtime slots,
- global startup and worker-failure state.

### Public lifecycle

```zig
/// Creates a network server and TLS transport without binding or starting workers.
pub fn init(
    allocator: std.mem.Allocator,
    io: std.Io,
    context: Context,
) !Server

/// Binds once, starts worker runtimes, accepts on the main backend, and joins on shutdown.
pub fn run(self: *Server, io: std.Io) !void
/// Closes the listener and shared TLS context after all workers and connections are gone.
pub fn deinit(self: *Server) void
```

`init` rejects zero workers and zero clients. `run` binds once, initializes all
worker runtimes, then blocks in the single main acceptor/dispatcher. It returns
only after shutdown and worker joins; `error.WorkerFailed` reports a worker
supervisor failure.

The accepted-socket lifetime is:

```text
main permit acquisition
  -> accept
  -> worker inbox
  -> TLS/access checks
  -> request processor
  -> stream close
  -> permit return
```

The listener must never be associated with worker IOCPs. Workers receive
already-accepted sockets only.

## `StreamServer`

Source: `src/server/network/stream_server.zig`

`StreamServer` owns the listener and shared TLS context:

```zig
/// Creates an inactive listener and loads TLS credentials when enabled.
pub fn init(io: std.Io, options: Options) !StreamServer
/// Binds the configured address and records the actual socket address.
pub fn listen(self: *StreamServer, address: Address) !void
/// Accepts one connected socket; the caller owns the returned stream.
pub fn accept(self: *StreamServer, io: std.Io) AcceptError!Connection
/// Performs an in-place TLS upgrade with the supplied handshake deadline.
pub fn upgrade(self: *StreamServer, stream: *Stream, timeout: std.Io.Timeout) !void
/// Stops listening while preserving owned TLS configuration.
pub fn close(self: *StreamServer) void
/// Closes the listener, releases TLS state, and invalidates the value.
pub fn deinit(self: *StreamServer) void
```

`Connection` is a value containing:

- an owned connected `Stream`,
- the remote `Address`.

After dispatch, the worker replaces `stream.io` with its worker backend. The
socket itself remains the same accepted OS handle.

## `Stream` and `secure`

Sources:

- `src/server/network/stream.zig`
- `src/server/network/secure.zig`

`Stream` presents one plaintext/TLS read-write contract:

```zig
/// Reads available plaintext bytes without an explicit timeout.
pub fn read(self: *Self, buffer: []u8) ReadError!usize
/// Reads plaintext with a deadline; zero bytes indicate EOF.
pub fn readTimed(self: *Self, buffer: []u8, timeout: std.Io.Timeout) ReadError!usize
/// Writes one portion of `bytes`; callers may receive a partial count.
pub fn write(self: *Self, bytes: []const u8) WriteError!usize
/// Repeats writes until all bytes are sent or an error occurs.
pub fn writeAll(self: *Self, bytes: []const u8) WriteError!void
/// Releases TLS/session state and closes the socket once; repeated calls are harmless.
pub fn close(self: *Self) void
```

TLS encryption is performed through OpenSSL memory BIOs; the network socket
continues to use the evented `std.Io` backend. `close` is idempotent and frees
TLS state before closing the socket.

## `processing.Processor`

Source: `src/server/processing/requests.zig`

The processor owns protocol parser state and one command `Handler`:

```zig
/// Initializes reusable protocol and command state for one connection.
pub fn init(allocator: std.mem.Allocator, context: Context) !Processor
/// Extracts and processes complete frames until a pipeline flush boundary is reached.
pub fn deframe(self: *Processor, connection: *Connection) void
/// Decodes and executes one borrowed request frame, appending one response or error.
pub fn process(self: *Processor, connection: *Connection, request: []u8) void
/// Encodes a stable connection/session error without a decoded command.
pub fn sendConnectionError(self: *Processor, connection: *Connection, err: anyerror) void
/// Releases parser, serializer, and arena state owned by this processor.
pub fn deinit(self: *Processor) void
```

`deframe` respects command-count and queued-response-byte boundaries. It leaves
an incomplete trailing frame in the connection buffer. `process`:

1. increments command metrics,
2. decodes one frame,
3. handles `AUTH`,
4. authorizes non-auth requests,
5. dispatches storage/command logic,
6. encodes a response or stable error,
7. resets the per-request protocol arena.

`request` is borrowed only for the call.

## `commands.Handler`

Source: `src/server/processing/commands.zig`

`Handler` executes decoded command arrays:

```zig
/// Creates a dispatcher that borrows configuration and shared services.
pub fn init(allocator: std.mem.Allocator, context: Context) Handler
/// Validates and executes a borrowed command array, returning a response or stable error.
pub fn process(
    self: *Handler,
    command_set: *const std.array_list.Managed(ZType),
) Result
/// Releases aggregate result values that own memory; command arguments remain borrowed.
pub fn free(
    self: *Handler,
    command_set: *const std.array_list.Managed(ZType),
    result: *Result,
) void
```

`Result` is:

```zig
pub const Result = union(enum) {
    /// Successful response; aggregate values may own allocations.
    ok: ZType,
    /// Failure translated to a stable server error code by the processing layer.
    err: anyerror,
};
```

The input array is borrowed. Successful aggregate results can own memory;
call `free` after encoding them. The pending journal record is internal
temporary state and is cleared when `process` returns.

Mutating commands:

1. use the received request as the AOF record, or pre-encode the record if the
   journal needs another one, such as an absolute deadline,
2. lock the shards of all keys involved and mutate storage,
3. append the record while those shards are still locked, so the records of a key
   are in the order in which they changed it,
4. clear the process-running flag if AOF append fails; the AOF then takes no
   further records,
5. release the shards and wait in `commit` until the record is durable.

## `Memory`

Source: `src/server/storage/memory.zig`

`Memory` is the supported storage facade. Avoid accessing `Fabric` or `Shard`
unless implementing storage internals.

```zig
/// Creates the shard fabric and adopts the configured global storage limit.
pub fn init(allocator, config: Config, persister: *snapshot.Handler) !Memory
/// Copies one value into storage, replacing any previous value and clearing expiry.
pub fn put(self, key: []const u8, value: ZType) !void
/// Atomically replaces alternating key/value pairs across only touched shards.
pub fn putAll(self, entries: []const ZType) !void
/// Atomically inserts every pair only when all keys are absent.
pub fn putAllIfAbsent(self, entries: []const ZType) !bool
/// Returns an owned value copy allocated with `allocator`.
pub fn getCopy(self, key, allocator) !ZType
/// Atomically increments a numeric value while preserving expiry.
pub fn increment(self, key, delta: i64) !i64
/// Atomically appends bytes to a string and returns its new length.
pub fn append(self, key, suffix: []const u8) !usize
/// Deletes a live key and reports whether a value was removed.
pub fn delete(self, key: []const u8) bool
/// Atomically moves a key and replaces an existing destination.
pub fn rename(self, source, destination: []const u8) !void
/// Copies a value; `replace` controls destination overwrite.
pub fn copy(self, source, destination: []const u8, replace: bool) !void
/// Releases every shard map, key, value, and allocator.
pub fn deinit(self: *Memory) void
```

### Borrowing rules

- `get` and `keys` return borrowed storage data. Do not retain it across a
  mutation or lock release.
- `getCopy`, `keysCopy`, and snapshot iterators return or expose data according
  to their documented ownership.
- `withValue` holds the shard read lock only for the callback duration.
- `iterator` holds all shard shared locks until its `deinit`.

`Memory.putAll` and `putAllIfAbsent` lock only touched shards in shard-index
order. The global byte budget is atomic; independent shard writes remain
concurrent.

The mutators of `Memory` do not journal. Command handlers call the `*Journaled`
variants of `Fabric`, which take a `Fabric.Record`.

## Persistence

### Snapshot `Handler`

Snapshot code owns point-in-time serialization and atomic file installation.
`Memory.save` performs the synchronous path; `Memory.saveAsync` schedules it
through `Agent`.

### AOF

The AOF module exposes:

```zig
/// Opens the journal, initializes bounded buffers, and positions the file for append.
pub fn init(allocator: std.mem.Allocator, context: Context) !AOF
/// Encodes and appends one terminated command under the configured flush policy.
pub fn appendCommand(self: *AOF, command: []const ZType) !void
/// Writes and syncs pending bytes, retaining them for retry on failure.
pub fn flush(self: *AOF) !void
/// Returns the complete records for replay after removing a torn tail.
pub fn recover(self: *AOF) ![]u8
/// Rebuilds and atomically replaces the journal from a current storage snapshot.
pub fn rewrite(self: *AOF) void
/// Starts the background flushing that every strategy except `.no` needs.
pub fn start(self: *AOF) !void
/// Ends background work and attempts the final flush.
pub fn stop(self: *AOF) !void
/// Calls `stop` if needed and closes owned resources.
pub fn deinit(self: *AOF) void
```

[processing/replay.zig](../src/server/processing/replay.zig) executes the
recovered records against staged storage and installs the Fabric only after
complete success, so the storage modules do not depend on command processing.

`replay` builds a staging Memory/Fabric, applies all records there, and installs
the new storage only after the complete journal succeeds. A malformed complete
record leaves live memory unchanged.

`.always` and `.auto` flushes run in a dedicated commit thread. With `.always`, a
connection waits for it once per pipeline batch, before the replies are sent.
`.everysec` flushes run through `Agent`, while the commit thread writes full chunks
without syncing them. A rewrite runs in a dedicated thread.

Records wait in [storage/journal_queue.zig](../src/server/storage/journal_queue.zig).
Appends reserve space atomically and copy their record without a lock. The mutex is
needed only to replace a full chunk.

## `Agent`

Source: `src/server/background/agent.zig`

`Agent` is the process background scheduler:

```zig
/// Creates queue state and retains the process running flag; no thread starts yet.
pub fn init(allocator, running: *std.atomic.Value(bool)) !Agent
/// Starts the drain thread and waits until it signals readiness.
pub fn kickoff(self: *Agent) !void
/// Clones task arguments and queues immediate or delayed callback work.
pub fn schedule(
    self: *Agent,
    comptime func: anytype,
    args: anytype,
    options: ?Queue.EnqueueOptions,
) !void
/// Queues recurring work and returns a cancellation handle synchronized with callbacks.
pub fn scheduleCancelable(
    self: *Agent,
    comptime func: anytype,
    args: anytype,
    interval: i64,
) !ScheduledTask
/// Rejects new work, joins the drain thread, and lets ready tasks complete.
pub fn stop(self: *Agent) void
/// Stops the worker and releases all remaining queued tasks and queue storage.
pub fn deinit(self: *Agent) void
```

Queued callbacks receive cloned tuple arguments. Only pointer-bearing task
arguments with the queue's documented ownership shape are deep-copied. Other
pointed-to objects must outlive the task.

`ScheduledTask.deinit` cancels future executions and waits for an executing
callback to leave its cancellation critical section.

## Error and shutdown contract

- Initialization errors must propagate before readiness is announced.
- Worker failure sets the global running flag and `NetworkServer.failed`.
- Network connection errors normally close one connection, not the process.
- AOF append/flush failures are fail-closed and clear the global running flag.
- `deinit` methods assume there are no remaining fibers or callbacks using the
  resource.
- Call `ScheduledTask.deinit`, AOF `deinit`, Agent `stop/deinit`, Network
  `deinit`, Memory `deinit`, and Config `deinit` in reverse ownership order.

## Extending the server

### Add a command

1. Add it to the command enum and dispatcher.
2. Validate arity and argument types before storage access.
3. Pre-encode a persistence record before mutation if the command mutates.
4. Return owned results through `Handler.Result` and update `Handler.free`.
5. Add the name to `COMMAND`, docs, client convenience methods, and tests.

### Add a shared service

1. Add the owned service in `main`.
2. Add only a non-owning pointer or adapter to `Context.Resources`.
3. Keep destruction in `main` after worker shutdown.
4. Use explicit `std.Io` parameters for network work.

### Add background work

Use `Agent.schedule` for one-shot callback ownership or
`scheduleCancelable` for long-lived recurring work. Never retain stack-local
arguments across enqueue.
