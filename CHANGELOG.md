# Changelog

All notable user-visible changes for zcached 1.0.0 are documented here.

## 1.0.0 - Unreleased

### Added

- Stable wire protocol with RESP-like encodings and typed scalar/compound values.
  It is not compatible with Redis clients.
- Snapshot and AOF recovery, rewrite, integrity checks, retention, TTL, and
  asynchronous save support.
- TLS, token authentication, command ACLs, key-prefix authorization, and
  persistent principal reload/revocation.
- Official Zig and C clients with pipelining, reconnects, TLS, stable ABI
  versioning, static/shared libraries, and complete command coverage.
- Runtime metrics, configurable network/memory limits, graceful shutdown,
  `zcached-cli`, benchmark/profiling tools, and automated E2E coverage.
- Long-running soak, high-concurrency stress, memory-growth monitoring, and
  ThreadSanitizer build modes.
- Linux x86_64/aarch64 and macOS aarch64 CI and release archives, plus
  multi-platform Docker publishing.
- Values may contain any byte, including the frame delimiter `0x03`.
- The Docker image starts with `/etc/zcached/zcached.conf.zon`, listens on port 7556,
  and keeps its data in `/var/lib/zcached`. `docker-compose.yml` publishes the port
  on the host's loopback interface only.
- Releases are published only after all tests pass for a tag that matches the source
  version. Release binaries target the baseline CPU of their architecture.
- Native Windows x86_64/aarch64 plaintext server and client support through a
  dedicated IOCP/overlapped WinSock reactor, with Windows unit/E2E CI and ZIP releases.
- `CLIENT LIST` and `CLIENT ID` report real connection ids and addresses.

### Durability and performance

- AOF rewrites and snapshots stream the state while mutations continue.
- With `.always`, concurrent clients and the commands of a pipeline share AOF syncs.
  `.auto` flushes in the background instead of delaying the client that reached the threshold.
- Single and pipelined commands are faster, most of all short ones and writes with the
  AOF enabled.
- Pipelined `SET` commands with string values are faster, because they are no longer
  scanned and parsed separately.
- `.io.busy_poll_us` lets workers poll for requests before they sleep. This lowers the
  latency of single requests at the cost of CPU time, and is disabled by default.
- `.network.accept_backlog` defaults to 1024 instead of 128, so that a few hundred clients
  can connect at once without delays.
- `GET` sends values of 16 KiB and more without copying them into a reply buffer, which
  is faster with pipelining and takes less memory. TLS and Windows still copy them.
- Keys take less memory: about 80 bytes instead of 250 to 320 for a 10-byte key with a
  20-byte value. On Linux, connections no longer take up to 2 MiB each when transparent
  huge pages are enabled for all programs.
- With the AOF enabled, mutations of different shards no longer wait for each other, and
  the longest delay of a write during an AOF rewrite is shorter.
- Writes with the AOF enabled are up to about twice as fast with pipelining, because
  records are appended without a lock. With `.everysec`, they no longer collect in memory
  for up to a second. `.aof.buffer_size` is now the size of one chunk of records and
  defaults to 256 KiB; `.aof.buffer_max_size` defaults to 1 MiB.
- AOF rewrites finish under constant load with `.always`. Before, the journal could keep
  growing until the load paused.
- Replies and client requests no longer wait for the peer's delayed TCP acknowledgements,
  which could add 40 ms or more when a pipeline arrived in several parts.
- Freeing memory, bulk deletes, and `FLUSH` no longer slow down with the number
  of stored keys, and lookups stay fast when keys are constantly replaced.
- A server refuses to start if its snapshots cannot be restored, or if another
  process uses the same port, AOF, or snapshot directory. It waits up to two seconds
  for the port, because Linux frees the port of a killed server with a delay.
- Persistence failures are reported through the exit status. The final snapshot and
  AOF flush also happen when the network layer fails.
- A server whose working directory was deleted exits with an error instead of hanging
  when it cannot create a relative snapshot directory.
- `.maintenance.shutdown_timeout_ms` limits the shutdown snapshot when the AOF holds
  the same data, and `.client_buffer` sets the initial buffer size of connections.
- A snapshot loads even if it exceeds `.memory.limit`; the server logs a warning and
  rejects writes until memory is freed.
- Snapshots saved after the system clock moved back are still loaded as the newest.
- Expired keys are reclaimed before a write fails at the memory limit.
- Mutations of a key whose previous value had expired survive a restart.

### Fixed

- Every AOF record has checksums, so startup detects changed bytes, and a value that
  contains complete records can no longer make it refuse a journal whose last write was
  interrupted. Journals of earlier versions are rejected; see
  [docs/migration.md](docs/migration.md).
