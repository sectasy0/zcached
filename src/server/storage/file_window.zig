//! Reads a file from front to back while keeping only a small part of it in memory.
//!
//! The caller looks at the unread bytes, asks for more until they hold a complete item,
//! and then skips that item. The buffer grows only for an item that is larger than it.

const std = @import("std");
const fs = @import("fs");
const runtime_io = @import("runtime_io");

const Self = @This();

/// Initial buffer size of readers that have no reason to choose another one.
pub const DEFAULT_SIZE = 256 * 1024;

file: fs.File,
allocator: std.mem.Allocator,
buffer: []u8,

/// Range of `buffer` that has been read but not skipped.
start: usize = 0,
end: usize = 0,

/// File offset after the bytes in `buffer`.
position: u64 = 0,

/// Borrows `file` and starts at its first byte.
pub fn init(allocator: std.mem.Allocator, file: fs.File, size: usize) !Self {
    return .{
        .file = file,
        .allocator = allocator,
        .buffer = try allocator.alloc(u8, size),
    };
}

pub fn deinit(self: *Self) void {
    self.allocator.free(self.buffer);
}

/// Returns the buffered bytes that were not skipped. Valid until the next `readMore`.
pub fn unread(self: *const Self) []u8 {
    return self.buffer[self.start..self.end];
}

/// File offset of the first unread byte.
pub fn offset(self: *const Self) u64 {
    return self.position - self.unread().len;
}

/// Marks the first `count` unread bytes as processed. They stay valid until `readMore`.
pub fn skip(self: *Self, count: usize) void {
    std.debug.assert(count <= self.unread().len);
    self.start += count;
}

/// Adds bytes after the unread ones. Returns false at the end of the file.
pub fn readMore(self: *Self) !bool {
    if (self.start != 0) {
        const rest = self.unread();
        std.mem.copyForwards(u8, self.buffer, rest);
        self.start = 0;
        self.end = rest.len;
    }

    if (self.end == self.buffer.len) {
        self.buffer = try self.allocator.realloc(self.buffer, self.buffer.len * 2);
    }

    const count = try self.file.inner.readPositional(
        runtime_io.get(),
        &.{self.buffer[self.end..]},
        self.position,
    );

    self.position += count;
    self.end += count;

    return count != 0;
}

/// Continues at `position`, which may be anywhere in the file.
pub fn seek(self: *Self, position: u64) void {
    self.start = 0;
    self.end = 0;
    self.position = position;
}
