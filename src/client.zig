//! Synchronous Zig client for the zcached wire protocol.
//!
//! A client owns one connection and is not safe for concurrent calls. Responses
//! own their recursively allocated values and must be released with `deinit`.

const std = @import("std");
const protocol = @import("protocol/types.zig");
const Deserializer = @import("protocol/deserializer.zig").Deserializer;
const framing = @import("protocol/frame.zig");
const fixed_buffer_stream = @import("protocol/fixed_buffer_stream.zig");

const Parser = @import("protocol/serializer.zig").SerializerT(
    fixed_buffer_stream.FixedBufferStream.Reader,
);

const tls = @import("client_tls.zig");

pub const Value = protocol.ZType;

pub fn copyValue(allocator: std.mem.Allocator, value: Value) !Value {
    return protocol.ztype_copy(value, allocator);
}

pub fn freeValue(allocator: std.mem.Allocator, value: *Value) void {
    protocol.ztype_free(value, allocator);
}

pub const Options = struct {
    connect_timeout_ms: u32 = 5_000,
    read_timeout_ms: u32 = 30_000,
    write_timeout_ms: u32 = 30_000,
    max_response_bytes: usize = 64 * 1024 * 1024,
    read_chunk_bytes: usize = 16 * 1024,
    reconnect_attempts: u8 = 3,
    reconnect_initial_delay_ms: u32 = 50,
    reconnect_max_delay_ms: u32 = 2_000,
    tls: TLSOptions = .{},
};

pub const TLSOptions = struct {
    enabled: bool = false,
    verify_mode: VerifyMode = .ca_and_host,
    server_name: ?[]const u8 = null,
    ca_path: ?[]const u8 = null,
    cert_path: ?[]const u8 = null,
    key_path: ?[]const u8 = null,

    pub const VerifyMode = enum {
        none,
        ca,
        ca_and_host,
    };
};

pub const Request = struct {
    command: []const u8,
    arguments: []const Value = &.{},
};

pub const KeyValue = struct {
    key: []const u8,
    value: Value,
};

pub const GetExExpiry = union(enum) {
    none,
    persist,
    ex: i64,
    px: i64,
    exat: i64,
    pxat: i64,
};

pub const Reply = union(enum) {
    value: Value,
    server_error: []const u8,
};

pub const Response = struct {
    allocator: std.mem.Allocator,
    reply: Reply,

    pub fn deinit(self: *Response) void {
        switch (self.reply) {
            .value => |*value| protocol.ztype_free(value, self.allocator),
            .server_error => |message| self.allocator.free(message),
        }

        self.* = undefined;
    }

    pub fn expectValue(self: Response) !Value {
        return switch (self.reply) {
            .value => |value| value,
            .server_error => error.ServerError,
        };
    }

    pub fn encodeWire(self: Response, allocator: std.mem.Allocator) ![]u8 {
        var output = std.array_list.Managed(u8).init(allocator);
        errdefer output.deinit();

        switch (self.reply) {
            .value => |value| try Deserializer.write(&output, value),
            .server_error => |message| {
                try output.append('-');
                try output.appendSlice(message);
                try output.appendSlice("\r\n");
            },
        }

        return output.toOwnedSlice();
    }
};

/// Request bytes that may be sent while nobody receives. Smaller than the default
/// socket buffers of every supported system.
const unattended_bytes = 16 * 1024;

/// Request bytes encoded and sent at a time.
const batch_bytes = 64 * 1024;

