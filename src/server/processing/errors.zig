//! Converts command-processing errors into the server's wire-format error replies.
//! Client-facing error replies contain stable codes only, never request text.

const Logger = @import("../logger.zig");
const consts = @import("../network/consts.zig");

/// Logs `err`, writes its stable code and terminator to `out`, and propagates I/O failures.
/// Ordinary replies such as a missing key or a rejected request are logged at debug level
/// only and counted in the metrics; failures of the server itself are warnings.
pub fn handle(out: anytype, err: anyerror, logger: *Logger) !void {
    const reply = code(err);
    const server_failure = switch (err) {
        error.SaveFailure, error.AuthReloadFailed => true,
        error.ServerShuttingDown => false,
        else => reply == null,
    };

    logger.log(
        if (server_failure) .Warning else .Debug,
        "event=command_failed error={s}",
        .{@errorName(err)},
    );

    try out.writeByte('-');
    try out.writeAll(reply orelse "INTERNAL_ERROR");
    try out.writeAll("\r\n");
    try out.writeByte(consts.EXT_CHAR);
}

/// Returns the stable code of an expected error, or null for an internal one.
fn code(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.Unprocessable => "UNPROCESSABLE",
        error.UnknownCommand => "UNKNOWN_COMMAND",
        error.InvalidType => "INVALID_TYPE",
        error.InvalidKey, error.KeyNotString => "KEY_NOT_STRING",
        error.InvalidCommand => "INVALID_COMMAND",
        error.InvalidArgs => "INVALID_ARGUMENTS",
        error.NoAuth => "NOAUTH",
        error.InvalidCredentials => "INVALID_CREDENTIALS",
        error.NoPermission => "NO_PERMISSION",
        error.AuthRateLimited => "AUTH_RATE_LIMITED",
        error.AuthTimeout => "AUTH_TIMEOUT",
        error.AuthReloadFailed => "AUTH_RELOAD_FAILED",
        error.NotFound => "NOT_FOUND",
        error.MemoryLimitExceeded => "MEMORY_LIMIT_EXCEEDED",
        error.MaxClientsReached => "MAX_CLIENTS_REACHED",
        error.PayloadExceeded => "PAYLOAD_EXCEEDED",
        error.ResponseTooLarge => "RESPONSE_TOO_LARGE",
        error.NotWhitelisted => "NOT_WHITELISTED",
        error.SaveFailure => "SAVE_FAILURE",
        error.SaveInProgress => "SAVE_IN_PROGRESS",
        error.InvalidLength => "INVALID_LENGTH",
        error.InvalidExpiry => "INVALID_EXPIRY",
        error.BusyKey => "BUSY_KEY",
        else => null,
    };
}
