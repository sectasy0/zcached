//! TLS context setup and encrypted stream operations backed by OpenSSL.

const std = @import("std");
const VerifyMode = @import("../config.zig").TLSConfig.VerifyMode;
const openssl = @import("tls_openssl");
const transport = @import("tls_stream");

/// Errors surfaced by TLS and its underlying socket operations.
pub const Error = transport.Error;

/// Owns an OpenSSL server context configured with credentials and verification policy.
pub const Context = struct {
    /// OpenSSL context retained until `deinit`.
    ctx: *openssl.SSL_CTX,

    /// Loads TLS 1.3 server credentials and optional client-certificate trust settings.
    pub fn init(
        key: []const u8,
        cert: []const u8,
        ca: ?[]const u8,
        verify_mode: VerifyMode,
    ) !Context {
        try openssl.init();

        const ctx = openssl.ctxNew(openssl.tlsServerMethod()) orelse return error.SSLContextFailure;
        errdefer openssl.ctxFree(ctx);

        if (openssl.ctxSetMinProtocol(ctx, openssl.TLS1_3_VERSION) != 1) return error.SSLMinVersion;

        var cert_buffer: [std.posix.PATH_MAX]u8 = undefined;
        var key_buffer: [std.posix.PATH_MAX]u8 = undefined;
        const certz = try std.mem.printSentinel(&cert_buffer, "{s}", .{cert}, 0);
        const keyz = try std.mem.printSentinel(&key_buffer, "{s}", .{key}, 0);

        const mode = switch (verify_mode) {
            .none => openssl.SSL_VERIFY_NONE,
            .peer => openssl.SSL_VERIFY_PEER,
            .fail_if_no_peer_cert => openssl.SSL_VERIFY_PEER |
                openssl.SSL_VERIFY_FAIL_IF_NO_PEER_CERT,
            .client_once => openssl.SSL_VERIFY_PEER | openssl.SSL_VERIFY_CLIENT_ONCE,
        };

        openssl.ctxSetVerify(ctx, mode);
        if (openssl.ctxSetSessionIdContext(ctx, "zcached") != 1) return error.SSLContextFailure;

        if (ca) |path| {
            var ca_buffer: [std.posix.PATH_MAX]u8 = undefined;
            const caz = try std.mem.printSentinel(&ca_buffer, "{s}", .{path}, 0);
            if (openssl.ctxLoadVerifyLocations(ctx, caz.ptr) != 1) return error.CALoadFailure;
        }

        if (openssl.ctxUseCertificate(ctx, certz.ptr) != 1) return error.CertFailure;
        if (openssl.ctxUsePrivateKey(ctx, keyz.ptr) != 1) return error.KeyFailure;
        if (openssl.ctxCheckPrivateKey(ctx) != 1) return error.InvalidKey;

        return .{ .ctx = ctx };
    }

    /// Performs a server-side TLS handshake and attaches TLS state to a socket stream.
    pub fn upgrade(
        self: *const Context,
        io: std.Io,
        socket: std.Io.net.Stream,
        timeout: std.Io.Timeout,
    ) !StreamContext {
        return .{ .stream = try transport.Context.accept(io, socket, self.ctx, timeout) };
    }

    /// Releases the context; existing upgraded streams own separate SSL sessions.
    pub fn deinit(self: *Context) void {
        openssl.ctxFree(self.ctx);
    }
};

/// E2E client helper; certificate verification is intentionally disabled.
/// Creates a temporary client context, completes negotiation, and returns stream state.
pub fn upgradeClient(io: std.Io, socket: std.Io.net.Stream) !StreamContext {
    try openssl.init();

    const ctx = openssl.ctxNew(openssl.tlsClientMethod()) orelse return error.SSLContextFailure;
    defer openssl.ctxFree(ctx);

    if (openssl.ctxSetMinProtocol(ctx, openssl.TLS1_3_VERSION) != 1) return error.SSLMinVersion;

    openssl.ctxSetVerify(ctx, openssl.SSL_VERIFY_NONE);

    return .{ .stream = try transport.Context.connect(io, socket, ctx, .none) };
}

/// Owns TLS session state and translates encrypted socket data to application bytes.
pub const StreamContext = struct {
    stream: transport.Context,

    /// Frees TLS state without sending a close-notify exchange.
    pub fn deinit(self: *StreamContext) void {
        // Closing the socket is nonblocking; no TLS close_notify exchange is attempted.
        self.stream.deinit();
    }

    /// Reads decrypted application data; zero indicates a clean TLS close-notify.
    pub fn read(
        self: *StreamContext,
        socket: std.Io.net.Stream,
        buffer: []u8,
        timeout: std.Io.Timeout,
    ) Error!usize {
        return self.stream.read(socket, buffer, timeout);
    }

    /// Writes up to the requested application bytes and flushes generated TLS records.
    pub fn write(self: *StreamContext, socket: std.Io.net.Stream, bytes: []const u8) Error!usize {
        return self.stream.write(socket, bytes, .none);
    }

    pub fn writeTimed(
        self: *StreamContext,
        socket: std.Io.net.Stream,
        bytes: []const u8,
        timeout: std.Io.Timeout,
    ) Error!usize {
        return self.stream.write(socket, bytes, timeout);
    }
};
