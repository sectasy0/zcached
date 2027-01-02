//! Frames incoming byte streams into requests and coordinates protocol decoding,
//! command execution, response serialization, and error reporting.

// Standard library
const std = @import("std");

// Networking
const Connection = @import("../network/connection.zig");

// Protocol handling
const proto = @import("../../protocol/handler.zig");
const fixed_buffer_stream = @import("../../protocol/fixed_buffer_stream.zig");
const ZType = @import("../../protocol/types.zig").ZType;

// Application logic
const Context = @import("../context.zig");
const commands = @import("commands.zig");
const errors = @import("errors.zig");
const Fabric = @import("../storage/fabric.zig");

const consts = @import("../network/consts.zig");
const Deserializer = @import("../../protocol/deserializer.zig").Deserializer;

/// Owns the protocol handler and command dispatcher used for incoming requests.
pub const Processor = @This();

const Protocol = proto.ProtocolHandlerT(fixed_buffer_stream.FixedBufferStream.Reader);

/// Command executor whose allocator is switched to the protocol arena per request.
cmd_handler: commands.Handler,

/// Shared configuration and server resources used for logging, storage, and errors.
context: Context,

/// Serializer/deserializer state reused across requests and reset after processing.
protocol: Protocol,

/// Initializes protocol state and a command handler; allocates resources that require `deinit`.
pub fn init(allocator: std.mem.Allocator, context: Context) !Processor {
    var protocol = try Protocol.init(allocator);
    if (context.config.max_request_elements != 0) {
        protocol.serializer.max_elements = context.config.max_request_elements;
    }

    return .{
        .cmd_handler = commands.Handler.init(
            allocator,
            context,
        ),
        .context = context,
        .protocol = protocol,
    };
}

/// Processes complete frames until output reaches its flush threshold.
/// Leaves unprocessed bytes in place and updates `receive_start`.
/// Input of another protocol gets one error, and the connection must then be closed:
/// a browser could otherwise be made to send commands inside an HTTP request.
/// All commands of the batch share one journal commit, which precedes their replies,
/// and one update of the shared metrics.
pub fn deframe(self: *Processor, connection: *Connection) void {
    const start = connection.tx_accumulator.items.len;
    self.deframeUncommitted(connection);
    self.commit(connection, start);
}

fn deframeUncommitted(self: *Processor, connection: *Connection) void {
    const watermark = self.context.config.network.max_pending_response_bytes;
    const max_commands = self.context.config.network.max_pipeline_commands;

    // GET and SET are the most frequent commands. They need no parsed values unless the
    // request must be authorized or logged.
    const plain_requests = !self.context.config.auth.enabled and
        !self.context.config.log_network_payloads;

    var processed: usize = 0;

    while ((watermark == 0 or connection.pendingOutput() < watermark) and
        (max_commands == 0 or processed < max_commands))
    {
        if (plain_requests) {
            if (connection.takePlainGet()) |key| {
                self.cmd_handler.unreported.commands += 1;
                self.processGet(connection, key);
                processed += 1;

                continue;
            }

            if (connection.takePlainSet()) |set| {
                self.cmd_handler.unreported.commands += 1;
                self.processPlainSet(connection, set);
                processed += 1;

                continue;
            }
        }

        if (connection.hasForeignInput()) {
            self.sendError(connection, error.Unprocessable);
            connection.discardInput();
            connection.closing = true;

            return;
        }

        self.processUncommitted(
            connection,
            connection.takeFrame() orelse break,
        );

        processed += 1;
    }

    connection.releaseConsumed();
}

/// Decodes and executes one request payload, appending one terminated response or error.
/// Request bytes are borrowed; per-request protocol arena allocations are reset on return.
pub fn process(self: *Processor, connection: *Connection, request: []u8) void {
    const start = connection.tx_accumulator.items.len;
    self.processUncommitted(connection, request);
    self.commit(connection, start);
}

/// Makes the processed commands durable. If that fails, the replies added since `start`
/// would acknowledge lost data: one error replaces them, and the connection must be closed.
fn commit(self: *Processor, connection: *Connection, start: usize) void {
    defer self.cmd_handler.reportMetrics();

    self.cmd_handler.commit() catch |err| {
        connection.truncateOutput(start);
        self.sendError(connection, err);
        connection.closing = true;
    };
}

