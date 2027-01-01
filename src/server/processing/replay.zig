//! Rebuilds memory from journal records by executing them as commands.

const std = @import("std");
const types = @import("../../protocol/types.zig");
const fixed_buffer_stream = @import("../../protocol/fixed_buffer_stream.zig");
const Protocol = @import("../../protocol/handler.zig").ProtocolHandler;
const AOF = @import("../storage/aof.zig");
const Memory = @import("../storage/memory.zig");
const Commands = @import("commands.zig");

/// Applies the journal on top of the current memory without journaling it again.
/// Records run against a staged copy that replaces the live data only if every
/// record succeeds, so a rejected journal leaves memory unchanged.
pub fn replay(aof: *AOF) !void {
    if (aof.strategy == .no) return;

    const allocator = aof.allocator;
    const logger = aof.context.resources.logger;
    const memory = aof.context.resources.memory;

    const bytes = try aof.recover();
    defer allocator.free(bytes);

    if (bytes.len == 0) return;

    var staged = try Memory.init(allocator, memory.config, memory.persister);
    defer staged.deinit();

    staged.fabric.replaying = true;

    {
        var iterator = memory.historicalIterator();
        defer iterator.deinit();

        while (iterator.next()) |entry| {
            try staged.putExpiring(entry.key, entry.value, entry.expired_at);
        }
    }

    var protocol: Protocol = try .init(allocator);
    defer protocol.deinit();

    protocol.serializer.max_depth = @TypeOf(protocol.serializer).MAX_STORED_DEPTH;

    var context = aof.context;
    context.resources.aof = null;
    context.resources.memory = &staged;

    var handler: Commands.Handler = .init(allocator, context);
    handler.replaying = true;

    var replayed: usize = 0;
    var records: AOF.Records = .{ .bytes = bytes };
    while (records.next()) |record| : (replayed += 1) {
        defer protocol.reset();

        var stream = fixed_buffer_stream.fixedBufferStream(record);
        const command = protocol.serialize(stream.reader()) catch {
            logger.err("# malformed complete record in AOF replay", .{});
            return error.InvalidFile;
        };

        if (command != .array or stream.pos != record.len) {
            logger.err("# invalid record in AOF replay", .{});
            return error.InvalidFile;
        }

        var result = handler.process(&command.array);
        if (result != .ok) {
            logger.err("# invalid command in AOF replay: {any}", .{result.err});
            return error.InvalidFile;
        }

        handler.free(&command.array, &result);
    }

    staged.fabric.replaying = false;
    staged.purgeExpired();
    std.mem.swap(Memory.Fabric, &memory.fabric, &staged.fabric);

    logger.log(
        .Info,
        "# Successfully replayed {d} commands from the AOF file ({d} bytes)",
        .{ replayed, bytes.len },
    );
}
