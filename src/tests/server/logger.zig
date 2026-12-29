const std = @import("std");
const builtin = @import("builtin");
const fs = @import("fs");
const runtime_io = @import("runtime_io");

const Logger = @import("../../server/logger.zig");

test "minimum log severity filters messages without disabling payload logging" {
    const allocator = std.testing.allocator;
    const path = "./tmp/minimum-log-severity.log";
    defer fs.cwd().deleteFile(path) catch {};
    var logger = try Logger.init(allocator, path, false);
    defer logger.deinit();
    logger.level = .Warning;
    logger.info("filtered dispatch", .{});
    logger.log(.Debug, "filtered direct", .{});
    logger.warn("kept warning", .{});
    logger.logEvent(.Request, "kept payload");
    logger.flush();

    const file = try fs.cwd().openFile(path, .{ .mode = .read_only });
    defer file.close();
    var buffer: [512]u8 = undefined;
    const size = (try file.stat()).size;
    try std.testing.expect(size <= buffer.len);
    const log = buffer[0..try file.readAll(buffer[0..size])];
    try std.testing.expect(std.mem.indexOf(u8, log, "filtered") == null);
    try std.testing.expect(std.mem.indexOf(u8, log, "kept warning") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "kept payload") != null);
}

test "logger removes legacy decoration prefixes from messages" {
    const path = "./tmp/normalized-log-prefixes.log";
    fs.cwd().deleteFile(path) catch {};
    var logger = try Logger.init(std.testing.allocator, path, false);
    defer {
        logger.deinit();
        fs.cwd().deleteFile(path) catch {};
    }

    logger.info("# startup event", .{});
    logger.warn("* client event", .{});

    var file = try fs.cwd().openFile(path, .{ .mode = .read_only });
    defer file.close();
    var buffer: [512]u8 = undefined;
    const size = (try file.stat()).size;
    try std.testing.expect(size <= buffer.len);
    const read_size = try file.readAll(buffer[0..size]);
    try std.testing.expectEqual(size, read_size);
    try std.testing.expect(std.mem.indexOf(u8, buffer[0..read_size], "] startup event\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, buffer[0..read_size], "] client event\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, buffer[0..read_size], "] # ") == null);
    try std.testing.expect(std.mem.indexOf(u8, buffer[0..read_size], "] * ") == null);
}

/// Returns the contents of a log file.
fn readLog(path: []const u8) ![]u8 {
    const file = try fs.cwd().openFile(path, .{ .mode = .read_only });
    defer file.close();
    return file.readToEndAllocOptions(std.testing.allocator, 16 * 1024 * 1024, null, .@"1", 0);
}

fn expectContains(text: []const u8, expected: []const u8) !void {
    if (std.mem.indexOf(u8, text, expected) != null) return;
    std.debug.print("missing: {s}\n", .{expected});
    return error.TextNotFound;
}

test "writer thread keeps record order and owns queued payloads" {
    const path = "./tmp/queued-records.log";
    fs.cwd().deleteFile(path) catch {};
    var logger = try Logger.init(std.testing.allocator, path, false);
    defer fs.cwd().deleteFile(path) catch {};
    defer logger.deinit();
    logger.level = .Debug;
    try logger.start();

    var payload = "before\r\nafter".*;
    logger.err("error value {d}", .{1});
    logger.warn("warning value {d}", .{2});
    logger.info("{s}", .{&payload});
    logger.debug("debug value {d}", .{3});
    logger.logEvent(.Request, &payload);
    logger.logEvent(.Response, &payload);
    @memset(&payload, 'x');
    logger.stop();

    const bytes = try readLog(path);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectStringStartsWith(bytes, "ERROR [");
    for ([_][]const u8{
        "] error value 1\nWARN [",
        "] warning value 2\nINFO [",
        "] before\\r\\nafter\nDEBUG [",
        "] debug value 3\nINFO [",
        "] > request: before\\r\\nafter\nINFO [",
    }) |expected| try expectContains(bytes, expected);
    try std.testing.expectStringEndsWith(bytes, "] < response: before\\r\\nafter\n");
}

