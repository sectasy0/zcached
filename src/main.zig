//! Initializes zcached's runtime, storage, background services, and network server.

const std = @import("std");
const builtin = @import("builtin");
const fs = @import("fs");
const runtime_io = @import("runtime_io");

// Core utilities
const Config = @import("server/config.zig");
const cli = @import("server/cli.zig");
const log = @import("server/logger.zig");

// Networking
const NetworkServer = @import("server/network/server.zig");

// Processing / application logic
const Context = @import("server/context.zig");
const Agent = @import("server/background/agent.zig");
const replay = @import("server/processing/replay.zig").replay;

// Storage / memory
const Memory = @import("server/storage/memory.zig");
const snapshot = @import("server/storage/snapshot.zig");
const AOF = @import("server/storage/aof.zig");
const Metrics = @import("server/metrics.zig");
const Auth = @import("server/auth.zig");

pub const panic = std.debug.FullPanic(panicHandler);

/// Indicates whether the server should continue accepting and serving work.
var running: std.atomic.Value(bool) = .init(true);

/// Records the reason why the process entered its shutdown path.
var shutdown_reason: std.atomic.Value(u8) = .init(0);

const ShutdownReason = enum(u8) {
    none = 0,
    sigterm = 1,
    sigint = 2,
};

/// Log file that receives a panic.
var panic_log_path: []const u8 = log.DEFAULT_PATH;
threadlocal var panicking = false;

/// Selects leak-checking debug allocation in safety builds.
const debug_allocator = builtin.mode == .debug or builtin.mode == .safe;

fn appendAOFBytes(ptr: *anyopaque, bytes: []const u8) anyerror!void {
    const aof: *AOF = @ptrCast(@alignCast(ptr));
    try aof.appendBuffered(bytes);
}

fn commitAOF(ptr: *anyopaque) anyerror!void {
    const aof: *AOF = @ptrCast(@alignCast(ptr));
    try aof.commit();
}

/// Requests graceful shutdown after a termination signal.
const handleSig = if (builtin.os.tag == .windows) struct {
    const windows = std.os.windows;

    extern "kernel32" fn SetConsoleCtrlHandler(
        handler: ?*const fn (windows.DWORD) callconv(.winapi) windows.BOOL,
        add: windows.BOOL,
    ) callconv(.winapi) windows.BOOL;

    fn console(_: windows.DWORD) callconv(.winapi) windows.BOOL {
        shutdown_reason.store(@backingInt(ShutdownReason.sigint), .seq_cst);
        running.store(false, .seq_cst);

        return .TRUE;
    }

    fn install() !void {
        if (SetConsoleCtrlHandler(&console, .TRUE) == .FALSE) return error.ConsoleHandlerFailed;
    }
}.install else struct {
    fn signal(sig: std.posix.SIG) callconv(.c) void {
        shutdown_reason.store(
            switch (sig) {
                .INT => @backingInt(ShutdownReason.sigint),
                .TERM => @backingInt(ShutdownReason.sigterm),
                else => @backingInt(ShutdownReason.none),
            },
            .seq_cst,
        );

        running.store(false, .seq_cst);
    }

    fn install() !void {
        var act: std.posix.Sigaction = .{
            .handler = .{ .handler = signal },
            .mask = std.mem.zeroes(std.posix.sigset_t),
            .flags = 0,
        };

        std.posix.sigaction(std.posix.SIG.TERM, &act, null);
        std.posix.sigaction(std.posix.SIG.INT, &act, null);
    }
}.install;

/// Writes a panic message and stack trace to the configured log before exiting.
fn panicHandler(msg: []const u8, first_trace_addr: ?usize) noreturn {
    @branchHint(.cold);

    // A panic while handling one must not start over.
    if (panicking) {
        std.process.exit(1);
    }

    panicking = true;

    std.log.err("# server panic: {s}", .{msg});

    std.debug.dumpCurrentStackTrace(.{
        .first_address = first_trace_addr orelse @returnAddress(),
    });

    if (log.writePanic(panic_log_path, msg, first_trace_addr orelse @returnAddress())) {
        std.log.err("# server panicked, please check logs in {s}", .{panic_log_path});
    } else |err| {
        std.log.err(
            "# failed to write the panic to {s}: {s}",
            .{ panic_log_path, @errorName(err) },
        );
    }

    std.process.exit(1);
}

