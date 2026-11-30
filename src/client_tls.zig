const std = @import("std");
const openssl = @import("openssl");

pub const VerifyMode = enum {
    none,
    ca,
    ca_and_host,
};

pub const Error = error{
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
    Timeout,
    ConnectionClosed,
    WriteZero,
};

pub const Options = struct {
    verify_mode: VerifyMode,
    server_name: ?[]const u8,
    ca_path: ?[]const u8,
    cert_path: ?[]const u8,
    key_path: ?[]const u8,
};

pub const Context = struct {
    io: std.Io,
    ssl: *openssl.SSL,
    input: *openssl.BIO,
    output: *openssl.BIO,

    pub fn connect(
        io: std.Io,
        socket: std.Io.net.Stream,
        timeout: std.Io.Timeout,
        options: Options,
    ) !Context {
        const context = openssl.SSL_CTX_new(openssl.TLS_client_method()) orelse
            return error.SSLContextFailure;
        defer openssl.SSL_CTX_free(context);
        if (openssl.SSL_CTX_set_min_proto_version(context, openssl.TLS1_3_VERSION) != 1)
            return error.SSLMinVersion;

        if (options.verify_mode == .none) {
            openssl.SSL_CTX_set_verify(context, openssl.SSL_VERIFY_NONE, null);
        } else {
            openssl.SSL_CTX_set_verify(context, openssl.SSL_VERIFY_PEER, null);
            const ca = options.ca_path orelse return error.TLSCALoadFailure;
            var ca_buffer: [std.posix.PATH_MAX]u8 = undefined;
            const ca_z = try std.mem.printSentinel(&ca_buffer, "{s}", .{ca}, 0);
            if (openssl.SSL_CTX_load_verify_locations(context, ca_z.ptr, null) != 1)
                return error.TLSCALoadFailure;
        }

        if (options.cert_path) |certificate| {
            var cert_buffer: [std.posix.PATH_MAX]u8 = undefined;
            var key_buffer: [std.posix.PATH_MAX]u8 = undefined;
            const cert_z = try std.mem.printSentinel(&cert_buffer, "{s}", .{certificate}, 0);
            const key_z = try std.mem.printSentinel(&key_buffer, "{s}", .{options.key_path.?}, 0);
            if (openssl.SSL_CTX_use_certificate_chain_file(context, cert_z.ptr) != 1)
                return error.TLSCertificateFailure;
            if (openssl.SSL_CTX_use_PrivateKey_file(
                context,
                key_z.ptr,
                openssl.SSL_FILETYPE_PEM,
            ) != 1) return error.TLSPrivateKeyFailure;
            if (openssl.SSL_CTX_check_private_key(context) != 1)
                return error.TLSInvalidPrivateKey;
        }

        const ssl = openssl.SSL_new(context) orelse return error.SSLInitFailure;
        errdefer openssl.SSL_free(ssl);
        const input = openssl.BIO_new(openssl.BIO_s_mem()) orelse return error.TLSBioFailure;
        const output = openssl.BIO_new(openssl.BIO_s_mem()) orelse {
            _ = openssl.BIO_free(input);
            return error.TLSBioFailure;
        };
        openssl.SSL_set_bio(ssl, input, output);
        openssl.SSL_set_connect_state(ssl);

        if (options.server_name) |name| {
            var name_buffer: [std.posix.PATH_MAX]u8 = undefined;
            const server_name_z = try std.mem.printSentinel(&name_buffer, "{s}", .{name}, 0);
            if (std.Io.net.IpAddress.parse(name, 0)) |_| {
                if (openssl.X509_VERIFY_PARAM_set1_ip_asc(
                    openssl.SSL_get0_param(ssl),
                    server_name_z.ptr,
                ) != 1) return error.TLSHostnameFailure;
            } else |_| {
                if (openssl.SSL_set1_host(ssl, server_name_z.ptr) != 1)
                    return error.TLSHostnameFailure;
                if (openssl.SSL_set_tlsext_host_name(ssl, server_name_z.ptr) != 1)
                    return error.TLSHostnameFailure;
            }
        }

        var result = Context{
            .io = io,
            .ssl = ssl,
            .input = input,
            .output = output,
        };
        try result.handshake(socket, timeout);
        return result;
    }

    pub fn deinit(self: *Context) void {
        openssl.SSL_free(self.ssl);
        self.* = undefined;
    }

    pub fn read(self: *Context, socket: std.Io.net.Stream, buffer: []u8, timeout: std.Io.Timeout) !usize {
        while (true) {
            openssl.ERR_clear_error();
            const result = openssl.SSL_read(self.ssl, buffer.ptr, @intCast(@min(buffer.len, std.math.maxInt(c_int))));
            const status = if (result > 0) openssl.SSL_ERROR_NONE else openssl.SSL_get_error(self.ssl, result);
            if (result > 0) {
                _ = try self.flush(socket, timeout);
                return @intCast(result);
            }
            if (status == openssl.SSL_ERROR_ZERO_RETURN) {
                _ = try self.flush(socket, timeout);
                return 0;
            }
            try self.proceed(socket, status, timeout);
        }
    }

    pub fn write(
        self: *Context,
        socket: std.Io.net.Stream,
        bytes: []const u8,
        timeout: std.Io.Timeout,
    ) !usize {
        while (true) {
            openssl.ERR_clear_error();
            const result = openssl.SSL_write(
                self.ssl,
                bytes.ptr,
                @intCast(@min(bytes.len, std.math.maxInt(c_int))),
            );
            const status = if (result > 0) openssl.SSL_ERROR_NONE else openssl.SSL_get_error(self.ssl, result);
            if (result > 0) {
                _ = try self.flush(socket, timeout);
                return @intCast(result);
            }
            if (status == openssl.SSL_ERROR_ZERO_RETURN) return error.TLSUnexpectedEof;
            try self.proceed(socket, status, timeout);
        }
    }

    fn flush(self: *Context, socket: std.Io.net.Stream, timeout: std.Io.Timeout) !usize {
        var buffer: [16384]u8 = undefined;
        var total: usize = 0;
        while (openssl.BIO_ctrl_pending(self.output) > 0) {
            const count = openssl.BIO_read(self.output, &buffer, buffer.len);
            if (count <= 0) return error.TLSBioFailure;
            const bytes: usize = @intCast(count);
            try socketWriteAll(self.io, socket, buffer[0..bytes], timeout);
            total += bytes;
        }
        return total;
    }

    fn receive(self: *Context, socket: std.Io.net.Stream, timeout: std.Io.Timeout) !void {
        var buffer: [16384]u8 = undefined;
        const count = try socketRead(self.io, socket, &buffer, timeout);
        if (count == 0) return error.TLSUnexpectedEof;
        var offset: usize = 0;
        while (offset < count) {
            const written = openssl.BIO_write(
                self.input,
                buffer[offset..count].ptr,
                @intCast(count - offset),
            );
            if (written <= 0) return error.TLSBioFailure;
            offset += @intCast(written);
        }
    }

    fn proceed(
        self: *Context,
        socket: std.Io.net.Stream,
        status: c_int,
        timeout: std.Io.Timeout,
    ) !void {
        const flushed = try self.flush(socket, timeout);
        switch (status) {
            openssl.SSL_ERROR_WANT_READ => try self.receive(socket, timeout),
            openssl.SSL_ERROR_WANT_WRITE => if (flushed == 0) return error.TLSNoProgress,
            else => return error.TLSProtocolError,
        }
    }

    fn handshake(self: *Context, socket: std.Io.net.Stream, timeout: std.Io.Timeout) !void {
        while (true) {
            openssl.ERR_clear_error();
            const result = openssl.SSL_do_handshake(self.ssl);
            const status = if (result == 1) openssl.SSL_ERROR_NONE else openssl.SSL_get_error(self.ssl, result);
            if (result == 1) {
                _ = try self.flush(socket, timeout);
                return;
            }
            try self.proceed(socket, status, timeout);
        }
    }
};

fn socketRead(io: std.Io, socket: std.Io.net.Stream, buffer: []u8, timeout: std.Io.Timeout) !usize {
    var vectors = [_][]u8{buffer};
    if (timeout == .none) return socket.read(io, &vectors);
    if (timeout.deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;
    return (try (try io.operateTimeout(.{ .net_read = .{
        .socket_handle = socket.socket.handle,
        .data = &vectors,
    } }, timeout)).net_read).data_len;
}

fn socketWriteAll(io: std.Io, socket: std.Io.net.Stream, bytes: []const u8, timeout: std.Io.Timeout) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const vectors = [_][]const u8{bytes[offset..]};
        const count = try (try io.operateTimeout(.{ .net_write = .{
            .socket_handle = socket.socket.handle,
            .data = &vectors,
            .splat = 1,
        } }, timeout)).net_write;
        if (count == 0) return error.WriteZero;
        offset += count;
    }
}
