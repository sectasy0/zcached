//! Locates frame boundaries by following declared value lengths.
//!
//! A frame is one encoded value followed by `DELIMITER`. The delimiter byte is
//! only meaningful after a complete value: inside bulk and simple strings it is
//! ordinary payload, so stored data can never terminate a frame early.

const std = @import("std");

/// Byte that must follow every complete top-level value.
pub const DELIMITER: u8 = '\x03';

/// Reports whether an encoded value can start with `byte`.
pub fn isMarker(byte: u8) bool {
    return switch (byte) {
        '+', '-', '$', ',', '*', '#', '_', '%', ':', '~', '/' => true,
        else => false,
    };
}

/// Resumable boundary scanner for one frame.
///
/// `scan` receives all bytes buffered since the start of the frame. It keeps its
/// position between calls, so data arriving in small reads is examined once.
/// Assign `.{}` before scanning the next frame.
pub const Scanner = struct {
    /// Offset of the first byte that has not been accepted yet.
    pos: usize = 0,

    /// Offset from which the search for a line or frame end continues.
    search: usize = 0,

    /// Values still expected before the delimiter.
    remaining: usize = 1,
    state: State = .value,

    /// Set when the frame violates the encoding rules and ends at an arbitrary delimiter.
    malformed: bool = false,

    const State = enum {
        /// Expecting a value, or the delimiter once `remaining` is zero.
        value,

        /// The frame is not well formed; it ends at the next delimiter byte.
        malformed,

        /// `pos` is the offset of the delimiter.
        complete,
    };

    /// Returns the offset of the frame's delimiter, or null if more bytes are needed.
    /// Repeated calls after completion return the same offset.
    pub fn scan(self: *Scanner, bytes: []const u8) ?usize {
        while (true) {
            switch (self.state) {
                .complete => return self.pos,
                .malformed => {
                    const end = std.mem.indexOfScalarPos(u8, bytes, self.search, DELIMITER) orelse {
                        self.search = bytes.len;
                        return null;
                    };

                    self.pos = end;
                    self.state = .complete;
                },
                .value => {
                    if (self.pos >= bytes.len) return null;

                    if (self.remaining == 0) {
                        if (bytes[self.pos] == DELIMITER) {
                            self.state = .complete;
                        } else {
                            _ = self.reject(self.pos);
                        }

                        continue;
                    }

                    if (!self.acceptValue(bytes)) return null;
                },
            }
        }
    }

    /// Like `scan` for values without a delimiter: returns the offset after the last of
    /// the `remaining` values, or null if more bytes are needed.
    pub fn scanValues(self: *Scanner, bytes: []const u8) error{Malformed}!?usize {
        while (self.remaining != 0) {
            if (self.pos >= bytes.len or !self.acceptValue(bytes)) return null;
            if (self.malformed) return error.Malformed;
        }

        return self.pos;
    }

    /// Consumes the next value header and any bulk payload.
    /// Returns false if the value is not fully buffered.
    fn acceptValue(self: *Scanner, bytes: []const u8) bool {
        const marker = bytes[self.pos];
        const free_text = switch (marker) {
            '+', '-' => true,
            '$', ',', '*', '#', '_', '%', ':', '~', '/' => false,
            else => return self.reject(self.pos),
        };

        const start = self.pos + 1;
        const from = @max(self.search, start);
        const newline = std.mem.indexOfScalarPos(u8, bytes, from, '\n');

        // Only text lines may contain the delimiter byte. Elsewhere it proves
        // that the line is broken, so the sender gets an error immediately.
        if (!free_text) {
            const stop = newline orelse bytes.len;
            if (std.mem.indexOfScalar(u8, bytes[@min(from, stop)..stop], DELIMITER)) |offset| {
                return self.reject(from + offset);
            }
        }

        const line_end = newline orelse {
            self.search = bytes.len;
            return false;
        };

        if (line_end == start or bytes[line_end - 1] != '\r') return self.reject(line_end);

        const line = bytes[start .. line_end - 1];
        const next = line_end + 1;

        switch (marker) {
            '$' => {
                const length = parseCount(line) orelse return self.reject(next);
                const payload_end = std.math.add(
                    usize,
                    next,
                    length,
                ) catch return self.reject(next);

                const end = std.math.add(usize, payload_end, 2) catch return self.reject(next);

                if (bytes.len > payload_end and bytes[payload_end] != '\r') {
                    return self.reject(payload_end);
                }

                if (bytes.len < end) {
                    // Rescan this short header when more of the payload arrives.
                    self.search = line_end;
                    return false;
                }

                if (bytes[payload_end + 1] != '\n') return self.reject(payload_end);

                self.advance(end);
            },
            '*', '~', '/', '%' => {
                const count = parseCount(line) orelse return self.reject(next);
                const children = std.math.mul(usize, count, if (marker == '%') 2 else 1) catch
                    return self.reject(next);

                self.remaining = std.math.add(usize, self.remaining, children) catch
                    return self.reject(next);

                self.advance(next);
            },
            '_' => {
                if (line.len != 0) return self.reject(next);

                self.advance(next);
            },
            else => self.advance(next),
        }

        return true;
    }

    fn advance(self: *Scanner, position: usize) void {
        self.pos = position;
        self.search = position;
        self.remaining -= 1;
    }

    fn reject(self: *Scanner, position: usize) bool {
        self.state = .malformed;
        self.malformed = true;
        self.search = position;

        return true;
    }
};

