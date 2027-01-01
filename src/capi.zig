//! Exports the client as the C library declared in `include/zcached.h`.

const std = @import("std");
const client = @import("client");
const Evented = @import("runtime_io").Evented;

/// Only tests replace it, to make allocations fail and to find leaks.
pub var allocator = std.heap.c_allocator;

const CValue = struct {
    value: client.Value,
};

const CClient = struct {
    evented: Evented,
    inner: client.Client,
    last_error: [256:0]u8 = @splat(0),
};

const CRequest = struct {
    command: []const u8,
    arguments: []client.Value,
};

const CResult = struct {
    status: zcached_result,
    value: ?*CValue = null,
};

const CPipeline = struct {
    owner: *CClient,
    requests: std.array_list.Managed(CRequest),
    results: std.array_list.Managed(CResult),

    fn clearRequests(self: *CPipeline) void {
        for (self.requests.items) |request| {
            for (request.arguments) |*value| {
                client.freeValue(allocator, value);
            }

            allocator.free(request.arguments);
        }

        self.requests.clearRetainingCapacity();
    }

    fn clearResults(self: *CPipeline) void {
        for (self.results.items) |result| {
            if (result.value) |value| {
                destroyValue(@ptrCast(value));
            }
        }

        self.results.clearRetainingCapacity();
    }
};

pub const zcached_client = opaque {};
pub const zcached_value = opaque {};
pub const zcached_pipeline = opaque {};

pub const zcached_result = enum(c_int) {
    ok = 0,
    not_found = 1,
    invalid_argument = 2,
    invalid_response = 3,
    server_error = 4,
    connection_closed = 5,
    timeout = 6,
    io_error = 7,
    tls_error = 8,
    out_of_memory = 9,
    wrong_thread = 10,
};

const ZValueType = enum(c_int) {
    string = 0,
    integer = 1,
    float = 2,
    map = 3,
    boolean = 4,
    array = 5,
    set = 6,
    unordered_set = 7,
    null = 8,
};

pub const zcached_command = enum(c_int) {
    ping = 0,
    auth = 1,
    get = 2,
    set = 3,
    gset = 4,
    expire = 5,
    ttl = 6,
    persist = 7,
    delete = 8,
    flush = 9,
    mget = 10,
    mset = 11,
    msetnx = 12,
    incr = 13,
    decr = 14,
    append = 15,
    dbsize = 16,
    save = 17,
    asave = 18,
    keys = 19,
    lastsave = 20,
    sizeof = 21,
    rename = 22,
    echo = 23,
    copy = 24,
    info = 25,
    command = 26,
    client = 27,
    getex = 28,
};

pub const zcached_tls_verify_mode = enum(c_int) {
    none = 0,
    ca = 1,
    ca_and_host = 2,
};

pub const zcached_options = extern struct {
    struct_size: usize,
    abi_version: u32,
    host: ?[*:0]const u8,
    port: u16,
    token: ?[*:0]const u8,
    connect_timeout_ms: u32,
    read_timeout_ms: u32,
    write_timeout_ms: u32,
    max_response_bytes: usize,
    read_chunk_bytes: usize,
    reconnect_attempts: u8,
    reconnect_initial_delay_ms: u32,
    reconnect_max_delay_ms: u32,
    tls_enabled: bool,
    tls_verify_mode: c_int,
    tls_server_name: ?[*:0]const u8,
    tls_ca_path: ?[*:0]const u8,
    tls_cert_path: ?[*:0]const u8,
    tls_key_path: ?[*:0]const u8,
};

pub const zcached_request = extern struct {
    command: c_int,
    arguments: ?[*]const ?*const zcached_value,
    argument_count: usize,
};

pub const zcached_key_value = extern struct {
    key: ?[*:0]const u8,
    value: ?*const zcached_value,
};

pub export fn zcached_client_abi_version() u32 {
    return 1;
}

pub export fn zcached_options_init(options: ?*zcached_options) void {
    const target = options orelse return;
    target.* = .{
        .struct_size = @sizeOf(zcached_options),
        .abi_version = 1,
        .host = null,
        .port = 7556,
        .token = null,
        .connect_timeout_ms = 5_000,
        .read_timeout_ms = 30_000,
        .write_timeout_ms = 30_000,
        .max_response_bytes = 64 * 1024 * 1024,
        .read_chunk_bytes = 16 * 1024,
        .reconnect_attempts = 3,
        .reconnect_initial_delay_ms = 50,
        .reconnect_max_delay_ms = 2_000,
        .tls_enabled = false,
        .tls_verify_mode = @backingInt(zcached_tls_verify_mode.ca_and_host),
        .tls_server_name = null,
        .tls_ca_path = null,
        .tls_cert_path = null,
        .tls_key_path = null,
    };
}

pub export fn zcached_connect(options: ?*const zcached_options) ?*zcached_client {
    return @ptrCast(connect(options orelse return null) catch return null);
}

