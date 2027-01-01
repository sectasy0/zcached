# Zig client design

The Zig client is the protocol-facing client core that future CLI, benchmark,
and C API bindings can share. Its public entry point is
`src/client.zig`.

## Public model

- `Client` owns exactly one plaintext or TLS connection and is not safe for
  concurrent calls. With `runtime_io.Evented` it also belongs to the thread
  that owns the backend, because only that thread runs its I/O.
- `Request` is borrowed for the duration of one call. The client encodes the
  command and arguments before returning.
- The client copies `host` and `token` during `connect`; they need not outlive
  the constructor call.
- `Response` owns returned nested values or the server error text. The caller
  must call `Response.deinit()`. Multiple responses from `pipeline` must each
  be released, followed by freeing the returned slice.
- Values use the existing tagged protocol type. The ABI-safe C representation
  remains a separate concern and must not expose its union layout.
- A `server_error` is a protocol result, not a socket failure. The connection
  remains usable. Transport, timeout, framing, and malformed-response failures
  close the current connection; the next operation reconnects automatically.

## Operations

`connect` accepts the I/O backend, host, port, and optional authentication
token as connection identity, followed by an `Options` value for
connect/read/write deadlines, response limits, and reconnect backoff. The
`execute` method sends one request and returns one ordered response. `pipeline`
returns the responses in request order. If the encoded requests exceed 16 KiB,
it receives replies while it is still sending, because the server stops reading
while its replies are not received. The length of a pipeline is therefore not
limited by socket buffers, only by memory for the requests and responses.
Receiving uses a concurrent task that decodes the replies as they arrive, so
`max_response_bytes` also limits a server that sends without reading. An I/O
backend without concurrency sends
everything first, and an oversized pipeline then ends in a write timeout.
`write_timeout_ms` applies to each batch sent (64 KiB, or one larger request).

The I/O backend must support concurrent network operations for configured
deadlines. On Windows, Zig 0.17.1's `std.Io.Threaded` does not provide these
operations; use the project's `runtime_io.Evented` backend instead. The CLI and
C client use this backend for their connections.

```zig
var client = try zcached.Client.connect(
    allocator,
    io,
    "127.0.0.1",
    7556,
    token_or_null,
    .{
        .connect_timeout_ms = 2_000,
        .read_timeout_ms = 5_000,
        .write_timeout_ms = 5_000,
        .reconnect_initial_delay_ms = 50,
        .reconnect_max_delay_ms = 2_000,
        .tls = .{
            .enabled = true,
            .verify_mode = .ca_and_host,
            .server_name = "cache.example",
            .ca_path = "certificates/ca.pem",
            .cert_path = "certificates/client.pem",
            .key_path = "certificates/client-key.pem",
        },
    },
);
defer client.deinit();

var response = try client.get("application:key");
defer response.deinit();
```

The client exposes a convenience method for every public command: `ping`,
`auth`/`authReload`, `info`, `commands`/`commandCount`,
`clientList`/`clientId`, `get`/`getEx`, `set`/`setEx`/`setPx`, `gset`, `expire`,
`ttl`, `persist`, `delete`, `flush`, `mget`, `mset`, `msetnx`, `incr`, `decr`,
`append`, `dbsize`, `save`, `asave`, `keys`, `lastsave`, `sizeof`, `rename`,
`echo`, and `copy`. `KeyValue` is used by `mset` and `msetnx`. `execute`
remains available for forward-compatible requests not yet exposed by a named
method.

`getEx(key, expiry)` accepts `.none`, `.persist`, or `.ex`, `.px`, `.exat`,
and `.pxat` with an `i64` value. The C equivalent is
`zcached_getex(client, key, mode, expiry, output)`, with `ZCACHED_GETEX_*`
mode constants; `expiry` is ignored for `NONE` and `PERSIST`. Returned values
follow the same ownership rules as `zcached_get`.

## Failure semantics

Writes are never retried automatically. A timeout or EOF after a request has
started is ambiguous: the server may have executed the command, so reconnect
and replay are application decisions.

A transport failure during a pipeline invalidates the entire connection.
Responses already read are released, and the operation returns the transport
error. The next client call reconnects before issuing a new request. Connection
retries use capped exponential backoff controlled by `reconnect_attempts`,
`reconnect_initial_delay_ms`, and `reconnect_max_delay_ms`. Authentication is
repeated after reconnect. The original failed request is never replayed.

Malformed or oversized responses close the connection because framing can no
longer be safely recovered. Stable server error replies do not close it.

## Current implementation boundary

The client implements plaintext and TLS TCP, typed request encoding, response
ownership, authentication, pipelining, and independent connect/read/write
timeouts. `Options.tls` defines transport enablement, verification mode, SNI,
CA trust, and optional mutual-TLS client credentials. The OpenSSL transport
supports TLS 1.3, CA verification, hostname verification, and client
certificates without changing request or response ownership.

## Tests

Client coverage lives in `src/tests/client/client.zig` and runs with
`zig build test-client`. The asynchronous cases use the native evented backend
and real loopback TCP sockets to cover concurrent client handles, ordered
pipelines, cancellation of a blocked read, and reconnect backoff.
`zig build e2e-client` runs the Zig, C, and CLI clients against plaintext and
TLS servers, including CA/hostname verification, reconnect, timeout, and
partial-pipeline failures, and pipelines of 100,000 commands with 1 KiB replies.