fn processUncommitted(self: *Processor, connection: *Connection, request: []u8) void {
    defer self.protocol.reset();

    self.cmd_handler.unreported.commands += 1;
    self.cmd_handler.allocator = self.protocol.serializer.arena.allocator();

    var stream = fixed_buffer_stream.fixedBufferStream(request);
    const reader = stream.reader();

    const result: ZType = self.protocol.serialize(reader) catch |err| {
        // The frame ended before its announced contents.
        self.sendError(connection, if (err == error.EndOfStream) error.Unprocessable else err);
        return;
    };

    if (stream.pos != request.len) {
        self.sendError(connection, error.Unprocessable);
        return;
    }

    if (result != .array) {
        self.sendError(connection, error.UnknownCommand);
        return;
    }

    const command_set = &result.array;
    defer command_set.deinit();

    const max_response = self.context.config.network.max_response_bytes;

    const is_auth = command_set.items.len > 0 and command_set.items[0] == .str and
        std.ascii.eqlIgnoreCase(command_set.items[0].str, "AUTH");

    if (is_auth) {
        self.authenticate(connection, command_set);
        return;
    }

    if (self.context.config.auth.enabled) {
        self.context.resources.auth.authorize(&connection.auth, command_set.items) catch |err| {
            if (err == error.NoPermission) {
                self.context.resources.metrics.authorizationDenied();
            }

            self.sendError(connection, err);

            return;
        };
    }

    if (self.context.config.log_network_payloads and !namesAuth(command_set.items)) {
        self.context.resources.logger.logEvent(.Request, request);
    }

    if (isGetCommand(command_set)) {
        const args = command_set.items[1..];
        if (args.len != 1) {
            self.failCommand(connection, error.InvalidCommand);
        } else if (args[0] != .str) {
            self.failCommand(connection, error.KeyNotString);
        } else {
            self.processGet(connection, args[0].str);
        }

        return;
    }

    var cmd_result = self.cmd_handler.processUncommitted(command_set, request);
    if (cmd_result != .ok) {
        self.failCommand(connection, cmd_result.err);
        return;
    }

    defer self.cmd_handler.free(command_set, &cmd_result);

    const encoded_len = Deserializer.encodedLen(cmd_result.ok) catch |err| {
        self.sendError(connection, err);
        return;
    };

    if (max_response != 0 and encoded_len > max_response -| 1) {
        self.sendError(connection, error.ResponseTooLarge);
        return;
    }

    const start = connection.tx_accumulator.items.len;
    Deserializer.write(&connection.tx_accumulator, cmd_result.ok) catch |err| {
        connection.tx_accumulator.shrinkRetainingCapacity(start);
        self.sendError(connection, err);

        return;
    };

    connection.tx_accumulator.append(consts.EXT_CHAR) catch |err| {
        connection.tx_accumulator.shrinkRetainingCapacity(start);
        self.sendError(connection, err);

        return;
    };

    if (self.context.config.log_network_payloads) {
        self.context.resources.logger.logEvent(
            .Response,
            connection.tx_accumulator.items[start .. connection.tx_accumulator.items.len - 1],
        );
    }
}

fn authenticate(
    self: *Processor,
    connection: *Connection,
    command_set: *const std.array_list.Managed(ZType),
) void {
    if (!self.context.config.auth.enabled) {
        self.sendError(connection, error.InvalidCommand);
        return;
    }

    if (command_set.items.len != 2 or command_set.items[1] != .str) {
        self.sendError(connection, error.InvalidCommand);
        return;
    }

    if (std.ascii.eqlIgnoreCase(command_set.items[1].str, "RELOAD")) {
        self.context.resources.auth.reload(&connection.auth, self.context.config.auth) catch |err| {
            if (err == error.NoPermission) {
                self.sendError(connection, err);
                return;
            }

            self.context.resources.metrics.authReloadFailed();
            self.sendError(connection, error.AuthReloadFailed);

            return;
        };

        self.context.resources.metrics.authReloaded();
        self.sendSimple(connection, "OK");

        return;
    }

    self.context.resources.auth.authenticate(
        &connection.auth,
        command_set.items[1].str,
        self.context.config.auth,
    ) catch |err| {
        const auth = self.context.resources.auth;
        if (auth.failure_log.admit()) |suppressed| {
            self.context.resources.logger.warn(
                "event=auth_failed address={f} error={s} suppressed={d}",
                .{ connection.address, @errorName(err), suppressed },
            );
        }

        self.sendError(connection, err);

        return;
    };

    self.sendSimple(connection, "OK");
}

fn sendSimple(self: *Processor, connection: *Connection, text: []const u8) void {
    const start = connection.tx_accumulator.items.len;
    Deserializer.write(&connection.tx_accumulator, .{ .sstr = text }) catch |err| {
        connection.tx_accumulator.shrinkRetainingCapacity(start);
        self.sendError(connection, err);

        return;
    };

    connection.tx_accumulator.append(consts.EXT_CHAR) catch |err| {
        connection.tx_accumulator.shrinkRetainingCapacity(start);
        self.sendError(connection, err);
    };
}