fn connect(source: *const zcached_options) !*CClient {
    if (source.struct_size < @sizeOf(zcached_options) or source.abi_version != 1) {
        return error.InvalidArgument;
    }

    const host_c = source.host orelse return error.InvalidArgument;

    const client_tls_verify: client.TLSOptions.VerifyMode = switch (source.tls_verify_mode) {
        @backingInt(zcached_tls_verify_mode.none) => .none,
        @backingInt(zcached_tls_verify_mode.ca) => .ca,
        @backingInt(zcached_tls_verify_mode.ca_and_host) => .ca_and_host,
        else => return error.InvalidArgument,
    };

    const holder = try allocator.create(CClient);
    errdefer allocator.destroy(holder);

    try holder.evented.init(allocator);
    errdefer holder.evented.deinit();

    const io = holder.evented.io();
    holder.last_error = @splat(0);

    holder.inner = try client.Client.connect(
        allocator,
        io,
        std.mem.span(host_c),
        source.port,
        if (source.token) |token| std.mem.span(token) else null,
        .{
            .connect_timeout_ms = source.connect_timeout_ms,
            .read_timeout_ms = source.read_timeout_ms,
            .write_timeout_ms = source.write_timeout_ms,
            .max_response_bytes = source.max_response_bytes,
            .read_chunk_bytes = source.read_chunk_bytes,
            .reconnect_attempts = source.reconnect_attempts,
            .reconnect_initial_delay_ms = source.reconnect_initial_delay_ms,
            .reconnect_max_delay_ms = source.reconnect_max_delay_ms,
            .tls = .{
                .enabled = source.tls_enabled,
                .verify_mode = client_tls_verify,
                .server_name = if (source.tls_server_name) |path| std.mem.span(path) else null,
                .ca_path = if (source.tls_ca_path) |path| std.mem.span(path) else null,
                .cert_path = if (source.tls_cert_path) |path| std.mem.span(path) else null,
                .key_path = if (source.tls_key_path) |path| std.mem.span(path) else null,
            },
        },
    );

    return holder;
}

pub export fn zcached_close(handle: ?*zcached_client) void {
    const holder: *CClient = @ptrCast(@alignCast(handle orelse return));

    // The handle is idle, so its runtime may be shut down by any thread.
    holder.evented.adopt();
    holder.inner.deinit();
    holder.evented.deinit();
    allocator.destroy(holder);
}

pub export fn zcached_last_error(handle: ?*zcached_client) ?[*:0]const u8 {
    const holder = cclient(handle) catch |err| return switch (err) {
        error.InvalidArgument => null,
        error.WrongThread => "WrongThread",
    };

    return &holder.last_error;
}

pub export fn zcached_ping(handle: ?*zcached_client) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    return finishResponse(holder, holder.inner.ping(), null);
}

pub export fn zcached_auth(handle: ?*zcached_client, token: ?[*:0]const u8) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const value = cstring(token) orelse return reportInvalid(holder);

    return finishResponse(holder, holder.inner.auth(value), null);
}

pub export fn zcached_auth_reload(handle: ?*zcached_client) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    return finishResponse(holder, holder.inner.authReload(), null);
}

pub export fn zcached_info(handle: ?*zcached_client, output: ?*?*zcached_value) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    return finishResponse(holder, holder.inner.info(), output);
}

pub export fn zcached_commands(handle: ?*zcached_client, output: ?*?*zcached_value) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    return finishResponse(holder, holder.inner.commands(), output);
}

pub export fn zcached_command_count(
    handle: ?*zcached_client,
    output: ?*?*zcached_value,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    return finishResponse(holder, holder.inner.commandCount(), output);
}

pub export fn zcached_client_list(
    handle: ?*zcached_client,
    output: ?*?*zcached_value,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    return finishResponse(holder, holder.inner.clientList(), output);
}

pub export fn zcached_client_id(
    handle: ?*zcached_client,
    output: ?*?*zcached_value,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    return finishResponse(holder, holder.inner.clientId(), output);
}

pub export fn zcached_get(
    handle: ?*zcached_client,
    key: ?[*:0]const u8,
    output: ?*?*zcached_value,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const key_slice = cstring(key) orelse return reportInvalid(holder);

    return finishResponse(holder, holder.inner.get(key_slice), output);
}

pub export fn zcached_getex(
    handle: ?*zcached_client,
    key: ?[*:0]const u8,
    mode: c_int,
    expiry: i64,
    output: ?*?*zcached_value,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const key_slice = cstring(key) orelse return reportInvalid(holder);

    const option: client.GetExExpiry = switch (mode) {
        0 => .none,
        1 => .persist,
        2 => .{ .ex = expiry },
        3 => .{ .px = expiry },
        4 => .{ .exat = expiry },
        5 => .{ .pxat = expiry },
        else => return reportInvalid(holder),
    };

    return finishResponse(holder, holder.inner.getEx(key_slice, option), output);
}

pub export fn zcached_set(
    handle: ?*zcached_client,
    key: ?[*:0]const u8,
    value: ?*const zcached_value,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const key_slice = cstring(key) orelse return reportInvalid(holder);
    const c_value: *const CValue = @ptrCast(@alignCast(value orelse return reportInvalid(holder)));

    return finishResponse(holder, holder.inner.set(key_slice, c_value.value), null);
}

