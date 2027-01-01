//! Runs long-duration soak and high-concurrency stress tests against zcached.

const std = @import("std");
const client = @import("client");
const runtime_io = @import("runtime_io");

const Io = std.Io;
const allocator = std.heap.page_allocator;

const Mode = enum {
    soak,
    stress,
    all,
};

/// Flush strategies of the server's append-only file.
const AofStrategy = enum {
    no,
    auto,
    everysec,
    always,
};

const Options = struct {
    mode: Mode = .all,
    aof: AofStrategy = .everysec,
    duration_secs: u64 = 300,
    stress_duration_secs: ?u64 = null,
    soak_clients: usize = 16,
    stress_clients: usize = 128,
    requests_per_client: usize = 1_000,
    reconnect_every: usize = 1_000,
    max_memory_growth_mib: usize = 16,
    max_rss_growth_mib: usize = 64,

    fn parse(args: []const [:0]const u8) !Options {
        if (args.len < 2) return error.MissingServerPath;

        var result: Options = .{};
        var index: usize = 2;
        while (index < args.len) : (index += 2) {
            if (index + 1 >= args.len) return error.MissingOptionValue;

            const name = args[index];
            const value = args[index + 1];
            if (std.mem.eql(u8, name, "--mode")) {
                result.mode = std.meta.stringToEnum(Mode, value) orelse return error.InvalidMode;
            } else if (std.mem.eql(u8, name, "--aof")) {
                result.aof = std.meta.stringToEnum(
                    AofStrategy,
                    value,
                ) orelse return error.InvalidAofStrategy;
            } else if (std.mem.eql(u8, name, "--duration-secs")) {
                result.duration_secs = try parsePositive(u64, value);
            } else if (std.mem.eql(u8, name, "--stress-duration-secs")) {
                result.stress_duration_secs = try parsePositive(u64, value);
            } else if (std.mem.eql(u8, name, "--soak-clients")) {
                result.soak_clients = try parseBounded(usize, value, 1, 256);
            } else if (std.mem.eql(u8, name, "--stress-clients")) {
                result.stress_clients = try parseBounded(usize, value, 1, 512);
            } else if (std.mem.eql(u8, name, "--requests")) {
                result.requests_per_client = try parseBounded(usize, value, 1, 1_000_000);
            } else if (std.mem.eql(u8, name, "--reconnect-every")) {
                result.reconnect_every = try parseBounded(usize, value, 1, 1_000_000);
            } else if (std.mem.eql(u8, name, "--max-memory-growth-mib")) {
                result.max_memory_growth_mib = try parsePositive(usize, value);
            } else if (std.mem.eql(u8, name, "--max-rss-growth-mib")) {
                result.max_rss_growth_mib = try parsePositive(usize, value);
            } else {
                return error.UnknownOption;
            }
        }

        return result;
    }

    /// Server connection limit: every worker at once, plus the monitor and
    /// connections that are still closing while a worker reconnects.
    fn maxClients(self: Options) usize {
        return @max(self.soak_clients, self.stress_clients) + 32;
    }
};

const Shared = struct {
    io: Io,
    address: Io.net.IpAddress,
    server_pid: std.process.Child.Id,
    client_count: usize = 0,
    ready_count: std.atomic.Value(usize) = .init(0),
    ready: Io.Event = .unset,
    start: Io.Event = .unset,
    completed: std.atomic.Value(usize) = .init(0),
    connect_mutex: Io.Mutex = .init,
};

