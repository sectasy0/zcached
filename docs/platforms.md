# Supported platforms and requirements

zcached 1.0 supports the following native targets:

| Operating system | Architecture | Event backend | Release archive |
| --- | --- | --- | --- |
| Linux | x86_64 | io_uring | yes |
| Linux | aarch64 | io_uring | yes |
| macOS | x86_64 | kqueue | no; build from source, not covered by CI |
| macOS | aarch64 (Apple Silicon) | kqueue | yes |
| Windows | x86_64 | IOCP/overlapped WinSock reactor | yes |
| Windows | aarch64 | IOCP/overlapped WinSock reactor | yes |

Native Windows plaintext and TLS server/client support is available. Windows
loads OpenSSL 3 dynamically at runtime, so `libssl-3-*.dll` and
`libcrypto-3-*.dll` must be available on `PATH` or beside the executable.

## Build requirements

- Zig 0.17.1 or a later 0.17 release. The build rejects other versions.
- A Unix libc and C linker on Unix targets, or Zig's MinGW C runtime on Windows.
- OpenSSL 3 headers and libraries for TLS binaries and tests on Unix targets.
- OpenSSL 3 runtime DLLs on Windows (`libssl-3-x64.dll` /
  `libssl-3-arm64.dll` and the matching `libcrypto-3-*.dll`).
- On macOS, an installed SDK available through `xcrun`.
- On Linux, a kernel that permits `io_uring` and reports
  `IORING_FEAT_NODROP` and `IORING_FEAT_EXT_ARG`.
- Windows 10 1809 or newer with WinSock 2 and the `ws2_32` system library.

Plaintext server startup does not require OpenSSL, although the default build
also creates client libraries whose public ABI includes TLS.

## Containers

Official images target `linux/amd64` and `linux/arm64`. The runtime must allow
the io_uring syscall set, which Docker's default seccomp profile blocks; see the
[operations guide](operations.md#docker) for a suitable profile.
zcached reports the unsupported ring as a startup failure rather than silently
using a different network backend.

Use a persistent volume for snapshots, AOF, logs, and authentication files.
The container runs as the unprivileged `zcached` user.

## Verification coverage

CI runs the native tests in the debug, safe, and fast build modes on Linux
x86_64/aarch64, macOS aarch64, and Windows x86_64, and builds the TLS server in each.
It also starts the Docker image with `docker-compose.yml` on Linux x86_64.
A separate Linux x86_64 ThreadSanitizer smoke test runs the concurrent stress
workload. Windows ARM64 test binaries are cross-compiled and linked on
`windows-latest`; CI does not currently run native Windows ARM64 tests.
macOS x86_64 is neither built nor tested by CI.
