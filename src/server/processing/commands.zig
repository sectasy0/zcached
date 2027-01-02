//! Dispatches decoded protocol commands to storage and persistence operations.
//! Returned values may own allocator-backed data; callers release them with `Handler.free`.

const std = @import("std");
const Metrics = @import("../metrics.zig");
const Deserializer = @import("../../protocol/deserializer.zig").Deserializer;

// Protocol types
const types = @import("../../protocol/types.zig");
const ZType = types.ZType;

// Storage
const Memory = @import("../storage/memory.zig");

// Processing / application logic
const registry = @import("../registry.zig");
const expiry_args = @import("../expiry.zig");
const Context = @import("../context.zig");
const Client = @import("../network/clients.zig").Client;

// Configuration and utilities
const Config = @import("../config.zig");
const Logger = @import("../logger.zig");

/// Executes commands against the shared application context.
pub const Handler = struct {
    /// Allocator used for result copies and temporary collections; `free` must use it too.
    allocator: std.mem.Allocator,

    /// Storage, persistence, logging, and configuration dependencies.
    context: Context,

    /// Journal record of the command being processed: the request itself, or
    /// `prepared_pending` if the command did not arrive in encoded form.
    pending_record: ?[]const u8 = null,
    prepared_pending: ?[]u8 = null,

    /// Whether the current command appended a journal record.
    journaled: bool = false,

    /// Whether commands succeeded whose journal records `commit` has not covered yet.
    uncommitted: bool = false,

    /// Commands and failures that the shared metrics do not include yet.
    unreported: Metrics.Batch = .{},
    replaying: bool = false,

    /// Connection that sends the commands; null when they do not come from the network.
    client: ?*const Client = null,

    /// Either a successful protocol value or the error that prevented execution.
    pub const Result = union(enum) {
        /// Successful result; some aggregate values own memory allocated by `allocator`.
        ok: ZType,

        /// Failure from validation, storage, serialization, or persistence.
        err: anyerror,
    };

    /// Creates a handler that borrows the supplied context and uses `allocator` for results.
    pub fn init(allocator: std.mem.Allocator, context: Context) Handler {
        return Handler{ .allocator = allocator, .context = context };
    }

    /// Executes a command and waits until its journal record is durable.
    /// The input is borrowed; returned owned results must be released with `free`.
    pub fn process(self: *Handler, command_set: *const std.array_list.Managed(ZType)) Result {
        var result = self.processUncommitted(command_set, null);
        self.commit() catch |err| {
            if (result == .ok) {
                self.free(command_set, &result);
            }

            return .{ .err = err };
        };

        return result;
    }

    /// Like `process`, but does not wait for the journal. The result must not reach
    /// a client before `commit` succeeded.
    /// `encoded` is the request that `command_set` was parsed from, if there is one.
    /// The journal takes it as it is, which saves encoding the command again.
    pub fn processUncommitted(
        self: *Handler,
        command_set: *const std.array_list.Managed(ZType),
        encoded: ?[]const u8,
    ) Result {
        self.journaled = false;
        self.pending_record = encoded;
        defer self.pending_record = null;

        const result = self.execute(command_set);
        if (result == .ok and self.journaled) {
            self.uncommitted = true;
        }

        return result;
    }

    /// Executes `SET key value` like `processUncommitted`, but without a parsed command.
    /// `encoded` is the request that contains the key and the value.
    pub fn setUncommitted(
        self: *Handler,
        key: []const u8,
        value: []const u8,
        encoded: []const u8,
    ) !void {
        if (!self.acceptsMutations()) return error.ServerShuttingDown;

        self.journaled = false;

        try self.context.resources.memory.fabric.putExpiringJournaled(
            key,
            .{ .str = value },
            0,
            self.record(encoded, null),
        );

        if (self.journaled) {
            self.uncommitted = true;
        }
    }

    /// Whether commands that may append to the journal can run. A journal failure or a
    /// shutdown stops them.
    fn acceptsMutations(self: *const Handler) bool {
        return self.replaying or
            self.context.resources.aof == null or
            self.context.running.load(.acquire);
    }

    /// Waits until the records of all commands processed so far are as durable as the
    /// configuration requires. No storage lock is held here, so one sync serves many
    /// clients. A failure stops the server.
    pub fn commit(self: *Handler) !void {
        if (!self.uncommitted) return;

        self.uncommitted = false;

        const aof = self.context.resources.aof orelse return;
        const commitRecords = aof.commit orelse return;
        commitRecords(aof.ptr) catch |err| {
            self.context.running.store(false, .release);
            return err;
        };
    }

    /// Adds the commands processed so far to the shared metrics.
    pub fn reportMetrics(self: *Handler) void {
        self.context.resources.metrics.commandsCompleted(&self.unreported);
    }

    /// Validates and dispatches a command array, borrowing it temporarily for AOF mutation logging.
    fn execute(self: *Handler, command_set: *const std.array_list.Managed(ZType)) Result {
        defer {
            if (self.prepared_pending) |prepared| {
                self.allocator.free(prepared);
            }

            self.prepared_pending = null;
        }

        // first element in command_set is command name and should be always str
        if (command_set.items.len == 0 or command_set.items[0] != .str) {
            return .{ .err = error.UnknownCommand };
        }

        const command_type = registry.parse(command_set.items[0].str) orelse {
            return .{ .err = error.UnknownCommand };
        };

        const spec = registry.spec(command_type);
        if (!spec.public and !self.replaying) return .{ .err = error.UnknownCommand };

        if (spec.mutates and self.pending_record == null) {
            self.prepared_pending = self.prepareCommand(command_set.items) catch |err| {
                return .{ .err = err };
            };

            self.pending_record = self.prepared_pending;
        }

        if (spec.ordered and !self.acceptsMutations()) {
            return .{ .err = error.ServerShuttingDown };
        }

        try switch (command_type) {
            .GET => {
                if (command_set.items.len != 2) return .{ .err = error.InvalidCommand };

                return self.get(command_set.items[1]);
            },
            // The request processor handles AUTH because it needs the session.
            .AUTH => return .{ .err = error.UnknownCommand },
            .GETEX => return self.getEx(command_set.items[1..]),
            .SET => {
                return self.set(command_set.items[1..]);
            },
            .GSET => {
                if (command_set.items.len != 3) return .{ .err = error.InvalidCommand };

                return self.getOrSet(command_set.items[1], command_set.items[2]);
            },
            .EXPIRE, .PEXPIREAT => {
                if (command_set.items.len != 3) return .{ .err = error.InvalidCommand };

                return self.expire(
                    command_set.items[1],
                    command_set.items[2],
                    command_type == .PEXPIREAT,
                );
            },
            .TTL, .PERSIST => {
                if (command_set.items.len != 2) return .{ .err = error.InvalidCommand };

                const key = command_set.items[1];
                if (key != .str) return .{ .err = error.KeyNotString };

                const memory = self.context.resources.memory;
                if (command_type == .TTL) return .{ .ok = .{ .int = memory.ttl(key.str) } };

                const changed = memory.fabric.persistJournaled(
                    key.str,
                    self.mutationRecord(),
                ) catch |err| return .{ .err = err };

                if (!changed) return .{ .ok = .{ .int = 0 } };

                return .{ .ok = .{ .int = 1 } };
            },
            .DELETE => {
                if (command_set.items.len != 2) return .{ .err = error.InvalidCommand };

                return self.delete(command_set.items[1]);
            },
            .SIZEOF => {
                if (command_set.items.len != 2) return .{ .err = error.InvalidCommand };

                return self.sizeof(command_set.items[1]);
            },
            .RENAME => {
                if (command_set.items.len != 3) return .{ .err = error.InvalidCommand };

                return self.rename(command_set.items[1], command_set.items[2]);
            },
            .ECHO => {
                if (command_set.items.len != 2) return .{ .err = error.InvalidCommand };

                switch (command_set.items[1]) {
                    .str => |text| return .{ .ok = .{ .str = text } },
                    .sstr => |text| return .{ .ok = .{ .sstr = text } },
                    // Maybe rename it to FieldNotString or ValueNotString?
                    else => return .{ .err = error.KeyNotString },
                }
            },
            .COPY => {
                if (command_set.items.len < 3) return .{ .err = error.InvalidCommand };
                if (command_set.items.len > 4) return .{ .err = error.InvalidCommand };

                return self.copy(command_set.items[1..command_set.items.len]);
            },
            .INFO => {
                if (command_set.items.len > 1) return .{ .err = error.InvalidCommand };

                return self.info();
            },
            .COMMAND => return self.commandList(command_set.items[1..]),
            .CLIENT => return self.clientInfo(command_set.items[1..]),
            .MGET => {
                if (command_set.items.len < 2) return .{ .err = error.InvalidArgs };

                return self.mget(command_set.items[1..command_set.items.len]);
            },
            .MSET => return self.mset(command_set.items[1..command_set.items.len]),
            .MSETNX => return self.msetnx(command_set.items[1..]),
            .INCR => {
                if (command_set.items.len != 2) return .{ .err = error.InvalidCommand };

                return self.increment(command_set.items[1], 1);
            },
            .DECR => {
                if (command_set.items.len != 2) return .{ .err = error.InvalidCommand };

                return self.increment(command_set.items[1], -1);
            },
            .APPEND => {
                if (command_set.items.len != 3) return .{ .err = error.InvalidCommand };

                return self.append(command_set.items[1], command_set.items[2]);
            },
            .PING => {
                if (command_set.items.len != 1) return .{ .err = error.InvalidCommand };

                return .{ .ok = .{ .sstr = "PONG" } };
            },
            .DBSIZE => {
                if (command_set.items.len != 1) return .{ .err = error.InvalidCommand };

                return .{ .ok = .{ .int = self.context.resources.memory.size() } };
            },
            .LASTSAVE => {
                if (command_set.items.len != 1) return .{ .err = error.InvalidCommand };

                return .{ .ok = .{ .int = self.context.resources.memory.lastSave() } };
            },
            .SAVE => {
                if (command_set.items.len != 1) return .{ .err = error.InvalidCommand };

                return self.save();
            },
            .ASAVE => {
                if (command_set.items.len != 1) return .{ .err = error.InvalidCommand };

                return self.asave();
            },
            .KEYS => {
                if (command_set.items.len != 1) return .{ .err = error.InvalidCommand };

                return self.zkeys();
            },
            .FLUSH => {
                if (command_set.items.len != 1) return .{ .err = error.InvalidCommand };

                return self.flush();
            },
        };
    }

    /// Returns an owned copy of a string-keyed value, or a key/type/storage error.
    fn get(self: *Handler, key: ZType) Result {
        if (key != .str) return .{ .err = error.KeyNotString };

        const value = self.context.resources.memory.getCopy(key.str, self.allocator) catch |err| {
            return .{ .err = err };
        };

        return .{ .ok = value };
    }

    fn getEx(self: *Handler, args: []const ZType) Result {
        if (args.len < 1) return .{ .err = error.InvalidCommand };

        const key = args[0];
        if (key != .str) return .{ .err = error.KeyNotString };

        var action: Memory.Fabric.GetExAction = .keep;
        var prepared: ?[]u8 = null;
        defer if (prepared) |bytes| self.allocator.free(bytes);

        const ExpiryOption = enum { persist, ex, px, exat, pxat };
        var selected: ?ExpiryOption = null;
        var expiry: ZType = .null;
        var index: usize = 1;
        while (index < args.len) {
            if (args[index] != .str) return .{ .err = error.InvalidCommand };

            const option = args[index].str;
            const current: ExpiryOption = if (std.ascii.eqlIgnoreCase(option, "PERSIST"))
                .persist
            else if (std.ascii.eqlIgnoreCase(option, "EX"))
                .ex
            else if (std.ascii.eqlIgnoreCase(option, "PX"))
                .px
            else if (std.ascii.eqlIgnoreCase(option, "EXAT"))
                .exat
            else if (std.ascii.eqlIgnoreCase(option, "PXAT"))
                .pxat
            else
                return .{ .err = error.InvalidCommand };

            if (selected) |previous| {
                if (previous != current) {
                    return .{ .err = error.InvalidCommand };
                }
            }

            selected = current;
            index += 1;
            if (current != .persist) {
                if (index == args.len) return .{ .err = error.InvalidCommand };

                expiry = args[index];
                index += 1;
            }
        }

        if (selected) |option| {
            if (option == .persist) {
                action = .persist;

                prepared = self.prepareCommand(&.{ .{ .str = "PERSIST" }, key }) catch |err| {
                    return .{ .err = err };
                };
            } else {
                const deadline = getExDeadline(
                    expiry,
                    option == .ex or option == .exat,
                    option == .ex or option == .px,
                );

                action = .{ .expire = deadline };

                if (deadline) |timestamp| {
                    prepared = self.prepareCommand(
                        &.{ .{ .str = "PEXPIREAT" }, key, .{ .int = timestamp } },
                    ) catch |err| {
                        return .{ .err = err };
                    };
                } else |_| {}
            }
        }

        const result = (self.context.resources.memory.fabric.getExJournaled(
            key.str,
            action,
            self.allocator,
            self.record(prepared orelse "", null),
        ) catch |err| {
            return .{ .err = err };
        }) orelse {
            return .{ .ok = .null };
        };

        return .{ .ok = result.value };
    }

    fn getExDeadline(value: ZType, seconds: bool, relative: bool) error{InvalidExpiry}!i64 {
        const amount = try expiry_args.parseExpiry(value);
        if (amount <= 0) return error.InvalidExpiry;

        const milliseconds = std.math.mul(
            i64,
            amount,
            if (seconds) 1000 else 1,
        ) catch return error.InvalidExpiry;

        if (!relative) return milliseconds;

        return std.math.add(i64, Memory.unixMillis(), milliseconds) catch error.InvalidExpiry;
    }

    /// Stores the value for a string key and records the successful mutation in the AOF.
    fn set(self: *Handler, args: []const ZType) Result {
        if (args.len != 2 and args.len != 4) return .{ .err = error.InvalidCommand };

        const key = args[0];
        if (key != .str) return .{ .err = error.KeyNotString };

        const value = args[1];
        const memory = self.context.resources.memory;
        if (args.len == 2) {
            memory.fabric.putExpiringJournaled(
                key.str,
                value,
                0,
                self.mutationRecord(),
            ) catch |err| return .{ .err = err };
        } else {
            if (args[2] != .str) return .{ .err = error.InvalidCommand };

            const duration = expiry_args.parseExpiry(args[3]) catch |err| return .{ .err = err };
            if (duration <= 0) return .{ .err = error.InvalidExpiry };

            const option = args[2].str;
            const deadline = if (self.replaying and std.ascii.eqlIgnoreCase(option, "PXAT"))
                duration
            else if (std.ascii.eqlIgnoreCase(option, "EX"))
                relativeDeadline(duration, 1000) catch |err| return .{ .err = err }
            else if (std.ascii.eqlIgnoreCase(option, "PX"))
                relativeDeadline(duration, 1) catch |err| return .{ .err = err }
            else
                return .{ .err = error.InvalidCommand };

            const prepared = self.prepareCommand(&.{
                .{ .str = "SET" },
                key,
                value,
                .{ .str = "PXAT" },
                .{ .int = deadline },
            }) catch |err| return .{ .err = err };
            defer self.allocator.free(prepared);

            memory.fabric.putExpiringJournaled(
                key.str,
                value,
                deadline,
                self.record(prepared, null),
            ) catch |err| return .{ .err = err };
        }

        return .{ .ok = .{ .sstr = "OK" } };
    }

    fn getOrSet(self: *Handler, key: ZType, fallback: ZType) Result {
        if (key != .str) return .{ .err = error.KeyNotString };

        const prepared = self.prepareCommand(&.{ .{ .str = "SET" }, key, fallback }) catch |err|
            return .{ .err = err };
        defer self.allocator.free(prepared);

        // Replay must apply the write even if an expired historical value still exists.
        const result = self.context.resources.memory.fabric.getOrSetJournaled(
            key.str,
            fallback,
            self.allocator,
            self.record(prepared, null),
        ) catch |err|
            return .{ .err = err };

        return .{ .ok = result.value };
    }

    fn relativeDeadline(duration: i64, scale: i64) error{InvalidExpiry}!i64 {
        const milliseconds = std.math.mul(i64, duration, scale) catch return error.InvalidExpiry;
        return std.math.add(i64, Memory.unixMillis(), milliseconds) catch error.InvalidExpiry;
    }

    fn expire(self: *Handler, key: ZType, value: ZType, absolute: bool) Result {
        if (key != .str) return .{ .err = error.KeyNotString };

        const expiry = expiry_args.parseExpiry(value) catch |err| return .{ .err = err };
        const deadline = if (expiry <= 0 or absolute)
            @max(expiry, 0)
        else
            relativeDeadline(expiry, 1000) catch |err| return .{ .err = err };

        const prepared = self.prepareCommand(&.{
            .{ .str = "PEXPIREAT" },
            key,
            .{ .int = deadline },
        }) catch |err|
            return .{ .err = err };
        defer self.allocator.free(prepared);

        const changed = self.context.resources.memory.fabric.expireAtJournaled(
            key.str,
            deadline,
            self.record(prepared, null),
        ) catch |err| return .{ .err = err };

        if (!changed) return .{ .ok = .{ .int = 0 } };

        return .{ .ok = .{ .int = 1 } };
    }

    /// Deletes an existing key and records the mutation; returns `NotFound` if absent.
    fn delete(self: *Handler, key: ZType) Result {
        if (key != .str) return .{ .err = error.KeyNotString };

        const result = self.context.resources.memory.fabric.deleteJournaled(
            key.str,
            self.mutationRecord(),
        ) catch |err| return .{ .err = err };

        if (result) {
            return .{ .ok = .{ .sstr = "OK" } };
        } else {
            return .{ .err = error.NotFound };
        }
    }

    /// Clears storage and records the flush operation for replay.
    fn flush(self: *Handler) Result {
        self.context.resources.memory.fabric.flushJournaled(
            self.mutationRecord(),
        ) catch |err| return .{ .err = err };

        return .{ .ok = .{ .sstr = "OK" } };
    }

    /// Saves non-empty in-memory data through the configured persistence handler.
    fn save(self: *Handler) Result {
        const size = self.context.resources.memory.save() catch |err| {
            self.context.resources.logger.err("# failed to save data: {any}", .{err});

            return .{ .err = error.SaveFailure };
        };

        self.context.resources.logger.debug("# saved {d} bytes", .{size});

        if (size > 0) return .{ .ok = .{ .sstr = "OK" } };

        return .{ .err = error.SaveFailure };
    }

    /// Queues a snapshot without waiting for encoding or filesystem I/O.
    fn asave(self: *Handler) Result {
        const resources = self.context.resources;
        resources.memory.saveAsync(resources.snapshot_agent orelse resources.agent) catch |err| {
            return .{ .err = err };
        };

        return .{ .ok = .{ .sstr = "OK" } };
    }

    /// Builds an owned map of requested values, substituting null for missing keys.
    /// On failure, frees all values accumulated before returning the error.
    fn mget(self: *Handler, keys: []ZType) Result {
        for (keys) |key| {
            if (key != .str) return .{ .err = error.KeyNotString };
        }

        var result = ZType.Map.init(self.allocator);
        self.collectValues(keys, &result) catch |err| {
            self.freeMapValues(&result);
            return .{ .err = err };
        };

        return .{ .ok = .{ .map = result } };
    }

    /// Copies the value of every distinct key, or null, until the response would become too large.
    fn collectValues(self: *Handler, keys: []const ZType, result: *ZType.Map) !void {
        var copy_state: BoundedCopy = .{
            .allocator = self.allocator,
            .remaining = self.maxResponse(),
        };

        for (keys) |key| {
            const entry = try result.getOrPut(key.str);
            if (entry.found_existing) continue;

            entry.value_ptr.* = .null;
            try copy_state.reserve(key);

            self.context.resources.memory.withValue(
                key.str,
                &copy_state,
                BoundedCopy.copy,
            ) catch |err| switch (err) {
                error.NotFound => {
                    try copy_state.reserve(.null);
                    continue;
                },
                else => return err,
            };

            entry.value_ptr.* = copy_state.value;
        }
    }

    /// Copies stored values while their encoded size stays within the response limit.
    const BoundedCopy = struct {
        allocator: std.mem.Allocator,
        remaining: usize,
        value: ZType = .null,

        fn reserve(self: *BoundedCopy, value: ZType) !void {
            const length = try Deserializer.encodedLen(value);
            if (length > self.remaining) return error.ResponseTooLarge;

            self.remaining -= length;
        }

        fn copy(self: *BoundedCopy, value: ZType) !void {
            try self.reserve(value);
            self.value = try types.ztype_copy(value, self.allocator);
        }
    };

    fn maxResponse(self: *const Handler) usize {
        const limit = self.context.config.network.max_response_bytes;
        return if (limit == 0) std.math.maxInt(usize) else limit;
    }

    /// Stores alternating key/value arguments and appends each successful pair as a SET.
    /// Requires at least one pair and an even number of entries.
    fn mset(self: *Handler, entries: []ZType) Result {
        if (entries.len == 0 or entries.len & 1 == 1) return .{ .err = error.InvalidArgs };

        for (entries, 0..) |entry, index| {
            if (index & 1 == 1 or index + 1 == entries.len) continue;
            if (entry != .str) return .{ .err = error.KeyNotString };
        }

        self.context.resources.memory.fabric.putAllJournaled(
            entries,
            self.mutationRecord(),
        ) catch |err| return .{ .err = err };

        return .{ .ok = .{ .sstr = "OK" } };
    }

    /// Atomically stores all pairs only when every requested key is absent.
    fn msetnx(self: *Handler, entries: []ZType) Result {
        if (entries.len == 0 or entries.len & 1 == 1) return .{ .err = error.InvalidArgs };

        var index: usize = 0;
        while (index < entries.len) : (index += 2) {
            if (entries[index] != .str) return .{ .err = error.KeyNotString };
        }

        // Replay cannot tell which keys had expired, so journal the effect.
        const effect = std.mem.concat(
            self.allocator,
            ZType,
            &.{ &.{.{ .str = "MSET" }}, entries },
        ) catch |err|
            return .{ .err = err };
        defer self.allocator.free(effect);

        const prepared = self.prepareCommand(effect) catch |err| return .{ .err = err };
        defer self.allocator.free(prepared);

        const inserted = self.context.resources.memory.fabric.putAllIfAbsentJournaled(
            entries,
            self.record(prepared, null),
        ) catch |err|
            return .{ .err = err };

        if (!inserted) return .{ .ok = .{ .int = 0 } };

        return .{ .ok = .{ .int = 1 } };
    }

    fn increment(self: *Handler, key: ZType, delta: i64) Result {
        if (key != .str) return .{ .err = error.KeyNotString };

        const creation = self.prepareCommand(&.{
            .{ .str = "SET" },
            key,
            .{ .int = delta },
        }) catch |err|
            return .{ .err = err };
        defer self.allocator.free(creation);

        const update = self.context.resources.memory.fabric.incrementJournaled(
            key.str,
            delta,
            self.record(self.pending_record orelse "", creation),
        ) catch |err|
            return .{ .err = err };

        return .{ .ok = .{ .int = update.result } };
    }

    fn append(self: *Handler, key: ZType, suffix: ZType) Result {
        if (key != .str) return .{ .err = error.KeyNotString };

        const suffix_bytes: []const u8 = switch (suffix) {
            .str, .sstr => |value| value,
            else => return .{ .err = error.InvalidType },
        };

        const creation = self.prepareCommand(&.{
            .{ .str = "SET" },
            key,
            .{ .str = suffix_bytes },
        }) catch |err|
            return .{ .err = err };
        defer self.allocator.free(creation);

        const update = self.context.resources.memory.fabric.appendJournaled(
            key.str,
            suffix_bytes,
            self.maxAppended(),
            self.record(self.pending_record orelse "", creation),
        ) catch |err|
            return .{ .err = err };

        return .{ .ok = .{ .int = @intCast(update.result) } };
    }

    /// Longest string that APPEND may produce. No other command can store a longer one,
    /// because it has to fit in a request. The journal may be older than the setting.
    fn maxAppended(self: *const Handler) usize {
        const limit = self.context.config.max_request_size;
        return if (limit == 0 or self.replaying) std.math.maxInt(usize) else limit;
    }

    /// Returns an owned array containing copies of all storage keys.
    /// Checks the response limit before copying any of them.
    fn zkeys(self: *Handler) Result {
        const result = self.collectKeys() catch |err| return .{ .err = err };
        return .{ .ok = .{ .array = result } };
    }

    fn collectKeys(self: *Handler) !ZType.Array {
        var keys = self.context.resources.memory.iterator();
        defer keys.deinit();

        // Most replies that are too large are rejected without visiting the keys.
        const shortest_key = "$0\r\n\r\n".len;
        var remaining = self.maxResponse();
        if (keys.keyBytes() +| keys.count() *| shortest_key > remaining) {
            return error.ResponseTooLarge;
        }

        var measured = keys;
        var count: usize = 0;
        while (measured.next()) |entry| : (count += 1) {
            const length = try Deserializer.encodedLen(.{ .str = entry.key });
            if (length > remaining) return error.ResponseTooLarge;

            remaining -= length;
        }

        var result = try ZType.Array.initCapacity(self.allocator, count);
        errdefer {
            var owned: ZType = .{ .array = result };
            types.ztype_free(&owned, self.allocator);
        }

        while (keys.next()) |entry| {
            result.appendAssumeCapacity(.{ .str = try self.allocator.dupe(u8, entry.key) });
        }

        return result;
    }

    /// Returns the encoded size of the value at a string key.
    fn sizeof(self: *Handler, key: ZType) Result {
        if (key != .str) return .{ .err = error.KeyNotString };

        const value_size = self.context.resources.memory.valueSize(key.str) catch |err| {
            return .{ .err = err };
        };

        return .{ .ok = .{ .int = @intCast(value_size) } };
    }

    /// Renames a string key and records the mutation; both arguments must be strings.
    fn rename(self: *Handler, key: ZType, value: ZType) Result {
        if (key != .str or value != .str) {
            return .{ .err = error.KeyNotString };
        }

        self.context.resources.memory.fabric.renameJournaled(
            key.str,
            value.str,
            self.mutationRecord(),
        ) catch |err| {
            return .{ .err = err };
        };

        return .{ .ok = .{ .sstr = "OK" } };
    }

    /// Copies a key to a destination, accepting only the optional `REPLACE` modifier.
    fn copy(self: *Handler, entries: []ZType) Result {
        if (entries[0] != .str or entries[1] != .str) {
            return .{ .err = error.KeyNotString };
        }

        const replace = entries.len > 2;
        if (replace and (entries[2] != .str or !registry.isReplace(entries[2].str))) {
            return .{ .err = error.InvalidCommand };
        }

        const prepared = self.prepareCommand(&.{
            .{ .str = "COPY" },
            entries[0],
            entries[1],
            .{ .str = "REPLACE" },
        }) catch |err|
            return .{ .err = err };
        defer self.allocator.free(prepared);

        // Replay may still have the destination's historical, now-expired value.
        self.context.resources.memory.fabric.copyJournaled(
            entries[0].str,
            entries[1].str,
            replace,
            self.record(prepared, null),
        ) catch |err| {
            return .{ .err = err };
        };

        return .{ .ok = .{ .str = "OK" } };
    }

    /// Returns server identity and key-space/resource metadata.
    fn info(self: *Handler) Result {
        self.reportMetrics();

        const text = std.fmt.allocPrint(
            self.allocator,
            "# Server\r\n" ++
                "zcached_version:{s}\r\n" ++
                "workers:{d}\r\n" ++
                "max_clients:{d}\r\n" ++
                "tls_enabled:{s}\r\n" ++
                "\r\n" ++
                "# Connections\r\n" ++
                "connections_accepted_total:{d}\r\n" ++
                "connections_active:{d}\r\n" ++
                "connections_closed_total:{d}\r\n" ++
                "connections_rejected_total:{d}\r\n" ++
                "read_timeouts_total:{d}\r\n" ++
                "auth_timeouts_total:{d}\r\n" ++
                "request_limit_rejections_total:{d}\r\n" ++
                "\r\n" ++
                "# Auth\r\n" ++
                "auth_generation:{d}\r\n" ++
                "auth_reload_total:{d}\r\n" ++
                "auth_reload_failures_total:{d}\r\n" ++
                "\r\n" ++
                "# Traffic\r\n" ++
                "commands_total:{d}\r\n" ++
                "command_errors_total:{d}\r\n" ++
                "auth_failures_total:{d}\r\n" ++
                "authorization_denials_total:{d}\r\n" ++
                "malformed_requests_total:{d}\r\n" ++
                "memory_limit_rejections_total:{d}\r\n" ++
                "response_limit_rejections_total:{d}\r\n" ++
                "request_bytes_total:{d}\r\n" ++
                "response_bytes_total:{d}\r\n" ++
                "response_batches_total:{d}\r\n" ++
                "write_errors_total:{d}\r\n" ++
                "\r\n" ++
                "# Persistence\r\n" ++
                "aof_enabled:{s}\r\n" ++
                "last_save_timestamp:{d}\r\n" ++
                "save_in_progress:{s}\r\n" ++
                "\r\n" ++
                "# Keyspace\r\n" ++
                "db_keys:{d}\r\n" ++
                "used_memory:{d}\r\n" ++
                "memory_limit:{d}\r\n",
            .{
                @import("../../version.zig").string,
                self.context.config.workers,
                self.context.config.max_clients,
                if (self.context.config.tls.enabled) "1" else "0",
                self.context.resources.metrics.connections_accepted.load(.monotonic),
                self.context.resources.metrics.connections_active.load(.monotonic),
                self.context.resources.metrics.connections_closed.load(.monotonic),
                self.context.resources.metrics.connections_rejected.load(.monotonic),
                self.context.resources.metrics.read_timeouts_total.load(.monotonic),
                self.context.resources.metrics.auth_timeouts_total.load(.monotonic),
                self.context.resources.metrics.request_limit_rejections_total.load(.monotonic),
                self.context.resources.auth.currentGeneration(),
                self.context.resources.metrics.auth_reload_total.load(.monotonic),
                self.context.resources.metrics.auth_reload_failures_total.load(.monotonic),
                self.context.resources.metrics.commands_total.load(.monotonic),
                self.context.resources.metrics.command_errors_total.load(.monotonic),
                self.context.resources.metrics.auth_failures_total.load(.monotonic),
                self.context.resources.metrics.authorization_denials_total.load(.monotonic),
                self.context.resources.metrics.malformed_requests_total.load(.monotonic),
                self.context.resources.metrics.memory_limit_rejections_total.load(.monotonic),
                self.context.resources.metrics.response_limit_rejections_total.load(.monotonic),
                self.context.resources.metrics.request_bytes_total.load(.monotonic),
                self.context.resources.metrics.response_bytes_total.load(.monotonic),
                self.context.resources.metrics.response_batches_total.load(.monotonic),
                self.context.resources.metrics.write_errors_total.load(.monotonic),
                if (self.context.config.aof.flush_strategy == .no) "0" else "1",
                self.context.resources.memory.lastSave(),
                if (self.context.resources.memory.isSaveInProgress()) "1" else "0",
                self.context.resources.memory.size(),
                self.context.resources.memory.memoryUsed(),
                self.context.resources.memory.fabric.limit,
            },
        ) catch |err| return .{ .err = err };

        return .{ .ok = .{ .str = text } };
    }

    /// Lists public commands or reports the command count.
    fn commandList(self: *Handler, args: []ZType) Result {
        const names = registry.public_names;
        if (args.len == 1 and args[0] == .str and std.ascii.eqlIgnoreCase(args[0].str, "COUNT")) {
            return .{ .ok = .{ .int = @intCast(names.len) } };
        }

        if (args.len != 0) return .{ .err = error.InvalidCommand };

        var result = ZType.Array.initCapacity(self.allocator, names.len) catch |err|
            return .{ .err = err };
        errdefer {
            var owned: ZType = .{ .array = result };
            types.ztype_free(&owned, self.allocator);
        }

        for (names) |name| {
            result.appendAssumeCapacity(.{
                .str = self.allocator.dupe(u8, name) catch |err| return .{ .err = err },
            });
        }

        return .{ .ok = .{ .array = result } };
    }

    /// Lists the connected clients or returns the id of this connection.
    fn clientInfo(self: *Handler, args: []ZType) Result {
        if (args.len == 1 and args[0] == .str) {
            if (std.ascii.eqlIgnoreCase(args[0].str, "LIST")) {
                const described = if (self.client) |client|
                    client.registry.describe(self.allocator)
                else
                    self.allocator.dupe(u8, "id=0 addr=unknown name=\r\n");

                const list = described catch |err| return .{ .err = err };

                return .{ .ok = .{ .str = list } };
            }

            if (std.ascii.eqlIgnoreCase(args[0].str, "ID")) {
                return .{ .ok = .{ .int = if (self.client) |client| client.id else 0 } };
            }
        }

        return .{ .err = error.InvalidCommand };
    }

    /// Journal record for a storage mutator, see `Fabric.Record`. The mutator journals
    /// `creation` instead of `bytes` if it created the key.
    fn record(self: *Handler, bytes: []const u8, creation: ?[]const u8) Memory.Fabric.Record {
        if (self.context.resources.aof == null) return .{};

        return .{ .context = self, .append = appendRecord, .bytes = bytes, .creation = creation };
    }

    /// Record of the command as it was received.
    fn mutationRecord(self: *Handler) Memory.Fabric.Record {
        return self.record(self.pending_record orelse "", null);
    }

    fn appendRecord(context: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *Handler = @ptrCast(@alignCast(context));
        const aof = self.context.resources.aof orelse return;
        if (bytes.len == 0) return error.InvalidCommand;

        aof.appendBytes(bytes) catch |err| {
            self.context.running.store(false, .release);
            return err;
        };

        self.journaled = true;
    }

    /// Serializes a command for the AOF; returns an empty slice if there is none.
    fn prepareCommand(self: *Handler, command: []const ZType) ![]u8 {
        if (self.context.resources.aof == null) return self.allocator.alloc(u8, 0);

        var output = std.array_list.Managed(u8).init(self.allocator);
        errdefer output.deinit();

        try Deserializer.writeArray(&output, command);
        try output.append(@import("../network/consts.zig").EXT_CHAR);

        return output.toOwnedSlice();
    }

    /// Releases allocator-owned data in a successful result according to its command kind.
    /// Does not free the borrowed command arguments; call only for successful results.
    pub fn free(
        self: *Handler,
        command_set: *const std.array_list.Managed(ZType),
        result: *Result,
    ) void {
        const command = registry.parse(command_set.items[0].str) orelse return;

        switch (registry.spec(command).result) {
            .none => {},
            .value => types.ztype_free(&result.ok, self.allocator),
            .map_values => self.freeMapValues(&result.ok.map),
        }
    }

    /// Frees every owned map value and then the map's backing storage.
    fn freeMapValues(self: *Handler, map: *ZType.Map) void {
        var iterator = map.iterator();
        while (iterator.next()) |entry| {
            types.ztype_free(entry.value_ptr, self.allocator);
        }

        map.deinit();
    }
};