pub export fn zcached_set_ex(
    handle: ?*zcached_client,
    key: ?[*:0]const u8,
    value: ?*const zcached_value,
    seconds: i64,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const key_slice = cstring(key) orelse return reportInvalid(holder);
    const c_value: *const CValue = @ptrCast(@alignCast(value orelse return reportInvalid(holder)));

    return finishResponse(holder, holder.inner.setEx(key_slice, c_value.value, seconds), null);
}

pub export fn zcached_set_px(
    handle: ?*zcached_client,
    key: ?[*:0]const u8,
    value: ?*const zcached_value,
    milliseconds: i64,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const key_slice = cstring(key) orelse return reportInvalid(holder);
    const c_value: *const CValue = @ptrCast(@alignCast(value orelse return reportInvalid(holder)));

    return finishResponse(holder, holder.inner.setPx(key_slice, c_value.value, milliseconds), null);
}

pub export fn zcached_gset(
    handle: ?*zcached_client,
    key: ?[*:0]const u8,
    value: ?*const zcached_value,
    output: ?*?*zcached_value,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const key_slice = cstring(key) orelse return reportInvalid(holder);
    const c_value: *const CValue = @ptrCast(@alignCast(value orelse return reportInvalid(holder)));

    return finishResponse(holder, holder.inner.gset(key_slice, c_value.value), output);
}

pub export fn zcached_expire(
    handle: ?*zcached_client,
    key: ?[*:0]const u8,
    seconds: i64,
    output: ?*?*zcached_value,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const key_slice = cstring(key) orelse return reportInvalid(holder);

    return finishResponse(holder, holder.inner.expire(key_slice, seconds), output);
}

pub export fn zcached_ttl(
    handle: ?*zcached_client,
    key: ?[*:0]const u8,
    output: ?*?*zcached_value,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const key_slice = cstring(key) orelse return reportInvalid(holder);

    return finishResponse(holder, holder.inner.ttl(key_slice), output);
}

pub export fn zcached_persist(
    handle: ?*zcached_client,
    key: ?[*:0]const u8,
    output: ?*?*zcached_value,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const key_slice = cstring(key) orelse return reportInvalid(holder);

    return finishResponse(holder, holder.inner.persist(key_slice), output);
}

pub export fn zcached_delete(handle: ?*zcached_client, key: ?[*:0]const u8) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const key_slice = cstring(key) orelse return reportInvalid(holder);

    return finishResponse(holder, holder.inner.delete(key_slice), null);
}

pub export fn zcached_flush(handle: ?*zcached_client) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    return finishResponse(holder, holder.inner.flush(), null);
}

pub export fn zcached_mget(
    handle: ?*zcached_client,
    key_names: ?[*]const ?[*:0]const u8,
    count: usize,
    output: ?*?*zcached_value,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    if (count != 0 and key_names == null) return reportInvalid(holder);

    const keys = allocator.alloc([]const u8, count) catch |err| return report(holder, err);
    defer allocator.free(keys);

    if (key_names) |source| {
        for (source[0..count], 0..) |key, index| {
            keys[index] = cstring(key) orelse return reportInvalid(holder);
        }
    }

    return finishResponse(holder, holder.inner.mget(keys), output);
}

pub export fn zcached_mset(
    handle: ?*zcached_client,
    pairs: ?[*]const zcached_key_value,
    count: usize,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const converted = convertPairs(pairs, count) catch |err| return report(holder, err);
    defer allocator.free(converted);

    return finishResponse(holder, holder.inner.mset(converted), null);
}

pub export fn zcached_msetnx(
    handle: ?*zcached_client,
    pairs: ?[*]const zcached_key_value,
    count: usize,
    output: ?*?*zcached_value,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const converted = convertPairs(pairs, count) catch |err| return report(holder, err);
    defer allocator.free(converted);

    return finishResponse(holder, holder.inner.msetnx(converted), output);
}

pub export fn zcached_incr(
    handle: ?*zcached_client,
    key: ?[*:0]const u8,
    output: ?*?*zcached_value,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const key_slice = cstring(key) orelse return reportInvalid(holder);

    return finishResponse(holder, holder.inner.incr(key_slice), output);
}

pub export fn zcached_decr(
    handle: ?*zcached_client,
    key: ?[*:0]const u8,
    output: ?*?*zcached_value,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const key_slice = cstring(key) orelse return reportInvalid(holder);

    return finishResponse(holder, holder.inner.decr(key_slice), output);
}

pub export fn zcached_append(
    handle: ?*zcached_client,
    key: ?[*:0]const u8,
    value: ?[*:0]const u8,
    output: ?*?*zcached_value,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const key_slice = cstring(key) orelse return reportInvalid(holder);
    const bytes = cstring(value) orelse return reportInvalid(holder);

    return finishResponse(holder, holder.inner.append(key_slice, bytes), output);
}