const Worker = struct {
    shared: *Shared,
    id: usize,
    iterations: ?usize,
    deadline_ns: ?i96,
    reconnect_every: usize,
    result: ?anyerror = null,

    fn run(self: *Worker) void {
        self.execute() catch |err| {
            self.result = err;
        };
    }

    fn announceReady(self: *Worker) void {
        if (self.shared.ready_count.fetchAdd(1, .acq_rel) + 1 == self.shared.client_count) {
            self.shared.ready.set(self.shared.io);
        }
    }

    fn execute(self: *Worker) !void {
        var announced = false;
        defer if (!announced) self.announceReady();

        const key = try std.fmt.allocPrint(allocator, "__reliability_worker_{d}__", .{self.id});
        defer allocator.free(key);

        var evented: runtime_io.Evented = undefined;
        try evented.init(allocator);
        defer evented.deinit();

        var zclient = try connect(self.shared, evented.io());
        defer if (!zclient.closed) zclient.deinit();

        try setAndExpect(&zclient, key);
        self.announceReady();
        announced = true;
        try self.shared.start.wait(self.shared.io);

        var completed: usize = 0;
        var connection_iterations: usize = 0;
        while (try self.shouldContinue(completed)) {
            try runIteration(&zclient, key);
            _ = self.shared.completed.fetchAdd(1, .monotonic);
            completed += 1;
            connection_iterations += 1;

            if (connection_iterations == self.reconnect_every and self.deadline_ns != null) {
                zclient.deinit();
                connection_iterations = 0;
                zclient = try connect(self.shared, evented.io());
            }
        }

        zclient.deinit();
    }

    fn shouldContinue(self: *Worker, completed: usize) !bool {
        if (self.iterations) |iterations| return completed < iterations;

        const now = std.Io.Clock.awake.now(self.shared.io).nanoseconds;

        return now < self.deadline_ns orelse return error.MissingDeadline;
    }
};

const MemoryStats = struct {
    baseline: usize,
    peak: usize,
    final: usize,
    samples: usize,

    /// Resident memory once every worker is connected, or null where it cannot be measured.
    rss_baseline: ?usize,
    rss_peak: usize,
};

const WorkloadResult = struct {
    operations: usize,
    memory: MemoryStats,
};

const MemoryMonitor = struct {
    shared: *Shared,
    running: std.atomic.Value(bool) = .init(true),
    baseline: usize,
    peak: usize,
    final: usize,
    samples: usize = 0,

    /// Set by `runWorkers` before the workload starts; sampling begins afterwards.
    measure_rss: std.atomic.Value(bool) = .init(false),
    rss_baseline: ?usize = null,
    rss_peak: usize = 0,
    result: ?anyerror = null,

    fn run(self: *MemoryMonitor) void {
        self.execute() catch |err| {
            self.result = err;
        };
    }

    fn execute(self: *MemoryMonitor) !void {
        self.record(self.baseline);

        while (self.running.load(.acquire)) {
            self.record(try readUsedMemory(self.shared));
            try self.recordRss();
            try self.shared.io.sleep(.fromMilliseconds(100), .awake);
        }

        self.record(try readUsedMemory(self.shared));
        try self.recordRss();
    }

    fn recordRss(self: *MemoryMonitor) !void {
        if (!self.measure_rss.load(.acquire)) return;

        self.rss_peak = @max(self.rss_peak, try readRss(self.shared) orelse return);
    }

    fn record(self: *MemoryMonitor, value: usize) void {
        self.final = value;
        self.peak = @max(self.peak, value);
        self.samples += 1;
    }

    fn stop(self: *MemoryMonitor, thread: std.Thread) !MemoryStats {
        self.running.store(false, .release);
        thread.join();
        if (self.result) |err| return err;

        return .{
            .baseline = self.baseline,
            .peak = self.peak,
            .final = self.final,
            .samples = self.samples,
            .rss_baseline = self.rss_baseline,
            .rss_peak = self.rss_peak,
        };
    }
};

fn parsePositive(comptime T: type, value: []const u8) !T {
    const parsed = try std.fmt.parseInt(T, value, 10);
    if (parsed == 0) return error.InvalidOptionValue;

    return parsed;
}

fn parseBounded(comptime T: type, value: []const u8, minimum: T, maximum: T) !T {
    const parsed = try parsePositive(T, value);
    if (parsed < minimum or parsed > maximum) return error.InvalidOptionValue;

    return parsed;
}

