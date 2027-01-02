//! Collects the unit tests of the server and its modules.

comptime {
    _ = @import("tests/helper.zig");
    _ = @import("tests/protocol/handler.zig");
    _ = @import("tests/protocol/serializer.zig");
    _ = @import("tests/protocol/deserializer.zig");
    _ = @import("tests/protocol/types.zig");
    _ = @import("tests/protocol/set.zig");
    _ = @import("tests/protocol/frame.zig");
    _ = @import("tests/protocol/conformance.zig");

    _ = @import("tests/server/config.zig");
    _ = @import("tests/server/cli.zig");
    _ = @import("tests/server/logger.zig");
    _ = @import("tests/server/record_queue.zig");
    _ = @import("tests/server/journal_queue.zig");
    _ = @import("tests/server/journal_record.zig");
    if (@import("builtin").os.tag != .windows) {
        _ = @import("tests/server/daemon.zig");
    }

    _ = @import("tests/server/utils.zig");

    _ = @import("tests/background/fifo.zig");
    _ = @import("tests/background/agent.zig");

    _ = @import("tests/network/connection.zig");
    _ = @import("tests/network/stream_server.zig");
    _ = @import("tests/network/server.zig");

    _ = @import("tests/server/commands.zig");
    _ = @import("tests/server/errors.zig");
    _ = @import("tests/server/requests.zig");
    _ = @import("tests/server/access.zig");
    _ = @import("tests/server/auth.zig");

    _ = @import("tests/server/memory.zig");
    _ = @import("tests/server/snapshot.zig");
    _ = @import("tests/server/aof.zig");
    _ = @import("tests/server/file_window.zig");
    _ = @import("tests/server/node.zig");

    _ = @import("tests/runtime/evented.zig");
    _ = @import("tests/runtime/fs.zig");
    _ = @import("tests/runtime/sync.zig");
    _ = @import("tests/tools/benchmark.zig");
    if (@import("builtin").os.tag == .macos) {
        _ = @import("tests/tools/profile.zig");
    }
}