/// Receives and decodes replies until all have arrived, it is canceled, or the stream
/// ends. Decoding right away applies the limit for a reply even while sending is blocked.
const Receiver = struct {
    client: *Client,
    socket: std.Io.net.Stream,
    responses: []Response,
    complete: *usize,

    /// Protects the TLS session, which the sender uses as well. Everything else that
    /// receiving changes in the client belongs to this task until it has ended.
    mutex: std.Io.Mutex = .init,

    fn run(self: *Receiver) anyerror!void {
        self.receive() catch |err| {
            // The sender may be blocked and must notice that the connection has failed.
            if (err != error.Canceled) {
                self.socket.shutdown(self.client.io, .both) catch {};
            }

            return err;
        };
    }

    fn receive(self: *Receiver) !void {
        const io = self.client.io;
        var buffer: [16 * 1024]u8 = undefined;
        while (self.complete.* < self.responses.len) {
            const count = try readPlain(io, self.socket, &buffer, .none);
            if (count == 0) return;

            {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);

                try self.client.accept(buffer[0..count]);
            }

            try self.client.takeResponses(self.responses, self.complete);
        }
    }
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    socket: ?std.Io.net.Stream = null,
    host: []const u8,
    port: u16,
    token: ?[]const u8,
    options: Options,
    tls_context: ?tls.Context = null,
    incoming: std.array_list.Managed(u8),

    /// Length of the prefix of `incoming` that has been decoded.
    consumed: usize = 0,

    /// Boundary search for the first response that has not been decoded.
    scanner: framing.Scanner = .{},
    closed: bool = false,

    pub fn connect(
        allocator: std.mem.Allocator,
        io: std.Io,
        host: []const u8,
        port: u16,
        token: ?[]const u8,
        options: Options,
    ) !Client {
        if (options.max_response_bytes == 0) return error.InvalidConfiguration;
        if (options.read_chunk_bytes == 0) return error.InvalidConfiguration;

        if (options.reconnect_max_delay_ms < options.reconnect_initial_delay_ms) {
            return error.InvalidConfiguration;
        }

        try validateTLSOptions(options.tls);

        const owned_host = try allocator.dupe(u8, host);
        const owned_token = if (token) |value|
            allocator.dupe(u8, value) catch |err| {
                allocator.free(owned_host);
                return err;
            }
        else
            null;

        const owned_options = cloneOptions(allocator, options) catch |err| {
            if (owned_token) |value| {
                allocator.free(value);
            }

            allocator.free(owned_host);

            return err;
        };

        var client = Client{
            .allocator = allocator,
            .io = io,
            .options = owned_options,
            .incoming = .init(allocator),
            .host = owned_host,
            .port = port,
            .token = owned_token,
        };
        errdefer client.deinit();

        try client.reconnect();

        return client;
    }

    pub fn deinit(self: *Client) void {
        self.close();
        self.incoming.deinit();
        deinitOptions(self.allocator, &self.options);
        self.allocator.free(self.host);

        if (self.token) |token| {
            self.allocator.free(token);
        }
    }

    pub fn close(self: *Client) void {
        if (self.closed) return;

        self.closed = true;
        self.disconnect();
    }

    pub fn execute(self: *Client, request: Request) !Response {
        const responses = try self.pipeline(&.{request});
        defer self.allocator.free(responses);

        return responses[0];
    }

    pub fn pipeline(self: *Client, requests: []const Request) ![]Response {
        if (self.closed) return error.ConnectionClosed;
        if (requests.len == 0) return error.EmptyPipeline;

        try self.ensureConnected();

        return self.pipelineConnected(requests);
    }

    fn pipelineConnected(self: *Client, requests: []const Request) ![]Response {
        if (self.socket == null) return error.ConnectionClosed;

        // After a failure, replies can no longer be matched to their requests.
        errdefer self.failConnection();

        const responses = try self.allocator.alloc(Response, requests.len);
        var complete: usize = 0;
        errdefer {
            for (responses[0..complete]) |*response| {
                response.deinit();
            }

            self.allocator.free(responses);
        }

        var outgoing = std.array_list.Managed(u8).init(self.allocator);
        defer outgoing.deinit();

        var encoded: usize = 0;
        while (encoded < requests.len and outgoing.items.len <= unattended_bytes) : (encoded += 1) {
            try appendRequest(&outgoing, requests[encoded]);
        }

        // The server answers a request before reading the next one, and stops reading
        // while its replies are not received. One request, or a few that fit into the
        // socket buffers, can be sent regardless; more need a receiver on the side.
        if (requests.len == 1 or outgoing.items.len <= unattended_bytes) {
            try self.writeAll(outgoing.items);
        } else {
            try self.sendWhileReceiving(requests[encoded..], &outgoing, responses, &complete);
        }

        while (complete < responses.len) {
            try self.takeResponses(responses, &complete);

            if (complete < responses.len) {
                try self.receive();
            }
        }

        return responses;
    }

    /// Sends `outgoing` and the remaining requests while a concurrent task receives.
    /// Replies that have not arrived by then are left to the caller.
    fn sendWhileReceiving(
        self: *Client,
        remaining: []const Request,
        outgoing: *std.array_list.Managed(u8),
        responses: []Response,
        complete: *usize,
    ) !void {
        var receiver: Receiver = .{
            .client = self,
            .socket = self.socket orelse return error.ConnectionClosed,
            .responses = responses,
            .complete = complete,
        };

        // Without concurrency, a pipeline that fills the socket buffers ends in a write timeout.
        var task: ?std.Io.Future(anyerror!void) = self.io.concurrent(
            Receiver.run,
            .{&receiver},
        ) catch null;

        const sent = self.sendBatches(&receiver, remaining, outgoing);
        const received = if (task) |*running| running.cancel(self.io) else {};

        // Sending fails as a consequence if receiving has failed.
        if (complete.* < responses.len) {
            received catch |err| if (err != error.Canceled) return err;
        }

        return sent;
    }

    fn sendBatches(
        self: *Client,
        receiver: *Receiver,
        remaining: []const Request,
        outgoing: *std.array_list.Managed(u8),
    ) !void {
        var records = std.array_list.Managed(u8).init(self.allocator);
        defer records.deinit();

        var encoded: usize = 0;
        while (outgoing.items.len != 0) {
            if (self.tls_context) |*context| {
                records.clearRetainingCapacity();

                receiver.mutex.lockUncancelable(self.io);
                defer receiver.mutex.unlock(self.io);

                try context.seal(outgoing.items, &records);
            }

            try writePlain(
                self.io,
                receiver.socket,
                if (self.tls_context == null) outgoing.items else records.items,
                timeout(self.io, self.options.write_timeout_ms),
            );

            outgoing.clearRetainingCapacity();

            while (encoded < remaining.len and outgoing.items.len < batch_bytes) : (encoded += 1) {
                try appendRequest(outgoing, remaining[encoded]);
            }
        }
    }

    /// Adds bytes read from the socket to `incoming`, decrypting them if necessary.
    fn accept(self: *Client, bytes: []const u8) !void {
        self.discardConsumed();
        if (self.tls_context) |*context| return context.open(bytes, &self.incoming);

        try self.incoming.appendSlice(bytes);
    }

    /// Decodes the complete replies in `incoming`.
    fn takeResponses(self: *Client, responses: []Response, complete: *usize) !void {
        while (complete.* < responses.len) : (complete.* += 1) {
            const pending = self.incoming.items[self.consumed..];
            const length = self.scanner.scan(pending) orelse {
                if (pending.len > self.options.max_response_bytes) return error.ResponseTooLarge;

                return;
            };

            if (length > self.options.max_response_bytes) return error.ResponseTooLarge;

            responses[complete.*] = try decodeResponse(self.allocator, pending[0..length]);
            self.scanner = .{};
            self.consumed += length + 1;
        }
    }

    pub fn ping(self: *Client) !Response {
        return self.execute(.{ .command = "PING" });
    }

    pub fn auth(self: *Client, token: []const u8) !Response {
        return self.execute(.{
            .command = "AUTH",
            .arguments = &.{.{ .str = token }},
        });
    }

    pub fn authReload(self: *Client) !Response {
        return self.execute(.{
            .command = "AUTH",
            .arguments = &.{.{ .str = "RELOAD" }},
        });
    }

    pub fn info(self: *Client) !Response {
        return self.execute(.{ .command = "INFO" });
    }

    pub fn commands(self: *Client) !Response {
        return self.execute(.{ .command = "COMMAND" });
    }

    pub fn commandCount(self: *Client) !Response {
        return self.execute(.{
            .command = "COMMAND",
            .arguments = &.{.{ .str = "COUNT" }},
        });
    }

    pub fn clientList(self: *Client) !Response {
        return self.execute(.{
            .command = "CLIENT",
            .arguments = &.{.{ .str = "LIST" }},
        });
    }

    pub fn clientId(self: *Client) !Response {
        return self.execute(.{
            .command = "CLIENT",
            .arguments = &.{.{ .str = "ID" }},
        });
    }

    pub fn get(self: *Client, key: []const u8) !Response {
        return self.execute(.{
            .command = "GET",
            .arguments = &.{.{ .str = key }},
        });
    }

    pub fn getEx(self: *Client, key: []const u8, expiry: GetExExpiry) !Response {
        return switch (expiry) {
            .none => self.execute(.{ .command = "GETEX", .arguments = &.{.{ .str = key }} }),
            .persist => self.execute(.{
                .command = "GETEX",
                .arguments = &.{ .{ .str = key }, .{ .str = "PERSIST" } },
            }),
            .ex, .px, .exat, .pxat => |value, tag| self.execute(.{
                .command = "GETEX",
                .arguments = &.{ .{ .str = key }, .{ .str = switch (tag) {
                    .ex => "EX",
                    .px => "PX",
                    .exat => "EXAT",
                    .pxat => "PXAT",
                    else => unreachable,
                } }, .{ .int = value } },
            }),
        };
    }

    pub fn set(self: *Client, key: []const u8, value: Value) !Response {
        return self.execute(.{
            .command = "SET",
            .arguments = &.{ .{ .str = key }, value },
        });
    }

    pub fn setEx(self: *Client, key: []const u8, value: Value, seconds: i64) !Response {
        return self.execute(.{
            .command = "SET",
            .arguments = &.{
                .{ .str = key },
                value,
                .{ .str = "EX" },
                .{ .int = seconds },
            },
        });
    }

    pub fn setPx(self: *Client, key: []const u8, value: Value, milliseconds: i64) !Response {
        return self.execute(.{
            .command = "SET",
            .arguments = &.{
                .{ .str = key },
                value,
                .{ .str = "PX" },
                .{ .int = milliseconds },
            },
        });
    }

    pub fn gset(self: *Client, key: []const u8, value: Value) !Response {
        return self.execute(.{
            .command = "GSET",
            .arguments = &.{ .{ .str = key }, value },
        });
    }

    pub fn expire(self: *Client, key: []const u8, seconds: i64) !Response {
        return self.execute(.{
            .command = "EXPIRE",
            .arguments = &.{ .{ .str = key }, .{ .int = seconds } },
        });
    }

    pub fn ttl(self: *Client, key: []const u8) !Response {
        return self.execute(.{
            .command = "TTL",
            .arguments = &.{.{ .str = key }},
        });
    }

    pub fn persist(self: *Client, key: []const u8) !Response {
        return self.execute(.{
            .command = "PERSIST",
            .arguments = &.{.{ .str = key }},
        });
    }

    pub fn delete(self: *Client, key: []const u8) !Response {
        return self.execute(.{
            .command = "DELETE",
            .arguments = &.{.{ .str = key }},
        });
    }

    pub fn flush(self: *Client) !Response {
        return self.execute(.{ .command = "FLUSH" });
    }

    pub fn mget(self: *Client, key_names: []const []const u8) !Response {
        const arguments = try self.allocator.alloc(Value, key_names.len);
        defer self.allocator.free(arguments);

        for (key_names, 0..) |key, index| {
            arguments[index] = .{ .str = key };
        }

        return self.execute(.{ .command = "MGET", .arguments = arguments });
    }

    pub fn mset(self: *Client, pairs: []const KeyValue) !Response {
        return self.executePairs("MSET", pairs);
    }

    pub fn msetnx(self: *Client, pairs: []const KeyValue) !Response {
        return self.executePairs("MSETNX", pairs);
    }

    pub fn incr(self: *Client, key: []const u8) !Response {
        return self.execute(.{
            .command = "INCR",
            .arguments = &.{.{ .str = key }},
        });
    }

    pub fn decr(self: *Client, key: []const u8) !Response {
        return self.execute(.{
            .command = "DECR",
            .arguments = &.{.{ .str = key }},
        });
    }

    pub fn append(self: *Client, key: []const u8, value: []const u8) !Response {
        return self.execute(.{
            .command = "APPEND",
            .arguments = &.{ .{ .str = key }, .{ .str = value } },
        });
    }

    pub fn dbsize(self: *Client) !Response {
        return self.execute(.{ .command = "DBSIZE" });
    }

    pub fn save(self: *Client) !Response {
        return self.execute(.{ .command = "SAVE" });
    }

    pub fn asave(self: *Client) !Response {
        return self.execute(.{ .command = "ASAVE" });
    }

    pub fn keys(self: *Client) !Response {
        return self.execute(.{ .command = "KEYS" });
    }

    pub fn lastsave(self: *Client) !Response {
        return self.execute(.{ .command = "LASTSAVE" });
    }

    pub fn sizeof(self: *Client, key: []const u8) !Response {
        return self.execute(.{
            .command = "SIZEOF",
            .arguments = &.{.{ .str = key }},
        });
    }

    pub fn rename(self: *Client, source: []const u8, destination: []const u8) !Response {
        return self.execute(.{
            .command = "RENAME",
            .arguments = &.{ .{ .str = source }, .{ .str = destination } },
        });
    }

    pub fn echo(self: *Client, message: []const u8) !Response {
        return self.execute(.{
            .command = "ECHO",
            .arguments = &.{.{ .str = message }},
        });
    }

    pub fn copy(
        self: *Client,
        source: []const u8,
        destination: []const u8,
        replace: bool,
    ) !Response {
        if (!replace) {
            return self.execute(.{
                .command = "COPY",
                .arguments = &.{ .{ .str = source }, .{ .str = destination } },
            });
        }

        return self.execute(.{
            .command = "COPY",
            .arguments = &.{ .{ .str = source }, .{ .str = destination }, .{ .str = "REPLACE" } },
        });
    }

    fn executePairs(self: *Client, command: []const u8, pairs: []const KeyValue) !Response {
        const argument_count = std.math.mul(usize, pairs.len, 2) catch return error.InvalidRequest;
        const arguments = try self.allocator.alloc(Value, argument_count);
        defer self.allocator.free(arguments);

        for (pairs, 0..) |pair, index| {
            arguments[index * 2] = .{ .str = pair.key };
            arguments[index * 2 + 1] = pair.value;
        }

        return self.execute(.{ .command = command, .arguments = arguments });
    }

    fn writeAll(self: *Client, bytes: []const u8) !void {
        const socket = self.socket orelse return error.ConnectionClosed;
        const deadline = timeout(self.io, self.options.write_timeout_ms);
        if (self.tls_context) |*context| {
            var offset: usize = 0;
            while (offset < bytes.len) {
                offset += try context.write(socket, bytes[offset..], deadline);
            }
        } else {
            try writePlain(self.io, socket, bytes, deadline);
        }
    }

    /// Waits for more bytes and appends them to `incoming`.
    fn receive(self: *Client) !void {
        const socket = self.socket orelse return error.ConnectionClosed;
        self.discardConsumed();

        const before = self.incoming.items.len;
        try self.incoming.resize(before + self.options.read_chunk_bytes);
        errdefer self.incoming.shrinkRetainingCapacity(before);

        const deadline = timeout(self.io, self.options.read_timeout_ms);
        const read = if (self.tls_context) |*context|
            try context.read(socket, self.incoming.items[before..], deadline)
        else
            try readPlain(self.io, socket, self.incoming.items[before..], deadline);

        if (read == 0) return error.ConnectionClosed;

        self.incoming.shrinkRetainingCapacity(before + read);
    }

    /// Removes decoded replies from the front of `incoming`.
    fn discardConsumed(self: *Client) void {
        if (self.consumed == 0) return;

        const pending = self.incoming.items.len - self.consumed;
        std.mem.copyForwards(u8, self.incoming.items, self.incoming.items[self.consumed..]);
        self.incoming.shrinkRetainingCapacity(pending);
        self.consumed = 0;
    }

    fn failConnection(self: *Client) void {
        self.disconnect();
    }

    fn ensureConnected(self: *Client) !void {
        if (self.closed) return error.ConnectionClosed;
        if (self.socket != null) return;

        try self.reconnect();
    }

    fn reconnect(self: *Client) !void {
        if (self.closed) return error.ConnectionClosed;

        const address = try std.Io.net.IpAddress.parse(self.host, self.port);
        var retry: u16 = 0;
        while (true) : (retry += 1) {
            const socket = connectTimed(
                self.io,
                &address,
                self.options.connect_timeout_ms,
            ) catch |err| {
                if (retry >= self.options.reconnect_attempts) return err;

                self.io.sleep(
                    .fromMilliseconds(backoffDelay(self.options, retry)),
                    .awake,
                ) catch return error.Canceled;

                continue;
            };

            self.socket = socket;

            if (self.options.tls.enabled) {
                self.tls_context = tls.Context.connect(
                    self.io,
                    socket,
                    timeout(self.io, self.options.connect_timeout_ms),
                    .{
                        .verify_mode = switch (self.options.tls.verify_mode) {
                            .none => .none,
                            .ca => .ca,
                            .ca_and_host => .ca_and_host,
                        },
                        .server_name = self.options.tls.server_name orelse
                            if (self.options.tls.verify_mode == .ca_and_host) self.host else null,
                        .ca_path = self.options.tls.ca_path,
                        .cert_path = self.options.tls.cert_path,
                        .key_path = self.options.tls.key_path,
                    },
                ) catch |err| {
                    self.disconnect();
                    if (retry >= self.options.reconnect_attempts) return err;

                    self.io.sleep(
                        .fromMilliseconds(backoffDelay(self.options, retry)),
                        .awake,
                    ) catch {
                        return error.Canceled;
                    };

                    continue;
                };
            }

            if (self.token) |token| {
                self.authenticate(token) catch |err| switch (err) {
                    error.AuthenticationRejected,
                    error.InvalidResponse,
                    => {
                        self.disconnect();
                        return err;
                    },
                    else => {
                        self.disconnect();
                        if (retry >= self.options.reconnect_attempts) return err;

                        self.io.sleep(
                            .fromMilliseconds(backoffDelay(self.options, retry)),
                            .awake,
                        ) catch return error.Canceled;

                        continue;
                    },
                };
            }

            return;
        }
    }

    fn authenticate(self: *Client, token: []const u8) !void {
        const responses = try self.pipelineConnected(&.{.{
            .command = "AUTH",
            .arguments = &.{.{ .str = token }},
        }});
        defer {
            for (responses) |*response| {
                response.deinit();
            }

            self.allocator.free(responses);
        }

        switch (responses[0].reply) {
            .value => |value| switch (value) {
                .sstr => |text| if (!std.mem.eql(
                    u8,
                    text,
                    "OK",
                )) return error.AuthenticationRejected,
                else => return error.InvalidResponse,
            },
            .server_error => return error.AuthenticationRejected,
        }
    }

    fn disconnect(self: *Client) void {
        if (self.tls_context) |*context| {
            context.deinit();
            self.tls_context = null;
        }

        if (self.socket) |socket| {
            var owned_socket = socket;
            owned_socket.close(self.io);
            self.socket = null;
        }

        self.incoming.clearRetainingCapacity();
        self.consumed = 0;
        self.scanner = .{};
    }
};