/// Builds the process runtime and starts the server using parsed CLI and config.
pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{ .safety = true }) = .init;
    defer {
        if (debug_allocator and gpa.deinit() == .leak) {
            std.process.exit(255);
        }
    }

    const allocator = if (debug_allocator) gpa.allocator() else std.heap.smp_allocator;

    runtime_io.runtime = init.io;
    @import("protocol/set.zig").randomizeHashKey(init.io);

    const result = cli.Parser.parse(allocator, init.minimal.args) catch |err| switch (err) {
        error.UnknownOption, error.MissingValue => std.process.exit(cli.Parser.usage_status),
        else => return err,
    };
    defer result.parser.deinit();

    if (result.args.help) return cli.Parser.showHelp();
    if (result.args.version) return cli.Parser.showVersion();

    var config = Config.load(
        allocator,
        result.args.@"config-path",
        result.args.@"log-path",
    ) catch |err| {
        std.log.err("# startup failed: configuration load from {s}: {any}", .{
            result.args.@"config-path" orelse Config.DEFAULT_PATH,
            err,
        });

        return err;
    };
    defer config.deinit();

    var log_path = result.args.@"log-path" orelse config.log.path;
    const daemon_mode = result.args.daemon or config.daemon.enabled;
    if (daemon_mode) {
        try startDaemon(init.arena.allocator(), result.args, config, &log_path);
    }

    var evented_io: runtime_io.Evented = undefined;
    evented_io.init(allocator) catch |err| {
        std.log.err("# startup failed: evented I/O initialization: {s}", .{@errorName(err)});
        std.process.exit(1);
    };

    defer {
        runtime_io.runtime = init.io;
        evented_io.deinit();
    }

    runtime_io.runtime = evented_io.io();

    // Background worker
    var agent: Agent = try .init(allocator, &running);
    defer agent.deinit();

    try agent.queue.ready.ensureTotalCapacity(config.agent.default_capacity);

    // Recurring persistence work depends on at least one attempt.
    agent.reschedule_retries = @max(1, config.agent.reschedule_retries);

    agent.reschedule_retry_delay_ms = @min(
        config.agent.reschedule_retry_delay_ms,
        std.time.ms_per_min,
    );

    const log_stdout = result.args.sout or config.log.stdout;
    var logger = log.Logger.init(
        allocator,
        log_path,
        log_stdout,
    ) catch |err| {
        std.log.err("# startup failed: logger initialization: {any}", .{err});
        return err;
    };
    defer logger.deinit();

    panic_log_path = logger.log_path;
    defer panic_log_path = log.DEFAULT_PATH;

    logger.configure(config.log) catch |err| {
        logger.err("# startup failed: invalid log buffer size: {any}", .{err});
        return err;
    };

    logger.start() catch |err| {
        logger.err("# startup failed: log writer thread: {any}", .{err});
        return err;
    };

    config.logWarnings(&logger);

    handleSig() catch |err| {
        logger.err("# startup failed: shutdown handler initialization: {s}", .{@errorName(err)});
        return err;
    };

    evented_io.setStackPoolCapacity(config.io.fiber_stack_pool_capacity);

    evented_io.setStackPoolSize(config.io.fiber_stack_size) catch |err| {
        logger.err("# startup failed: invalid fiber stack size: {s}", .{@errorName(err)});
        return err;
    };

    var persister = snapshot.Handler.init(
        allocator,
        config,
        &logger,
        null,
    ) catch |err| {
        logger.err("# startup failed: snapshot handler initialization: {any}", .{err});
        return err;
    };
    defer persister.deinit();

    var memory = Memory.init(
        allocator,
        config,
        &persister,
    ) catch |err| {
        logger.err("# startup failed: memory initialization: {any}", .{err});
        return err;
    };
    defer memory.deinit();

    agent.kickoff() catch |err| {
        logger.err("# startup failed: background agent initialization: {any}", .{err});
        return err;
    };
    defer agent.stop();

    // Released only after the snapshot worker below has finished its last save.
    const snapshot_lock = persister.acquireLock() catch |err| switch (err) {
        error.AlreadyLocked => {
            logger.err(
                "# startup failed: another process is using the snapshot directory {s}",
                .{persister.path.?},
            );

            return err;
        },
        else => unlocked: {
            logger.warn(
                "# snapshot directory {s} is not writable: {any}",
                .{ persister.path.?, err },
            );

            break :unlocked null;
        },
    };
    defer if (snapshot_lock) |file| file.close();

    var snapshot_agent: Agent = try .init(allocator, &running);
    defer snapshot_agent.deinit();

    snapshot_agent.kickoff() catch |err| {
        logger.err("# startup failed: snapshot worker initialization: {any}", .{err});
        return err;
    };

    var auth = Auth.init(allocator, config.auth) catch |err| {
        logger.err("# startup failed: auth configuration: {any}", .{err});
        return err;
    };
    defer auth.deinit();

    var metrics: Metrics = .{};
    var context = Context{
        .config = &config,
        .resources = .{
            .memory = &memory,
            .aof = null,
            .logger = &logger,
            .agent = &agent,
            .snapshot_agent = &snapshot_agent,
            .metrics = &metrics,
            .auth = &auth,
        },
        .running = &running,
    };

    const aof_enabled = config.aof.flush_strategy != .no;
    const aof_lock = if (aof_enabled) AOF.acquireLock(allocator, config.aof.path) catch |err| {
        logger.err(
            "# startup failed: AOF lock (is another process using this file?): {any}",
            .{err},
        );

        return err;
    } else null;
    defer if (aof_lock) |file| file.close();

    var aof = if (aof_enabled) AOF.init(allocator, context) catch |err| {
        logger.err("# startup failed: AOF initialization: {any}", .{err});
        return err;
    } else null;
    defer if (aof) |*journal| journal.deinit();

    if (aof) |*journal| {
        context.resources.aof = .{
            .ptr = journal,
            .append_bytes = appendAOFBytes,
            .commit = commitAOF,
        };

        try restoreFromJournal(journal, &persister, &memory, &logger);
    } else {
        try restoreFromSnapshot(&persister, &memory, &logger);

        const limit = memory.fabric.limit;
        if (limit != 0 and memory.memoryUsed() > limit) {
            logger.warn(
                "# restored data uses {d} bytes, above the memory limit of {d}; writes that need memory will fail",
                .{ memory.memoryUsed(), limit },
            );
        }

        warnAboutUnusedJournal(config.aof.path orelse AOF.AOF_PATH, &persister, &logger);
    }

    const purge_ms = config.maintenance.expired_key_purge_interval_ms;
    const expiry_purge_seconds: i64 = @intCast(
        purge_ms / 1000 + @intFromBool(purge_ms % 1000 != 0),
    );

    var expiry_task = agent.scheduleCancelable(
        Memory.purgeExpired,
        .{&memory},
        expiry_purge_seconds,
    ) catch |err| {
        logger.err("# startup failed: key-expiry scheduling: {any}", .{err});
        return err;
    };
    defer expiry_task.deinit();

    if (aof) |*journal| {
        journal.start() catch |err| {
            logger.err("# startup failed: AOF flush scheduling: {any}", .{err});
            return err;
        };
    }

    persister.start(&snapshot_agent, &memory.fabric) catch |err| {
        logger.err("# startup failed: snapshot scheduling: {any}", .{err});
        return err;
    };
    defer persister.stop();

    {
        var server = NetworkServer.init(allocator, evented_io.io(), context) catch |err| {
            logger.err("# startup failed: network server initialization: {any}", .{err});
            return err;
        };
        defer server.deinit();

        if (daemon_mode and builtin.os.tag != .windows) {
            server.on_ready = @import("server/daemon.zig").ready;
        }

        var shutdown: Shutdown = .{
            .persister = &persister,
            .journal = if (aof) |*journal| journal else null,
            .maintenance = config.maintenance,
        };

        server.on_stopping = .{ .context = &shutdown, .call = Shutdown.begin };

        // A network failure still leaves intact data, which must be saved first.
        const outcome = server.run(evented_io.io());
        Shutdown.begin(&shutdown);

        if (outcome) |_| {} else |err| {
            logger.err("# network server failed: {any}", .{err});
        }

        switch (@as(ShutdownReason, @fromBackingInt(@intCast(shutdown_reason.load(.seq_cst))))) {
            .sigterm => logger.info("# shutdown requested by SIGTERM", .{}),
            .sigint => logger.info("# shutdown requested by SIGINT", .{}),
            .none => logger.info("# server supervisor stopped; beginning graceful shutdown", .{}),
        }

        // Supervisors restart the server only if the exit status reports the failure.
        var stored = true;
        shutdown.secureJournal();

        if (config.maintenance.save_on_shutdown) {
            if (persister.saveFinal(&memory.fabric)) |_| {
                if (aof) |*journal| {
                    journal.snapshot_time = persister.newestTimestamp() catch null;
                }
            } else |err| {
                switch (err) {
                    error.ShutdownTimeout => logger.warn(
                        "# shutdown snapshot abandoned after {d} ms; only the AOF holds the latest data, so keep it enabled",
                        .{config.maintenance.shutdown_timeout_ms},
                    ),
                    else => {
                        logger.err("# shutdown snapshot failed: {any}", .{err});
                        stored = false;
                    },
                }
            }
        }

        if (aof) |*journal| {
            if (journal.stop()) {
                logger.info("# AOF shutdown flush complete", .{});
            } else |err| {
                logger.err("# shutdown incomplete: failed to flush AOF: {any}", .{err});
            }

            if (journal.failed.load(.acquire)) {
                stored = false;
            }
        }

        if (shutdown.overrun()) |elapsed_ms| {
            logger.warn(
                "# shutdown took {d} ms, longer than .maintenance.shutdown_timeout_ms, to avoid losing data",
                .{elapsed_ms},
            );
        }

        if (!stored) return error.PersistenceFailed;

        try outcome;
    }
}