test "payload records wait for their batch and stop writes them at once" {
    const path = "./tmp/batched-payloads.log";
    fs.cwd().deleteFile(path) catch {};
    var logger = try Logger.init(std.testing.allocator, path, false);
    defer fs.cwd().deleteFile(path) catch {};
    defer logger.deinit();
    logger.flush_interval_ms = std.math.maxInt(u32);
    try logger.start();
    logger.logEvent(.Request, "waiting");
    runtime_io.sleepNanoseconds(20 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u64, 0), (try logger.file.stat()).size);
    logger.stop();
    try std.testing.expect((try logger.file.stat()).size > 0);
}

test "payload records are written after the flush interval or a full batch" {
    for ([_]struct { interval: u32, batch: usize }{
        .{ .interval = 5, .batch = 64 * 1024 },
        .{ .interval = std.math.maxInt(u32), .batch = 16 },
    }) |case| {
        const path = "./tmp/due-payloads.log";
        fs.cwd().deleteFile(path) catch {};
        var logger = try Logger.init(std.testing.allocator, path, false);
        defer fs.cwd().deleteFile(path) catch {};
        defer logger.deinit();
        logger.flush_interval_ms = case.interval;
        logger.batch_size = case.batch;
        try logger.start();
        logger.logEvent(.Request, "due");
        for (0..1000) |_| {
            if ((try logger.file.stat()).size > 0) break;
            runtime_io.sleepNanoseconds(5 * std.time.ns_per_ms);
        } else return error.RecordNotWritten;
    }
}

test "a full queue drops records, keeps room for errors, and reports the count" {
    for ([_]struct { bytes: usize, records: usize }{
        .{ .bytes = 4096, .records = 1_000_000 },
        .{ .bytes = 1024 * 1024, .records = 20 },
    }) |limit| {
        const path = "./tmp/bounded-queue.log";
        fs.cwd().deleteFile(path) catch {};
        var logger = try Logger.init(std.testing.allocator, path, false);
        defer fs.cwd().deleteFile(path) catch {};
        defer logger.deinit();
        logger.max_queued_bytes = limit.bytes;
        logger.max_queued_records = limit.records;
        {
            // Stands in for a disk that does not accept writes.
            logger.write_mutex.lock();
            defer logger.write_mutex.unlock();
            try logger.start();
            for (0..5000) |index| logger.info("filler {d}", .{index});
            logger.err("important", .{});
            try std.testing.expect(logger.queue.items.len <= limit.bytes);
            try std.testing.expect(logger.queued_records <= limit.records);
            try std.testing.expect(logger.dropped_total > 4000);
        }
        logger.stop();

        const bytes = try readLog(path);
        defer std.testing.allocator.free(bytes);
        try expectContains(bytes, "] important\n");
        var buffer: [64]u8 = undefined;
        try expectContains(bytes, try std.fmt.bufPrint(&buffer, "event=log_records_dropped count={d}\n", .{logger.dropped_total}));
    }
}

test "records are single printable lines of bounded length" {
    const path = "./tmp/escaped-records.log";
    fs.cwd().deleteFile(path) catch {};
    var logger = try Logger.init(std.testing.allocator, path, false);
    defer fs.cwd().deleteFile(path) catch {};
    defer logger.deinit();
    logger.logEvent(.Request, "a\nERROR [now] forged\r\x1b[31m\x00\x7f\x9b\tz");
    logger.warn("{s}", .{"b\nERROR forged"});
    const long: [300 * 1024]u8 = @splat('x');
    logger.logEvent(.Response, &long);

    const bytes = try readLog(path);
    defer std.testing.allocator.free(bytes);
    try expectContains(bytes, "> request: a\\nERROR [now] forged\\r\\x1b[31m\\x00\\x7f\\x9b\\tz\n");
    try expectContains(bytes, "] b\\nERROR forged\n");
    try std.testing.expectStringEndsWith(bytes, "xxx... (307200 bytes)\n");
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, bytes, "\n"));
    try std.testing.expect(bytes.len < 2 * Logger.max_text_bytes);
}

test "new log files are private" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const path = "./tmp/private.log";
    fs.cwd().deleteFile(path) catch {};
    var logger = try Logger.init(std.testing.allocator, path, false);
    defer fs.cwd().deleteFile(path) catch {};
    defer logger.deinit();
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), (try logger.file.stat()).permissions.toMode() & 0o777);
}

