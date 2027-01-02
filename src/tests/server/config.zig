const std = @import("std");
const builtin = @import("builtin");
const fs = @import("fs");
const Logger = @import("../../server/logger.zig");
const Address = @import("../../server/network/address.zig").Address;

const Config = @import("../../server/config.zig");

fn testPath(comptime line: u32) []const u8 {
    return std.fmt.comptimePrint("./tmp/zcached.{d}.conf.zon", .{line});
}

const fixtures = @import("../fixtures.zig");
const ConfigFile = fixtures.ConfigFile;

test "config default values ipv4" {
    var config_file = try ConfigFile.init(testPath(@src().line));
    try config_file.create(std.testing.allocator, ".{}");
    defer config_file.deinit();

    var config = try Config.load(std.testing.allocator, config_file.path, null);
    defer config.deinit();

    const address = Address.initIp4(.{ 127, 0, 0, 1 }, 7556);
    try std.testing.expect(config.address.eql(address));
    try std.testing.expectEqual(config.max_clients, 512);
    try std.testing.expectEqual(config.workers, 4);
    try std.testing.expectEqual(@as(u31, 1024), config.network.accept_backlog);
    try std.testing.expectEqual(@as(u32, 0), config.network.idle_timeout_ms);
    try std.testing.expectEqual(@as(u32, 30_000), config.network.request_timeout_ms);
    try std.testing.expectEqual(@as(usize, 1024 * 1024), config.max_request_elements);
    try std.testing.expectEqual(@as(usize, 2), config.io.fiber_stack_pool_capacity);
    try std.testing.expectEqual(@as(usize, 4 * 1024 * 1024), config.io.fiber_stack_size);
    try std.testing.expectEqual(@as(u32, 0), config.io.busy_poll_us);
    try std.testing.expectEqual(@as(usize, 512 * 1024), config.memory.allocator_pool_size);
    try std.testing.expectEqual(@as(usize, 128 * 1024), config.memory.pool_growth_chunk);
    try std.testing.expectEqual(@as(f64, 0.25), config.memory.pool_shrink_threshold);
    try std.testing.expectEqual(@as(f64, 0.5), config.memory.pool_shrink_factor);
    try std.testing.expectEqual(@as(u64, 30_000), config.memory.pool_shrink_interval);
    try std.testing.expectEqual(config.client_buffer, 4096);
    try std.testing.expect(!config.log_network_payloads);
    try std.testing.expectEqual(config.max_request_size, 10 * 1024 * 1024);
    try std.testing.expectEqual(config.max_memory, 0);
}

test "config loads fiber stack pool capacity including zero" {
    var file = try ConfigFile.init(testPath(@src().line));
    defer file.deinit();

    for ([_]struct { source: []const u8, capacity: usize }{
        .{ .source = ".{ .io = .{ .fiber_stack_pool_capacity = 0 } }", .capacity = 0 },
        .{ .source = ".{ .io = .{ .fiber_stack_pool_capacity = 5 } }", .capacity = 5 },
    }) |case| {
        try file.create(std.testing.allocator, case.source);

        var config = try Config.load(std.testing.allocator, file.path, null);
        defer config.deinit();

        try std.testing.expectEqual(case.capacity, config.io.fiber_stack_pool_capacity);
    }
}

