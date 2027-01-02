//! Encodes the header that protects each record of the journal (AOF v1).
//!
//! | Bytes | Content |
//! | --- | --- |
//! | 0 | `VERSION` |
//! | 1-5 | Length of the payload, little-endian |
//! | 6-7 | Low 16 bits of the XXH64 hash of bytes 0-5, little-endian |
//! | 8-11 | Low 32 bits of the XXH64 hash of the payload, little-endian |
//!
//! The length has a checksum of its own. An incomplete record at the end of the file is
//! therefore known to be one, whatever its payload contains.

const std = @import("std");

const Hash = std.hash.XxHash64;

/// First byte of every record. Identifies the format of the journal.
pub const VERSION: u8 = 1;

pub const HEADER_SIZE = 12;

pub const Header = struct {
    length: usize,
    checksum: u32,
};

/// Returns the header that precedes `payload`.
pub fn headerOf(payload: []const u8) [HEADER_SIZE]u8 {
    std.debug.assert(payload.len != 0 and payload.len <= std.math.maxInt(u40));

    var header: [HEADER_SIZE]u8 = undefined;
    header[0] = VERSION;
    std.mem.writeInt(
        u40,
        header[1..6],
        @intCast(payload.len),
        .little,
    );
    std.mem.writeInt(
        u16,
        header[6..8],
        headerChecksum(&header),
        .little,
    );
    std.mem.writeInt(
        u32,
        header[8..12],
        payloadChecksum(payload),
        .little,
    );

    return header;
}

/// Decodes a header, or returns null if it is damaged.
pub fn parse(header: *const [HEADER_SIZE]u8) ?Header {
    if (header[0] != VERSION) return null;

    if (std.mem.readInt(u16, header[6..8], .little) != headerChecksum(header)) {
        return null;
    }

    const length = std.math.cast(
        usize,
        std.mem.readInt(u40, header[1..6], .little),
    ) orelse return null;

    if (length == 0) return null;

    return .{
        .length = length,
        .checksum = std.mem.readInt(u32, header[8..12], .little),
    };
}

/// Whether `payload` is what the header was made for.
pub fn matches(header: Header, payload: []const u8) bool {
    return header.checksum == payloadChecksum(payload);
}

fn headerChecksum(header: *const [HEADER_SIZE]u8) u16 {
    return @truncate(Hash.hash(0, header[0..6]));
}

fn payloadChecksum(payload: []const u8) u32 {
    return @truncate(Hash.hash(0, payload));
}
