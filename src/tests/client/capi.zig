const std = @import("std");
const c = @import("capi");

test "C ABI initializes versioned options and exposes scalar values" {
    try std.testing.expectEqual(@as(u32, c.ZCACHED_ABI_VERSION), c.zcached_client_abi_version());

    var options: c.zcached_options = undefined;
    c.zcached_options_init(&options);
    try std.testing.expectEqual(@as(usize, @sizeOf(c.zcached_options)), options.struct_size);
    try std.testing.expectEqual(@as(u32, c.ZCACHED_ABI_VERSION), options.abi_version);
    try std.testing.expectEqual(@as(u16, 7556), options.port);

    const integer = c.zcached_value_new_integer(42) orelse return error.ValueAllocationFailed;
    defer c.zcached_value_free(integer);
    var result: i64 = 0;
    try std.testing.expect(c.zcached_value_as_integer(integer, &result));
    try std.testing.expectEqual(@as(i64, 42), result);
    try std.testing.expectEqual(@as(c_uint, c.ZCACHED_VALUE_INTEGER), c.zcached_value_type(integer));

    const string = c.zcached_value_new_string("hello", 5) orelse return error.ValueAllocationFailed;
    defer c.zcached_value_free(string);
    var data: ?*const anyopaque = null;
    var length: usize = 0;
    try std.testing.expect(c.zcached_value_as_string(string, &data, &length));
    try std.testing.expectEqual(@as(usize, 5), length);
    try std.testing.expectEqualStrings("hello", @as([*]const u8, @ptrCast(data.?))[0..length]);
}

test "C ABI compound values copy and release nested data" {
    const first = c.zcached_value_new_string("first", 5) orelse return error.ValueAllocationFailed;
    defer c.zcached_value_free(first);
    const second = c.zcached_value_new_boolean(true) orelse return error.ValueAllocationFailed;
    defer c.zcached_value_free(second);
    const items = [_]?*const c.zcached_value{ first, second };
    const array = c.zcached_value_new_array(&items, items.len) orelse
        return error.ValueAllocationFailed;
    defer c.zcached_value_free(array);

    try std.testing.expectEqual(@as(usize, 2), c.zcached_value_length(array));
    var copy: ?*c.zcached_value = null;
    try std.testing.expect(c.zcached_value_array_at(array, 1, &copy));
    defer c.zcached_value_free(copy);
    var boolean = false;
    try std.testing.expect(c.zcached_value_as_boolean(copy, &boolean));
    try std.testing.expect(boolean);
}

test "C ABI exports a convenience function for every public command" {
    const symbols = [_]usize{
        @intFromPtr(&c.zcached_ping),
        @intFromPtr(&c.zcached_auth),
        @intFromPtr(&c.zcached_auth_reload),
        @intFromPtr(&c.zcached_info),
        @intFromPtr(&c.zcached_commands),
        @intFromPtr(&c.zcached_command_count),
        @intFromPtr(&c.zcached_client_list),
        @intFromPtr(&c.zcached_client_id),
        @intFromPtr(&c.zcached_get),
        @intFromPtr(&c.zcached_getex),
        @intFromPtr(&c.zcached_set),
        @intFromPtr(&c.zcached_set_ex),
        @intFromPtr(&c.zcached_set_px),
        @intFromPtr(&c.zcached_gset),
        @intFromPtr(&c.zcached_expire),
        @intFromPtr(&c.zcached_ttl),
        @intFromPtr(&c.zcached_persist),
        @intFromPtr(&c.zcached_delete),
        @intFromPtr(&c.zcached_flush),
        @intFromPtr(&c.zcached_mget),
        @intFromPtr(&c.zcached_mset),
        @intFromPtr(&c.zcached_msetnx),
        @intFromPtr(&c.zcached_incr),
        @intFromPtr(&c.zcached_decr),
        @intFromPtr(&c.zcached_append),
        @intFromPtr(&c.zcached_dbsize),
        @intFromPtr(&c.zcached_save),
        @intFromPtr(&c.zcached_asave),
        @intFromPtr(&c.zcached_keys),
        @intFromPtr(&c.zcached_lastsave),
        @intFromPtr(&c.zcached_sizeof),
        @intFromPtr(&c.zcached_rename),
        @intFromPtr(&c.zcached_echo),
        @intFromPtr(&c.zcached_copy),
        @intFromPtr(&c.zcached_execute),
    };
    for (symbols) |symbol| try std.testing.expect(symbol != 0);
}