test "config loads byte sizes from numbers and unit strings" {
    var file = try ConfigFile.init(testPath(@src().line));
    defer file.deinit();

    for ([_]struct { source: []const u8, expected: usize }{
        .{ .source = ".{ .io = .{ .fiber_stack_size = 2097152 } }", .expected = 2 * 1024 * 1024 },
        .{ .source = ".{ .io = .{ .fiber_stack_size = \"2 MiB\" } }", .expected = 2 * 1024 * 1024 },
        .{
            .source = ".{ .max_memory = \"1GiB\", .max_request_size = \"10 MiB\", .client_buffer = \"4KiB\" }",
            .expected = 1024 * 1024 * 1024,
        },
        .{
            .source = ".{ .memory = .{ .limit = \"512MiB\" }, .network = .{ .max_pending_response_bytes = \"1MiB\", .max_response_bytes = \"8MiB\" } }",
            .expected = 512 * 1024 * 1024,
        },
        .{
            .source = ".{ .aof = .{ .rewrite_min_size = \"64MiB\", .rewrite_buffer_size = \"64KiB\", .rewrite_buffer_max_size = \"256KiB\" } }",
            .expected = 64 * 1024 * 1024,
        },
    }) |case| {
        try file.create(std.testing.allocator, case.source);

        var config = try Config.load(std.testing.allocator, file.path, null);
        defer config.deinit();

        if (std.mem.indexOf(u8, case.source, ".fiber_stack_size") != null) {
            try std.testing.expectEqual(case.expected, config.io.fiber_stack_size);
        } else if (std.mem.indexOf(u8, case.source, ".max_memory") != null) {
            try std.testing.expectEqual(case.expected, config.max_memory);
            try std.testing.expectEqual(@as(usize, 10 * 1024 * 1024), config.max_request_size);
            try std.testing.expectEqual(@as(usize, 4 * 1024), config.client_buffer);
        } else if (std.mem.indexOf(u8, case.source, ".memory") != null) {
            try std.testing.expectEqual(case.expected, config.memory.limit);

            try std.testing.expectEqual(
                @as(usize, 1024 * 1024),
                config.network.max_pending_response_bytes,
            );

            try std.testing.expectEqual(
                @as(usize, 8 * 1024 * 1024),
                config.network.max_response_bytes,
            );
        } else {
            try std.testing.expectEqual(case.expected, config.aof.rewrite_min_size);
            try std.testing.expectEqual(@as(usize, 64 * 1024), config.aof.rewrite_buffer_size);
            try std.testing.expectEqual(@as(usize, 256 * 1024), config.aof.rewrite_buffer_max_size);
        }
    }
}

test "config rejects invalid byte size strings" {
    var file = try ConfigFile.init(testPath(@src().line));
    defer file.deinit();

    for ([_][]const u8{
        ".{ .max_request_size = \"10MB\" }",
        ".{ .io = .{ .fiber_stack_size = \"four MiB\" } }",
        ".{ .memory = .{ .limit = \"18446744073709551615GiB\" } }",
    }) |source| {
        try file.create(std.testing.allocator, source);

        try std.testing.expectError(
            error.ParseZon,
            Config.load(std.testing.allocator, file.path, null),
        );
    }
}

test "config loads per-shard allocator pool size" {
    var file = try ConfigFile.init(testPath(@src().line));
    defer file.deinit();

    try file.create(std.testing.allocator, ".{ .memory = .{ .allocator_pool_size = \"1MiB\" } }");

    var config = try Config.load(std.testing.allocator, file.path, null);
    defer config.deinit();

    try std.testing.expectEqual(@as(usize, 1024 * 1024), config.memory.allocator_pool_size);
}

test "config keeps a limited number of snapshots by default" {
    var file = try ConfigFile.init(testPath(@src().line));
    defer file.deinit();

    for ([_][]const u8{ ".{}", ".{ .snapshot = .{ .interval_secs = 60 } }" }) |source| {
        try file.create(std.testing.allocator, source);

        var config = try Config.load(std.testing.allocator, file.path, null);
        defer config.deinit();

        try std.testing.expectEqual(@as(usize, 5), config.snapshot.keep_last);
    }
}

test "config limits response writes unless the limit is disabled" {
    try std.testing.expectEqual(@as(u32, 30_000), (Config.NetworkConfig{}).write_timeout_ms);

    const cases = [_]struct { source: []const u8, expected: u32 }{
        .{ .source = ".{}", .expected = 30_000 },
        .{ .source = ".{ .network = .{ .idle_timeout_ms = 1 } }", .expected = 30_000 },
        .{ .source = ".{ .network = .{ .write_timeout_ms = 0 } }", .expected = 0 },
    };

    for (cases) |case| {
        var file = try ConfigFile.init(testPath(@src().line));
        defer file.deinit();

        try file.create(std.testing.allocator, case.source);

        var config = try Config.load(std.testing.allocator, file.path, null);
        defer config.deinit();

        try std.testing.expectEqual(case.expected, config.network.write_timeout_ms);
    }
}