/// Applies `shutdown_timeout_ms` to the only slow work that can be cut short
/// without losing data: a snapshot of a state that the AOF holds as well.
const Shutdown = struct {
    persister: *snapshot.Handler,
    journal: ?*AOF,
    maintenance: Config.MaintenanceConfig,
    started_ms: ?i64 = null,

    /// Starts the clock. A snapshot that a client requested earlier is covered too.
    fn begin(context: *anyopaque) void {
        const self: *Shutdown = @ptrCast(@alignCast(context));
        if (self.started_ms != null) return;

        self.started_ms = runtime_io.awakeMilliseconds();

        const journal = self.journal orelse return;

        if (self.maintenance.shutdown_timeout_ms == 0 or !self.maintenance.flush_aof_on_shutdown) {
            return;
        }

        journal.flush() catch {};
        if (journal.failed.load(.acquire)) return;

        self.persister.setDeadline(self.started_ms.? + self.maintenance.shutdown_timeout_ms);
    }

    /// Flushes the last records ahead of the final snapshot. If this fails, no
    /// snapshot may be abandoned any more.
    fn secureJournal(self: *Shutdown) void {
        const journal = self.journal orelse return;
        if (!self.maintenance.flush_aof_on_shutdown) return;

        journal.flush() catch {};

        if (journal.failed.load(.acquire)) {
            self.persister.setDeadline(null);
        }
    }

    /// Returns the elapsed milliseconds if work that must not be cut short exceeded the
    /// configured time.
    fn overrun(self: *const Shutdown) ?i64 {
        const limit = self.maintenance.shutdown_timeout_ms;
        const elapsed = runtime_io.awakeMilliseconds() - self.started_ms.?;

        return if (limit != 0 and elapsed > limit and !self.persister.hasDeadline())
            elapsed
        else
            null;
    }
};