## Library artifacts

`zig build client` and the default install step produce:

- `lib/libzcached-1.0.0.a`
- `lib/libzcached.so.1.0.0` on Linux or `lib/libzcached.1.0.0.dylib` on
  macOS, with the conventional unversioned/major symlinks
- `include/zcached.h`

The installed [C header](../../include/zcached.h) provides ABI version 1:

- versioned `zcached_options`
- handle-based client creation and explicit close
- `zcached_execute` for all public commands
- typed convenience functions for every public command, including expiry,
  multi-key, authentication-reload, and introspection variants
- owned opaque scalar, array, map, ordered-set, and unordered-set values
- ordered pipeline requests and per-request result access

`zcached_options` strings, including TLS paths and server names, are copied
during `connect`; all later modifications are independent of those original
buffers. Values passed to command and
pipeline functions are borrowed only for the duration of the call. Values
returned by `zcached_get`, `zcached_execute`, or constructors are caller-owned
and released with `zcached_value_free`.

Pipeline result values are borrowed from the pipeline and remain valid until
the next execute or `zcached_pipeline_free`. A pipeline refers to its client:
after `zcached_close`, only its results may be read and `zcached_pipeline_free`
called. `zcached_pipeline_add` and `zcached_pipeline_execute` would use freed
memory. `zcached_last_error` is overwritten
by the next operation on that client.

A C client owns an evented I/O runtime that only runs on the thread that called
`zcached_connect`. On any other thread, calls that use the client return
`ZCACHED_RESULT_WRONG_THREAD` at once without touching the connection, and
`zcached_pipeline_create` returns `NULL`. An external lock does not lift this
restriction: use one handle per thread. Only `zcached_close` may be called on
another thread, provided no other call on the handle is running or can start.
Values, pipeline results, and `zcached_pipeline_free` are not tied to a thread.

The library does not install signal handlers. Its socket writes do not raise
`SIGPIPE`, so the host needs no handler for it either.

A failed write or pipeline remains ambiguous and is never replayed
automatically. The next operation reconnects with capped exponential backoff.
TLS options are part of ABI 1. Invalid certificates, hostnames, keys, protocol
negotiation, and peer validation failures return `ZCACHED_RESULT_TLS_ERROR`.

The downstream example in `examples/capi.c` can be linked as follows:

```sh
cc examples/capi.c -Izig-out/include -Lzig-out/lib -lzcached -o capi-example
```

When linking the static library directly, add the OpenSSL dependency:

```sh
cc examples/capi.c -Izig-out/include zig-out/lib/libzcached-1.0.0.a \
  -lssl -lcrypto -o capi-example
```

On macOS with Homebrew, add `-L"$(brew --prefix openssl)/lib"` so that the linker
finds OpenSSL.

### Basic C usage

```c
#include <stdio.h>
#include <zcached.h>

zcached_options options;
zcached_options_init(&options);
options.host = "127.0.0.1";
options.port = 7556;
options.connect_timeout_ms = 2000;
options.read_timeout_ms = 5000;
options.write_timeout_ms = 5000;

zcached_client *client = zcached_connect(&options);
if (client == NULL) {
    return 1;
}

zcached_value *value = zcached_value_new_string("hello", 5);
zcached_result result = zcached_set(client, "app:key", value);
zcached_value_free(value);
if (result != ZCACHED_RESULT_OK) {
    fprintf(stderr, "%s\n", zcached_last_error(client));
    zcached_close(client);
    return 1;
}

zcached_value *stored = NULL;
result = zcached_get(client, "app:key", &stored);
if (result == ZCACHED_RESULT_OK) {
    const void *bytes = NULL;
    size_t length = 0;
    zcached_value_as_string(stored, &bytes, &length);
    zcached_value_free(stored);
}

zcached_close(client);
```

Arguments passed to `zcached_set` are borrowed only for the call. The value
returned by `zcached_get` is owned by the caller and must be released
separately.

### C pipeline usage

```c
zcached_pipeline *pipeline = zcached_pipeline_create(client);
zcached_request requests[] = {
    { .command = ZCACHED_COMMAND_PING },
    { .command = ZCACHED_COMMAND_DBSIZE },
};

for (size_t i = 0; i < 2; ++i) {
    if (zcached_pipeline_add(pipeline, &requests[i]) != ZCACHED_RESULT_OK) {
        goto cleanup;
    }
}

if (zcached_pipeline_execute(pipeline) != ZCACHED_RESULT_OK) {
    fprintf(stderr, "%s\n", zcached_last_error(client));
    goto cleanup;
}

for (size_t i = 0; i < zcached_pipeline_result_count(pipeline); ++i) {
    const zcached_value *result_value = NULL;
    zcached_result status =
        zcached_pipeline_result(pipeline, i, &result_value);
    if (status != ZCACHED_RESULT_OK) {
        /* Per-command server error; later requests still have valid results. */
        continue;
    }
    /* Inspect result_value through the zcached_value_* accessors. */
}

cleanup:
zcached_pipeline_free(pipeline);
```

Pipeline result values are borrowed. They remain valid until the next
`zcached_pipeline_execute` on that pipeline or `zcached_pipeline_free`.