test "config loads maintenance, daemon, log and network extensions" {
    var file = try ConfigFile.init(testPath(@src().line));
    defer file.deinit();

    try file.create(
        std.testing.allocator,
        \\.{
        \\    .io = .{ .busy_poll_us = 50 },
        \\    .network = .{ .write_timeout_ms = 2500, .accept_backlog = 256 },
        \\    .maintenance = .{
        \\        .expired_key_purge_interval_ms = 250,
        \\        .shutdown_timeout_ms = 8000,
        \\        .save_on_shutdown = false,
        \\        .flush_aof_on_shutdown = false,
        \\    },
        \\    .daemon = .{
        \\        .enabled = true,
        \\        .pid_path = "./tmp/zcached.pid",
        \\        .working_directory = "./tmp",
        \\    },
        \\    .log = .{
        \\        .level = .warning,
        \\        .path = "./tmp/zcached.log",
        \\        .stdout = true,
        \\        .flush_interval_ms = 250,
        \\        .buffer_size = "8KiB",
        \\        .batch_size = "32KiB",
        \\        .max_buffer_size = "128KiB",
        \\    },
        \\}
        ,
    );

    var config = try Config.load(std.testing.allocator, file.path, null);
    defer config.deinit();

    try std.testing.expectEqual(@as(u32, 2500), config.network.write_timeout_ms);
    try std.testing.expectEqual(@as(u31, 256), config.network.accept_backlog);
    try std.testing.expectEqual(@as(u32, 50), config.io.busy_poll_us);
    try std.testing.expectEqual(@as(u32, 250), config.maintenance.expired_key_purge_interval_ms);
    try std.testing.expectEqual(@as(u32, 8000), config.maintenance.shutdown_timeout_ms);
    try std.testing.expect(!config.maintenance.save_on_shutdown);
    try std.testing.expect(!config.maintenance.flush_aof_on_shutdown);
    try std.testing.expect(config.daemon.enabled);
    try std.testing.expectEqualStrings("./tmp/zcached.pid", config.daemon.pid_path.?);
    try std.testing.expectEqualStrings("./tmp", config.daemon.working_directory.?);
    try std.testing.expectEqual(.warning, config.log.level);
    try std.testing.expectEqualStrings("./tmp/zcached.log", config.log.path.?);
    try std.testing.expect(config.log.stdout);
    try std.testing.expectEqual(@as(u32, 250), config.log.flush_interval_ms);
    try std.testing.expectEqual(@as(usize, 8 * 1024), config.log.buffer_size);
    try std.testing.expectEqual(@as(usize, 32 * 1024), config.log.batch_size);
    try std.testing.expectEqual(@as(usize, 128 * 1024), config.log.max_buffer_size);
}

test "config can enable network payload logging explicitly" {
    var config_file = try ConfigFile.init(testPath(@src().line));

    const override: []const u8 =
        \\ .{
        \\     .log_network_payloads = true,
        \\ }
    ;

    try config_file.create(std.testing.allocator, override);
    defer config_file.deinit();

    var config = try Config.load(std.testing.allocator, config_file.path, null);
    defer config.deinit();

    try std.testing.expect(config.log_network_payloads);
}

test "TLS config requires server credentials and a CA for client verification" {
    const TLSConfig = Config.TLSConfig;
    const valid_encryption: TLSConfig = .{
        .enabled = true,
        .cert_path = "server-chain.pem",
        .key_path = "server-key.pem",
    };

    try valid_encryption.validate();

    const invalid_configs = [_]TLSConfig{
        .{ .enabled = true },
        .{ .enabled = true, .cert_path = "", .key_path = "server-key.pem" },
        .{
            .enabled = true,
            .cert_path = "server-chain.pem",
            .key_path = "server-key.pem",
            .verify_mode = .peer,
        },
        .{
            .enabled = true,
            .cert_path = "server-chain.pem",
            .key_path = "server-key.pem",
            .verify_mode = .fail_if_no_peer_cert,
        },
        .{
            .enabled = true,
            .cert_path = "server-chain.pem",
            .key_path = "server-key.pem",
            .ca_path = "",
        },
    };

    for (invalid_configs) |config| {
        try std.testing.expectError(error.InvalidTLSConfig, config.validate());
    }

    const mutual_tls: TLSConfig = .{
        .enabled = true,
        .cert_path = "server-chain.pem",
        .key_path = "server-key.pem",
        .ca_path = "client-ca.pem",
        .verify_mode = .fail_if_no_peer_cert,
    };

    try mutual_tls.validate();
}

