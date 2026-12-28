# Supported platforms and requirements

zcached 1.0 supports the following native release targets:

| Operating system | Architecture | Event backend |
| --- | --- | --- |
| Linux | x86_64 | io_uring |
| Linux | aarch64 | io_uring |
| macOS | x86_64 | kqueue |
| macOS | aarch64 (Apple Silicon) | kqueue |
| Windows | x86_64 | IOCP/overlapped WinSock reactor |
| Windows | aarch64 | IOCP/overlapped WinSock reactor |

Native Windows plaintext and TLS server/client support is available. Windows
loads OpenSSL 3 dynamically at runtime, so `libssl-3-*.dll` and
`libcrypto-3-*.dll` must be available on `PATH` or beside the executable.

## Build requirements

- Zig 0.17.1. This is a hard requirement of the build scripts.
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
the io_uring syscall set; restrictive seccomp profiles can prevent startup.
zcached reports the unsupported ring as a startup failure rather than silently
using a different network backend.

Use a persistent volume for snapshots, AOF, logs, and authentication files.
The container runs as the unprivileged `zcached` user.

## Verification coverage

CI runs native Debug tests on Linux x86_64/aarch64, macOS aarch64, and Windows
x86_64, and builds Debug, ReleaseSafe, and ReleaseFast variants including TLS.
A separate Linux x86_64 ThreadSanitizer smoke test runs the concurrent stress
workload. Windows ARM64 test binaries are cross-compiled and linked on
`windows-latest`; CI does not currently run native Windows ARM64 tests.
The macOS x86_64 release is built separately and is not covered by the native
test matrix.
