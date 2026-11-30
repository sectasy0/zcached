## Building from Source
### Prerequisites
- [zig](https://ziglang.org/download/) (0.17.1)
- Unix-based operating system (Linux, macOS). For Windows users, please refer to the `Docker` section below.

The network reactor supports aarch64 and x86_64. Linux must allow `io_uring_setup`
and provide the `IORING_FEAT_NODROP` and `IORING_FEAT_EXT_ARG` features. Containers
may need a seccomp policy that allows io_uring syscalls. A denied or unsupported
ring fails startup explicitly; there is no automatic threaded/epoll fallback.
macOS uses kqueue. `zig build test-io` exercises the actual native backend;
`zig build test` includes these tests alongside the existing unit suite.

The build generates libc and OpenSSL bindings with Zig's `translate-c` build
step; no checked-in generated bindings or additional Zig packages are required.
OpenSSL headers and libraries must be available when building TLS or the E2E
client. The static/shared client libraries also require OpenSSL because their
plain and TLS transports share one ABI.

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
zig build -Doptimize=ReleaseFast
# Build and install the TLS-enabled server variant.
zig build -Dtls-enabled=true
# Build versioned static/shared client libraries and the C header.
zig build client
```
Debug and ReleaseSafe builds retain the debug allocator and leak checks.

**4. Run the executable.**
```bash
./zig-out/bin/zcached
```
---

## Docker 🐳
> zcached source is available under `~/source` inside docker.

For production state volumes, resource limits, health checks, and service
supervision, see the [operations guide](operations.md).

### Prerequisites
- [Docker Compose](https://docs.docker.com/compose/install/)
- [docker-compose.yml](https://github.com/sectasy0/zcached/raw/master/docker-compose.yml)
- [zcached.conf.example](https://github.com/sectasy0/zcached/raw/master/zcached.conf.example)

### Steps
**1. Modify the config.**
- Rename the config file from `zcached.conf.example` to `zcached.conf`.
- Change the `address` field to `0.0.0.0`.
- Remove the addresses from the whitelist. The line should look like this: `whitelist=`.

**2. Run the container.**
> Remember to keep the `docker-compose.yml` and `zcached.conf` files in the same directory!
```bash
docker compose up
```

## Installation script

- [zig](https://ziglang.org/download/) (0.17.1)
- Unix-based operating system (Linux, macOS). For Windows users, please refer to the `Docker` section above.

This process is similar to building from source, but it simplifies the setup by using an installation script to compile and configure `zcached` to run with your system. If you prefer not to use systemd configuration, please refer to the instructions in the `Building from Source` section.

**1. Clone the repository.**
```bash
git clone https://github.com/sectasy0/zcached
```
**2. Run script.**
Ensure that `zig` is available in your system's PATH, or set the `ZIG_ENV` environment variable to specify the path to `zig` if necessary.
```bash
sh install.sh
```
**3. Start zcached.**
```bash
sudo systemctl start zcached.service
```