pub export fn zcached_dbsize(handle: ?*zcached_client, output: ?*?*zcached_value) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    return finishResponse(holder, holder.inner.dbsize(), output);
}

pub export fn zcached_save(handle: ?*zcached_client) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    return finishResponse(holder, holder.inner.save(), null);
}

pub export fn zcached_asave(handle: ?*zcached_client) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    return finishResponse(holder, holder.inner.asave(), null);
}

pub export fn zcached_keys(handle: ?*zcached_client, output: ?*?*zcached_value) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    return finishResponse(holder, holder.inner.keys(), output);
}

pub export fn zcached_lastsave(handle: ?*zcached_client, output: ?*?*zcached_value) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    return finishResponse(holder, holder.inner.lastsave(), output);
}

pub export fn zcached_sizeof(
    handle: ?*zcached_client,
    key: ?[*:0]const u8,
    output: ?*?*zcached_value,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const key_slice = cstring(key) orelse return reportInvalid(holder);

    return finishResponse(holder, holder.inner.sizeof(key_slice), output);
}

pub export fn zcached_rename(
    handle: ?*zcached_client,
    source: ?[*:0]const u8,
    destination: ?[*:0]const u8,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const old = cstring(source) orelse return reportInvalid(holder);
    const new = cstring(destination) orelse return reportInvalid(holder);

    return finishResponse(holder, holder.inner.rename(old, new), null);
}

pub export fn zcached_echo(
    handle: ?*zcached_client,
    message: ?[*:0]const u8,
    output: ?*?*zcached_value,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const value = cstring(message) orelse return reportInvalid(holder);

    return finishResponse(holder, holder.inner.echo(value), output);
}

pub export fn zcached_copy(
    handle: ?*zcached_client,
    source: ?[*:0]const u8,
    destination: ?[*:0]const u8,
    replace: bool,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);
    const source_key = cstring(source) orelse return reportInvalid(holder);
    const destination_key = cstring(destination) orelse return reportInvalid(holder);

    return finishResponse(holder, holder.inner.copy(source_key, destination_key, replace), null);
}

pub export fn zcached_execute(
    handle: ?*zcached_client,
    command: c_int,
    arguments: ?[*]const ?*const zcached_value,
    argument_count: usize,
    output: ?*?*zcached_value,
) zcached_result {
    const holder = cclient(handle) catch |err| return handleError(err);

    if (output) |ptr| {
        ptr.* = null;
    }

    const name = commandName(command) orelse return reportInvalid(holder);
    const values = copyArguments(arguments, argument_count) catch |err| return report(holder, err);
    defer {
        for (values) |*value| {
            client.freeValue(allocator, value);
        }

        allocator.free(values);
    }

    var response = holder.inner.execute(.{
        .command = name,
        .arguments = values,
    }) catch |err| return report(holder, err);
    defer response.deinit();

    if (output) |ptr| return responseValue(holder, &response, ptr);

    return consumeStatus(holder, &response);
}

pub export fn zcached_pipeline_create(handle: ?*zcached_client) ?*zcached_pipeline {
    const holder = cclient(handle) catch return null;
    const pipeline = allocator.create(CPipeline) catch return null;
    pipeline.* = .{
        .owner = holder,
        .requests = .init(allocator),
        .results = .init(allocator),
    };

    return @ptrCast(pipeline);
}

pub export fn zcached_pipeline_add(
    handle: ?*zcached_pipeline,
    request: ?*const zcached_request,
) zcached_result {
    const pipeline = cpipeline(handle) catch |err| return handleError(err);
    const source = request orelse {
        setClientError(pipeline.owner, "request is null");
        return .invalid_argument;
    };

    const command = commandName(source.command) orelse return reportInvalid(pipeline.owner);
    pipeline.requests.ensureUnusedCapacity(1) catch |err| return report(pipeline.owner, err);

    const values = copyArguments(
        source.arguments,
        source.argument_count,
    ) catch |err| return report(pipeline.owner, err);

    pipeline.requests.appendAssumeCapacity(.{ .command = command, .arguments = values });

    return success(pipeline.owner);
}

pub export fn zcached_pipeline_execute(handle: ?*zcached_pipeline) zcached_result {
    const pipeline = cpipeline(handle) catch |err| return handleError(err);
    pipeline.clearResults();
    if (pipeline.requests.items.len == 0) return reportInvalid(pipeline.owner);

    const requests = allocator.alloc(client.Request, pipeline.requests.items.len) catch
        return report(pipeline.owner, error.OutOfMemory);
    defer allocator.free(requests);

    for (pipeline.requests.items, 0..) |request, index| {
        requests[index] = .{
            .command = request.command,
            .arguments = request.arguments,
        };
    }

    var responses = pipeline.owner.inner.pipeline(requests) catch |err|
        return report(pipeline.owner, err);
    defer allocator.free(responses);

    var copied: usize = 0;
    defer for (responses[copied..]) |*response| response.deinit();

    pipeline.results.ensureTotalCapacity(responses.len) catch |err| {
        return report(pipeline.owner, err);
    };

    for (responses) |*response| {
        const status = switch (response.reply) {
            .server_error => |message| serverErrorStatus(message),
            .value => |value| blk: {
                const result_value = createValueCopy(value) catch |err| {
                    pipeline.clearResults();
                    return report(pipeline.owner, err);
                };

                pipeline.results.appendAssumeCapacity(.{ .status = .ok, .value = result_value });

                break :blk null;
            },
        };

        if (status) |result_status| {
            pipeline.results.appendAssumeCapacity(.{
                .status = result_status,
            });
        }

        response.deinit();
        copied += 1;
    }

    return success(pipeline.owner);
}

