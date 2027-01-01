# Snapshot and AOF format compatibility

This document describes the on-disk formats currently implemented and sets
the compatibility policy that applies starting with zcached `1.0.0`. Before
`1.0.0`, persistence formats may change without a compatibility guarantee.
For value encodings, see [types.md](types.md).

## Snapshots

Snapshots are named `dump_<timestamp>.zcpf`. The reader selects the validly
named file with the newest timestamp in the configured snapshot directory.
The payload is one count-bearing format:

```text
zcpf%N\r\n
:<crc32>\r\n
<key><value>:<deadline>\r\n
...
```

`N` is the decimal entry count. Writers pad it with leading zeros to 20 digits,
so that it can be filled in after the entries have been streamed; readers must
accept any width. The CRC-32 is an eight-digit hexadecimal checksum of
all key, value, and deadline bytes after the checksum header. Every entry
includes an absolute Unix-millisecond deadline; `0` means no expiry. The
reader requires this header and checksum and rejects legacy or incomplete
files. It falls back to the newest older snapshot that passes validation. Only
damage causes this fallback. If a valid snapshot cannot be loaded for another
reason, such as a lack of system memory, or if every snapshot is damaged, startup
fails and leaves the files unchanged. `.memory.limit` does not apply while a
snapshot is loaded, so a server that saved at its limit can start again.

A snapshot holds the state of one instant although writes continue while it is
written: a shard is written out before the first later write changes it.

If the system clock has moved back, a new snapshot is named one second after
the newest existing one, so that it is still the one selected at the next start.

An unfinished snapshot is named `dump.zcpf.tmp`. The next start or save removes one that
a crash left behind.

After every successful manual or scheduled save, `keep_last` is applied to
the snapshot directory. The just-completed snapshot is always protected from
deletion so clock rollback or a file with a future timestamp cannot remove
the only newly validated save.

## Append-only file

The current AOF format is **AOF v1**. It is intentionally headerless for
compatibility with existing files. It consists of serialized command arrays,
each terminated by the byte `0x03`. An empty file is a valid empty journal.
Mutation records are encoded and allocated before changing memory. A failed
preflight therefore leaves storage untouched. A commit or flush failure is
fatal: the server rejects the command and begins shutdown instead of continuing
with a RAM/AOF divergence. Multi-key `MSET` stages all values and reserves all
destination shard capacity before installing any key.

Records describe effects that replay can reproduce. `INCR`, `DECR`, and `APPEND`
are journaled as `SET` when they created the key, and a successful `MSETNX` as
`MSET`: replay keeps expired values until it has finished, so it could not tell
that the original command had ignored one.

An AOF rewrite creates a full-state baseline beginning with `FLUSH`, followed
by `SET` records for stored values. Values with an expiry use the `PXAT`
absolute Unix-millisecond deadline argument. The baseline is streamed to
`<path>.rewrite` while mutations continue to be journaled to the current file.
Their records are then copied after the baseline. While the last of them are
copied and synced, new records stay in memory; an atomic rename then installs the
new file.

A record ends with the byte `0x03` after its command array. Readers follow the
declared lengths, so that byte may also occur inside values. Replay removes an
incomplete last record, as left by an interrupted write, before accepting new
writes. If the removed bytes contain `0x03`, they are first saved to
`<path>.torn`. A malformed complete record, or a damaged length followed by
intact records, aborts startup with the journal unchanged. Records carry no
checksum: a changed byte inside a value is not detected.

Successful AOF writes are synced before the buffered bytes are discarded.
After a write or sync failure, retrying a buffered AOF flush first removes
the incomplete or unconfirmed batch and writes it again from its original
offset. If the process crashes before retrying, a fully written record whose
sync failed may still be replayed; its durability was not confirmed.
After creating or renaming a file, zcached syncs its directory where the
platform supports it. On macOS it also flushes the drive cache.

A running server holds advisory locks on `<path>.lock` and on `.lock` in the
snapshot directory. A second server using either path refuses to start. The
operating system releases the locks when the process ends; the files remain.

## Recovery precedence

If AOF is enabled and starts with a baseline, startup rebuilds the state from it
alone, because the baseline's `FLUSH` would discard a snapshot anyway. A warning
is logged if a snapshot is newer than the last AOF write.

Otherwise the newest valid snapshot is restored first, independent of whether
snapshots are manual or scheduled, and the AOF, if enabled, is replayed over it.
Before accepting requests, the server then installs a full baseline.
For a legacy non-baseline journal and snapshot, the server logs a warning: the
files do not identify which journal mutations are already in the snapshot, so
non-idempotent operations may be repeated. Back up and verify the recovered state.
If there is no snapshot, startup continues with AOF-only recovery. When AOF is
disabled, recovery is snapshot-only.

## Compatibility guarantees

Starting with `1.0.0`, compatible 1.x releases must continue to read the
single `zcpf` snapshot format with its CRC header and AOF v1. Older binaries
are not guaranteed to read files written by newer releases, so downgrading
with existing persistence files is unsupported; back up data before upgrades.

An incompatible format must not silently reuse an existing identifier. It
requires a new explicit format version and a major release, and must retain a
reader for prior formats or provide a documented migration tool.

These guarantees cover format compatibility, not recovery from corruption.
Snapshot replay requires the CRC header and validates all entries; AOF replay
rejects a journal with malformed records.
