//! Dispatches decoded protocol commands to storage and persistence operations.
//! Returned values may own allocator-backed data; callers release them with `Handler.free`.

const std = @import("std");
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
    /// Command currently being processed, borrowed only until `process` returns.
    pending_command: ?[]const ZType = null,
    prepared_pending: ?[]u8 = null,
    /// Whether the current command appended a journal record.
    journaled: bool = false,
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
        self.journaled = false;
        var result = self.execute(command_set);
        if (result != .ok or !self.journaled) return result;

        // Wait after releasing the mutation lock, so that one sync serves many clients.
        const aof = self.context.resources.aof orelse return result;
        const commit = aof.commit orelse return result;
        commit(aof.ptr) catch |err| {
            self.context.running.store(false, .release);
            self.free(command_set, &result);
            return .{ .err = err };
        };
        return result;
    }

    /// Validates and dispatches a command array, borrowing it temporarily for AOF mutation logging.
    fn execute(self: *Handler, command_set: *const std.array_list.Managed(ZType)) Result {
        self.pending_command = command_set.items;
        defer {
            self.pending_command = null;
            if (self.prepared_pending) |prepared| self.allocator.free(prepared);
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
        if (spec.mutates) {
            self.prepared_pending = self.prepareCommand(command_set.items) catch |err| {
                return .{ .err = err };
            };
        }

        const ordered = self.context.resources.aof != null and !self.replaying and spec.ordered;
        if (ordered) {
            self.context.resources.memory.mutation_lock.lock();
        }
        defer if (ordered) self.context.resources.memory.mutation_lock.unlock();

        if (ordered and !self.context.running.load(.acquire)) {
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
                return self.expire(command_set.items[1], command_set.items[2], command_type == .PEXPIREAT);
            },
            .TTL, .PERSIST => {
                if (command_set.items.len != 2) return .{ .err = error.InvalidCommand };
                const key = command_set.items[1];
                if (key != .str) return .{ .err = error.KeyNotString };
                const memory = self.context.resources.memory;
                if (command_type == .TTL) return .{ .ok = .{ .int = memory.ttl(key.str) } };
                if (!memory.persist(key.str)) return .{ .ok = .{ .int = 0 } };
                self.appendMutation() catch |err| return .{ .err = err };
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
                    else => return .{ .err = error.KeyNotString }, // Maybe rename it to FieldNotString or ValueNotString?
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
            if (selected) |previous| if (previous != current)
                return .{ .err = error.InvalidCommand };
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
                const deadline = getExDeadline(expiry, option == .ex or option == .exat, option == .ex or option == .px);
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

        var result = (self.context.resources.memory.getEx(key.str, action, self.allocator) catch |err| {
            return .{ .err = err };
        }) orelse {
            return .{ .ok = .null };
        };

        if (result.changed) {
            self.appendPrepared(prepared.?) catch |err| {
                types.ztype_free(&result.value, self.allocator);
                return .{ .err = err };
            };
        }
        return .{ .ok = result.value };
    }

    fn getExDeadline(value: ZType, seconds: bool, relative: bool) error{InvalidExpiry}!i64 {
        const amount = try expiry_args.parseExpiry(value);
        if (amount <= 0) return error.InvalidExpiry;
        const milliseconds = std.math.mul(i64, amount, if (seconds) 1000 else 1) catch return error.InvalidExpiry;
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
            memory.put(key.str, value) catch |err| return .{ .err = err };
            self.appendMutation() catch |err| return .{ .err = err };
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
                .{ .str = "SET" }, key, value, .{ .str = "PXAT" }, .{ .int = deadline },
            }) catch |err| return .{ .err = err };
            defer self.allocator.free(prepared);
            memory.putExpiring(key.str, value, deadline) catch |err| return .{ .err = err };
            self.appendPrepared(prepared) catch |err|
                return .{ .err = err };
        }
        return .{ .ok = .{ .sstr = "OK" } };
    }

    fn getOrSet(self: *Handler, key: ZType, fallback: ZType) Result {
        if (key != .str) return .{ .err = error.KeyNotString };
        const prepared = self.prepareCommand(&.{ .{ .str = "SET" }, key, fallback }) catch |err|
            return .{ .err = err };
        defer self.allocator.free(prepared);
        var result = self.context.resources.memory.getOrSet(key.str, fallback, self.allocator) catch |err|
            return .{ .err = err };
        if (result.inserted) {
            // Replay must apply the write even if an expired historical value still exists.
            self.appendPrepared(prepared) catch |err| {
                types.ztype_free(&result.value, self.allocator);
                return .{ .err = err };
            };
        }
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
        const prepared = self.prepareCommand(&.{ .{ .str = "PEXPIREAT" }, key, .{ .int = deadline } }) catch |err|
            return .{ .err = err };
        defer self.allocator.free(prepared);
        if (!self.context.resources.memory.expireAt(key.str, deadline)) return .{ .ok = .{ .int = 0 } };
        self.appendPrepared(prepared) catch |err|
            return .{ .err = err };
        return .{ .ok = .{ .int = 1 } };
    }

    /// Deletes an existing key and records the mutation; returns `NotFound` if absent.
    fn delete(self: *Handler, key: ZType) Result {
        if (key != .str) return .{ .err = error.KeyNotString };
        const result = self.context.resources.memory.delete(key.str);

        if (result) {
            self.appendMutation() catch |err| return .{ .err = err };
            return .{ .ok = .{ .sstr = "OK" } };
        } else {
            return .{ .err = error.NotFound };
        }
    }

    /// Clears storage and records the flush operation for replay.
    fn flush(self: *Handler) Result {
        self.context.resources.memory.flush();
        self.appendMutation() catch |err| return .{ .err = err };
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
        resources.memory.saveAsync(resources.snapshot_agent orelse resources.agent) catch |err|
            return .{ .err = err };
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
        var copy_state: BoundedCopy = .{ .allocator = self.allocator, .remaining = self.maxResponse() };
        for (keys) |key| {
            const entry = try result.getOrPut(key.str);
            if (entry.found_existing) continue;
            entry.value_ptr.* = .null;
            try copy_state.reserve(key);
            self.context.resources.memory.withValue(key.str, &copy_state, BoundedCopy.copy) catch |err| switch (err) {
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
        self.context.resources.memory.putAll(entries) catch |err| return .{ .err = err };
        self.appendMutation() catch |err| return .{ .err = err };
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
        const effect = std.mem.concat(self.allocator, ZType, &.{ &.{.{ .str = "MSET" }}, entries }) catch |err|
            return .{ .err = err };
        defer self.allocator.free(effect);
        const prepared = self.prepareCommand(effect) catch |err| return .{ .err = err };
        defer self.allocator.free(prepared);
        const inserted = self.context.resources.memory.putAllIfAbsent(entries) catch |err|
            return .{ .err = err };
        if (!inserted) return .{ .ok = .{ .int = 0 } };
        self.appendPrepared(prepared) catch |err| return .{ .err = err };
        return .{ .ok = .{ .int = 1 } };
    }

    fn increment(self: *Handler, key: ZType, delta: i64) Result {
        if (key != .str) return .{ .err = error.KeyNotString };
        const creation = self.prepareCommand(&.{ .{ .str = "SET" }, key, .{ .int = delta } }) catch |err|
            return .{ .err = err };
        defer self.allocator.free(creation);
        const update = self.context.resources.memory.increment(key.str, delta) catch |err|
            return .{ .err = err };
        self.appendUpdate(update.created, creation) catch |err| return .{ .err = err };
        return .{ .ok = .{ .int = update.result } };
    }

    fn append(self: *Handler, key: ZType, suffix: ZType) Result {
        if (key != .str) return .{ .err = error.KeyNotString };
        const suffix_bytes: []const u8 = switch (suffix) {
            .str, .sstr => |value| value,
            else => return .{ .err = error.InvalidType },
        };
        const creation = self.prepareCommand(&.{ .{ .str = "SET" }, key, .{ .str = suffix_bytes } }) catch |err|
            return .{ .err = err };
        defer self.allocator.free(creation);
        const update = self.context.resources.memory.append(key.str, suffix_bytes) catch |err|
            return .{ .err = err };
        self.appendUpdate(update.created, creation) catch |err| return .{ .err = err };
        return .{ .ok = .{ .int = @intCast(update.result) } };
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

        var measured = keys;
        var count: usize = 0;
        var remaining = self.maxResponse();
        while (measured.next()) |entry| : (count += 1) {
            const length = try Deserializer.encodedLen(.{ .str = entry.key_ptr.* });
            if (length > remaining) return error.ResponseTooLarge;
            remaining -= length;
        }

        var result = try ZType.Array.initCapacity(self.allocator, count);
        errdefer {
            var owned: ZType = .{ .array = result };
            types.ztype_free(&owned, self.allocator);
        }
        while (keys.next()) |entry|
            result.appendAssumeCapacity(.{ .str = try self.allocator.dupe(u8, entry.key_ptr.*) });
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

        self.context.resources.memory.rename(key.str, value.str) catch |err| {
            return .{ .err = err };
        };

        self.appendMutation() catch |err| return .{ .err = err };
        return .{ .ok = .{ .sstr = "OK" } };
    }

    /// Copies a key to a destination, accepting only the optional `REPLACE` modifier.
    fn copy(self: *Handler, entries: []ZType) Result {
        if (entries[0] != .str or entries[1] != .str) {
            return .{ .err = error.KeyNotString };
        }

        const replace = entries.len > 2;
        if (replace and (entries[2] != .str or !registry.isReplace(entries[2].str))) return .{ .err = error.InvalidCommand };

        const prepared = self.prepareCommand(&.{ .{ .str = "COPY" }, entries[0], entries[1], .{ .str = "REPLACE" } }) catch |err|
            return .{ .err = err };
        defer self.allocator.free(prepared);
        self.context.resources.memory.copy(entries[0].str, entries[1].str, replace) catch |err| {
            return .{ .err = err };
        };
        // Replay may still have the destination's historical, now-expired value.
        self.appendPrepared(prepared) catch |err|
            return .{ .err = err };
        return .{ .ok = .{ .str = "OK" } };
    }

    /// Returns server identity and key-space/resource metadata.
    fn info(self: *Handler) Result {
        const text = std.fmt.allocPrint(
            self.allocator,
            "# Server\r\nzcached_version:{s}\r\nworkers:{d}\r\nmax_clients:{d}\r\ntls_enabled:{s}\r\n\r\n# Connections\r\nconnections_accepted_total:{d}\r\nconnections_active:{d}\r\nconnections_closed_total:{d}\r\nread_timeouts_total:{d}\r\nauth_timeouts_total:{d}\r\nrequest_limit_rejections_total:{d}\r\n\r\n# Auth\r\nauth_generation:{d}\r\nauth_reload_total:{d}\r\nauth_reload_failures_total:{d}\r\n\r\n# Traffic\r\ncommands_total:{d}\r\ncommand_errors_total:{d}\r\nauth_failures_total:{d}\r\nauthorization_denials_total:{d}\r\nmalformed_requests_total:{d}\r\nmemory_limit_rejections_total:{d}\r\nresponse_limit_rejections_total:{d}\r\nrequest_bytes_total:{d}\r\nresponse_bytes_total:{d}\r\nresponse_batches_total:{d}\r\nwrite_errors_total:{d}\r\n\r\n# Persistence\r\naof_enabled:{s}\r\nlast_save_timestamp:{d}\r\nsave_in_progress:{s}\r\n\r\n# Keyspace\r\ndb_keys:{d}\r\nused_memory:{d}\r\nmemory_limit:{d}\r\n",
            .{
                @import("../../version.zig").string,
                self.context.config.workers,
                self.context.config.max_clients,
                if (self.context.config.tls.enabled) "1" else "0",
                self.context.resources.metrics.connections_accepted.load(.monotonic),
                self.context.resources.metrics.connections_active.load(.monotonic),
                self.context.resources.metrics.connections_closed.load(.monotonic),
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
            result.appendAssumeCapacity(.{ .str = self.allocator.dupe(u8, name) catch |err| return .{ .err = err } });
        }
        return .{ .ok = .{ .array = result } };
    }

    /// Lists the connected clients or returns the id of this connection.
    fn clientInfo(self: *Handler, args: []ZType) Result {
        if (args.len == 1 and args[0] == .str) {
            if (std.ascii.eqlIgnoreCase(args[0].str, "LIST")) {
                const list = (if (self.client) |client|
                    client.registry.describe(self.allocator)
                else
                    self.allocator.dupe(u8, "id=0 addr=unknown name=\r\n")) catch |err| return .{ .err = err };
                return .{ .ok = .{ .str = list } };
            }
            if (std.ascii.eqlIgnoreCase(args[0].str, "ID")) {
                return .{ .ok = .{ .int = if (self.client) |client| client.id else 0 } };
            }
        }
        return .{ .err = error.InvalidCommand };
    }

    /// Appends the currently processed command to AOF, if one is configured.
    fn appendMutation(self: *Handler) !void {
        const bytes = self.prepared_pending orelse return error.InvalidCommand;
        try self.appendPrepared(bytes);
    }

    /// Journals a command that reads the value it changes. If it created the key,
    /// `creation` is journaled instead: an expired value that the command ignored
    /// is still present during replay, where the command itself would use it.
    fn appendUpdate(self: *Handler, created: bool, creation: []const u8) !void {
        if (created) try self.appendPrepared(creation) else try self.appendMutation();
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

    fn appendPrepared(self: *Handler, prepared: []const u8) !void {
        const aof = self.context.resources.aof orelse return;
        if (prepared.len == 0) return;
        aof.appendBytes(prepared) catch |err| {
            self.context.running.store(false, .release);
            return err;
        };
        self.journaled = true;
    }

    /// Releases allocator-owned data in a successful result according to its command kind.
    /// Does not free the borrowed command arguments; call only for successful results.
    pub fn free(self: *Handler, command_set: *const std.array_list.Managed(ZType), result: *Result) void {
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
        while (iterator.next()) |entry| types.ztype_free(entry.value_ptr, self.allocator);
        map.deinit();
    }
};
