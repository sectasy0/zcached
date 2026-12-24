# Supported platforms and requirements

zcached 1.0 supports the following native release targets:

| Operating system | Architecture | Event backend |
| --- | --- | --- |
| Linux | x86_64 | io_uring |
| Linux | aarch64 | io_uring |
| macOS | x86_64 | kqueue |
| macOS | aarch64 (Apple Silicon) | kqueue |

Windows is not a supported native target. Use a supported Linux container
instead.

## Build requirements

- Zig 0.17.1. This is a hard requirement of the build scripts.
- A Unix libc and C linker.
- OpenSSL 3 headers and libraries for TLS binaries, the Zig/C client
  libraries, client integration tests, and downstream C linkage.
- On macOS, an installed SDK available through `xcrun`.
- On Linux, a kernel that permits `io_uring` and reports
  `IORING_FEAT_NODROP` and `IORING_FEAT_EXT_ARG`.

Plaintext server startup does not require OpenSSL, although the default build
also creates client libraries whose public ABI includes TLS.

## Containers

Official images target `linux/amd64` and `linux/arm64`. The runtime must allow
the io_uring syscall set; restrictive seccomp profiles can prevent startup.
zcached reports the unsupported ring as a startup failure rather than silently
using a different network backend.

Use a persistent volume for snapshots, AOF, logs, and authentication files.
The container runs as the unprivileged `zcached` user.

## Verification coverage

Native CI tests every supported platform in Debug mode and builds plaintext and
TLS artifacts in Debug, ReleaseSafe, and ReleaseFast. A separate Linux
x86_64 ThreadSanitizer smoke test runs the concurrent stress workload.
