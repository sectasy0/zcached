//! Interpretation of expiry arguments, shared by authorization and execution.

const std = @import("std");
const ZType = @import("../protocol/types.zig").ZType;
const Command = @import("registry.zig").Command;

/// Reports whether the arguments give the key a deadline that has already
/// passed. This deletes the key, so it needs the delete scope as well.
/// `now` is a Unix time in milliseconds.
pub fn expiresAtOnce(command: Command, args: []const ZType, now: i64) bool {
    switch (command) {
        .EXPIRE => return args.len > 1 and (parseExpiry(args[1]) catch return false) <= 0,
        .GETEX => {
            var index: usize = 1;
            while (index + 1 < args.len) : (index += 1) {
                if (args[index] != .str) continue;

                const scale: i64 = if (std.ascii.eqlIgnoreCase(args[index].str, "EXAT"))
                    1000
                else if (std.ascii.eqlIgnoreCase(args[index].str, "PXAT"))
                    1
                else
                    continue;

                const amount = parseExpiry(args[index + 1]) catch continue;

                // GETEX rejects amounts that are not positive.
                if (amount > 0 and amount *| scale <= now) return true;
            }

            return false;
        },
        else => return false,
    }
}

/// Reads the integer argument of a command that sets an expiry.
pub fn parseExpiry(value: ZType) error{InvalidExpiry}!i64 {
    return switch (value) {
        .int => value.int,
        .str, .sstr => |text| std.fmt.parseInt(i64, text, 10) catch error.InvalidExpiry,
        else => error.InvalidExpiry,
    };
}