/// Restores memory from the snapshots alone. Startup fails rather than continue
/// without data that exists: a later save would replace it with less.
fn restoreFromSnapshot(persister: *snapshot.Handler, memory: *Memory, logger: *log.Logger) !void {
    persister.load(&memory.fabric) catch |err| switch (err) {
        error.SnapshotNotFound => logger.info(
            "# no snapshot found; starting with empty storage",
            .{},
        ),
        else => {
            logger.err(
                "# startup failed: snapshots in {s} cannot be restored: {any}. " ++
                    "Fix the cause, or move the files away to start with empty storage.",
                .{ persister.path.?, err },
            );

            return err;
        },
    };
}

/// Restores memory from the journal, preceded by a snapshot if the journal does
/// not start with a baseline of its own.
fn restoreFromJournal(
    journal: *AOF,
    persister: *snapshot.Handler,
    memory: *Memory,
    logger: *log.Logger,
) !void {
    const complete = journal.hasBaseline() catch |err| {
        logger.err("# startup failed: AOF baseline inspection: {any}", .{err});
        return err;
    };

    if (complete) {
        if (persister.newestTimestamp() catch null) |saved_at| {
            persister.last_save.store(@min(saved_at, runtime_io.timestamp()), .monotonic);

            const written_at = (try journal.journal.stat()).mtime.toSeconds();
            if (saved_at > written_at) {
                logger.warn(
                    "# a snapshot is newer than the last AOF write; the AOF is authoritative. " ++
                        "If the server ran without the AOF meanwhile, those changes are only in the snapshot.",
                    .{},
                );
            }
        }
    } else {
        persister.loadForReplay(&memory.fabric) catch |err| switch (err) {
            error.SnapshotNotFound => {},
            else => {
                logger.err(
                    "# startup failed: snapshots in {s} cannot be restored: {any}. " ++
                        "Fix the cause, or move the files away to use only the AOF.",
                    .{ persister.path.?, err },
                );

                return err;
            },
        };

        if (memory.size() != 0 and journal.size() != 0) {
            logger.warn(
                "# an AOF without a baseline and a snapshot may replay mutations more than once; verify restored data",
                .{},
            );
        }
    }

    replay(journal) catch |err| {
        logger.err("# startup failed: AOF replay: {any}", .{err});
        return err;
    };

    journal.ensureBaseline() catch |err| {
        logger.err("# startup failed: AOF baseline creation: {any}", .{err});
        return err;
    };
}