fn connectTimed(
    io: std.Io,
    address: *const std.Io.net.IpAddress,
    milliseconds: u32,
) !std.Io.net.Stream {
    if (milliseconds == 0) return connectPlain(io, address);

    const Result = union(enum) {
        connected: anyerror!std.Io.net.Stream,
        deadline: std.Io.Cancelable!void,
    };

    var futures: [2]Result = undefined;
    var select = std.Io.Select(Result).init(io, &futures);

    // Both tasks may finish together; a connection that lost the race must be closed.
    defer while (select.cancel()) |late| switch (late) {
        .connected => |result| if (result) |stream| stream.close(io) else |_| {},
        .deadline => {},
    };

    try select.concurrent(.connected, connectPlain, .{ io, address });

    try select.concurrent(
        .deadline,
        std.Io.sleep,
        .{ io, .fromMilliseconds(milliseconds), .awake },
    );

    return switch (try select.await()) {
        .connected => |result| try result,
        .deadline => |result| {
            try result;
            return error.Timeout;
        },
    };
}

fn connectPlain(io: std.Io, address: *const std.Io.net.IpAddress) !std.Io.net.Stream {
    return address.connect(io, .{ .mode = .stream });
}

fn writePlain(
    io: std.Io,
    socket: std.Io.net.Stream,
    bytes: []const u8,
    deadline: std.Io.Timeout,
) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const vectors = [_][]const u8{bytes[offset..]};
        const written = try (try io.operateTimeout(
            .{ .net_write = .{
                .socket_handle = socket.socket.handle,
                .data = &vectors,
                .splat = 1,
            } },
            deadline,
        )).net_write;

        if (written == 0) return error.ConnectionClosed;

        offset += written;
    }
}