test "config loads memory sharding settings alongside legacy memory limit" {
    var config_file = try ConfigFile.init(testPath(@src().line));
    defer config_file.deinit();

    try config_file.create(
        std.testing.allocator,
        \\.{
        \\    .max_memory = 4096,
        \\    .memory = .{ .shard_count = 3, .default_capacity = 8, .limit = 8192 },
        \\}
        ,
    );

    var config = try Config.load(std.testing.allocator, config_file.path, null);
    defer config.deinit();

    try std.testing.expectEqual(@as(usize, 3), config.memory.shard_count);
    try std.testing.expectEqual(@as(usize, 8), config.memory.default_capacity);
    try std.testing.expectEqual(@as(usize, 8192), config.memory.limit);
    try std.testing.expectEqual(@as(usize, 4096), config.max_memory);
}

test "config loads typed network, snapshot and logging sections" {
    var file = try ConfigFile.init(testPath(@src().line));
    defer file.deinit();

    const allocator = std.testing.allocator;
    try file.create(
        allocator,
        \\.{
        \\    .network = .{
        \\        .idle_timeout_ms = 30000,
        \\        .request_timeout_ms = 5000,
        \\        .max_pipeline_commands = 64,
        \\        .max_pending_response_bytes = 65536,
        \\        .max_response_bytes = 1048576,
        \\    },
        \\    .auth = .{
        \\        .enabled = true,
        \\        .path = "./tmp/auth.zon",
        \\        .timeout_ms = 10000,
        \\        .max_attempts = 3,
        \\        .rate_window_ms = 30000,
        \\        .rate_block_ms = 120000,
        \\    },
        \\    .snapshot = .{ .path = "./tmp/snapshots", .interval_secs = 60, .keep_last = 3 },
        \\    .log = .{ .level = .@"error" },
        \\}
        ,
    );

    var config = try Config.load(allocator, file.path, null);
    defer config.deinit();

    try std.testing.expectEqual(@as(u32, 30000), config.network.idle_timeout_ms);
    try std.testing.expectEqual(@as(u32, 5000), config.network.request_timeout_ms);
    try std.testing.expectEqual(@as(usize, 64), config.network.max_pipeline_commands);
    try std.testing.expectEqual(@as(usize, 65536), config.network.max_pending_response_bytes);
    try std.testing.expectEqual(@as(usize, 1048576), config.network.max_response_bytes);
    try std.testing.expect(config.auth.enabled);
    try std.testing.expectEqualStrings("./tmp/auth.zon", config.auth.path.?);
    try std.testing.expectEqual(@as(u32, 10000), config.auth.timeout_ms);
    try std.testing.expectEqual(@as(u16, 3), config.auth.max_attempts);
    try std.testing.expectEqual(@as(u32, 30000), config.auth.rate_window_ms);
    try std.testing.expectEqual(@as(u32, 120000), config.auth.rate_block_ms);
    try std.testing.expectEqualStrings("./tmp/snapshots", config.snapshot.path.?);
    try std.testing.expectEqual(@as(u32, 60), config.snapshot.interval_secs);
    try std.testing.expectEqual(@as(usize, 3), config.snapshot.keep_last);
    try std.testing.expectEqual(.@"error", config.log.level);
}

