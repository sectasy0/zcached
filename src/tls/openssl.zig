//! OpenSSL facade shared by the server and client TLS modules.
//!
//! Unix builds use translated bindings. Windows loads OpenSSL 3 at runtime so
//! native MinGW artifacts do not depend on a compiler-time OpenSSL installation.

const std = @import("std");
const builtin = @import("builtin");
const native = if (builtin.os.tag == .windows) undefined else @import("openssl");

pub const SSL = if (builtin.os.tag == .windows) opaque {} else native.SSL;
pub const SSL_CTX = if (builtin.os.tag == .windows) opaque {} else native.SSL_CTX;
pub const BIO = if (builtin.os.tag == .windows) opaque {} else native.BIO;
pub const SSL_METHOD = if (builtin.os.tag == .windows) opaque {} else native.SSL_METHOD;
pub const VerifyParam = if (builtin.os.tag == .windows) opaque {} else native.X509_VERIFY_PARAM;

pub const TLS1_3_VERSION = 0x0304;
pub const SSL_VERIFY_NONE: c_int = 0x00;
pub const SSL_VERIFY_PEER: c_int = 0x01;
pub const SSL_VERIFY_FAIL_IF_NO_PEER_CERT: c_int = 0x02;
pub const SSL_VERIFY_CLIENT_ONCE: c_int = 0x04;
pub const SSL_FILETYPE_PEM: c_int = 1;
pub const SSL_ERROR_NONE: c_int = 0;
pub const SSL_ERROR_WANT_READ: c_int = 2;
pub const SSL_ERROR_WANT_WRITE: c_int = 3;
pub const SSL_ERROR_ZERO_RETURN: c_int = 6;

pub fn init() !void {
    if (builtin.os.tag == .windows) {
        try WindowsApi.load();
    }
}

pub fn tlsClientMethod() ?*const SSL_METHOD {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.tlsClientMethod()
    else
        native.TLS_client_method();
}

pub fn tlsServerMethod() ?*const SSL_METHOD {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.tlsServerMethod()
    else
        native.TLS_server_method();
}

pub fn ctxNew(method: ?*const SSL_METHOD) ?*SSL_CTX {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.ctxNew(method)
    else
        native.SSL_CTX_new(method);
}

pub fn ctxFree(ctx: *SSL_CTX) void {
    if (builtin.os.tag == .windows) {
        WindowsApi.instance.ctxFree(ctx);
    } else {
        native.SSL_CTX_free(ctx);
    }
}

pub fn ctxSetMinProtocol(ctx: *SSL_CTX, version: c_int) c_long {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.ctxCtrl(ctx, WindowsApi.ssl_ctrl_set_min_proto_version, version, null)
    else
        native.SSL_CTX_set_min_proto_version(ctx, version);
}

pub fn ctxGetMinProtocol(ctx: *SSL_CTX) c_long {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.ctxCtrl(ctx, WindowsApi.ssl_ctrl_get_min_proto_version, 0, null)
    else
        native.SSL_CTX_get_min_proto_version(ctx);
}

pub fn ctxSetVerify(ctx: *SSL_CTX, mode: c_int) void {
    if (builtin.os.tag == .windows) {
        WindowsApi.instance.ctxSetVerify(ctx, mode, null);
    } else {
        native.SSL_CTX_set_verify(ctx, mode, null);
    }
}

/// Names the application that issued a session. OpenSSL refuses to resume
/// sessions without it once client certificates are verified.
pub fn ctxSetSessionIdContext(ctx: *SSL_CTX, id: []const u8) c_int {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.ctxSetSessionIdContext(ctx, id.ptr, @intCast(id.len))
    else
        native.SSL_CTX_set_session_id_context(ctx, id.ptr, @intCast(id.len));
}

pub fn ctxLoadVerifyLocations(ctx: *SSL_CTX, ca: [*:0]const u8) c_int {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.ctxLoadVerifyLocations(ctx, ca, null)
    else
        native.SSL_CTX_load_verify_locations(ctx, ca, null);
}

pub fn ctxUseCertificate(ctx: *SSL_CTX, path: [*:0]const u8) c_int {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.ctxUseCertificate(ctx, path)
    else
        native.SSL_CTX_use_certificate_chain_file(ctx, path);
}

pub fn ctxUsePrivateKey(ctx: *SSL_CTX, path: [*:0]const u8) c_int {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.ctxUsePrivateKey(ctx, path, SSL_FILETYPE_PEM)
    else
        native.SSL_CTX_use_PrivateKey_file(ctx, path, SSL_FILETYPE_PEM);
}