fn readPlain(io: std.Io, socket: std.Io.net.Stream, buffer: []u8, deadline: std.Io.Timeout) !usize {
    var vectors = [_][]u8{buffer};
    if (deadline == .none) return socket.read(io, &vectors);
    if (deadline.deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;

    return (try (try io.operateTimeout(
        .{ .net_read = .{
            .socket_handle = socket.socket.handle,
            .data = &vectors,
        } },
        deadline,
    )).net_read).data_len;
}

fn cloneOptions(allocator: std.mem.Allocator, options: Options) !Options {
    var result = options;
    result.tls.server_name = try duplicateOptional(allocator, options.tls.server_name);
    errdefer if (result.tls.server_name) |value| allocator.free(value);

    result.tls.ca_path = try duplicateOptional(allocator, options.tls.ca_path);
    errdefer if (result.tls.ca_path) |value| allocator.free(value);

    result.tls.cert_path = try duplicateOptional(allocator, options.tls.cert_path);
    errdefer if (result.tls.cert_path) |value| allocator.free(value);

    result.tls.key_path = try duplicateOptional(allocator, options.tls.key_path);

    return result;
}

fn duplicateOptional(allocator: std.mem.Allocator, value: ?[]const u8) !?[]const u8 {
    return if (value) |text| try allocator.dupe(u8, text) else null;
}

fn deinitOptions(allocator: std.mem.Allocator, options: *Options) void {
    if (options.tls.server_name) |value| {
        allocator.free(value);
    }

    if (options.tls.ca_path) |value| {
        allocator.free(value);
    }

    if (options.tls.cert_path) |value| {
        allocator.free(value);
    }

    if (options.tls.key_path) |value| {
        allocator.free(value);
    }
}

pub fn encodeRequest(allocator: std.mem.Allocator, request: Request) ![]u8 {
    var output = std.array_list.Managed(u8).init(allocator);
    errdefer output.deinit();

    try appendRequest(&output, request);

    return output.toOwnedSlice();
}

fn appendRequest(output: *std.array_list.Managed(u8), request: Request) !void {
    if (request.command.len == 0) return error.InvalidRequest;

    try output.print("*{d}\r\n", .{request.arguments.len + 1});
    try Deserializer.write(output, .{ .str = request.command });

    for (request.arguments) |argument| {
        try Deserializer.write(output, argument);
    }

    try output.append(framing.DELIMITER);
}

pub fn decodeResponse(allocator: std.mem.Allocator, frame: []const u8) !Response {
    if (frame.len == 0) return error.InvalidResponse;

    var stream = fixed_buffer_stream.fixedBufferStream(frame);
    var parser = try Parser.init(allocator);
    defer parser.deinit();

    const parsed = try parser.process(stream.reader());
    if (stream.pos != frame.len) return error.InvalidResponse;

    return switch (parsed) {
        .err => |server_error| .{
            .allocator = allocator,
            .reply = .{ .server_error = try allocator.dupe(u8, server_error.message) },
        },
        else => .{
            .allocator = allocator,
            .reply = .{ .value = try protocol.ztype_copy(parsed, allocator) },
        },
    };
}

fn timeout(io: std.Io, milliseconds: u32) std.Io.Timeout {
    if (milliseconds == 0) return .none;

    return .{ .deadline = std.Io.Clock.Timestamp.now(io, .awake).addDuration(.{
        .raw = .fromMilliseconds(milliseconds),
        .clock = .awake,
    }) };
}

fn backoffDelay(options: Options, retry: u16) i64 {
    var delay: u64 = options.reconnect_initial_delay_ms;
    var remaining = retry;
    while (remaining > 0 and delay < options.reconnect_max_delay_ms) : (remaining -= 1) {
        delay = @min(
            @as(u64, options.reconnect_max_delay_ms),
            delay * 2,
        );
    }

    return @intCast(delay);
}

fn validateTLSOptions(options: TLSOptions) !void {
    if (!options.enabled) return;

    if (options.verify_mode != .none and options.ca_path == null) {
        return error.TLSCACertificateRequired;
    }

    if ((options.cert_path == null) != (options.key_path == null)) {
        return error.TLSClientCertificatePairRequired;
    }
}
