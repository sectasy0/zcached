//! Provides small helpers for enum conversion, paths, timestamps, and formatting.

const std = @import("std");
const fs = @import("fs");
const builtin = @import("builtin");
const ctime = @import("c");

/// Resolves an enum name or tagged-union tag name without regard to ASCII case.
/// Returns `null` when the spelling is not a member; unsupported types fail compilation.
pub inline fn enumTypeFromStr(comptime T: type, str: []const u8) ?T {
    const tag = switch (@typeInfo(T)) {
        .@"enum" => T,
        .@"union" => |info| info.tag_type orelse @compileError("expected tagged union"),
        else => @compileError("expected type T to be union or enum"),
    };

    const info = @typeInfo(tag).@"enum";
    inline for (info.field_names, info.field_values) |name, value| {
        if (std.ascii.eqlIgnoreCase(str, name)) return @fromBackingInt(@intCast(value));
    }

    return null;
}

/// Creates the parent directory of a file path, accessible only to the owner; logs and
/// suppresses other creation errors. Who can write to a log directory could replace the
/// log with a link to another file of the server account.
pub fn createPath(file_path: []const u8) void {
    const path = std.fs.path.dirname(file_path) orelse return;

    fs.cwd().makePrivatePath(path) catch |err| {
        if (err == error.PathAlreadyExists) return;

        std.log.err("failed to create path: {s} ({any})", .{ path, err });

        return;
    };
}

/// Writes a local-time timestamp into the caller-provided buffer and returns its byte length.
pub fn timestampf(buff: []u8) usize {
    var buffer: [40]u8 = undefined;

    const time = ctime.time(null);

    // Threads format timestamps concurrently, and `localtime` returns shared memory,
    // except on Windows, where each thread has its own.
    var storage: ctime.struct_tm = undefined;
    const local_time = if (builtin.os.tag == .windows)
        ctime.localtime(&time)
    else
        ctime.localtime_r(&time, &storage);

    const time_len = ctime.strftime(
        &buffer,
        buffer.len,
        "%Y-%m-%dT%H:%M:%S.000 %Z",
        local_time,
    );

    @memcpy(buff.ptr, buffer[0..time_len]);

    return time_len;
}

/// Escapes each CRLF pair as the visible characters `\\r\\n` in an allocated result.
/// The caller owns the returned slice and must free it with `allocator`.
pub fn repr(allocator: std.mem.Allocator, value: []const u8) ![]const u8 {
    const size = std.mem.replacementSize(u8, value, "\r\n", "\\r\\n");
    const output = try allocator.alloc(u8, size);
    _ = std.mem.replace(u8, value, "\r\n", "\\r\\n", output);

    return output;
}