/// A GET request in the form that clients send, found at the start of buffered input.
pub const PlainGet = struct {
    key: []const u8,

    /// Bytes of the frame including its delimiter.
    length: usize,
};

/// A SET request without an expiry whose value is a bulk string, like `PlainGet`.
pub const PlainSet = struct {
    key: []const u8,
    value: []const u8,

    /// Bytes of the frame including its delimiter.
    length: usize,
};

/// Recognizes a complete `GET key` frame without parsing it in general. Returns null
/// for every other input, also if it is an unusual or incomplete encoding of GET.
pub fn plainGet(bytes: []const u8) ?PlainGet {
    const prefix = "*2\r\n$3\r\nGET\r\n";
    if (!std.mem.startsWith(u8, bytes, prefix)) return null;

    var pos: usize = prefix.len;
    const key = plainString(bytes, &pos) orelse return null;
    if (pos == bytes.len or bytes[pos] != DELIMITER) return null;

    return .{ .key = key, .length = pos + 1 };
}

/// Recognizes a complete `SET key value` frame under the same conditions as `plainGet`.
pub fn plainSet(bytes: []const u8) ?PlainSet {
    const prefix = "*3\r\n$3\r\nSET\r\n";
    if (!std.mem.startsWith(u8, bytes, prefix)) return null;

    var pos: usize = prefix.len;
    const key = plainString(bytes, &pos) orelse return null;
    const value = plainString(bytes, &pos) orelse return null;
    if (pos == bytes.len or bytes[pos] != DELIMITER) return null;

    return .{ .key = key, .value = value, .length = pos + 1 };
}

/// Returns the bulk string at `pos` and moves `pos` behind it. Returns null if it is
/// incomplete, or if its length is written with anything but a few digits.
inline fn plainString(bytes: []const u8, pos: *usize) ?[]const u8 {
    // Longer strings are rare, and the bound rules out overflow.
    const max_digits = 9;
    if (pos.* == bytes.len or bytes[pos.*] != '$') return null;

    const digits = pos.* + 1;
    var digits_end = digits;
    var length: usize = 0;
    while (digits_end < bytes.len and std.ascii.isDigit(bytes[digits_end])) : (digits_end += 1) {
        if (digits_end == digits + max_digits) return null;

        length = length * 10 + (bytes[digits_end] - '0');
    }

    if (digits_end == digits) return null;

    const line_break = "\r\n";
    const start = digits_end + line_break.len;
    const end = start + length;
    if (bytes.len < end + line_break.len) return null;
    if (!std.mem.eql(u8, bytes[digits_end..][0..line_break.len], line_break)) return null;
    if (!std.mem.eql(u8, bytes[end..][0..line_break.len], line_break)) return null;

    pos.* = end + line_break.len;

    return bytes[start..end];
}

/// Parses a length exactly as the value parser does, so both agree on boundaries.
pub fn parseCount(line: []const u8) ?usize {
    return std.fmt.parseInt(usize, line, 10) catch null;
}