pub export fn zcached_pipeline_result_count(handle: ?*const zcached_pipeline) usize {
    const pipeline: *const CPipeline = @ptrCast(@alignCast(handle orelse return 0));
    return pipeline.results.items.len;
}

pub export fn zcached_pipeline_result(
    handle: ?*const zcached_pipeline,
    index: usize,
    output: ?*?*const zcached_value,
) zcached_result {
    const pipeline: *const CPipeline = @ptrCast(@alignCast(handle orelse return .invalid_argument));

    if (output) |ptr| {
        ptr.* = null;
    }

    if (index >= pipeline.results.items.len) return .invalid_argument;

    const result = pipeline.results.items[index];
    if (output) |ptr| {
        ptr.* = if (result.value) |value| @ptrCast(value) else null;
    }

    return result.status;
}

pub export fn zcached_pipeline_free(handle: ?*zcached_pipeline) void {
    const pipeline: *CPipeline = @ptrCast(@alignCast(handle orelse return));
    pipeline.clearRequests();
    pipeline.clearResults();
    pipeline.requests.deinit();
    pipeline.results.deinit();
    allocator.destroy(pipeline);
}

pub export fn zcached_value_new_string(data: ?[*]const u8, length: usize) ?*zcached_value {
    if (length != 0 and data == null) return null;

    const bytes: []const u8 = if (data) |ptr| ptr[0..length] else &.{};
    const owned = allocator.dupe(u8, bytes) catch return null;

    return createOpaqueValue(.{ .str = owned });
}

pub export fn zcached_value_new_integer(value: i64) ?*zcached_value {
    return createOpaqueValue(.{ .int = value });
}

pub export fn zcached_value_new_float(value: f64) ?*zcached_value {
    return createOpaqueValue(.{ .float = value });
}

pub export fn zcached_value_new_boolean(value: bool) ?*zcached_value {
    return createOpaqueValue(.{ .bool = value });
}

pub export fn zcached_value_new_null() ?*zcached_value {
    return createOpaqueValue(.{ .null = {} });
}

pub export fn zcached_value_new_array(
    items: ?[*]const ?*const zcached_value,
    count: usize,
) ?*zcached_value {
    const value = buildArray(items, count) catch return null;
    return createOpaqueValue(value);
}

pub export fn zcached_value_new_map(
    keys: ?[*]const ?[*]const u8,
    key_lengths: ?[*]const usize,
    values: ?[*]const ?*const zcached_value,
    count: usize,
) ?*zcached_value {
    const value = buildMap(keys, key_lengths, values, count) catch return null;
    return createOpaqueValue(value);
}

pub export fn zcached_value_new_set(
    items: ?[*]const ?*const zcached_value,
    count: usize,
) ?*zcached_value {
    const value = buildSet(items, count, false) catch return null;
    return createOpaqueValue(value);
}

pub export fn zcached_value_new_unordered_set(
    items: ?[*]const ?*const zcached_value,
    count: usize,
) ?*zcached_value {
    const value = buildSet(items, count, true) catch return null;
    return createOpaqueValue(value);
}

pub export fn zcached_value_free(value: ?*zcached_value) void {
    destroyValue(value);
}

pub export fn zcached_value_type(handle: ?*const zcached_value) ZValueType {
    const value: *const CValue = @ptrCast(@alignCast(handle orelse return .null));
    return switch (value.value) {
        .str, .sstr, .err => .string,
        .int => .integer,
        .float => .float,
        .map => .map,
        .bool => .boolean,
        .array => .array,
        .set => .set,
        .uset => .unordered_set,
        .null => .null,
    };
}

pub export fn zcached_value_as_string(
    handle: ?*const zcached_value,
    output: ?*?[*]const u8,
    length: ?*usize,
) bool {
    const value: *const CValue = @ptrCast(@alignCast(handle orelse return false));
    const bytes: []const u8 = switch (value.value) {
        .str, .sstr => |text| text,
        else => return false,
    };

    if (output) |ptr| {
        ptr.* = bytes.ptr;
    }

    if (length) |ptr| {
        ptr.* = bytes.len;
    }

    return true;
}

pub export fn zcached_value_as_integer(handle: ?*const zcached_value, output: ?*i64) bool {
    const value: *const CValue = @ptrCast(@alignCast(handle orelse return false));
    if (value.value != .int) return false;

    if (output) |ptr| {
        ptr.* = value.value.int;
    }

    return true;
}