test "config rejects invalid operational settings" {
    var file = try ConfigFile.init(testPath(@src().line));
    defer file.deinit();

    const allocator = std.testing.allocator;
    for ([_]struct { source: []const u8, failure: anyerror }{
        .{ .source = ".{ .network = .{ .request_timeout_ms = -1 } }", .failure = error.ParseZon },
        .{ .source = ".{ .io = .{ .fiber_stack_pool_capacity = -1 } }", .failure = error.ParseZon },
        .{ .source = ".{ .io = .{ .busy_poll_us = -1 } }", .failure = error.ParseZon },
        .{
            .source = ".{ .network = .{ .idle_timeout_ms = 4294967296 } }",
            .failure = error.ParseZon,
        },
        .{ .source = ".{ .snapshot = .{ .path = \"\" } }", .failure = error.InvalidSnapshotPath },
        .{ .source = ".{ .auth = .{ .path = \"\" } }", .failure = error.InvalidAuthPath },
        .{
            .source = ".{ .memory = .{ .allocator_pool_size = \"513KiB\" } }",
            .failure = error.InvalidAllocatorPoolSize,
        },
        .{
            .source = ".{ .memory = .{ .pool_growth_chunk = \"127KiB\" } }",
            .failure = error.InvalidPoolGrowthChunk,
        },
        .{
            .source = ".{ .memory = .{ .pool_shrink_threshold = 1.1 } }",
            .failure = error.InvalidPoolShrinkSettings,
        },
        .{
            .source = ".{ .memory = .{ .pool_shrink_threshold = 0.5, .pool_shrink_factor = 0 } }",
            .failure = error.InvalidPoolShrinkSettings,
        },
        .{
            .source = ".{ .memory = .{ .allocator_pool_size = \"512KiB\", .pool_growth_chunk = \"128KiB\", .huge_pages = true } }",
            .failure = error.InvalidHugePageConfiguration,
        },
        .{
            .source = ".{ .network = .{ .accept_backlog = 0 } }",
            .failure = error.InvalidAcceptBacklog,
        },
        .{
            .source = ".{ .log = .{ .buffer_size = \"0B\" } }",
            .failure = error.InvalidLogBufferSettings,
        },
        .{
            .source = ".{ .maintenance = .{ .expired_key_purge_interval_ms = 0 } }",
            .failure = error.InvalidMaintenanceSettings,
        },
        .{
            .source = ".{ .aof = .{ .buffer_size = \"0B\" } }",
            .failure = error.InvalidAOFBufferSettings,
        },
        .{
            .source = ".{ .aof = .{ .rewrite_buffer_size = \"0B\" } }",
            .failure = error.InvalidAOFBufferSettings,
        },
        .{
            .source = ".{ .snapshot = .{ .path = \"./persist\" }, .log = .{ .level = .verbose } }",
            .failure = error.ParseZon,
        },
    }) |case| {
        try file.create(allocator, case.source);

        const result = Config.load(allocator, file.path, null);
        if (result) |config| {
            config.deinit();
        } else |_| {}

        try std.testing.expectError(case.failure, result);
    }
}

test "config load custom values ipv4" {
    var config_file = try ConfigFile.init(testPath(@src().line));
    config_file.address = "192.168.0.1";
    config_file.port = "1234";
    config_file.max_clients = "1024";
    config_file.max_memory = "500";
    config_file.client_buffer = "8192";

    try config_file.create(std.testing.allocator, null);
    defer config_file.deinit();

    var config = try Config.load(std.testing.allocator, config_file.path, null);
    defer config.deinit();

    const address = Address.initIp4(.{ 192, 168, 0, 1 }, 1234);
    try std.testing.expect(config.address.eql(address));
    try std.testing.expectEqual(config.max_clients, 1024);
    try std.testing.expectEqual(config.workers, 4);
    try std.testing.expectEqual(config.client_buffer, 8192);
    try std.testing.expectEqual(config.max_request_size, 10 * 1024 * 1024);
    try std.testing.expectEqual(config.max_memory, 500);
}

test "config load custom values ipv6" {
    var config_file = try ConfigFile.init(testPath(@src().line));
    config_file.address = "1fa7:68c4:a912:a3a7:f882:706d:15eb:1fd1";
    config_file.port = "1234";
    config_file.max_clients = "1024";
    config_file.workers = "12";
    config_file.max_memory = "500";

    try config_file.create(std.testing.allocator, null);
    defer config_file.deinit();

    var config = try Config.load(std.testing.allocator, config_file.path, null);
    defer config.deinit();

    const addr: [16]u8 = .{
        0x1f, 0xa7, 0x68, 0xc4,
        0xa9, 0x12, 0xa3, 0xa7,
        0xf8, 0x82, 0x70, 0x6d,
        0x15, 0xeb, 0x1f, 0xd1,
    };

    const address = Address.initIp6(addr, 1234, 0, 0);

    try std.testing.expect(config.address.eql(address));
    try std.testing.expectEqual(config.max_clients, 1024);
    try std.testing.expectEqual(config.workers, 12);
    try std.testing.expectEqual(config.client_buffer, 4096);
    try std.testing.expectEqual(config.max_request_size, 10 * 1024 * 1024);
    try std.testing.expectEqual(config.max_memory, 500);
}

test "config rejects empty port" {
    var config_file = try ConfigFile.init(testPath(@src().line));
    config_file.address = "1fa7:68c4:a912:a3a7:f882:706d:15eb:1fd1";

    // in case there is empty port or another integer value
    // parsing will fail and default values will be loaded.
    config_file.port = "";

    try config_file.create(std.testing.allocator, null);
    defer config_file.deinit();

    try std.testing.expectError(
        error.ParseZon,
        Config.load(std.testing.allocator, config_file.path, null),
    );
}

