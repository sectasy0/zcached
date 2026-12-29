## Building from Source
### Prerequisites
- [zig](https://ziglang.org/download/) 0.17.1 or a later 0.17 release
- Linux, macOS, or Windows 10 1809 and newer.

The network reactor supports aarch64 and x86_64. Linux must allow `io_uring_setup`
and provide the `IORING_FEAT_NODROP` and `IORING_FEAT_EXT_ARG` features. Docker's
default seccomp profile blocks io_uring; see [Docker](operations.md#docker). A denied or unsupported
ring fails startup explicitly; there is no automatic threaded/epoll fallback.
macOS uses kqueue. Windows uses an IOCP/overlapped WinSock reactor and loads
OpenSSL 3 DLLs dynamically for TLS. `zig build test-io` exercises the actual native backend;
`zig build test` includes these tests alongside the existing unit suite.

The build generates libc and Unix OpenSSL bindings with Zig's `translate-c`
step; no checked-in generated bindings or additional Zig packages are required.
On Unix, OpenSSL headers and libraries must be available when building TLS or
the E2E client. On Windows, OpenSSL is a runtime dependency and must be present
as `libssl-3-*.dll` and `libcrypto-3-*.dll`; no compiler-time import library is
required.

### Steps
**1. Clone the repository.**
```bash
git clone https://github.com/sectasy0/zcached
```
**2. Navigate into the project directory.**
```bash
cd zcached
```
**3. Build the project.**
```bash
# Build the plaintext server (TLS remains unavailable in this binary).
zig build
# Production build: optimized code and the scalable SMP allocator.
zig build -Doptimize=fast
# Build and install the TLS-enabled server variant.
zig build -Dtls-enabled=true
# Build versioned static/shared client libraries and the C header.
zig build client
```
Builds with `-Doptimize=debug` (the default) and `-Doptimize=safe` retain the debug allocator and leak checks.

**4. Run the executable.**
```bash
./zig-out/bin/zcached
```
---

## Docker 🐳
For volumes, the seccomp profile, exposing the port, and TLS, see the
[operations guide](operations.md#docker).

### Prerequisites
- [Docker Compose](https://docs.docker.com/compose/install/)
- A clone of this repository, or `docker-compose.yml` together with the files
  `docker/zcached.conf.zon` and `docker/seccomp.json` in the same layout.

### Steps
**1. Adjust the configuration if needed.**

`docker/zcached.conf.zon` is mounted at `/etc/zcached/zcached.conf.zon`. It listens on
all addresses inside the container. The published port is bound to `127.0.0.1` on
the host, so only this machine can connect.

**2. Run the container.**
```bash
docker compose up -d
docker compose exec server zcached-cli PING
```

## Installation script

- [zig](https://ziglang.org/download/) 0.17.1 or a later 0.17 release
- Linux with systemd

This process is similar to building from source, but it simplifies the setup by using an installation script to compile and configure `zcached` to run with your system. If you prefer not to use systemd configuration, please refer to the instructions in the `Building from Source` section.

**1. Clone the repository.**
```bash
git clone https://github.com/sectasy0/zcached
```
**2. Run script.**
Ensure that `zig` is available in your system's PATH, or set the `ZIG_PATH` environment variable to the path of the `zig` executable. The script needs root; with `sudo` it compiles as the calling user.
```bash
sudo ZIG_PATH="$(command -v zig)" ./install.sh
```
**3. Start zcached.**
```bash
sudo systemctl start zcached.service
```

On Windows, build and run the native binaries directly. For TLS, ensure the
OpenSSL 3 runtime DLLs are installed on `PATH`.

```powershell
zig build -Dtls-enabled=true -Doptimize=fast
.\zig-out\bin\zcached_tls.exe --config-path .\zcached.conf.zon
.\zig-out\bin\zcached-cli.exe --host 127.0.0.1 --port 7556 PING
```

The Unix `--daemon` option is intentionally rejected on Windows. Use Task
Scheduler or a Windows service manager for background supervision.