pub export fn zcached_value_as_float(handle: ?*const zcached_value, output: ?*f64) bool {
    const value: *const CValue = @ptrCast(@alignCast(handle orelse return false));
    if (value.value != .float) return false;

    if (output) |ptr| {
        ptr.* = value.value.float;
    }

    return true;
}

pub export fn zcached_value_as_boolean(handle: ?*const zcached_value, output: ?*bool) bool {
    const value: *const CValue = @ptrCast(@alignCast(handle orelse return false));
    if (value.value != .bool) return false;

    if (output) |ptr| {
        ptr.* = value.value.bool;
    }

    return true;
}

pub export fn zcached_value_length(handle: ?*const zcached_value) usize {
    const value: *const CValue = @ptrCast(@alignCast(handle orelse return 0));
    return switch (value.value) {
        .array => |array| array.items.len,
        .map => |map| map.count(),
        .set => |set| set.count(),
        .uset => |set| set.count(),
        .str, .sstr => |text| text.len,
        else => 0,
    };
}

pub export fn zcached_value_array_at(
    handle: ?*const zcached_value,
    index: usize,
    output: ?*?*zcached_value,
) bool {
    if (output) |ptr| {
        ptr.* = null;
    }

    const value: *const CValue = @ptrCast(@alignCast(handle orelse return false));
    if (value.value != .array or index >= value.value.array.items.len) return false;

    return outputCopy(value.value.array.items[index], output);
}

pub export fn zcached_value_map_at(
    handle: ?*const zcached_value,
    index: usize,
    key_output: ?*?[*]const u8,
    key_length_output: ?*usize,
    value_output: ?*?*zcached_value,
) bool {
    if (key_output) |ptr| {
        ptr.* = null;
    }

    if (key_length_output) |ptr| {
        ptr.* = 0;
    }

    if (value_output) |ptr| {
        ptr.* = null;
    }

    const value: *const CValue = @ptrCast(@alignCast(handle orelse return false));
    if (value.value != .map) return false;

    var iterator = value.value.map.iterator();
    var current: usize = 0;
    while (iterator.next()) |entry| : (current += 1) {
        if (current != index) continue;

        if (key_output) |ptr| {
            ptr.* = entry.key_ptr.*.ptr;
        }

        if (key_length_output) |ptr| {
            ptr.* = entry.key_ptr.*.len;
        }

        return outputCopy(entry.value_ptr.*, value_output);
    }

    return false;
}

pub export fn zcached_value_set_at(
    handle: ?*const zcached_value,
    index: usize,
    output: ?*?*zcached_value,
) bool {
    const value: *const CValue = @ptrCast(@alignCast(handle orelse return false));

    if (output) |ptr| {
        ptr.* = null;
    }

    var current: usize = 0;

    return switch (value.value) {
        .set => |set| blk: {
            var iterator = set.iterator();
            while (iterator.next()) |entry| : (current += 1) {
                if (current == index) {
                    break :blk outputCopy(entry.key_ptr.*, output);
                }
            }

            break :blk false;
        },
        .uset => |set| blk: {
            var iterator = set.iterator();
            while (iterator.next()) |entry| : (current += 1) {
                if (current == index) {
                    break :blk outputCopy(entry.*, output);
                }
            }

            break :blk false;
        },
        else => false,
    };
}

fn createOpaqueValue(value: client.Value) ?*zcached_value {
    const owned = allocator.create(CValue) catch {
        var mutable = value;
        client.freeValue(allocator, &mutable);

        return null;
    };

    owned.* = .{ .value = value };

    return @ptrCast(owned);
}

fn createValueCopy(value: client.Value) !*CValue {
    const owned = try allocator.create(CValue);
    errdefer allocator.destroy(owned);

    owned.value = try client.copyValue(allocator, value);

    return owned;
}

fn destroyValue(value: ?*zcached_value) void {
    const owned: *CValue = @ptrCast(@alignCast(value orelse return));
    client.freeValue(allocator, &owned.value);
    allocator.destroy(owned);
}

fn outputCopy(value: client.Value, output: ?*?*zcached_value) bool {
    const output_ptr = output orelse return false;
    const copy = createValueCopy(value) catch return false;
    output_ptr.* = @ptrCast(copy);

    return true;
}

const HandleError = error{ InvalidArgument, WrongThread };

/// Resolves a handle for a call that uses its runtime. Only the thread that created
/// the handle runs that runtime; on any other thread the call would never finish.
fn cclient(handle: ?*zcached_client) HandleError!*CClient {
    const holder: *CClient = @ptrCast(@alignCast(handle orelse return error.InvalidArgument));
    if (holder.evented.owner != std.Thread.getCurrentId()) return error.WrongThread;

    return holder;
}

fn cpipeline(handle: ?*zcached_pipeline) HandleError!*CPipeline {
    const pipeline: *CPipeline = @ptrCast(@alignCast(handle orelse return error.InvalidArgument));
    _ = try cclient(@ptrCast(pipeline.owner));

    return pipeline;
}

