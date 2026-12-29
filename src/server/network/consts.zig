//! Shared request-framing settings for the network layer.

/// Unread request bytes allowed before authentication; enough for any `AUTH` command.
pub const UNAUTHENTICATED_REQUEST_SIZE: usize = 16 * 1024;

/// Byte that terminates a protocol frame on the client stream.
pub const EXT_CHAR: u8 = @import("../../protocol/frame.zig").DELIMITER;