/// Opens one connection at a time and waits for a reply on it, so that a burst of
/// clients cannot overflow the listen backlog, which macOS caps at 128.
fn connect(shared: *Shared, io: Io) !client.Client {
    try shared.connect_mutex.lock(shared.io);
    defer shared.connect_mutex.unlock(shared.io);

    var zclient = try client.Client.connect(
        allocator,
        io,
        "127.0.0.1",
        shared.address.getPort(),
        null,
        .{
            .connect_timeout_ms = 0,
            .read_timeout_ms = 30_000,
            .write_timeout_ms = 30_000,
            .reconnect_attempts = 0,
        },
    );
    errdefer zclient.deinit();

    var response = try zclient.ping();
    defer response.deinit();

    try expectValue(response, .{ .sstr = "PONG" });

    return zclient;
}

fn readUsedMemory(shared: *Shared) !usize {
    var evented: runtime_io.Evented = undefined;
    try evented.init(allocator);
    defer evented.deinit();

    var zclient = try connect(shared, evented.io());
    defer zclient.deinit();

    var response = try zclient.info();
    defer response.deinit();

    const info = switch (try response.expectValue()) {
        .str => |value| value,
        else => return error.UnexpectedInfoType,
    };

    const marker = "used_memory:";
    const marker_index = std.mem.indexOf(
        u8,
        info,
        marker,
    ) orelse return error.MissingUsedMemoryMetric;

    const value_start = marker_index + marker.len;
    const value_end = std.mem.indexOfScalarPos(u8, info, value_start, '\r') orelse info.len;

    return std.fmt.parseInt(usize, info[value_start..value_end], 10);
}