/// The handle's error text is not updated: it belongs to the owning thread.
fn handleError(err: HandleError) zcached_result {
    return switch (err) {
        error.InvalidArgument => .invalid_argument,
        error.WrongThread => .wrong_thread,
    };
}

fn cstring(value: ?[*:0]const u8) ?[]const u8 {
    return std.mem.span(value orelse return null);
}

fn commandName(command_value: c_int) ?[]const u8 {
    return switch (command_value) {
        @backingInt(zcached_command.ping) => "PING",
        @backingInt(zcached_command.auth) => "AUTH",
        @backingInt(zcached_command.get) => "GET",
        @backingInt(zcached_command.getex) => "GETEX",
        @backingInt(zcached_command.set) => "SET",
        @backingInt(zcached_command.gset) => "GSET",
        @backingInt(zcached_command.expire) => "EXPIRE",
        @backingInt(zcached_command.ttl) => "TTL",
        @backingInt(zcached_command.persist) => "PERSIST",
        @backingInt(zcached_command.delete) => "DELETE",
        @backingInt(zcached_command.flush) => "FLUSH",
        @backingInt(zcached_command.mget) => "MGET",
        @backingInt(zcached_command.mset) => "MSET",
        @backingInt(zcached_command.msetnx) => "MSETNX",
        @backingInt(zcached_command.incr) => "INCR",
        @backingInt(zcached_command.decr) => "DECR",
        @backingInt(zcached_command.append) => "APPEND",
        @backingInt(zcached_command.dbsize) => "DBSIZE",
        @backingInt(zcached_command.save) => "SAVE",
        @backingInt(zcached_command.asave) => "ASAVE",
        @backingInt(zcached_command.keys) => "KEYS",
        @backingInt(zcached_command.lastsave) => "LASTSAVE",
        @backingInt(zcached_command.sizeof) => "SIZEOF",
        @backingInt(zcached_command.rename) => "RENAME",
        @backingInt(zcached_command.echo) => "ECHO",
        @backingInt(zcached_command.copy) => "COPY",
        @backingInt(zcached_command.info) => "INFO",
        @backingInt(zcached_command.command) => "COMMAND",
        @backingInt(zcached_command.client) => "CLIENT",
        else => null,
    };
}

fn buildArray(items: ?[*]const ?*const zcached_value, count: usize) !client.Value {
    if (count != 0 and items == null) return error.InvalidArgument;

    var array = client.Value.Array.init(allocator);
    errdefer {
        var owned: client.Value = .{ .array = array };
        client.freeValue(allocator, &owned);
    }

    try array.ensureTotalCapacity(count);

    if (items) |pointers| {
        for (pointers[0..count]) |item| {
            const source: *const CValue = @ptrCast(@alignCast(
                item orelse return error.InvalidArgument,
            ));

            array.appendAssumeCapacity(try client.copyValue(allocator, source.value));
        }
    }

    return .{ .array = array };
}

fn buildMap(
    keys: ?[*]const ?[*]const u8,
    key_lengths: ?[*]const usize,
    values: ?[*]const ?*const zcached_value,
    count: usize,
) !client.Value {
    if (count != 0 and (keys == null or key_lengths == null or values == null)) {
        return error.InvalidArgument;
    }

    var map = client.Value.Map.init(allocator);
    errdefer {
        var owned: client.Value = .{ .map = map };
        client.freeValue(allocator, &owned);
    }

    if (count == 0) return .{ .map = map };

    const key_ptrs = keys.?;
    const lengths = key_lengths.?;
    const item_ptrs = values.?;
    for (0..count) |index| {
        const key_ptr = key_ptrs[index] orelse return error.InvalidArgument;
        const key = key_ptr[0..lengths[index]];
        if (map.contains(key)) return error.InvalidArgument;

        const owned_key = try allocator.dupe(u8, key);
        errdefer allocator.free(owned_key);

        const source: *const CValue = @ptrCast(@alignCast(item_ptrs[index] orelse
            return error.InvalidArgument));

        var copied = try client.copyValue(allocator, source.value);
        errdefer client.freeValue(allocator, &copied);

        try map.put(owned_key, copied);
    }

    return .{ .map = map };
}

fn buildSet(
    items: ?[*]const ?*const zcached_value,
    count: usize,
    unordered: bool,
) !client.Value {
    if (count != 0 and items == null) return error.InvalidArgument;

    if (unordered) {
        var set = client.Value.USet.init(allocator);
        errdefer {
            var owned: client.Value = .{ .uset = set };
            client.freeValue(allocator, &owned);
        }

        if (items) |pointers| {
            for (pointers[0..count]) |item| {
                const source: *const CValue = @ptrCast(@alignCast(
                    item orelse return error.InvalidArgument,
                ));

                var copied = try client.copyValue(allocator, source.value);
                errdefer client.freeValue(allocator, &copied);

                if (!set.contains(copied)) {
                    try set.insert(copied);
                } else {
                    client.freeValue(allocator, &copied);
                }
            }
        }

        return .{ .uset = set };
    }

    var set = client.Value.Set.init(allocator);
    errdefer {
        var owned: client.Value = .{ .set = set };
        client.freeValue(allocator, &owned);
    }

    if (items) |pointers| {
        for (pointers[0..count]) |item| {
            const source: *const CValue = @ptrCast(@alignCast(
                item orelse return error.InvalidArgument,
            ));

            var copied = try client.copyValue(allocator, source.value);
            errdefer client.freeValue(allocator, &copied);

            if (!set.contains(copied)) {
                try set.insert(copied);
            } else {
                client.freeValue(allocator, &copied);
            }
        }
    }

    return .{ .set = set };
}