pub fn ctxCheckPrivateKey(ctx: *SSL_CTX) c_int {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.ctxCheckPrivateKey(ctx)
    else
        native.SSL_CTX_check_private_key(ctx);
}

pub fn sslNew(ctx: *SSL_CTX) ?*SSL {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.sslNew(ctx)
    else
        native.SSL_new(ctx);
}

pub fn sslFree(ssl: *SSL) void {
    if (builtin.os.tag == .windows) {
        WindowsApi.instance.sslFree(ssl);
    } else {
        native.SSL_free(ssl);
    }
}

pub fn bioNewMemory() ?*BIO {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.bioNew(WindowsApi.instance.bioMethodMem())
    else
        native.BIO_new(native.BIO_s_mem());
}

pub fn bioFree(bio: *BIO) c_int {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.bioFree(bio)
    else
        native.BIO_free(bio);
}

pub fn sslSetBio(ssl: *SSL, input: *BIO, output: *BIO) void {
    if (builtin.os.tag == .windows) {
        WindowsApi.instance.sslSetBio(ssl, input, output);
    } else {
        native.SSL_set_bio(ssl, input, output);
    }
}

pub fn sslSetConnectState(ssl: *SSL) void {
    if (builtin.os.tag == .windows) {
        WindowsApi.instance.sslSetConnectState(ssl);
    } else {
        native.SSL_set_connect_state(ssl);
    }
}

pub fn sslSetAcceptState(ssl: *SSL) void {
    if (builtin.os.tag == .windows) {
        WindowsApi.instance.sslSetAcceptState(ssl);
    } else {
        native.SSL_set_accept_state(ssl);
    }
}

pub fn sslGetVerifyParam(ssl: *SSL) *VerifyParam {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.sslGet0Param(ssl)
    else
        native.SSL_get0_param(ssl).?;
}

pub fn verifyParamSetIp(param: *VerifyParam, address: [*:0]const u8) c_int {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.verifyParamSetIp(param, address)
    else
        native.X509_VERIFY_PARAM_set1_ip_asc(param, address);
}

pub fn sslSetHost(ssl: *SSL, host: [*:0]const u8) c_int {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.sslSetHost(ssl, host)
    else
        native.SSL_set1_host(ssl, host);
}

pub fn sslSetSni(ssl: *SSL, name: [*:0]const u8) c_long {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.sslCtrl(ssl, 55, 0, @constCast(name))
    else
        native.SSL_set_tlsext_host_name(ssl, name);
}

pub fn errClear() void {
    if (builtin.os.tag == .windows) {
        WindowsApi.instance.errClear();
    } else {
        native.ERR_clear_error();
    }
}

pub fn sslHandshake(ssl: *SSL) c_int {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.sslHandshake(ssl)
    else
        native.SSL_do_handshake(ssl);
}

pub fn sslError(ssl: *SSL, result: c_int) c_int {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.sslError(ssl, result)
    else
        native.SSL_get_error(ssl, result);
}

pub fn sslRead(ssl: *SSL, buffer: []u8) c_int {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.sslRead(ssl, buffer.ptr, @intCast(buffer.len))
    else
        native.SSL_read(ssl, buffer.ptr, @intCast(buffer.len));
}

pub fn sslWrite(ssl: *SSL, buffer: []const u8) c_int {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.sslWrite(ssl, buffer.ptr, @intCast(buffer.len))
    else
        native.SSL_write(ssl, buffer.ptr, @intCast(buffer.len));
}

pub fn bioPending(bio: *BIO) usize {
    return if (builtin.os.tag == .windows)
        @intCast(WindowsApi.instance.bioCtrl(bio, 10, 0, null))
    else
        native.BIO_ctrl_pending(bio);
}

pub fn bioRead(bio: *BIO, buffer: []u8) c_int {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.bioRead(bio, buffer.ptr, @intCast(buffer.len))
    else
        native.BIO_read(bio, buffer.ptr, @intCast(buffer.len));
}

pub fn bioWrite(bio: *BIO, buffer: []const u8) c_int {
    return if (builtin.os.tag == .windows)
        WindowsApi.instance.bioWrite(bio, buffer.ptr, @intCast(buffer.len))
    else
        native.BIO_write(bio, buffer.ptr, @intCast(buffer.len));
}