/// Returns the server's resident set size in bytes, or null on Windows.
fn readRss(shared: *Shared) !?usize {
    if (@import("builtin").os.tag == .windows) return null;

    var pid_buffer: [32]u8 = undefined;
    const pid = try std.fmt.bufPrint(&pid_buffer, "{d}", .{shared.server_pid});
    const result = try std.process.run(allocator, shared.io, .{
        .argv = &.{ "ps", "-o", "rss=", "-p", pid },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    const kib = try std.fmt.parseInt(usize, std.mem.trim(u8, result.stdout, " \n"), 10);

    return kib * 1024;
}

fn expectValue(response: client.Response, expected: client.Value) !void {
    const actual = try response.expectValue();
    switch (expected) {
        .sstr => |value| switch (actual) {
            .sstr => |received| try std.testing.expectEqualStrings(value, received),
            else => return error.UnexpectedValueType,
        },
        .str => |value| switch (actual) {
            .str => |received| try std.testing.expectEqualStrings(value, received),
            else => return error.UnexpectedValueType,
        },
        .int => |value| switch (actual) {
            .int => |received| try std.testing.expectEqual(value, received),
            else => return error.UnexpectedValueType,
        },
        else => return error.UnsupportedExpectedValue,
    }
}

fn setAndExpect(zclient: *client.Client, key: []const u8) !void {
    var response = try zclient.set(key, .{ .str = "reliability-value" });
    defer response.deinit();

    try expectValue(response, .{ .sstr = "OK" });
}

fn runIteration(zclient: *client.Client, key: []const u8) !void {
    const requests = [_]client.Request{
        .{ .command = "INCR", .arguments = &.{.{ .str = "__reliability_counter__" }} },
        .{ .command = "SET", .arguments = &.{ .{ .str = key }, .{ .str = "reliability-value" } } },
        .{ .command = "GET", .arguments = &.{.{ .str = key }} },
        .{ .command = "PING" },
    };

    const responses = try zclient.pipeline(&requests);
    defer {
        for (responses) |*response| {
            response.deinit();
        }

        allocator.free(responses);
    }

    switch (try responses[0].expectValue()) {
        .int => |value| try std.testing.expect(value > 0),
        else => return error.UnexpectedValueType,
    }

    try expectValue(responses[1], .{ .sstr = "OK" });
    try expectValue(responses[2], .{ .str = "reliability-value" });
    try expectValue(responses[3], .{ .sstr = "PONG" });
}

fn initializeCounter(shared: *Shared) !void {
    var evented: runtime_io.Evented = undefined;
    try evented.init(allocator);
    defer evented.deinit();

    var zclient = try connect(shared, evented.io());
    defer zclient.deinit();

    var response = try zclient.set("__reliability_counter__", .{ .int = 0 });
    defer response.deinit();

    try expectValue(response, .{ .sstr = "OK" });
}

fn verifyCounter(shared: *Shared, expected: i64) !void {
    var evented: runtime_io.Evented = undefined;
    try evented.init(allocator);
    defer evented.deinit();

    var zclient = try connect(shared, evented.io());
    defer zclient.deinit();

    var response = try zclient.get("__reliability_counter__");
    defer response.deinit();

    try expectValue(response, .{ .int = expected });
}

fn runWorkers(
    shared: *Shared,
    client_count: usize,
    iterations: ?usize,
    deadline_ns: ?i96,
    reconnect_every: usize,
) !WorkloadResult {
    shared.client_count = client_count;

    const baseline = try readUsedMemory(shared);
    var monitor = MemoryMonitor{
        .shared = shared,
        .baseline = baseline,
        .peak = baseline,
        .final = baseline,
    };

    const monitor_thread = try std.Thread.spawn(.{}, MemoryMonitor.run, .{&monitor});
    var monitor_stopped = false;
    defer if (!monitor_stopped) {
        _ = monitor.stop(monitor_thread) catch |err| {
            std.debug.print("Failed to stop memory monitor: {s}\n", .{@errorName(err)});
        };
    };

    const workers = try allocator.alloc(Worker, client_count);
    defer allocator.free(workers);

    const threads = try allocator.alloc(std.Thread, client_count);
    defer allocator.free(threads);

    var spawned: usize = 0;
    errdefer {
        shared.start.set(shared.io);

        for (threads[0..spawned]) |thread| {
            thread.join();
        }
    }

    for (workers, threads, 0..) |*worker, *thread, id| {
        worker.* = .{
            .shared = shared,
            .id = id,
            .iterations = iterations,
            .deadline_ns = deadline_ns,
            .reconnect_every = reconnect_every,
        };

        thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
        spawned += 1;
    }

    try shared.ready.wait(shared.io);
    monitor.rss_baseline = try readRss(shared);
    monitor.measure_rss.store(true, .release);
    shared.start.set(shared.io);

    for (threads[0..spawned]) |thread| {
        thread.join();
    }

    spawned = 0;

    for (workers) |worker| {
        if (worker.result) |err| return err;
    }

    const memory = try monitor.stop(monitor_thread);
    monitor_stopped = true;

    return .{
        .operations = shared.completed.load(.acquire),
        .memory = memory,
    };
}

fn reservePort(io: Io) !Io.net.IpAddress {
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var reservation = try address.listen(io, .{});
    defer reservation.deinit(io);

    return reservation.socket.address;
}

fn waitForServer(shared: *Shared) !void {
    var evented: runtime_io.Evented = undefined;
    try evented.init(allocator);
    defer evented.deinit();

    const deadline = std.Io.Clock.awake.now(shared.io).nanoseconds + 10 * std.time.ns_per_s;
    while (std.Io.Clock.awake.now(shared.io).nanoseconds < deadline) {
        var zclient = connect(shared, evented.io()) catch |err| switch (err) {
            error.ConnectionRefused => {
                try shared.io.sleep(.fromMilliseconds(50), .awake);
                continue;
            },
            else => return err,
        };

        zclient.deinit();

        return;
    }

    std.debug.print("Server did not accept connections on port {d}\n", .{shared.address.getPort()});

    return error.ServerStartupTimeout;
}

fn createConfig(io: Io, root: []const u8, port: u16, options: Options) !void {
    var buffer: [2048]u8 = undefined;
    const config = try std.fmt.bufPrint(
        &buffer,
        \\.{{
        \\    .address = "127.0.0.1", .port = {d}, .workers = 8,
        \\    .max_clients = {d}, .client_buffer = 4096,
        \\    .memory = .{{ .limit = 0 }},
        \\    .log_network_payloads = false,
        \\    .tls = .{{ .enabled = false }},
        \\    .snapshot = .{{ .path = "{s}/snapshots", .interval_secs = 0 }},
        \\    .aof = .{{ .flush_strategy = .{s}, .path = "{s}/appendonly.aof", .rewrite_min_size = "1MiB" }},
        \\    .whitelist = .{{ "127.0.0.1" }},
        \\}}
        \\
    ,
        .{ port, options.maxClients(), root, @tagName(options.aof), root },
    );

    const path = try std.fmt.allocPrint(allocator, "{s}/config.zon", .{root});
    defer allocator.free(path);

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = config });
}