/// Handles GET through storage's read-locked node callback. Serializes the value directly
/// to the output, or refers to it there if it is large.
/// Rolls back partial output before reporting lookup, serialization, or terminator errors.
fn processGet(self: *Processor, connection: *Connection, key: []const u8) void {
    const output_start = connection.tx_accumulator.items.len;
    const insertions_start = connection.insertions.items.len;
    const fabric = &self.context.resources.memory.fabric;
    const output: ValueOutput = .{
        .connection = connection,
        .fabric = fabric,
        .max_response = self.context.config.network.max_response_bytes,
        .share = connection.canInsert(),
    };

    fabric.withNode(key, &output, appendNode) catch |err| {
        connection.truncateOutput(output_start);
        self.failCommand(connection, err);

        return;
    };

    connection.tx_accumulator.append(consts.EXT_CHAR) catch |err| {
        connection.truncateOutput(output_start);
        self.sendError(connection, err);

        return;
    };

    if (self.context.config.log_network_payloads) {
        const logger = self.context.resources.logger;
        const output_end = connection.tx_accumulator.items.len - 1;
        const reply = connection.tx_accumulator.items[output_start..output_end];
        if (connection.insertions.items.len == insertions_start) {
            logger.logEvent(.Response, reply);
        } else {
            // The connection keeps the value until it has sent the reply.
            const insertion = connection.insertions.items[insertions_start];
            const split = insertion.position - output_start;
            logger.logEventParts(
                .Response,
                &.{ reply[0..split], insertion.shared.text, reply[split..] },
            );
        }
    }
}

/// Executes a SET that was not parsed. Gives the same reply as `processUncommitted`.
fn processPlainSet(self: *Processor, connection: *Connection, set: Connection.PlainSet) void {
    self.cmd_handler.setUncommitted(set.key, set.value, set.encoded) catch |err| {
        self.failCommand(connection, err);
        return;
    };

    const reply = "+OK\r\n" ++ [_]u8{consts.EXT_CHAR};
    const max_response = self.context.config.network.max_response_bytes;
    if (max_response != 0 and reply.len > max_response) {
        self.sendError(connection, error.ResponseTooLarge);
        return;
    }

    connection.tx_accumulator.appendSlice(reply) catch |err| {
        self.sendError(connection, err);
    };
}

/// Sends the error of a command that was dispatched.
fn failCommand(
    self: *Processor,
    connection: *Connection,
    err: anyerror,
) void {
    self.sendError(connection, err);
}

/// Reports whether a request may carry a token, even if its name has a type that AUTH rejects.
fn namesAuth(command_set: []const ZType) bool {
    if (command_set.len == 0) return false;

    return switch (command_set[0]) {
        .str, .sstr => |name| std.ascii.eqlIgnoreCase(name, "AUTH"),
        else => false,
    };
}

/// Identifies GET case-insensitively so its value can be serialized without an intermediate copy.
fn isGetCommand(command_set: *const std.array_list.Managed(ZType)) bool {
    return command_set.items.len > 0 and
        command_set.items[0] == .str and
        std.ascii.eqlIgnoreCase(command_set.items[0].str, "GET");
}

/// Where `appendNode` writes a reply.
const ValueOutput = struct {
    connection: *Connection,
    fabric: *Fabric,
    max_response: usize,

    /// Whether large strings are sent from the storage. Otherwise they are copied.
    share: bool,
};

fn appendNode(output: *const ValueOutput, node: *Fabric.Shard.Node) !void {
    const value = node.value();
    const encoded_len = try Deserializer.encodedLen(value);
    if (output.max_response != 0 and encoded_len > output.max_response -| 1) {
        return error.ResponseTooLarge;
    }

    const connection = output.connection;
    if (output.share) {
        if (output.fabric.share(node)) |shared| {
            errdefer shared.cancel();

            try connection.tx_accumulator.print("${d}\r\n", .{shared.text.len});
            try connection.tx_accumulator.ensureUnusedCapacity(2);
            try connection.insert(shared);
            connection.tx_accumulator.appendSliceAssumeCapacity("\r\n");

            return;
        }
    }

    try Deserializer.write(&connection.tx_accumulator, value);
}

/// Writes an error response; failures to write are logged because this path cannot return them.
fn sendError(self: *Processor, connection: *Connection, err: anyerror) void {
    self.context.resources.metrics.commandFailed(&self.cmd_handler.unreported, err);

    errors.handle(connection.out(), err, self.context.resources.logger) catch |write_error| {
        self.context.resources.logger.err(
            "event=error_response_write_failed error={s}",
            .{@errorName(write_error)},
        );
    };
}

/// Sends a stable transport/session error without requiring a decoded command.
pub fn sendConnectionError(self: *Processor, connection: *Connection, err: anyerror) void {
    self.sendError(connection, err);
    self.cmd_handler.reportMetrics();
}

/// Releases protocol serializer and deserializer resources owned by this processor.
pub fn deinit(self: *Processor) void {
    self.protocol.deinit();
}
