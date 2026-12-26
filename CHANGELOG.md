# Changelog

All notable user-visible changes for zcached 1.0.0 are documented here.

## 1.0.0 - Unreleased

### Added

- Stable RESP-compatible wire protocol and typed scalar/compound values.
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
- Multi-architecture Linux/macOS CI and release archives, plus multi-platform
  Docker publishing.
- Native Windows x86_64/aarch64 plaintext server and client support through a
  dedicated IOCP/overlapped WinSock reactor, with Windows unit/E2E CI and ZIP releases.

### Security

- TLS credentials and client verification requirements are validated at
  startup.
- Authentication tokens are stored only as SHA-256 hashes in `auth.zon`.
- Network payload logging is disabled by default.
- Resource limits bound requests, pipelines, responses, active clients, and
  stored memory.

### Compatibility

Wire responses, public commands, C API symbols, and persistence formats are
governed by [docs/compatibility.md](docs/compatibility.md). The first stable
release establishes the 1.0 compatibility baseline; pre-1.0 persistence and API
behavior is not guaranteed.