test "config rejects empty address" {
    var config_file = try ConfigFile.init(testPath(@src().line));

    // address will be ignored and port will be loaded
    config_file.address = "";
    config_file.port = "1234";

    try config_file.create(std.testing.allocator, null);
    defer config_file.deinit();

    try std.testing.expectError(
        error.ParseFailed,
        Config.load(std.testing.allocator, config_file.path, null),
    );
}

test "config rejects empty workers" {
    var config_file = try ConfigFile.init(testPath(@src().line));
    config_file.address = "1fa7:68c4:a912:a3a7:f882:706d:15eb:1fd1";

    // in case there is empty port or another integer value
    // parsing will fail and default values will be loaded.
    config_file.workers = "";

    try config_file.create(std.testing.allocator, null);
    defer config_file.deinit();

    try std.testing.expectError(
        error.ParseZon,
        Config.load(std.testing.allocator, config_file.path, null),
    );
}

test "config load custom values whitelist" {
    // we alerady have set whitelist in ConfigFile
    var config_file = try ConfigFile.init(testPath(@src().line));
    try config_file.create(std.testing.allocator, null);
    defer config_file.deinit();

    var config = try Config.load(std.testing.allocator, config_file.path, null);
    defer config.deinit();

    const address = Address.initIp4(.{ 127, 0, 0, 1 }, 7556);
    try std.testing.expect(config.address.eql(address));
    try std.testing.expectEqual(config.max_clients, 512);
    try std.testing.expectEqual(config.workers, 4);
    try std.testing.expectEqual(config.client_buffer, 4096);
    try std.testing.expectEqual(config.max_request_size, 10 * 1024 * 1024);
    try std.testing.expectEqual(config.max_memory, 0);

    var whitelist = std.array_list.Managed(Address).init(std.testing.allocator);
    defer whitelist.deinit();

    try whitelist.append(Address.initIp4(.{ 127, 0, 0, 1 }, 7556));
    try whitelist.append(Address.initIp4(.{ 127, 0, 0, 2 }, 7556));
    try whitelist.append(Address.initIp4(.{ 127, 0, 0, 3 }, 7556));
    try whitelist.append(Address.initIp4(.{ 127, 0, 0, 4 }, 7556));

    try std.testing.expectEqual(config.whitelist.items.len, 4);
}

test "config of the Docker image loads and is reachable from outside" {
    var config = try Config.load(std.testing.allocator, "docker/zcached.conf.zon", null);
    defer config.deinit();

    try std.testing.expect(config.address.eqlIp(try Address.parseIp("0.0.0.0", 0)));
    try std.testing.expectEqual(0, config.whitelist.items.len);
    try std.testing.expect(std.mem.startsWith(u8, config.aof.path.?, "/var/lib/zcached/"));
}

test "config rejects object whitelist" {
    // we alerady have set whitelist in ConfigFile
    var config_file = try ConfigFile.init(testPath(@src().line));

    const override: []const u8 =
        \\ .{
        \\     .address = "127.0.0.8",
        \\     .port = 7556,
        \\     .max_clients = 512,
        \\     .max_memory = 0,
        \\     .max_request_size = 0,
        \\     .workers = 12,
        \\     .client_buffer = 1024,
        \\     .whitelist = .{}
        \\ }
    ;

    try config_file.create(std.testing.allocator, override);
    defer config_file.deinit();

    try std.testing.expectError(
        error.ParseZon,
        Config.load(std.testing.allocator, config_file.path, null),
    );
}

test "config rejects string whitelist" {
    var config_file = try ConfigFile.init(testPath(@src().line));

    const override: []const u8 =
        \\ .{
        \\     .address = "127.0.0.8",
        \\     .port = 7556,
        \\     .max_clients = 512,
        \\     .max_memory = 0,
        \\     .max_request_size = 0,
        \\     .workers = 12,
        \\     .client_buffer = 1024,
        \\     .whitelist = "",
        \\ }
    ;

    try config_file.create(std.testing.allocator, override);
    defer config_file.deinit();

    try std.testing.expectError(
        error.ParseZon,
        Config.load(std.testing.allocator, config_file.path, null),
    );
}