test "a panic is appended to the given log with its complete stack trace" {
    const path = "./tmp/panic.log";
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = "earlier record\n" });
    defer fs.cwd().deleteFile(path) catch {};
    try nestedPanic(path, 40);

    const bytes = try readLog(path);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectStringStartsWith(bytes, "earlier record\n== PANIC ==\nbroken invariant\n");
    try std.testing.expectStringEndsWith(bytes, "== END OF ERROR TRACE ==\n");
    // The trace must outgrow the writer's buffer for this test to cover draining it.
    if (builtin.mode == .debug and builtin.os.tag != .windows) try std.testing.expect(bytes.len > 4096);
}

/// Produces a deep stack.
noinline fn nestedPanic(path: []const u8, depth: usize) !void {
    if (depth == 0) return Logger.writePanic(path, "broken invariant", @returnAddress());
    try nestedPanic(path, depth - 1);
    std.mem.doNotOptimizeAway(depth);
}

test "test logger debug" {
    fs.cwd().deleteTree("log") catch {};

    var logger = try Logger.init(
        std.testing.allocator,
        null,
        false,
    );
    defer logger.deinit();
    logger.level = .Debug;
    logger.log(.Debug, "{s}", .{"test"});

    logger.flush();

    var file = try fs.cwd().openFile(Logger.DEFAULT_PATH, .{ .mode = .read_only });
    defer file.close();

    const file_size = (try file.stat()).size;
    const buffer = try std.testing.allocator.alloc(u8, file_size);
    const readed = try file.readAll(buffer);
    _ = readed;
    defer std.testing.allocator.free(buffer);

    try std.testing.expectStringEndsWith(buffer, "test\n");
    try std.testing.expectStringStartsWith(buffer, "DEBUG [");

    fs.cwd().deleteTree("log") catch {};
}

test "test logger info" {
    fs.cwd().deleteTree("log") catch {};
    var logger = try Logger.init(std.testing.allocator, null, false);
    defer logger.deinit();

    logger.log(.Info, "{s}", .{"test"});
    logger.flush();

    var file = try fs.cwd().openFile(Logger.DEFAULT_PATH, .{ .mode = .read_only });
    defer file.close();

    const file_size = (try file.stat()).size;
    const buffer = try std.testing.allocator.alloc(u8, file_size);
    const readed = try file.readAll(buffer);
    _ = readed;
    defer std.testing.allocator.free(buffer);

    try std.testing.expectStringEndsWith(buffer, "test\n");
    try std.testing.expectStringStartsWith(buffer, "INFO [");

    fs.cwd().deleteTree("log") catch {};
}

test "test logger warning" {
    fs.cwd().deleteTree("log") catch {};
    var logger = try Logger.init(std.testing.allocator, null, false);
    defer logger.deinit();

    logger.log(.Warning, "{s}", .{"test"});
    logger.flush();

    var file = try fs.cwd().openFile(Logger.DEFAULT_PATH, .{ .mode = .read_only });
    defer file.close();

    const file_size = (try file.stat()).size;
    const buffer = try std.testing.allocator.alloc(u8, file_size);
    const readed = try file.readAll(buffer);
    _ = readed;
    defer std.testing.allocator.free(buffer);

    try std.testing.expectStringEndsWith(buffer, "test\n");
    try std.testing.expectStringStartsWith(buffer, "WARN [");

    fs.cwd().deleteTree("log") catch {};
}

test "test logger error" {
    fs.cwd().deleteTree("log") catch {};

    var logger = try Logger.init(std.testing.allocator, null, false);
    defer logger.deinit();

    logger.log(.Error, "{s}", .{"test"});
    logger.flush();

    var file = try fs.cwd().openFile(Logger.DEFAULT_PATH, .{ .mode = .read_only });
    defer file.close();

    const file_size = (try file.stat()).size;
    const buffer = try std.testing.allocator.alloc(u8, file_size);
    const readed = try file.readAll(buffer);
    _ = readed;
    defer std.testing.allocator.free(buffer);

    try std.testing.expectStringEndsWith(buffer, "test\n");
    try std.testing.expectStringStartsWith(buffer, "ERROR [");

    fs.cwd().deleteTree("log") catch {};
}