fn warnAboutUnusedJournal(
    path: []const u8,
    persister: *snapshot.Handler,
    logger: *log.Logger,
) void {
    const stat = fs.cwd().statFile(path) catch return;
    if (stat.size == 0) return;

    const saved_at = persister.newestTimestamp() catch null;
    if (saved_at == null or stat.mtime.toSeconds() > saved_at.?) {
        return logger.err(
            "# the AOF is disabled but {s} was written after the newest snapshot, " ++
                "so the loaded data may be outdated. Do not delete the file. To keep its " ++
                "data, start with the AOF enabled and run SAVE before disabling it.",
            .{path},
        );
    }

    logger.warn(
        "# the AOF is disabled but {s} contains data. Move the file away before enabling " ++
            "the AOF again, or its old contents will replace newer snapshots.",
        .{path},
    );
}

/// Detaches the process. Command-line paths are relative to the launch directory;
/// paths from the configuration file are relative to the daemon's working directory.
fn startDaemon(
    arena: std.mem.Allocator,
    args: cli.Args,
    config: Config,
    log_path: *?[]const u8,
) !void {
    if (builtin.os.tag == .windows) {
        std.log.err("# --daemon is not supported on Windows; run through a service manager", .{});
        std.process.exit(1);
    }

    const launch_directory = try std.process.currentPathAlloc(runtime_io.get(), arena);
    if (args.@"log-path") |path| {
        log_path.* = try fs.path.resolve(arena, &.{ launch_directory, path });
    }

    const pid_path = if (args.pid) |path|
        try fs.path.resolve(arena, &.{ launch_directory, path })
    else
        config.daemon.pid_path orelse {
            std.log.err("# the daemon needs a PID file: use --pid or .daemon.pid_path", .{});
            std.process.exit(cli.Parser.usage_status);
        };

    const working_directory = try arena.dupeSentinel(
        u8,
        config.daemon.working_directory orelse "/",
        0,
    );

    @import("server/daemon.zig").daemonize(pid_path, working_directory) catch |err| {
        std.log.err("# startup failed: daemon (pid file {s}, working directory {s}): {s}", .{
            pid_path,
            working_directory,
            @errorName(err),
        });

        std.process.exit(1);
    };
}
