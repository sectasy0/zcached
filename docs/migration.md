# Migration and upgrade guide

## Scope

No pre-1.0 wire, persistence, C ABI, or configuration behavior is covered by a
stable compatibility promise. This guide applies when moving a development or
release-candidate deployment to 1.0.0.

## Before upgrade

1. Stop accepting writes and run `SAVE`.
2. Wait for `ASAVE` completion if a save is already in progress.
3. Back up the complete snapshot directory, AOF, `zcached.conf.zon`,
   `auth.zon`, TLS credentials, and the server log.
4. Record the output of `INFO`, `COMMAND COUNT`, and `DBSIZE`.
5. Build the new binary for the exact target platform and run its test suite.

Keep the old binary until the new instance has passed all post-upgrade checks.

## Configuration

Rename or verify all sections against the current example. Specifically:

- use `.workers` and `.max_clients` for admission capacity;
- use `.memory.limit` for live storage accounting;
- select AOF flush policy explicitly;
- configure `.snapshot.keep_last` (default 5) rather than deleting snapshots manually;
- set TLS credentials and verification mode explicitly;
- use `.auth` with a separate SHA-256 principal file;
- review request, pipeline, and response limits.

Unknown or malformed fields are startup errors. The 1.x policy for later
additions is documented in [compatibility.md](compatibility.md).

## Data recovery

Copy existing persistence paths, install 1.0.0, and start it while pointing to
the copied paths. Startup restores the newest valid snapshot, then replays the
AOF. If startup reports corruption or an unsupported persistence version, do
not delete or replace the files; preserve them and inspect the startup
diagnostic.

If an older AOF does not begin with a full-state `FLUSH` baseline and a snapshot
exists, startup warns and applies the legacy replay behavior. The files do not
record the snapshot's AOF position, so operations already in the snapshot can
be repeated. A baseline is then installed by replacing the copied AOF; it
preserves the recovered result, not necessarily the intended original state.
Keep an untouched backup and verify the data before allowing writes.

On later startups a baseline AOF supersedes the snapshot. With `.everysec` or
`.auto`, a crash can lose operations not yet made durable in the AOF even if a
newer snapshot happened to include them. `.no` disables AOF writes and replay.

After startup:

1. Compare `DBSIZE`.
2. Spot-check representative keys and TTLs.
3. Confirm `LASTSAVE` and the restored AOF state.
4. Write and read a canary key, then restart once to verify recovery.

## Client and C API migration

- Use the installed `include/zcached.h`; do not hand-code opaque C layouts.
- Check `zcached_client_abi_version()` before integration.
- Replace untyped status handling with `zcached_result`.
- Use constructors/accessors and release returned values with
  `zcached_value_free`.
- Use one client handle per thread.
- Configure reconnect, read/write/connect timeout, response-limit, and TLS
  options explicitly.

The native Zig client is the reference implementation for C API semantics.

## Rollback

If validation fails, stop 1.0.0 before another process writes to the data
files. Restore the pre-upgrade snapshot/AOF backup and use the original binary.
Do not roll a newer AOF backward across incompatible format versions.