fn stopServer(io: Io, process: *std.process.Child) !void {
    const pid = process.id orelse return;
    if (@import("builtin").os.tag == .windows) {
        process.kill(io);
        return;
    } else {
        try std.posix.kill(pid, .TERM);
    }

    const term = try process.wait(io);
    if (term != .exited or term.exited != 0) {
        return error.ServerExitedUncleanly;
    }
}

fn expectMemoryBounded(result: WorkloadResult, options: Options) !void {
    const memory = result.memory;
    try expectGrowthBounded(
        "stored data",
        memory.baseline,
        memory.peak,
        options.max_memory_growth_mib,
    );

    if (memory.rss_baseline) |baseline| {
        try expectGrowthBounded("resident", baseline, memory.rss_peak, options.max_rss_growth_mib);
    }
}

fn expectGrowthBounded(
    name: []const u8,
    baseline: usize,
    peak: usize,
    max_growth_mib: usize,
) !void {
    const max_growth = try std.math.mul(usize, max_growth_mib, 1024 * 1024);
    const growth = peak -| baseline;
    if (growth > max_growth) {
        std.debug.print(
            "{s} memory growth exceeded limit: peak={d} baseline={d} growth={d} limit={d}\n",
            .{ name, peak, baseline, growth, max_growth },
        );

        return error.MemoryGrowthLimitExceeded;
    }
}

fn mib(bytes: usize) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
}

/// Runs the soak workload and returns the resulting counter value.
fn runSoak(shared: *Shared, options: Options) !i64 {
    try initializeCounter(shared);

    const deadline_ns = std.Io.Clock.awake.now(shared.io).nanoseconds +
        try std.math.mul(i96, @intCast(options.duration_secs), std.time.ns_per_s);

    const start = std.Io.Clock.awake.now(shared.io).nanoseconds;

    const result = try runWorkers(
        shared,
        options.soak_clients,
        null,
        deadline_ns,
        options.reconnect_every,
    );

    const counter: i64 = @intCast(result.operations);
    try verifyCounter(shared, counter);
    try expectMemoryBounded(result, options);

    const elapsed_ns = std.Io.Clock.awake.now(shared.io).nanoseconds - start;
    const elapsed_secs = @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, std.time.ns_per_s);

    std.debug.print(
        "soak: {d} clients, {d} iterations, {d:.2}s, {d:.0} iter/s, memory {d:.2}/{d:.2}/{d:.2} MiB baseline/peak/final ({d} samples), RSS {d:.0}/{d:.0} MiB baseline/peak\n",
        .{
            options.soak_clients,
            result.operations,
            elapsed_secs,
            @as(f64, @floatFromInt(result.operations)) / elapsed_secs,
            mib(result.memory.baseline),
            mib(result.memory.peak),
            mib(result.memory.final),
            result.memory.samples,
            mib(result.memory.rss_baseline orelse 0),
            mib(result.memory.rss_peak),
        },
    );

    return counter;
}