- Startup no longer loads the whole AOF or snapshot into memory. Journals with commands
  that the server never writes are rejected, and snapshots with error values fall back
  to an older one.
- A crash during a save no longer leaves files that accumulate, `.everysec` cannot stop
  flushing silently and limits its buffer, and `.aof.rewrite_buffer_size = 0` is rejected
  instead of blocking all writes.
- Clients: pipelines of any length complete instead of stalling, failed connects
  release their resources, C handles used on another thread return
  `ZCACHED_RESULT_WRONG_THREAD` instead of hanging, and the C library leaves the
  host's signal handlers alone. Network timeouts no longer make each request
  slower with every idle connection.
- `DBSIZE` and `INFO` no longer visit every key, `KEYS` rejects a reply that is too large
  before it reads the keys, and repeated `APPEND` to a long string no longer copies it
  each time.
- Linux: a connection closed right after its wait was canceled no longer stops the
  server.
- Clients: `max_response_bytes` also applies while a long pipeline is being sent,
  and a failed reply ends the blocked write at once.

### Changed

- `.snapshot.keep_last` defaults to 5 instead of keeping all snapshots: the first save
  deletes older ones. Set it to `0` before upgrading to keep them.
- `.network.write_timeout_ms` defaults to 30 seconds instead of no limit, so clients
  that do not read their replies are disconnected. `0` restores the old behavior.
- `.network.request_timeout_ms` defaults to 30 seconds instead of no limit, and also
  limits TLS handshakes. `0` restores the old behavior.
- Clients above `.max_clients` get `MAX_CLIENTS_REACHED` and are disconnected, instead of
  waiting without a reply. `INFO` counts them in `connections_rejected_total`.
- `APPEND` returns `PAYLOAD_EXCEEDED` if the string would get longer than
  `.max_request_size` (10 MiB by default), which already limits every other write.
- The server rejects unknown command-line options and a missing `--config-path`
  file, and daemon mode uses `.daemon.working_directory`, reports startup failures
  to the launching command, and locks its PID file.
- Logging runs on its own thread with a bounded queue, defaults to `.info`, and
  records expected client errors only at `.debug` level.
- `zcached-cli` supports TLS, prints results to standard output, and exits with a
  non-zero status on errors.

### Security

- New log files and directories are private to the server account, and every log record is one
  escaped line. `zcached-cli auth` keeps the mode and owner of `auth.zon` and
  accepts only what the server accepts; simultaneous edits are all kept.
- TLS credentials and client verification requirements are validated at
  startup.
- Authentication tokens are stored only as SHA-256 hashes in `auth.zon`.
- Network payload logging is disabled by default.
- Resource limits bound requests, pipelines, responses, active clients, and
  stored memory.
- Failed `AUTH` attempts are limited and logged per source address. One deadline
  covers a connection until it authenticates, and its input is limited to 16 KiB.
- Commands whose reply depends on the stored value need read access: `INCR`, `DECR`,
  `APPEND`, `EXPIRE`, `PERSIST`, `MSETNX`, and `COPY` without `REPLACE`. `EXPIRE` and
  `GETEX` need delete access when they delete the key. `*` in a deny list denies every
  command. `AUTH RELOAD` reads the file only for administrators.
- Stored keys use keyed hashing with a random key per process, so crafted keys cannot
  slow the server down. The same applies to sets and maps in the client libraries, and to
  the table of addresses with failed `AUTH` attempts.
- `.max_request_elements` limits the elements of a request to 1048576 by default, and
  parsing a collection takes less than half of the memory it did.
- Connections are logged at `.debug` level, so clients cannot fill the disk by reconnecting.
- Input of other protocols, such as HTTP, closes the connection.
- Truncated frames return `UNPROCESSABLE`, and `GET` and `COPY` return
  `INVALID_COMMAND` for unsupported arguments.
- Error values in requests are rejected. Nested sets, maps, and arrays compare by
  content, with keyed hashing that crafted input cannot slow down.
- `MGET` and `KEYS` stop at the response limit, and large buffers are released when
  a connection goes quiet.
- Failed TLS handshakes no longer leak memory, and TLS sessions resume when client
  certificates are verified.
- The server survives a shortage of file descriptors and raises its open-file limit
  at startup. Logs show client addresses, and the whitelist matches IPv4-mapped ones.
- Very large and very small floats are encoded with their exact length.

### Compatibility

Wire responses, public commands, C API symbols, and persistence formats are
governed by [docs/compatibility.md](docs/compatibility.md). The first stable
release establishes the 1.0 compatibility baseline; pre-1.0 persistence and API
behavior is not guaranteed.