fn copyArguments(arguments: ?[*]const ?*const zcached_value, count: usize) ![]client.Value {
    if (count != 0 and arguments == null) return error.InvalidArgument;

    const result = try allocator.alloc(client.Value, count);
    errdefer allocator.free(result);

    var copied: usize = 0;
    errdefer for (result[0..copied]) |*value| client.freeValue(allocator, value);

    if (arguments) |source| {
        for (source[0..count]) |pointer| {
            const value: *const CValue = @ptrCast(@alignCast(
                pointer orelse return error.InvalidArgument,
            ));

            result[copied] = try client.copyValue(allocator, value.value);
            copied += 1;
        }
    }

    return result;
}

fn convertPairs(
    pairs: ?[*]const zcached_key_value,
    count: usize,
) ![]client.KeyValue {
    if (count != 0 and pairs == null) return error.InvalidArgument;

    const result = try allocator.alloc(client.KeyValue, count);
    errdefer allocator.free(result);

    if (pairs) |source| {
        for (source[0..count], 0..) |pair, index| {
            const key = cstring(pair.key) orelse return error.InvalidArgument;

            const value: *const CValue = @ptrCast(@alignCast(
                pair.value orelse return error.InvalidArgument,
            ));

            result[index] = .{ .key = key, .value = value.value };
        }
    }

    return result;
}

fn finishResponse(
    holder: *CClient,
    response_result: anyerror!client.Response,
    output: ?*?*zcached_value,
) zcached_result {
    if (output) |ptr| {
        ptr.* = null;
    }

    var response = response_result catch |err| return report(holder, err);
    defer response.deinit();

    if (output) |ptr| return responseValue(holder, &response, ptr);

    return consumeStatus(holder, &response);
}

fn responseValue(
    holder: *CClient,
    response: *client.Response,
    output: *?*zcached_value,
) zcached_result {
    return switch (response.reply) {
        .server_error => |message| reportServer(holder, message),
        .value => |value| {
            output.* = @ptrCast(createValueCopy(value) catch |err| return report(holder, err));
            return success(holder);
        },
    };
}

fn consumeStatus(holder: *CClient, response: *client.Response) zcached_result {
    return switch (response.reply) {
        .server_error => |message| reportServer(holder, message),
        .value => success(holder),
    };
}

fn reportServer(holder: *CClient, message: []const u8) zcached_result {
    const result = serverErrorStatus(message);
    setClientError(holder, message);

    return result;
}

fn serverErrorStatus(message: []const u8) zcached_result {
    if (std.mem.eql(u8, message, "NOT_FOUND")) return .not_found;

    if (std.mem.eql(u8, message, "INVALID_TYPE") or
        std.mem.eql(u8, message, "KEY_NOT_STRING") or
        std.mem.eql(u8, message, "INVALID_COMMAND") or
        std.mem.eql(u8, message, "INVALID_ARGUMENTS") or
        std.mem.eql(u8, message, "INVALID_EXPIRY"))
    {
        return .invalid_argument;
    }

    return .server_error;
}

fn report(holder: *CClient, err: anyerror) zcached_result {
    setClientError(holder, @errorName(err));
    if (err == error.Timeout) return .timeout;
    if (err == error.OutOfMemory) return .out_of_memory;

    if (err == error.InvalidArgument or
        err == error.InvalidRequest or
        err == error.InvalidConfiguration or
        err == error.EmptyPipeline)
    {
        return .invalid_argument;
    }

    if (err == error.InvalidResponse) return .invalid_response;

    if (err == error.ConnectionClosed or
        err == error.Canceled or
        err == error.ConnectionRefused or
        err == error.ConnectionResetByPeer)
    {
        return if (holder.inner.options.tls.enabled) .tls_error else .connection_closed;
    }

    if (err == error.TLSNotImplemented or
        std.mem.startsWith(u8, @errorName(err), "TLS") or
        std.mem.startsWith(u8, @errorName(err), "SSL"))
    {
        return .tls_error;
    }

    return .io_error;
}

fn reportInvalid(holder: *CClient) zcached_result {
    return report(holder, error.InvalidArgument);
}

fn success(holder: *CClient) zcached_result {
    holder.last_error[0] = 0;
    return .ok;
}

fn setClientError(holder: *CClient, message: []const u8) void {
    const length = @min(message.len, holder.last_error.len - 1);
    @memcpy(holder.last_error[0..length], message[0..length]);
    holder.last_error[length] = 0;
}