test "config rejects integer whitelist" {
    // we alerady have set whitelist in ConfigFile
    var config_file = try ConfigFile.init(testPath(@src().line));

    const override: []const u8 =
        \\ .{
        \\     .address = "127.0.0.8",
        \\     .port = 7556,
        \\     .max_clients = 512,
        \\     .max_memory = 0,
        \\     .max_request_size = 0,
        \\     .workers = 12,
        \\     .client_buffer = 1024,
        \\     .whitelist = 0,
        \\ }
    ;

    try config_file.create(std.testing.allocator, override);
    defer config_file.deinit();

    try std.testing.expectError(
        error.ParseZon,
        Config.load(std.testing.allocator, config_file.path, null),
    );
}

test "config load custom values only root" {
    var config_file = try ConfigFile.init(testPath(@src().line));

    const override: []const u8 = ".{}";

    try config_file.create(std.testing.allocator, override);
    defer config_file.deinit();

    var config = try Config.load(std.testing.allocator, config_file.path, null);
    defer config.deinit();

    const address = Address.initIp4(.{ 127, 0, 0, 1 }, 7556);
    try std.testing.expect(config.address.eql(address));
    try std.testing.expectEqual(config.max_clients, 512);
    try std.testing.expectEqual(config.workers, 4);
    try std.testing.expectEqual(config.client_buffer, 4096);
    try std.testing.expectEqual(config.max_request_size, 10 * 1024 * 1024);
    try std.testing.expectEqual(config.max_memory, 0);

    try std.testing.expectEqual(config.whitelist.items.len, 0);
}

test "config rejects empty file" {
    var config_file = try ConfigFile.init(testPath(@src().line));

    const override: []const u8 = "";

    try config_file.create(std.testing.allocator, override);
    defer config_file.deinit();

    try std.testing.expectError(
        error.ParseZon,
        Config.load(std.testing.allocator, config_file.path, null),
    );
}

test "config rejects malformed partial config" {
    // we alerady have set whitelist in ConfigFile
    var config_file = try ConfigFile.init(testPath(@src().line));

    const override: []const u8 =
        \\ .{{
        \\     .address = "127.0.0.8",
        \\     .port = 7556,
        \\     .whitelist = .{},
        \\ }}
    ;

    try config_file.create(std.testing.allocator, override);
    defer config_file.deinit();

    try std.testing.expectError(
        error.ParseZon,
        Config.load(std.testing.allocator, config_file.path, null),
    );
}

test "config rejects unknown root fields" {
    var config_file = try ConfigFile.init(testPath(@src().line));
    try config_file.create(std.testing.allocator, ".{ .unknown_option = 1 }");
    defer config_file.deinit();

    try std.testing.expectError(
        error.ParseZon,
        Config.load(std.testing.allocator, config_file.path, null),
    );
}

test "config rejects overflowing port and zero workers" {
    var config_file = try ConfigFile.init(testPath(@src().line));
    try config_file.create(std.testing.allocator, ".{ .port = 70000 }");
    defer config_file.deinit();

    try std.testing.expectError(
        error.ParseZon,
        Config.load(std.testing.allocator, config_file.path, null),
    );

    try config_file.create(std.testing.allocator, ".{ .workers = 0 }");

    try std.testing.expectError(
        error.InvalidWorkerCount,
        Config.load(std.testing.allocator, config_file.path, null),
    );
}

test "config loads AOF strategy path and rewrite thresholds" {
    var config_file = try ConfigFile.init(testPath(@src().line));

    const override: []const u8 =
        \\ .{
        \\     .aof = .{
        \\         .flush_strategy = .auto,
        \\         .path = "./tmp/test-appendonly.aof",
        \\         .rewrite_percentage = 50,
        \\         .rewrite_min_size = 1024,
        \\     },
        \\ }
    ;

    try config_file.create(std.testing.allocator, override);
    defer config_file.deinit();

    var config = try Config.load(std.testing.allocator, config_file.path, null);
    defer config.deinit();

    try std.testing.expectEqual(Config.AOFConfig.FlushStrategy.auto, config.aof.flush_strategy);
    try std.testing.expectEqualStrings("./tmp/test-appendonly.aof", config.aof.path.?);
    try std.testing.expectEqual(@as(u32, 50), config.aof.rewrite_percentage);
    try std.testing.expectEqual(@as(usize, 1024), config.aof.rewrite_min_size);
}

test "config rejects a named file that does not exist without creating its directory" {
    const directory = "./tmp/zcached-missing-config";
    try std.testing.expectError(
        error.FileNotFound,
        Config.load(std.testing.allocator, directory ++ "/zcached.conf.zon", null),
    );

    try std.testing.expectError(error.FileNotFound, fs.cwd().statFile(directory));
}

