//! Shared TLS record transport for client and server connections.

const std = @import("std");
const openssl = @import("openssl");

pub const Role = enum {
    client,
    server,
};

pub const Error = std.Io.net.Stream.Reader.Error ||
    std.Io.net.Stream.Writer.Error ||
    std.Io.OperateTimeoutError ||
    error{
        TLSProtocolError,
        TLSUnexpectedEof,
        TLSNoProgress,
        TLSBioFailure,
        SSLInitFailure,
        Timeout,
        ConnectionClosed,
        WriteZero,
    };

pub const Context = struct {
    io: std.Io,
    ssl: *openssl.SSL,
    input: *openssl.BIO,
    output: *openssl.BIO,

    pub fn connect(
        io: std.Io,
        socket: std.Io.net.Stream,
        ssl_context: *openssl.SSL_CTX,
        timeout: std.Io.Timeout,
    ) !Context {
        var self = try initContext(io, ssl_context, .client);
        errdefer self.deinit();

        try self.handshake(socket, timeout);

        return self;
    }

    pub fn accept(
        io: std.Io,
        socket: std.Io.net.Stream,
        ssl_context: *openssl.SSL_CTX,
        timeout: std.Io.Timeout,
    ) !Context {
        var self = try initContext(io, ssl_context, .server);
        errdefer self.deinit();

        try self.handshake(socket, timeout);

        return self;
    }

    pub fn initClient(io: std.Io, ssl_context: *openssl.SSL_CTX) !Context {
        return initContext(io, ssl_context, .client);
    }

    fn initContext(
        io: std.Io,
        ssl_context: *openssl.SSL_CTX,
        role: Role,
    ) !Context {
        const ssl = openssl.sslNew(ssl_context) orelse return error.SSLInitFailure;
        errdefer openssl.sslFree(ssl);

        const input = openssl.bioNewMemory() orelse return error.TLSBioFailure;
        errdefer _ = openssl.bioFree(input);

        const output = openssl.bioNewMemory() orelse return error.TLSBioFailure;
        openssl.sslSetBio(ssl, input, output);

        switch (role) {
            .client => openssl.sslSetConnectState(ssl),
            .server => openssl.sslSetAcceptState(ssl),
        }

        return .{
            .io = io,
            .ssl = ssl,
            .input = input,
            .output = output,
        };
    }

    pub fn deinit(self: *Context) void {
        openssl.sslFree(self.ssl);
        self.* = undefined;
    }

    pub fn read(
        self: *Context,
        socket: std.Io.net.Stream,
        buffer: []u8,
        timeout: std.Io.Timeout,
    ) Error!usize {
        while (true) {
            openssl.errClear();

            const result = openssl.sslRead(self.ssl, buffer);
            const status = if (result > 0)
                openssl.SSL_ERROR_NONE
            else
                openssl.sslError(self.ssl, result);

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
    ) Error!usize {
        while (true) {
            openssl.errClear();

            const result = openssl.sslWrite(self.ssl, bytes);
            const status = if (result > 0)
                openssl.SSL_ERROR_NONE
            else
                openssl.sslError(self.ssl, result);

            if (result > 0) {
                _ = try self.flush(socket, timeout);
                return @intCast(result);
            }

            if (status == openssl.SSL_ERROR_ZERO_RETURN) return error.TLSUnexpectedEof;

            try self.proceed(socket, status, timeout);
        }
    }

    pub fn handshake(
        self: *Context,
        socket: std.Io.net.Stream,
        timeout: std.Io.Timeout,
    ) Error!void {
        while (true) {
            openssl.errClear();

            const result = openssl.sslHandshake(self.ssl);
            const status = if (result == 1)
                openssl.SSL_ERROR_NONE
            else
                openssl.sslError(self.ssl, result);

            if (result == 1) {
                _ = try self.flush(socket, timeout);
                return;
            }

            try self.proceed(socket, status, timeout);
        }
    }

    fn proceed(
        self: *Context,
        socket: std.Io.net.Stream,
        status: c_int,
        timeout: std.Io.Timeout,
    ) Error!void {
        const flushed = try self.flush(socket, timeout);
        switch (status) {
            openssl.SSL_ERROR_WANT_READ => try self.receive(socket, timeout),
            openssl.SSL_ERROR_WANT_WRITE => if (flushed == 0) return error.TLSNoProgress,
            else => return error.TLSProtocolError,
        }
    }

    fn flush(self: *Context, socket: std.Io.net.Stream, timeout: std.Io.Timeout) Error!usize {
        var buffer: [16384]u8 = undefined;
        var total: usize = 0;
        while (openssl.bioPending(self.output) > 0) {
            const count = openssl.bioRead(self.output, &buffer);
            if (count <= 0) return error.TLSBioFailure;

            const bytes: usize = @intCast(count);
            try writeAll(self.io, socket, buffer[0..bytes], timeout);
            total += bytes;
        }

        return total;
    }

    fn receive(self: *Context, socket: std.Io.net.Stream, timeout: std.Io.Timeout) Error!void {
        var buffer: [16384]u8 = undefined;
        const count = try readSocket(self.io, socket, &buffer, timeout);
        if (count == 0) return error.TLSUnexpectedEof;

        var offset: usize = 0;
        while (offset < count) {
            const written = openssl.bioWrite(self.input, buffer[offset..count]);
            if (written <= 0) return error.TLSBioFailure;

            offset += @intCast(written);
        }
    }
};

fn readSocket(
    io: std.Io,
    socket: std.Io.net.Stream,
    buffer: []u8,
    timeout: std.Io.Timeout,
) Error!usize {
    var vectors = [_][]u8{buffer};
    if (timeout == .none) return socket.read(io, &vectors);
    if (expired(io, timeout)) return error.Timeout;

    var storage: [1]std.Io.Operation.Storage = undefined;
    var batch: std.Io.Batch = .init(&storage);
    batch.addAt(0, .{ .net_read = .{
        .socket_handle = socket.socket.handle,
        .data = &vectors,
    } });

    batch.awaitConcurrent(io, timeout) catch |err| if (err != error.Timeout) return err;

    // The read may complete while the timeout cancels it; its bytes must not be lost.
    const completion = batch.next() orelse return error.Timeout;

    return (try completion.result.net_read).data_len;
}

fn expired(io: std.Io, timeout: std.Io.Timeout) bool {
    return timeout != .none and timeout.deadline.durationFromNow(io).raw.nanoseconds <= 0;
}

fn writeAll(
    io: std.Io,
    socket: std.Io.net.Stream,
    bytes: []const u8,
    timeout: std.Io.Timeout,
) Error!void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        if (expired(io, timeout)) return error.Timeout;

        const vectors = [_][]const u8{bytes[offset..]};
        const count = try (try io.operateTimeout(
            .{ .net_write = .{
                .socket_handle = socket.socket.handle,
                .data = &vectors,
                .splat = 1,
            } },
            timeout,
        )).net_write;

        if (count == 0) return error.WriteZero;

        offset += count;
    }
}
