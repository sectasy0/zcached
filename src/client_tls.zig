const std = @import("std");
const openssl = @import("tls_openssl");
const transport = @import("tls_stream");

pub const VerifyMode = enum {
    none,
    ca,
    ca_and_host,
};

pub const Error = transport.Error || error{
    TLSProtocolError,
    TLSUnexpectedEof,
    TLSNoProgress,
    TLSBioFailure,
    SSLContextFailure,
    SSLMinVersion,
    SSLInitFailure,
    TLSCALoadFailure,
    TLSCertificateFailure,
    TLSPrivateKeyFailure,
    TLSInvalidPrivateKey,
    TLSHostnameFailure,
};

pub const Options = struct {
    verify_mode: VerifyMode,
    server_name: ?[]const u8,
    ca_path: ?[]const u8,
    cert_path: ?[]const u8,
    key_path: ?[]const u8,
};

pub const Context = struct {
    stream: transport.Context,

    pub fn connect(
        io: std.Io,
        socket: std.Io.net.Stream,
        timeout: std.Io.Timeout,
        options: Options,
    ) !Context {
        try openssl.init();
        const context = openssl.ctxNew(openssl.tlsClientMethod()) orelse
            return error.SSLContextFailure;
        defer openssl.ctxFree(context);
        if (openssl.ctxSetMinProtocol(context, openssl.TLS1_3_VERSION) != 1)
            return error.SSLMinVersion;

        if (options.verify_mode == .none) {
            openssl.ctxSetVerify(context, openssl.SSL_VERIFY_NONE);
        } else {
            openssl.ctxSetVerify(context, openssl.SSL_VERIFY_PEER);
            const ca = options.ca_path orelse return error.TLSCALoadFailure;
            var ca_buffer: [std.posix.PATH_MAX]u8 = undefined;
            const ca_z = try std.mem.printSentinel(&ca_buffer, "{s}", .{ca}, 0);
            if (openssl.ctxLoadVerifyLocations(context, ca_z.ptr) != 1)
                return error.TLSCALoadFailure;
        }

        if (options.cert_path) |certificate| {
            var cert_buffer: [std.posix.PATH_MAX]u8 = undefined;
            var key_buffer: [std.posix.PATH_MAX]u8 = undefined;
            const cert_z = try std.mem.printSentinel(&cert_buffer, "{s}", .{certificate}, 0);
            const key_z = try std.mem.printSentinel(&key_buffer, "{s}", .{options.key_path.?}, 0);
            if (openssl.ctxUseCertificate(context, cert_z.ptr) != 1)
                return error.TLSCertificateFailure;
            if (openssl.ctxUsePrivateKey(
                context,
                key_z.ptr,
            ) != 1) return error.TLSPrivateKeyFailure;
            if (openssl.ctxCheckPrivateKey(context) != 1)
                return error.TLSInvalidPrivateKey;
        }

        var stream = try transport.Context.initClient(io, context);
        errdefer stream.deinit();
        if (options.server_name) |name| {
            var name_buffer: [std.posix.PATH_MAX]u8 = undefined;
            const server_name_z = try std.mem.printSentinel(&name_buffer, "{s}", .{name}, 0);
            if (std.Io.net.IpAddress.parse(name, 0)) |_| {
                if (openssl.verifyParamSetIp(
                    openssl.sslGetVerifyParam(stream.ssl),
                    server_name_z.ptr,
                ) != 1) return error.TLSHostnameFailure;
            } else |_| {
                if (openssl.sslSetHost(stream.ssl, server_name_z.ptr) != 1)
                    return error.TLSHostnameFailure;
                if (openssl.sslSetSni(stream.ssl, server_name_z.ptr) != 1)
                    return error.TLSHostnameFailure;
            }
        }

        try stream.handshake(socket, timeout);
        return .{ .stream = stream };
    }

    pub fn deinit(self: *Context) void {
        self.stream.deinit();
        self.* = undefined;
    }

    pub fn read(self: *Context, socket: std.Io.net.Stream, buffer: []u8, timeout: std.Io.Timeout) !usize {
        return self.stream.read(socket, buffer, timeout);
    }

    pub fn write(
        self: *Context,
        socket: std.Io.net.Stream,
        bytes: []const u8,
        timeout: std.Io.Timeout,
    ) !usize {
        return self.stream.write(socket, bytes, timeout);
    }
};