test "config rejects text that is not ZON" {
    var file = try ConfigFile.init(testPath(@src().line));
    defer file.deinit();

    for ([_][]const u8{
        "garbage",
        "{}",
        ".{ .port = }",
        ".{ .port = 1 + 1 }",
        "\x00",
        ".{ .a = .{} } }",
    }) |source| {
        try file.create(std.testing.allocator, source);

        try std.testing.expectError(
            error.ParseZon,
            Config.load(std.testing.allocator, file.path, null),
        );
    }
}

test "startup warnings name ignored options, defaults, and an exposed auth file" {
    const auth_path = "./tmp/exposed-auth.zon";
    const log_path = "./tmp/startup-warnings.log";
    fs.cwd().deleteFile(log_path) catch {};
    fs.cwd().deleteFile(auth_path) catch {};
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = auth_path, .data = ".{}" });
    defer fs.cwd().deleteFile(auth_path) catch {};
    defer fs.cwd().deleteFile(log_path) catch {};

    var logger = try Logger.init(std.testing.allocator, log_path, false);
    defer logger.deinit();

    // Defaults, as in the example configuration, are not worth a warning.
    var config: Config = .{ .allocator = std.testing.allocator };
    config.logWarnings(&logger);
    try std.testing.expectEqual(@as(u64, 0), (try logger.file.stat()).size);

    config.missing_file = true;
    config.auth = .{ .enabled = true, .path = auth_path };

    if (builtin.os.tag != .windows) {
        const file = try fs.cwd().openFile(auth_path, .{});
        defer file.close();

        try file.inner.setPermissions(std.testing.io, .fromMode(0o640));
    }

    config.logWarnings(&logger);

    var buffer: [2048]u8 = undefined;
    const file = try fs.cwd().openFile(log_path, .{});
    defer file.close();

    const text = buffer[0..try file.readAll(buffer[0..@min(buffer.len, (try file.stat()).size)])];
    for ([_][]const u8{ "event=config_missing", "without authentication" }) |expected| {
        try std.testing.expect(std.mem.indexOf(u8, text, expected) != null);
    }

    if (builtin.os.tag != .windows) {
        try std.testing.expect(
            std.mem.indexOf(
                u8,
                text,
                "event=auth_file_exposed path=./tmp/exposed-auth.zon mode=640;",
            ) != null,
        );
    }
}

test "client_buffer must be positive and at most 16 MiB" {
    const path = "./tmp/client-buffer.zon";
    try fs.cwd().makePath("./tmp");
    defer fs.cwd().deleteFile(path) catch {};

    for ([_]struct { size: []const u8, valid: bool }{
        .{ .size = "0", .valid = false },
        .{ .size = "1", .valid = true },
        .{ .size = "\"16MiB\"", .valid = true },
        .{ .size = "16777217", .valid = false },
    }) |case| {
        const source = try std.fmt.allocPrint(
            std.testing.allocator,
            ".{{ .client_buffer = {s} }}",
            .{case.size},
        );
        defer std.testing.allocator.free(source);

        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = source });

        if (Config.load(std.testing.allocator, path, null)) |loaded| {
            var config = loaded;
            config.deinit();
            try std.testing.expect(case.valid);
        } else |err| {
            try std.testing.expectEqual(error.InvalidClientBuffer, err);
            try std.testing.expect(!case.valid);
        }
    }
}

test "config loads the limits that a client must not exceed" {
    var file = try ConfigFile.init(testPath(@src().line));
    defer file.deinit();

    for ([_]struct { source: []const u8, elements: usize, timeout: u32 }{
        .{ .source = ".{ .max_request_elements = 7 }", .elements = 7, .timeout = 30_000 },
        .{ .source = ".{ .max_request_elements = 0 }", .elements = 0, .timeout = 30_000 },
        .{
            .source = ".{ .network = .{ .request_timeout_ms = 0 } }",
            .elements = 1024 * 1024,
            .timeout = 0,
        },
    }) |case| {
        try file.create(std.testing.allocator, case.source);

        var config = try Config.load(std.testing.allocator, file.path, null);
        defer config.deinit();

        try std.testing.expectEqual(case.elements, config.max_request_elements);
        try std.testing.expectEqual(case.timeout, config.network.request_timeout_ms);
    }
}