/// Runs the stress workload and returns the resulting counter value.
fn runStress(shared: *Shared, options: Options) !i64 {
    try initializeCounter(shared);

    const deadline_ns = if (options.stress_duration_secs) |duration_secs|
        std.Io.Clock.awake.now(shared.io).nanoseconds +
            try std.math.mul(i96, @intCast(duration_secs), std.time.ns_per_s)
    else
        null;

    const iterations: ?usize = if (deadline_ns == null) options.requests_per_client else null;
    const result = try runWorkers(
        shared,
        options.stress_clients,
        iterations,
        deadline_ns,
        options.reconnect_every,
    );

    const counter: i64 = @intCast(result.operations);
    try verifyCounter(shared, counter);
    try expectMemoryBounded(result, options);

    if (iterations != null) {
        try std.testing.expectEqual(
            std.math.mul(usize, options.stress_clients, options.requests_per_client),
            result.operations,
        );
    }

    std.debug.print(
        "stress: {d} clients, {d} pipeline iterations, {d} validated commands, memory {d:.2}/{d:.2}/{d:.2} MiB baseline/peak/final ({d} samples), RSS {d:.0}/{d:.0} MiB baseline/peak\n",
        .{
            options.stress_clients,
            result.operations,
            result.operations * 4,
            mib(result.memory.baseline),
            mib(result.memory.peak),
            mib(result.memory.final),
            result.memory.samples,
            mib(result.memory.rss_baseline orelse 0),
            mib(result.memory.rss_peak),
        },
    );

    return counter;
}

fn startServer(io: Io, argv: []const []const u8) !std.process.Child {
    return std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .inherit,
    });
}

fn resetShared(shared: *Shared) void {
    shared.client_count = 0;
    shared.ready_count = .init(0);
    shared.ready = .unset;
    shared.start = .unset;
    shared.completed = .init(0);
}

fn runReliability(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = Options.parse(args) catch |err| {
        std.debug.print(
            \\Usage: reliability SERVER [--mode soak|stress|all]
            \\  [--duration-secs N] [--soak-clients 1..256]
            \\  [--stress-clients 1..512] [--requests 1..1000000]
            \\  [--stress-duration-secs N]
            \\  [--reconnect-every 1..1000000] [--max-memory-growth-mib N]
            \\  [--aof no|auto|everysec|always] [--max-rss-growth-mib N]
            \\
        ,
            .{},
        );

        return err;
    };

    var threaded = Io.Threaded.init(allocator, .{ .environ = init.minimal.environ });
    defer threaded.deinit();

    const io = threaded.io();
    runtime_io.runtime = io;

    Io.Dir.cwd().createDir(io, "tmp", .default_dir) catch |err| {
        if (err != error.PathAlreadyExists) return err;
    };

    const root = try std.fmt.allocPrint(
        allocator,
        "tmp/.zcached-reliability-{d}",
        .{runtime_io.timestampNanoseconds()},
    );
    defer allocator.free(root);

    try Io.Dir.cwd().createDir(io, root, .default_dir);

    defer Io.Dir.cwd().deleteTree(io, root) catch |err| {
        std.debug.print("Failed to remove {s}: {s}\n", .{ root, @errorName(err) });
    };

    const address = try reservePort(io);
    try createConfig(io, root, address.getPort(), options);

    const config_path = try std.fmt.allocPrint(allocator, "{s}/config.zon", .{root});
    defer allocator.free(config_path);

    const log_path = try std.fmt.allocPrint(allocator, "{s}/server.log", .{root});
    defer allocator.free(log_path);

    const argv = [_][]const u8{ args[1], "--config-path", config_path, "--log-path", log_path };
    var process = try startServer(io, &argv);
    var stopped = false;
    defer if (!stopped) process.kill(io);

    var shared: Shared = .{ .io = io, .address = address, .server_pid = process.id.? };
    try waitForServer(&shared);

    const counter = switch (options.mode) {
        .soak => try runSoak(&shared, options),
        .stress => try runStress(&shared, options),
        .all => all: {
            _ = try runSoak(&shared, options);
            resetShared(&shared);

            break :all try runStress(&shared, options);
        },
    };

    stopped = true;
    try stopServer(io, &process);

    // On Windows the server is killed, which may lose the last unflushed second.
    if (options.aof == .no or @import("builtin").os.tag == .windows) return;

    process = try startServer(io, &argv);
    stopped = false;
    try waitForServer(&shared);
    try verifyCounter(&shared, counter);
    stopped = true;
    try stopServer(io, &process);
}

pub fn main(init: std.process.Init) !void {
    try runReliability(init);
}