const WindowsApi = if (builtin.os.tag == .windows) struct {
    const windows = std.os.windows;
    const Handle = windows.HMODULE;
    const ssl_ctrl_set_min_proto_version = 123;
    const ssl_ctrl_get_min_proto_version = 130;
    extern "kernel32" fn LoadLibraryA(name: [*:0]const u8) callconv(.winapi) ?Handle;

    extern "kernel32" fn GetProcAddress(
        handle: Handle,
        name: [*:0]const u8,
    ) callconv(.winapi) ?*const anyopaque;

    const Api = struct {
        tlsClientMethod: *const fn () callconv(.c) ?*const SSL_METHOD,
        tlsServerMethod: *const fn () callconv(.c) ?*const SSL_METHOD,
        ctxNew: *const fn (?*const SSL_METHOD) callconv(.c) ?*SSL_CTX,
        ctxFree: *const fn (*SSL_CTX) callconv(.c) void,
        ctxCtrl: *const fn (*SSL_CTX, c_int, c_long, ?*anyopaque) callconv(.c) c_long,
        ctxSetVerify: *const fn (*SSL_CTX, c_int, ?*const anyopaque) callconv(.c) void,
        ctxSetSessionIdContext: *const fn (*SSL_CTX, [*]const u8, c_uint) callconv(.c) c_int,
        ctxLoadVerifyLocations: *const fn (
            *SSL_CTX,
            [*:0]const u8,
            ?[*:0]const u8,
        ) callconv(.c) c_int,

        ctxUseCertificate: *const fn (*SSL_CTX, [*:0]const u8) callconv(.c) c_int,
        ctxUsePrivateKey: *const fn (*SSL_CTX, [*:0]const u8, c_int) callconv(.c) c_int,
        ctxCheckPrivateKey: *const fn (*SSL_CTX) callconv(.c) c_int,
        sslNew: *const fn (*SSL_CTX) callconv(.c) ?*SSL,
        sslFree: *const fn (*SSL) callconv(.c) void,
        sslSetBio: *const fn (*SSL, *BIO, *BIO) callconv(.c) void,
        sslSetConnectState: *const fn (*SSL) callconv(.c) void,
        sslSetAcceptState: *const fn (*SSL) callconv(.c) void,
        sslGet0Param: *const fn (*SSL) callconv(.c) *VerifyParam,
        verifyParamSetIp: *const fn (*VerifyParam, [*:0]const u8) callconv(.c) c_int,
        sslSetHost: *const fn (*SSL, [*:0]const u8) callconv(.c) c_int,
        sslCtrl: *const fn (*SSL, c_int, c_long, ?*anyopaque) callconv(.c) c_long,
        sslHandshake: *const fn (*SSL) callconv(.c) c_int,
        sslError: *const fn (*SSL, c_int) callconv(.c) c_int,
        sslRead: *const fn (*SSL, [*]u8, c_int) callconv(.c) c_int,
        sslWrite: *const fn (*SSL, [*]const u8, c_int) callconv(.c) c_int,
        bioNew: *const fn (?*const anyopaque) callconv(.c) ?*BIO,
        bioMethodMem: *const fn () callconv(.c) ?*const anyopaque,
        bioFree: *const fn (*BIO) callconv(.c) c_int,
        bioCtrl: *const fn (*BIO, c_int, c_long, ?*anyopaque) callconv(.c) c_long,
        bioRead: *const fn (*BIO, [*]u8, c_int) callconv(.c) c_int,
        bioWrite: *const fn (*BIO, [*]const u8, c_int) callconv(.c) c_int,
        errClear: *const fn () callconv(.c) void,
    };

    pub var instance: Api = undefined;
    var state: std.atomic.Value(u8) = .init(0);

    pub fn load() !void {
        while (true) {
            switch (state.load(.acquire)) {
                2 => return,
                1 => std.atomic.spinLoopHint(),
                0 => if (state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) break,
                else => unreachable,
            }
        }

        errdefer state.store(0, .release);

        const ssl_handle = try openFirst(&.{
            "libssl-3-x64.dll",
            "libssl-3-arm64.dll",
            "libssl-3.dll",
        });

        const crypto_handle = try openFirst(&.{
            "libcrypto-3-x64.dll",
            "libcrypto-3-arm64.dll",
            "libcrypto-3.dll",
        });

        instance = .{
            .tlsClientMethod = try lookup(
                ssl_handle,
                @TypeOf(instance.tlsClientMethod),
                "TLS_client_method",
            ),
            .tlsServerMethod = try lookup(
                ssl_handle,
                @TypeOf(instance.tlsServerMethod),
                "TLS_server_method",
            ),
            .ctxNew = try lookup(ssl_handle, @TypeOf(instance.ctxNew), "SSL_CTX_new"),
            .ctxFree = try lookup(ssl_handle, @TypeOf(instance.ctxFree), "SSL_CTX_free"),
            .ctxCtrl = try lookup(ssl_handle, @TypeOf(instance.ctxCtrl), "SSL_CTX_ctrl"),
            .ctxSetVerify = try lookup(
                ssl_handle,
                @TypeOf(instance.ctxSetVerify),
                "SSL_CTX_set_verify",
            ),
            .ctxSetSessionIdContext = try lookup(
                ssl_handle,
                @TypeOf(instance.ctxSetSessionIdContext),
                "SSL_CTX_set_session_id_context",
            ),
            .ctxLoadVerifyLocations = try lookup(
                ssl_handle,
                @TypeOf(instance.ctxLoadVerifyLocations),
                "SSL_CTX_load_verify_locations",
            ),
            .ctxUseCertificate = try lookup(
                ssl_handle,
                @TypeOf(instance.ctxUseCertificate),
                "SSL_CTX_use_certificate_chain_file",
            ),
            .ctxUsePrivateKey = try lookup(
                ssl_handle,
                @TypeOf(instance.ctxUsePrivateKey),
                "SSL_CTX_use_PrivateKey_file",
            ),
            .ctxCheckPrivateKey = try lookup(
                ssl_handle,
                @TypeOf(instance.ctxCheckPrivateKey),
                "SSL_CTX_check_private_key",
            ),
            .sslNew = try lookup(ssl_handle, @TypeOf(instance.sslNew), "SSL_new"),
            .sslFree = try lookup(ssl_handle, @TypeOf(instance.sslFree), "SSL_free"),
            .sslSetBio = try lookup(ssl_handle, @TypeOf(instance.sslSetBio), "SSL_set_bio"),
            .sslSetConnectState = try lookup(
                ssl_handle,
                @TypeOf(instance.sslSetConnectState),
                "SSL_set_connect_state",
            ),
            .sslSetAcceptState = try lookup(
                ssl_handle,
                @TypeOf(instance.sslSetAcceptState),
                "SSL_set_accept_state",
            ),
            .sslGet0Param = try lookup(
                ssl_handle,
                @TypeOf(instance.sslGet0Param),
                "SSL_get0_param",
            ),
            .verifyParamSetIp = try lookup(
                crypto_handle,
                @TypeOf(instance.verifyParamSetIp),
                "X509_VERIFY_PARAM_set1_ip_asc",
            ),
            .sslSetHost = try lookup(ssl_handle, @TypeOf(instance.sslSetHost), "SSL_set1_host"),
            .sslCtrl = try lookup(ssl_handle, @TypeOf(instance.sslCtrl), "SSL_ctrl"),
            .sslHandshake = try lookup(
                ssl_handle,
                @TypeOf(instance.sslHandshake),
                "SSL_do_handshake",
            ),
            .sslError = try lookup(ssl_handle, @TypeOf(instance.sslError), "SSL_get_error"),
            .sslRead = try lookup(ssl_handle, @TypeOf(instance.sslRead), "SSL_read"),
            .sslWrite = try lookup(ssl_handle, @TypeOf(instance.sslWrite), "SSL_write"),
            .bioNew = try lookup(crypto_handle, @TypeOf(instance.bioNew), "BIO_new"),
            .bioMethodMem = try lookup(crypto_handle, @TypeOf(instance.bioMethodMem), "BIO_s_mem"),
            .bioFree = try lookup(crypto_handle, @TypeOf(instance.bioFree), "BIO_free"),
            .bioCtrl = try lookup(crypto_handle, @TypeOf(instance.bioCtrl), "BIO_ctrl"),
            .bioRead = try lookup(crypto_handle, @TypeOf(instance.bioRead), "BIO_read"),
            .bioWrite = try lookup(crypto_handle, @TypeOf(instance.bioWrite), "BIO_write"),
            .errClear = try lookup(crypto_handle, @TypeOf(instance.errClear), "ERR_clear_error"),
        };

        state.store(2, .release);
    }

    fn openFirst(names: []const []const u8) !Handle {
        for (names) |name| {
            var buffer: [128]u8 = undefined;
            const name_z = std.mem.printSentinel(
                &buffer,
                "{s}",
                .{name},
                0,
            ) catch return error.NameTooLong;

            if (LoadLibraryA(name_z.ptr)) |handle| return handle;
        }

        return error.OpenSSLNotFound;
    }

    fn lookup(handle: Handle, comptime T: type, name: [:0]const u8) !T {
        return @ptrCast(@alignCast(
            GetProcAddress(handle, name.ptr) orelse return error.OpenSSLSymbolMissing,
        ));
    }
} else struct {};
