# Network architecture

This document describes the implemented network path, not a proposed design.
The runtime uses a custom Zig 0.17.1 `std.Io` backend with cooperative fibers,
kqueue on macOS, io_uring on Linux, and a dedicated IOCP/overlapped WinSock
reactor on Windows. TLS uses OpenSSL memory BIOs; encrypted
socket traffic goes through the same reactor as plaintext traffic.

## Contents

- [Component boundaries](#component-boundaries)
- [Tasks, threads, and ownership](#tasks-threads-and-ownership)
- [Connection lifecycle](#connection-lifecycle)
- [Request and response flow](#request-and-response-flow)
- [Copy and allocation inventory](#copy-and-allocation-inventory)
- [TLS transport](#tls-transport)
- [Admission control and backpressure](#admission-control-and-backpressure)
- [Errors and shutdown](#errors-and-shutdown)
- [Implementation constraints](#implementation-constraints)
- [Verification and maintenance](#verification-and-maintenance)

## Component boundaries

| Component | Responsibility | Source |
| --- | --- | --- |
| Process entry point | Creates the I/O backend and shared resources; installs signal handlers; coordinates teardown. | [main.zig](../../src/main.zig) |
| Evented `std.Io` adapter | Owns fiber stacks, ready queue, timers, futures, groups, cancellation, futex waiters, and TCP operations. | [evented.zig](../../src/runtime/evented.zig) |
| Evented scheduler | Owns stack allocation, ready queues, parking, cancellation and readiness dispatch. | [scheduler.zig](../../src/runtime/evented/scheduler.zig) |
| Platform socket operations | Implement POSIX or Windows listen/connect/accept/read/write through shared scheduler hooks. | [posix.zig](../../src/runtime/evented/posix.zig), [windows.zig](../../src/runtime/evented/windows.zig) |
| Runtime `Worker` | Owns the worker thread and its stable backend; initializes/destroys it on the owner thread and passes `std.Io` to the supplied entry function. | [io.zig](../../src/runtime/io.zig) |
| Native reactor | Common one-shot reactor with kqueue, io_uring, and IOCP state in one module. | [reactor.zig](../../src/runtime/reactor.zig) |
| Network `Server` | Owns the single listener/acceptor, global admission, bounded worker inboxes, and worker supervision. | [network/server.zig](../../src/server/network/server.zig) |
| `StreamServer` | Owns the listening socket and optional shared TLS context; binds, accepts, and upgrades streams. | [stream_server.zig](../../src/server/network/stream_server.zig) |
| `Stream` / `StreamT` | Presents the same read/write/close API for plaintext and TLS; also exposes a buffered `std.Io.Reader` adapter. | [stream.zig](../../src/server/network/stream.zig) |
| Socket adapter | Uses `std.Io.net.Stream.read` and `std.Io.operate` network operations; handles partial writes. | [socket.zig](../../src/server/network/socket.zig) |
| TLS adapter | Drives handshakes, encryption, and decryption through OpenSSL input/output memory BIOs. | [secure.zig](../../src/server/network/secure.zig) |
| `Connection` | Owns receive/transmit accumulators, an unread offset, and an adaptive read chunk. | [connection.zig](../../src/server/network/connection.zig) |
| `Processor` | Extracts complete frames, parses commands, encodes responses, and compacts unread bytes. | [requests.zig](../../src/server/processing/requests.zig) |
| Command handler and storage | Execute commands synchronously in the connection task; storage methods provide their own locking. | [commands.zig](../../src/server/processing/commands.zig), [memory.zig](../../src/server/storage/memory.zig) |
| Access policy | Stateless IP whitelist verification, including rejection logging. | [access.zig](../../src/server/middleware/access.zig) |
| `Logger` | Formats records in the calling task and appends them to a bounded lock-free queue; its own thread writes them in batches. | [logger.zig](../../src/server/logger.zig), [record_queue.zig](../../src/server/record_queue.zig) |
| Background `Agent` | Serializes recurring AOF flushes and other scheduled work on an existing database background thread. | [agent.zig](../../src/server/background/agent.zig), [aof.zig](../../src/server/storage/aof.zig) |

The network supervisor and former listener responsibilities live together:
there is no separately allocated array of listener objects. `StreamServer`
remains separate because socket/TLS lifecycle is reusable independently of
request processing. `Context` contains references to shared resources; copying
it does not copy the database, logger, or background queue.

```mermaid
flowchart TD
    Main["main: resource lifetime + Evented std.Io"]
    Server["Network Server"]
    Transport["StreamServer: one listening socket + optional SSL_CTX"]
    Runtime["Worker runtime: backend lifetime + OS threads"]
    Accept["main acceptor + global semaphore + worker inboxes"]
    Serve["one serve task per admitted connection"]
    Access["IP whitelist"]
    Stream["Stream: plaintext or TLS"]
    Processor["Connection buffers + Processor"]
    DB["Command handler -> Memory -> Fabric -> locked shards"]
    AOF["AOF append in connection task"]
    Queue["Agent queue: recurring everysec sync"]
    Backend["Evented std.Io: fibers + native reactor"]
    Main -->|"control std.Io"| Server
    Server -->|"control std.Io"| Transport
    Server --> Runtime
    Runtime -. owns .-> Backend
    Server --> Accept
    Accept -->|"dispatch accepted stream"| Runtime
    Runtime -->|"worker std.Io argument"| Serve
    Serve --> Access
    Serve -->|"stream carries std.Io"| Stream
    Serve --> Processor
    Processor --> DB
    Processor --> AOF
    Processor --> Queue
    AOF -. recurring flush .-> Queue
    Transport --> Backend
    Stream -->|"stored std.Io"| Backend
```

Arrows describe calls or task creation, not transfers of ownership. The queue
arrow for AOF represents its scheduled flush, not command dispatch.

## Tasks, threads, and ownership

`main` uses `std.process.Init.io` for CLI/bootstrap work, then initializes
`Evented` **after daemonization**, and publishes its `std.Io` through
[runtime/io.zig](../../src/runtime/io.zig). Initializing after the final fork
avoids inheriting an invalid kqueue or retaining the parent's thread identity.
Daemon stdout/stderr are redirected to `/dev/null`, not left closed, so newly
opened reactor descriptors cannot be accidentally used by diagnostic output.
This happens when every worker is running; at that point the daemon also reports
success to the launching process, which waits on a pipe. Before that, startup
errors still reach the launcher's standard error. The daemon runs in
`.daemon.working_directory`, or in `/`, and relative configuration paths resolve
there.
The network path receives `std.Io` explicitly: `main` passes the control handle
to `Server.init`/`run`, the runtime passes a worker handle to `runWorker`, and
accept/serve tasks receive it as an argument. Each accepted `Stream` stores
that handle; plaintext and TLS read/write/close operations use it instead of
looking up an ambient runtime.

Each backend is initialized in place on its owner thread and must not be moved
or migrated. `Server.run` owns a stable array of runtime `Worker` objects. The
runtime, not the network worker entry function, initializes and destroys their
backends. It waits for initialization before reporting startup success and
propagates initialization failures to the network supervisor.

The existing runtime override remains for filesystem and shared
synchronization helpers that have not been converted to explicit parameters.
Bootstrap and external background threads use the process backend. Network
operations do not depend on that override. Backend lifetime ends only after
its connection tasks finish.

Network unit tests supply `std.testing.io` explicitly; runtime worker tests
exercise the supplied native handle. Other unit tests use the runtime adapter.
The
separate `zcached-io-tests` executable directly constructs `Evented`, so native
backend coverage cannot accidentally be replaced by the testing backend.

`Server.run` binds once, starts `config.workers` runtime workers, then accepts
exclusively on the main control thread. Each accepted socket needs a permit
from one global `admission` semaphore. The first client that finds none waits up to
100 ms, so that a client can replace its connection. After that, clients are
rejected at once with `MAX_CLIENTS_REACHED` until a permit is free again. The acceptor
dispatches the admitted
socket round-robin into bounded single-producer/single-consumer worker inboxes.
Each worker runs one inbox consumer and owns a group of connection tasks. This
is the only acceptance path on every platform.

```text
main / Server.run
  owns StreamServer + global admission
  owns worker inboxes and joins runtime Worker objects
  main accept fiber -> StreamServer.accept -> global admission -> inbox
    +-- runtime Worker #0: thread + Evented backend
    |     consumeConnections -> worker-owned connection Group
    |       +-- serve connection A
    |       +-- serve connection B
    +-- runtime Worker #1: thread + Evented backend
    |     consumeConnections -> worker-owned connection Group
    |       +-- serve connection C
    +-- ... up to config.workers OS worker threads

separate existing Agent drain thread
  consumes immediate log tasks and delayed AOF flush tasks
```

Accept runs on the main Evented backend. Worker consumer, connection, and
supervisor tasks are fibers on their respective OS threads. A pending
accept/read/write/handshake parks a fiber, not an OS thread. Different workers
can execute commands in parallel across CPU cores;
shared storage, AOF buffers, and background queues retain their locking. The
main supervisor, existing Agent drain thread, and optional AOF rewrite thread
remain separate. Without a rewrite, the normal process has `workers + 2` OS
threads, independent of the number of admitted connections.

Fibers of all backends that wait on a futex are indexed by address in one hash
table with a mutex per bucket. A wake visits only the bucket of its address and
notifies each affected reactor through its wake pipe; any remaining wake budget
goes to OS waiters. A waiter checks the futex value and registers under the
bucket mutex, so an unlock on one worker cannot lose a waiter parked on another
worker. A wake skips fibers already resumed by a deadline or cancellation, and a
woken fiber does not report a later cancellation, so no wake is used up without
effect. A resumed fiber takes the bucket mutex before it continues, which keeps
its backend alive until the waker is done with it.

Commands call storage directly from connection fibers, not through the Agent.
Within each worker, task execution is cooperative, not preemptive. A fiber may
read a request and write its reply without interruption. Before further socket
operations, and before every accept, it yields through the FIFO ready queue even
when a syscall could complete immediately, allowing other fibers and deadlines to
progress. Pure computation and synchronous filesystem calls can still delay
that worker's reactor.
Socket readiness uses a direct key-to-waiter index, so completions do not scan
all live fibers. Deadlines are kept in a min-heap and can be selected in
O(1); the scheduler can run up to 32 ready
fibers between kernel readiness polls. An empty ready queue polls immediately.
This amortizes zero-timeout kernel waits while retaining FIFO scheduling and
bounded opportunities to discover socket readiness.

### Native readiness and scheduling

The design adopts the one-shot completion/readiness architecture of the
[pinned Bun/TigerBeetle I/O code](https://github.com/oven-sh/bun/tree/e14a3af491ece8d1b0309e76ae3022b4fad91f16/src/io).
It is an independent implementation for Zig 0.17.1, not a vendored Bun
dependency or a claim of API/performance equivalence with TigerBeetle.

```mermaid
flowchart TD
    Task["connection fiber: std.Io operation"]
    FIFO["FIFO ready fibers"]
    Call["nonblocking accept / connect / recvmsg / sendmsg"]
    Park["EAGAIN, pending connect, or read after a short read:<br/>register fd + interest; park fiber"]
    Kernel["macOS: kqueue EV_ONESHOT<br/>Linux: io_uring POLL_ADD / POLL_REMOVE<br/>Windows: IOCP + overlapped AcceptEx/WSARecv/WSASend/ConnectEx"]
    Scheduler["scheduler: readiness + deadlines + queued wakeups"]
    Cancel["cancel request / futex wake from Agent thread"]
    Pipe["nonblocking wake pipe"]
    Task --> FIFO --> Call
    Call -->|"success / EOF / error"| Task
    Call --> Park --> Kernel --> Scheduler
    Cancel --> Pipe --> Kernel
    Scheduler --> FIFO
```

The kernel watches descriptors, **not fiber pointers or application byte
buffers**. Buffer reads/writes happen in the resumed fiber using nonblocking
syscalls. A read that returned less than was asked for has emptied the socket, so
the next read of that fiber waits for readiness first instead of failing with
`EAGAIN`. On macOS and Linux, registrations are submitted by the system call that
waits. Each carries a generation number, so that a completion from before a
disarm/rearm is recognized as stale; cancellation CQEs use a reserved ID. On Linux
5.19 and later, completions do not interrupt a running worker. Read and write
interests are independent, and multiple accept fibers may wait on the
same listening descriptor.

The scheduler polls readiness without blocking while fibers are ready.
Otherwise it waits in the kernel until readiness, a wake-pipe event, or the
nearest deadline. There is no timer thread. External queue-thread wakeups use
the pipe; a full pipe already represents a pending wakeup. Futex value checking
and fiber registration are serialized with wakeups to prevent lost wakes.

Cancellation wakes a cancelable parked fiber and is delivered at its next
cancellation check. Blocked cancellation protection retains the request until
unblocked; delivery consumes it once, and `recancel` re-arms it. Future awaits
and group cancellation wait for cleanup. A completed group member is destroyed
immediately after switching off its stack; future result storage remains until
await/cancel. Finished fiber stacks are returned to a bounded backend-local
pool allocator as soon as the scheduler resumes. Native batches use the same
fiber scheduler and drain pending operations before returning a
timeout/cancellation, so stack-owned operation buffers cannot outlive their
caller. A single socket read or write with a timeout needs no batch task: the
calling fiber runs it and parks with the deadline. On Windows, an overlapped send
uses a private copy of at most 64 KiB, which is freed when the kernel reports its
completion, even if the write was cancelled before.

### Backend boundaries and memory

| Facility | Implementation |
| --- | --- |
| TCP IPv4/IPv6 listen, accept, connect, read, write | Nonblocking sockets; native reactor readiness; cooperative fibers. |
| Futures, groups, sleeps, native operation batches | Fiber scheduler and monotonic/selected-clock deadlines. |
| Mutexes, events, semaphores on reactor fibers | `std.Io` futex callbacks park/wake fibers. |
| Synchronization on the existing external threads | Synchronous OS futex/condition services; wake pipe notifies the reactor. |
| Filesystem, processes, clocks, randomness, socket close/shutdown | Reused synchronous `std.Io.Threaded` platform services with no concurrency and no signal handlers; its task scheduler is not used. The server ignores SIGPIPE through the `std.Io.Threaded` instance of its process entry point. |
| DNS, UDP/datagram operations, Unix sockets, socketpair, sendfile | Not used by this server; explicitly logged and rejected rather than silently routed to a blocking network backend. |

A shard's map holds one pointer per slot. It points to a
[node](../../src/server/storage/node.zig): one allocation with the expiry, the key,
and a short string value or an integer. Strings of 16 KiB or more have an allocation
of their own, and so do shorter ones if that takes less memory after rounding to
powers of two, and the contents of collections.

Strings with their own allocation have a reference count, because a `GET` reply sends
a value of 16 KiB or more directly from the node. The map holds one reference and each
pending reply another, taken under the shard lock. While a reply holds one, a write to
the key creates a new node instead of changing the text in place. The last holder frees
the node, under the exclusive shard lock. Until then it counts as used memory, so near
the memory limit a write can fail although it would fit after the reply was sent. What
one connection can hold is limited like its other output by
`.network.max_pending_response_bytes`.

Each memory shard owns a debug allocator and an independent buddy pool. The pool
uses `.memory.allocator_pool_size` bytes (default 512 KiB) for allocations from
64 B through the configured pool capacity. When exhausted, it can allocate
additional `.memory.pool_growth_chunk` chunks (default 128 KiB); allocations
that do not fit a chunk fall back to the shard's backed allocator. Pool blocks
are coalesced on free and the backed allocator verifies that backing chunks are
released at teardown. Shrink checks run on release, no earlier than
`.memory.pool_shrink_interval` after growth (default 30 seconds). A pass runs
only below `.memory.pool_shrink_threshold` utilization (default 25%) and
reclaims at most `.memory.pool_shrink_factor` of total capacity (default 50%),
never removing a shard's initial pool chunk.
The reserved pool capacity is allocator infrastructure, so it is not included
in the live-byte `memory.limit`; allocations served by the pool still reserve
their requested size in that limit.

This is a **network-evented, synchronous-filesystem hybrid**, not an
asynchronous disk engine or a complete implementation of every `std.Io`
network facility. AOF `everysec` syncs on the Agent queue, and a commit thread writes
full chunks between the syncs; `always` and `auto` flush in the commit thread. Waiting
for the disk therefore does not block the reactor.

Each spawned fiber and the scheduler reserve a 4 MiB virtual stack plus one
guard page. Fiber stacks are acquired and released through a backend-local
pool allocator. It retains up to `.io.fiber_stack_pool_capacity` free blocks for
reuse (default 2; 0 disables pooling), with a stack size set by
`.io.fiber_stack_size` (default 4 MiB). The settings apply to the main backend
and each worker. The stack size must be page-aligned. Changing it drains pooled
blocks from the previous size; already-running stacks keep their original size.
On Linux, stacks opt out of transparent huge pages, which would commit 2 MiB for a
few used KiB.
Additional stacks are released, and the pool is drained during backend teardown.
Pooled stacks retain their guard pages and may retain resident memory. On
Windows, the mappings also retain their commit charge. Overflow hits the lower
guard page.
Context switches explicitly save/restore the C ABI's callee-saved registers and
floating-point control state on the suspended stack. They do not rely on the
inline standard-library switch that failed optimized Zig 0.17 tests. Native
regressions are exercised in both Debug and ReleaseSafe.
Task arguments/results are separate allocator-owned copies; their referenced
payloads remain governed by the existing caller/queue ownership rules. Completed
group members and futures no longer own their execution stacks.

`scheduler.State` owns the live-fiber list, FIFO ready queue, wake pipe,
socket-waiter index, and deadline heap. Readiness dispatch is O(1) per key plus the number of waiters on that key, and
deadline insertion/removal is logarithmic. Removing a finished fiber from the
live-fiber list still scans it. The backend currently supports macOS/Linux on aarch64
and x86_64 plus native Windows x86_64/aarch64 plaintext and TLS networking. Linux
requires usable io_uring with `NODROP` and `EXT_ARG` support;
denial by seccomp or unsupported features is an explicit startup error. There
is no fallback to Threaded network tasks or epoll.

### Ownership rules

| Resource | Owner and lifetime |
| --- | --- |
| Listening socket and shared `SSL_CTX` | `StreamServer`, owned by the network server; destroyed after its accept/connection groups finish. |
| Worker backend and thread | Stable runtime `Worker` slot owned by `Server.run`; initialized/destroyed on the worker thread, joined before the slot is freed. |
| `std.Io` handles in tasks, streams, and TLS state | Non-owning copies of backend userdata/vtable pointers; valid until the owning runtime finishes those tasks and destroys the backend. |
| Accepted socket and per-connection `SSL` / BIOs | The `accepted.stream` local in `serve`; closed on every exit path. |
| Stream value inside `Connection` | A shallow handle/context copy used for I/O, not a second resource owner. `Connection.deinit` frees buffers only. |
| Receive and transmit arrays | `Connection`; created after admission and TLS upgrade, freed when `serve` exits. |
| Parsing and snapshot arenas | The connection's `Processor.protocol`; reset after each command once encoding/log copies are complete, destroyed with the processor. |
| Semaphore permit | Taken after `accept`; held through access verification, handshake, processing, and teardown. |
| Fiber stack / copied task closure | Evented backend; finished stacks are cached up to the per-backend limit or freed, while future results remain until await/cancel. |
| Log records | Formatted text is copied into the logger's queue before the call returns, so arguments and payloads are never retained. The writer thread copies them into its batch and frees their space before it writes. |
| AOF scheduled callback | Non-owning AOF pointer protected by a cancelable task handle; cancellation waits for an executing callback. |

Passing `Stream`, addresses, or `Context` by value copies metadata and pointers,
not their underlying byte buffers.

## Connection lifecycle

```mermaid
sequenceDiagram
    participant Run as Server.run
    participant Runtime as runtime Worker
    participant Accept as main acceptAndDispatch
    participant Queue as worker inbox
    participant IO as std.Io / socket
    participant Serve as serve
    participant TLS as OpenSSL memory BIOs
    participant Proc as Processor / Memory
    Run->>IO: bind + listen once
    Run->>Runtime: start worker and await backend initialization
    Runtime->>Queue: start worker inbox consumer
    Accept->>IO: accept
    IO-->>Accept: stream carrying std.Io + peer address
    Accept->>Accept: take a global semaphore permit or reject the client
    Accept->>Queue: round-robin dispatch
    Queue->>Serve: connections.concurrent(io, serve, server + worker io + stream)
    Serve->>Serve: verify IP whitelist
    opt TLS compiled in and enabled in config
        Serve->>TLS: upgrade + handshake through std.Io
    end
    Serve->>Serve: allocate Connection + Processor
    loop until EOF, error, or cancellation
        Serve->>IO: read through Stream
        Serve->>Proc: deframe + process complete requests
        Proc-->>Serve: encoded bytes appended to transmit accumulator
        Serve->>IO: writeAll pending response bytes
    end
    Serve->>Serve: destroy Processor, then Connection buffers
    Serve->>IO: free TLS state and close accepted socket
    Serve->>Accept: return semaphore permit
```

Admission happens before allocating protocol buffers. Whitelist verification
also precedes TLS handshake work. A failed connection-task spawn explicitly
closes the accepted stream and returns its permit.

TLS is selected for the entire listening socket: a TLS-capable binary with TLS
disabled uses plaintext. There is no STARTTLS command, protocol sniffing, or
simultaneous plaintext/TLS negotiation on one listener. The server initializes
TLS only when both the build option and runtime configuration enable it.

## Request and response flow

### Framing and ordering

The transport is a TCP byte stream, not a message transport. A frame is one
encoded value, whose end follows from its declared lengths, and a delimiter. This is `EXT_CHAR`, byte `0x03`, defined in
[network/consts.zig](../../src/server/network/consts.zig). For example:

```text
request:  *1\r\n$4\r\nPING\r\n\x03
response: +PONG\r\n\x03
```

1. `Connection.readPending` reads directly into spare receive-accumulator
   capacity. The requested chunk starts at `client_buffer` (default 4 KiB), doubles
   after full reads up to 64 KiB, and stays at `client_buffer` if that is larger. Near the receive limit it requests at most the remaining
   allowance plus one byte, so an oversized request can still be detected.
2. If no frame is complete after that read, it returns `IncompleteMessage`; `serve`
   keeps reading without discarding accumulated bytes. The scanner in
   [protocol/frame.zig](../../src/protocol/frame.zig) keeps its position between reads.
3. `Processor.deframe` takes complete frames from the accumulator and processes them
   in order. Each frame is a borrowed slice, excluding `0x03`. `GET key` and
   `SET key value` in the form that clients send are recognized in one pass and skip
   the scanner and the parser, unless authentication or payload logging is enabled.
4. Responses for those frames accumulate in the same transmit array.
5. A fully consumed receive array is cleared without freeing capacity. A
   trailing partial frame stays in place behind an unread offset. It is moved
   to the start only when the next read lacks sufficient tail capacity. Either
   buffer is released once its spare capacity exceeds 128 KiB, or twice
   `client_buffer` if that is more, and the client has been quiet for one second.
6. `Connection.writePending` sends the transmit array with `Stream.writeAll`,
   then clears its length only after successful transmission.

Requests on one connection execute sequentially and their responses retain
that order. Different connections have no ordering guarantee. A read can
contain several requests or only part of one; one response can require several
socket writes.

The production request path calls `Stream.read` directly; it does **not** pass
through `Stream.Reader`. The buffered `std.Io.Reader` adapter is used by the E2E
client and stream tests. Its buffer is a separate client-side concern, not an
extra server-side receive accumulator.

### Plaintext byte path

```text
IN
kernel TCP receive buffer
  -> std.Io net_read -> receive accumulator spare space [direct read]
  -> request slice + FixedBufferStream                  [borrow, no frame copy]
  -> parsed ZType strings                              [borrow input slices]
  -> Memory.put for stored keys / values                [owned database copy]

OUT
command result
  -> MGET/KEYS owned copies under shard locks          [read-value copy]
  -> Deserializer.write(tx_accumulator) + append(0x03) [direct encode]
  -> Stream.writeTimed -> std.Io net_write
  -> kernel TCP send buffer                            [kernel boundary]

GET
stored value
  -> below 16 KiB: Deserializer.write under shard lock [direct encode]
  -> otherwise: reference to the node                  [no copy]
  -> Stream.writeSlicesTimed(framing, values)          [one sendmsg for up to 64 parts]
  -> kernel TCP send buffer                            [kernel boundary]
```

The protocol's naming is historical: `Protocol.serialize` parses incoming
bytes; `Protocol.deserialize` encodes a response. Parsing allocates containers
in the serializer arena but `takeLineSlice` borrows string bytes directly from
the receive accumulator. The production encoder writes to the TX array in one
pass; the allocating `Protocol.deserialize` API remains for other callers.
Command cleanup frees snapshots and resets both protocol arenas after the
request has been encoded and logging has taken ownership of its payload.

## Copy and allocation inventory

These are application-visible copies and allocations. Kernel, cryptographic,
and allocator implementation internals are not counted as exact operations.
In particular, this is **not** an end-to-end zero-copy design.

| Stage | What happens | Ownership / cost |
| --- | --- | --- |
| Socket receive, plaintext | The backend fills spare receive-accumulator capacity. | No intermediate application-owned socket buffer in this path. |
| Reactor readiness | Descriptor/interest and registration metadata pass through the kernel event queue. | No application payload buffer submitted to kqueue/io_uring; readiness is not a payload copy. |
| Fiber task arguments/results | Task argument bytes are copied into owned storage; a future result is copied out on await/cancel. | Pointer/slice arguments are shallow copies, not automatically duplicated payloads. |
| Receive accumulation | The receive array length advances after a successful, size-checked read; growth may relocate existing bytes. | Connection-owned heap array; no extra copy of newly received bytes. |
| Frame extraction | `items[start..request_end]` borrows the frame. | No frame-sized allocation or copy. |
| Incomplete-tail compaction | `@memmove` moves the unread suffix to offset zero. | Conditional in-place copy, only when tail capacity is insufficient for the next read. |
| Protocol parsing | String/line slices borrow input; arrays/maps/sets allocate container storage in an arena. | Not a deep copy of every request value. |
| Database `SET` | `Memory.put` routes through Fabric and copies the value; a new key is duplicated. | Each shard's allocator owns data independently of network buffers; compatible string overwrites reuse their storage. |
| Database `GET` | The value is encoded into the transmit array while holding the shard read lock. A string of 16 KiB or more is referenced instead, except with TLS and on Windows. | No intermediate copy; a referenced value stays allocated until its reply was sent or given up. |
| Database `MGET` / `KEYS` | Values or keys are copied while holding the relevant shard read locks. | Command-owned snapshots; no storage-borrowed payload survives into network response encoding. |
| Response encoding | The shared encoder appends scalars, strings, and compound elements directly to the TX array. | One-pass encoding; no repeated concatenation of growing prefixes or separate response-sized staging allocation. |
| Transmit accumulation | Encoded bytes and delimiters are already in the transmit array. | Connection-owned heap array; growth may relocate its allocation. |
| Plaintext transmission | Successive slices are passed to the backend until all bytes are accepted. Referenced values are first prefetched, because the kernel copies uncached memory slowly. | No additional full-response application staging buffer. |
| TLS receive | Ciphertext is read into a 16 KiB local buffer, copied into an input memory BIO, then decrypted into the caller's buffer. | Additional TLS staging/BIO storage; see the TLS diagram. |
| TLS transmission | OpenSSL encodes records into an output BIO; `BIO_read` copies them into a 16 KiB local buffer before socket writes. | Additional record staging; not direct fd-based TLS. |
| Request/response logging | The connection task escapes at most the first 4 KiB of a payload into a buffer of its thread, also from a referenced value, and copies the record to the log queue. The queue never refers to stored values. | No allocation per record, no full payload copy, and no lock: tasks only compete for the atomic reservation of queue space. |
| Mutation AOF append | The record is copied once, into space that was reserved atomically in the current chunk of the journal queue. Its checksums are computed before. Records that differ from the request are encoded first. | No lock shared by all mutations, except to replace a full chunk; `.no` skips encoding entirely. |

Protocol strings must not outlive the receive frame unless copied into a
different owner. For example, `SET` performs its database copy before
`deframe` can clear or move the accumulator.

### Memory budgeting

At initialization, a `Connection` requests `client_buffer` bytes of capacity for
each of its two dynamic arrays: 8 KiB of raw buffer capacity by default, or 2 MiB
per connection with a `client_buffer` of 1 MiB,
**excluding** object metadata, allocator
rounding, task/thread stacks, TLS state, and protocol arenas.

Both arrays retain capacity after normal processing. Command parsing and
snapshot arena capacity can reflect the largest command processed, but arenas
are reset between requests rather than accumulating their histories. Neither
receive length nor this starting size bounds the connection's
total memory, particularly large TX batches and retained capacities.

The application backing allocator is `std.heap.smp_allocator` in ReleaseFast
and ReleaseSmall; Debug and ReleaseSafe retain debug allocators and leak checks.
Each database shard owns a separate `std.heap.DebugAllocator` heap, wrapped
by a shared-budget allocator. Every allocation, resize, remap, and free updates
one atomic requested-byte counter with a compare-exchange reservation. Writes
on independent shards therefore remain concurrent; no Fabric-wide mutation
mutex is used. The shard lock still protects that shard's map and owned values.
Its waiters retry for a few microseconds and then sleep without owning it. A woken
fiber waits behind the other ready fibers of its worker, so an owner that slept would
close the shard for that long. The lock does not guarantee an order among waiters.

Logging queues, database allocations, AOF buffers, and kernel socket buffers
are additional memory consumers. `.memory.limit` (falling back to
`max_memory` when zero) is a database storage check, not a global cap on
networking or process memory. Shard map capacities count toward this check;
allocator metadata does not.

## TLS transport

OpenSSL never owns the network fd through `SSL_set_fd` in this implementation.
`SSL_set_bio` attaches two memory BIOs to each connection's `SSL`; `SSL_free`
releases that TLS state. The shared `SSL_CTX` is configured once by
`StreamServer`, with a minimum protocol version of TLS 1.3.

```mermaid
flowchart LR
    Peer["peer TCP socket"]
    Receive["std.Io net_read -> local ciphertext buffer (16 KiB)"]
    InBIO["BIO_write -> input memory BIO"]
    SSLRead["SSL_read -> Connection.buffer (plaintext)"]
    RX["receive accumulator"]
    TX["transmit accumulator (plaintext)"]
    SSLWrite["SSL_write -> output memory BIO"]
    Flush["BIO_read -> local ciphertext buffer (16 KiB)"]
    Send["std.Io writeAll"]
    Peer --> Receive --> InBIO --> SSLRead --> RX
    TX --> SSLWrite --> Flush --> Send --> Peer
```

`SSL_do_handshake`, `SSL_read`, and `SSL_write` may need more transport work.
The adapter:

- Clears OpenSSL's error queue before each SSL operation.
- Flushes pending output BIO bytes.
- On `SSL_ERROR_WANT_READ`, receives more ciphertext and fills the input BIO.
- On `SSL_ERROR_WANT_WRITE`, requires flushing to have made progress; otherwise
  returns `TLSNoProgress`.
- Treats other SSL errors as `TLSProtocolError`.

This also permits a read operation to send TLS control traffic. A received
TLS `close_notify` appears as `SSL_ERROR_ZERO_RETURN` and ends a read normally;
raw TCP EOF while TLS expects ciphertext is `TLSUnexpectedEof`.

Certificate/key paths, optional CA, and peer verification mode come from
`Config.TLSConfig`. The server loads a PEM certificate chain and matching
private key. TLS configuration is rejected at startup if credentials are
missing, paths are empty or contain NUL, or client-certificate verification is
selected without a CA bundle. `peer` verifies a supplied client certificate
but does not require one; `fail_if_no_peer_cert` requires and verifies it.
Client-certificate verification is disabled by default, so enabling TLS alone
does not enable mutual TLS. The E2E `upgradeClient` helper deliberately
disables server certificate verification; it is a test convenience, not a
production client security policy.

## Admission control and backpressure

| Control | Implemented meaning |
| --- | --- |
| `workers` | Number of OS worker threads, each with its own reactor and a bounded connection inbox; default 4. |
| `io.fiber_stack_pool_capacity` | Maximum free fiber stack blocks retained by each main or worker backend pool; default 2, 0 disables pooling. |
| `io.fiber_stack_size` | Page-aligned guarded stack size for newly allocated fibers; default 4 MiB. |
| `io.busy_poll_us` | Microseconds that a worker's scheduler polls its reactor before the thread sleeps; default 0. The main backend always sleeps at once. |

Byte-size options accept raw integers or quoted binary-unit strings (`B`, `KiB`,
`MiB`, `GiB`, `TiB`), with optional whitespace between the number and unit.
| `max_clients` | Global active-connection permits owned by the main acceptor; default 512. Idle connections, queued sockets, and unfinished handshakes retain permits. Clients beyond the limit are rejected. |
| Aggregate admitted connections | At most `max_clients` sockets globally, plus the one being admitted or rejected, including worker-inbox entries, pending TLS handshakes, and active connections. The main acceptor distributes round-robin. |
| Listen backlog | `network.accept_backlog`, default 1024; the OS may apply its own limits. It is not the number of active application tasks. |
| Read chunk | Starts at `client_buffer` (default 4 KiB, at most 16 MiB), doubles after full reads up to 64 KiB (a larger `client_buffer` is used as is), and is retained for later reads. Both connection buffers start at the same size. |
| `max_request_size` | Caps unread receive bytes before committing a read; default 10 MiB. Consumed prefixes do not count. Several pipelined frames can count against it together. |
| `max_request_elements` | Caps the elements of all collections in one request; default 1048576. Collections are allocated at their exact size, after this check. |
| `max_pipeline_commands` | Stops a processing batch after 256 commands by default and lets the server flush replies before continuing with the remaining pipeline. |
| `max_pending_response_bytes` | Flushes a response batch after the 1 MiB threshold by default. A batch can exceed the threshold by at most one encoded response. |
| `max_response_bytes` | Rejects one reply larger than 8 MiB before serializing it, using `RESPONSE_TOO_LARGE`. |
| Unauthenticated input | At most 16 KiB of unread bytes when authentication is enabled. |
| Timeouts | Idle reads, incomplete request framing, TLS handshake, and writes use configured deadlines. One authentication deadline covers all of them until `AUTH` succeeds. |
| Background queue | Dynamic immediate FIFO and delayed priority queue; its test capacity hook is not production admission control. |

The actual receive-size check is
`unread_len > max_size || read_size > max_size - unread_len`.
The per-response cap and the batch flush threshold bound queued response memory:
at most the threshold plus one permitted response, plus small error replies.
`0` disables an individual limit. Collection declarations in malformed requests
are also rejected when their declared count cannot fit in the bytes remaining
in the frame, avoiding oversized parser allocations.

The main acceptor never executes TLS or request processing. It accepts a socket,
copies it into the selected worker inbox, and wakes that worker. The global
permit was acquired right after accept and remains owned by the connection through
inbox, handshake, processing, and close. A queued socket consumes both inbox
capacity and one global active-client permit.

A slow reader blocks that connection's `writeAll`; its permit remains occupied
and the task does not read more requests until its pending response is sent
or `.network.write_timeout_ms` (30 seconds by default) closes the connection.
Other connections have independent tasks, but share backend capacity, CPU,
allocation resources, and storage locks. Therefore isolation is practical,
not an unconditional latency guarantee.

## Errors and shutdown

### Error handling

- `ConnectionAborted` during accept is retried.
- Other accept errors, such as a shortage of descriptors, are logged at a limited
  rate and retried after 10 ms, doubling up to 1 s. Only the loss of the listener
  initiates shutdown.
- A connection that arrives while a bounded accept wait is being cancelled is still
  served.
- Whitelist rejection is logged by the access policy and closes the connection
  without allocating a processor or negotiating TLS.
- TLS, allocation, and non-normal read/write failures are logged and terminate
  that connection. `Canceled` propagates through task error returns.
- Incomplete frames remain buffered. EOF/reset closes the connection.
- Protocol/command errors generally use the protocol error writer and permit
  processing to continue; they are distinct from transport failures.
- Records that do not fit in the log queue or cannot be written are counted and
  reported in the log; logging is not a guaranteed durable audit trail.

### Shutdown order

SIGINT and SIGTERM only clear the atomic running flag. The main acceptor checks
it through a bounded accept select, while worker supervisors check it with a
100 ms sleep. The worker inbox consumers stop, cancel their connection groups,
and wait for every serve task. The main supervisor joins every started worker
before destroying the listener or TLS context, including partial startup
failure.

```text
signal -> running = false
  -> main acceptAndDispatch exits; accepted streams still in inboxes are drained
  -> each worker cancels/waits its inbox consumer
       -> worker connection group cancels/waits each connection task
            -> Processor arenas freed
            -> Connection buffers freed
            -> TLS state freed + accepted socket closed
            -> global semaphore permit returned
  -> worker backends destroyed on their owner threads; worker threads joined
  -> StreamServer listening socket + shared TLS context destroyed
  -> AOF scheduled flush canceled; running callback awaited
       -> outstanding rewrite thread joined
       -> final buffer write attempted; AOF resources closed
  -> Agent.stop rejects new work, drains ready tasks, and joins the drain thread
  -> Logger writes its bounded queue and joins its writer thread
  -> remaining shared storage/config/logger resources released
  -> Agent.deinit frees queued task arguments
  -> Evented scheduler, stacks, native reactor, wake pipe, and synchronous services destroyed
  -> allocators destroyed
```

The supervisor polling interval is not a maximum shutdown duration. Synchronous
command work, filesystem writes, uncancelable storage locks, and AOF rewrite
completion may delay it. Cancellation is cleanup-oriented: it does not
guarantee delivery of an already encoded response.

The server frees TLS state and closes the socket without calling
`SSL_shutdown`; it does not attempt an outbound TLS `close_notify` exchange.
That is distinct from recognizing a peer's incoming `close_notify`.

## Implementation constraints

The following points are important when interpreting the architecture:

1. **Frames follow declared lengths.** `takeFrame` uses the scanner in
   [protocol/frame.zig](../../src/protocol/frame.zig), which skips bulk-string
   payloads, so values may contain any byte including the delimiter `0x03`.
   After a malformed frame, scanning resumes behind the next `0x03`.
2. **Network reads use snapshots.** `GET` encodes the value under the storage read
   lock or takes a reference that keeps it unchanged. `MGET` copies values and `KEYS`
   copies keys under that lock before encoding. `SIZEOF` inspects
   the value while locked. The storage never returns a borrowed value after
   releasing its lock. Multi-key reads are not transactional snapshots.
3. **There is no transaction spanning database mutation and AOF append.**
   Commands mutate memory and then append their persistence representation.
   Any append failure clears the global running flag, so the process stops
   accepting work instead of continuing after a known durability failure.
   Startup AOF replay is separate: all journal commands are applied to staged
   storage, and the staging Fabric is installed only after the complete replay
   succeeds. A malformed journal leaves the pre-replay memory unchanged.
4. **`everysec` is a scheduling policy, not a durability deadline.**
   A periodic flush error also clears the running flag. Records are retained until
   they are written, and repeated if that fails; successful flushes call the native
   sync operation. Full chunks are written before the sync and not retained for it, so
   a failed sync stops the server and forces a final snapshot. AOF rewrite still uses
   its separate thread.
5. **Logging is on the data path.** Every complete request and successful
   encoded response is escaped into the log queue if payload logging is on. The
   logger thread writes roughly 64 KiB batches, or smaller ones after
   `.log.flush_interval_ms`. Other records are due immediately. The queue is
   bounded; records beyond it are dropped and counted.
6. **Limits are local, not a complete process budget.** Per-loop permits,
   receive lengths, and database memory checks do not bound all fiber stacks,
   response arenas, log copies, or TLS allocations.

These are descriptions of the current code, not guarantees added by this
documentation or promises of future optimizations.

## Verification and maintenance

Relevant automated coverage:

| Behavior | Tests |
| --- | --- |
| Actual native scheduling, same-thread futures, protected cancellation/recancel, external futex wakeups, bounded group stack reuse, TCP connect/accept/read/write, backpressure cancellation, deadlines, futex wakes racing with deadlines and cancellation | [Evented and reactor tests](../../src/tests/runtime/), run with `zig build test-io` |
| Native one-shot readiness, disarm/rearm, bounded waits | [runtime/reactor.zig](../../src/runtime/reactor.zig) |
| Fragmented/pipelined requests, idle client cancellation, permit release | [tests/network/server.zig](../../src/tests/network/server.zig) |
| Ephemeral-port binding, buffered reader behavior, transport errors | [tests/network/stream_server.zig](../../src/tests/network/stream_server.zig) |
| Receive accumulation, pending writes, size checks | [tests/network/connection.zig](../../src/tests/network/connection.zig) |
| Whitelist rejection and IP-only matching | [tests/server/access.zig](../../src/tests/server/access.zig) |
| Authentication limits, key scopes, and log contents | [tests/server/auth.zig](../../src/tests/server/auth.zig) |
| Log queue ownership, limits, escaping, batching, and panic records | [tests/server/logger.zig](../../src/tests/server/logger.zig), [tests/server/record_queue.zig](../../src/tests/server/record_queue.zig) |
| Delayed queue wakeup, cancellation synchronization, rescheduling | [tests/background/agent.zig](../../src/tests/background/agent.zig) |
| Queued AOF flush and cancellation before AOF destruction | [tests/server/aof.zig](../../src/tests/server/aof.zig) |
| Plaintext/TLS commands, large payloads, handshake/shutdown regressions | [tests/e2e/main.zig](../../src/tests/e2e/main.zig) |

```sh
zig build test --summary all
zig build test-io
zig build e2e
zig build
zig build -Dtls-enabled=true
zig fmt --check .
```

Tests cover concrete behavior; they do not prove zero-copy transfer, bounded
memory under indefinitely long sessions, an exact shutdown deadline, or
event-loop-scale performance. When changing the backend, frame ownership,
TLS buffering, task grouping, or admission policy, update both this document
and the corresponding regression tests.

### Port validation

Before native worker threads were added, on macOS/aarch64 the port passed the existing 186 unit tests, 100 TCP/TLS E2E
checks, and eight direct native-backend/reactor tests. Unit/E2E checks ran in
Debug and ReleaseSafe; native backend tests also passed in ReleaseFast. A paced idle-client check
measured **2 OS threads before and after 512 TCP connections**, and likewise
**2 threads with 128 incomplete TLS handshakes**. Separate clients still
received PONG; SIGTERM with these clients open exited successfully in about
0.13 s (TCP) and 0.07 s (TLS). RSS was approximately 16 MiB and 24 MiB
respectively. Daemon-mode PONG and shutdown also passed with absolute storage
paths. These are local ReleaseSafe-build observations, not capacity/SLA or
burst-admission guarantees; the configured listen backlog remains finite.
The two-thread counts describe that earlier single-reactor configuration, not
the current `workers + 2` threading model.

### Native worker validation before command-path optimization

The native worker version passed 186 unit tests and 100 TCP/TLS E2E checks in
ReleaseSafe, plus nine direct native-backend/reactor tests in Debug, ReleaseSafe,
and ReleaseFast. The additional test exchanges 2,000 semaphore request/response
pairs between two owner threads with independent reactors and shared
`std.Io` synchronization.

A local Apple M2 loopback benchmark in ReleaseFast configured eight network
workers and observed ten OS threads: eight workers, the main supervisor, and
the Agent. With eight Zig client threads, no pipeline, 10-byte random keys,
20-byte values, AOF disabled, TLS disabled, and full request/response file
logging, each repeat completed 80,000 SET and 80,000 GET commands:

| Repeat | Elapsed | Commands/s | Sampled maximum RSS |
| --- | --- | --- | --- |
| 1 | 1.851 s | 86,440 | 45.0 MiB |
| 2 | 2.095 s | 76,372 | 47.0 MiB |
| 3 | 2.089 s | 76,592 | 47.7 MiB |

Median throughput was 76,592 commands/s, versus 27,421 commands/s in the earlier
single-reactor, two-thread process under the same client workload. These
same-host measurements were not taken on an exclusive machine and do not
establish maximum server capacity or a comparison against the old Threaded
network backend. The existing client checks response framing; full logs were
also audited for successful response statuses/shapes, and SET/GET probes
checked exact payloads.

### Command-path optimization validation

An alternating baseline/optimized ReleaseFast benchmark on the same Apple M2
used eight workers (ten OS threads), eight client connections, no pipeline,
10-byte random keys, 20-byte values, TLS off, and full payload file logging.
Each of three trials per profile completed 160,000 commands. The baseline was
the native-worker version at commit `43fb6628221885ca23e2b6ac94729c333bd58838`.

| Profile | Median commands/s | Highest sampled RSS |
| --- | --- | --- |
| Baseline, AOF off | 79,090 | 49.6 MiB |
| Optimized, AOF off | 114,204 | 24.5 MiB |
| Optimized, AOF everysec | 121,488 | 28.5 MiB |

No-AOF median throughput increased approximately 44%, and maximum observed RSS
fell approximately 51%. Every trial produced the same 27,122,820 log bytes and
passed a successful-response status/shape audit; payload logging was not
disabled to obtain the improvement. All everysec trials retained 80,001 AOF
mutation records (80,000 SET operations plus the setup probe), totaling
4,640,059 bytes, and passed clean restart/replay key-count and sampled-value
checks. This is not crash-durability or fsync validation. Clock-seeded random
keys can collide, so replay counts were compared with the parsed journal rather
than assuming every SET creates a distinct key.

These are client-inclusive, shared-host loopback observations, not an exclusive
capacity measurement. The everysec profile ran after the alternating no-AOF
trials; its higher median does not establish that enabling persistence improves
performance. That optimization version passed 194 unit tests and nine native I/O tests in
ReleaseSafe, nine native I/O tests in ReleaseFast, and 100 TCP/TLS E2E checks in
ReleaseSafe. Focused regressions cover bounded per-command arenas,
large collection encoding, owned read snapshots, large AOF/log payloads,
partial-copy allocation failure cleanup, recurring queue priority, and draining
ready tasks after the running flag clears.

### Explicit I/O dependency validation

The runtime-managed worker and explicit network-handle refactor passed 196 unit
tests and nine native I/O tests in ReleaseSafe, nine native I/O tests in
ReleaseFast, and 100 TCP/TLS E2E checks in ReleaseSafe. Focused tests verify
that stream reads/writes use the supplied I/O implementation rather than the
ambient runtime, and that a runtime worker can await native futures and join
only after their backend resources have been released. The network modules
contain no `runtime_io.get()` calls or backend construction.

A separate ReleaseFast smoke check with eight configured workers observed ten
OS threads and verified 1,280 pipelined PING responses across 64 connections.
SIGTERM with those connections still open exited with status 0 in approximately
71 ms. The owned process exited and the listening port was released; this is a
local shutdown observation, not a maximum-latency guarantee.