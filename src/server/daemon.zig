//! Detaches the server into the background, reports its startup result to the
//! launching process, and owns the PID file.

const std = @import("std");
const fs = @import("fs");
const c = @import("c");

/// Write end of the pipe on which the launching process waits.
var launcher: std.posix.fd_t = -1;

/// `/dev/null`, kept open until standard output and error move to it.
var null_file: fs.File = undefined;

/// Locked for the lifetime of the daemon, so a second instance cannot use it.
var pid_file: fs.File = undefined;

/// Continues in a detached process running in `working_directory`.
///
/// The launching process does not return: it exits with status 0 once the daemon calls
/// `ready`, and with status 1 if the daemon exits before that. Until then the daemon
/// keeps the launcher's standard error, so startup failures stay visible.
pub fn daemonize(pid_path: []const u8, working_directory: [:0]const u8) !void {
    var pipe: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&pipe) != 0) return error.PipeFailed;

    const child = c.fork();
    if (child < 0) return error.ForkFailed;

    if (child > 0) {
        _ = std.c.close(pipe[1]);
        awaitReady(pipe[0]);
    }

    _ = std.c.close(pipe[0]);
    launcher = pipe[1];

    if (c.setsid() < 0) return error.SetSidFailed;

    // A process that does not lead its session cannot acquire a terminal.
    const daemon = c.fork();
    if (daemon < 0) return error.ForkFailed;

    if (daemon > 0) {
        std.c._exit(0);
    }

    _ = c.umask(0o007);
    if (c.chdir(working_directory.ptr) < 0) return error.WorkingDirectoryUnavailable;

    null_file = try fs.cwd().openFile("/dev/null", .{ .mode = .read_write });
    try redirect(std.posix.STDIN_FILENO);
    pid_file = try createPidFile(pid_path, c.getpid());
}

/// Tells the launching process that the server accepts connections and lets go of its output.
pub fn ready() void {
    // Keep the descriptors occupied so that reactor handles cannot be mistaken for them.
    for ([_]c_int{ std.posix.STDOUT_FILENO, std.posix.STDERR_FILENO }) |target| {
        redirect(target) catch |err| std.log.err(
            "# failed to redirect daemon output: {s}",
            .{@errorName(err)},
        );
    }

    while (std.c.write(launcher, "1", 1) < 0 and std.c.errno(-1) == .INTR) {}
    _ = std.c.close(launcher);
}

/// Exits with the daemon's startup result. End of file means that it exited early.
fn awaitReady(pipe: std.posix.fd_t) noreturn {
    var byte: [1]u8 = undefined;
    while (true) {
        const count = std.c.read(pipe, &byte, 1);
        if (count < 0 and std.c.errno(-1) == .INTR) continue;

        if (count == 1) {
            std.c._exit(0);
        }

        std.debug.print("zcached: the daemon failed to start\n", .{});
        std.c._exit(1);
    }
}

/// Replaces a standard descriptor with `/dev/null`, retrying interrupted copies.
fn redirect(target: c_int) !void {
    while (true) {
        switch (std.posix.errno(c.dup2(null_file.inner.handle, target))) {
            .SUCCESS => return,
            .INTR => continue,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

/// Locks the PID file and then replaces its contents. The caller keeps it open to hold the lock.
/// A file locked by a running instance is left unchanged.
pub fn createPidFile(pid_path: []const u8, pid: c.pid_t) !fs.File {
    const file = try fs.cwd().createFile(pid_path, .{ .truncate = false });
    errdefer file.close();

    if (!try file.tryLock(.exclusive)) return error.AlreadyRunning;

    try file.inner.setLength(@import("runtime_io").get(), 0);

    var buffer: [32]u8 = undefined;
    try file.writeAll(try std.fmt.bufPrint(&buffer, "{d}", .{pid}));

    return file;
}
