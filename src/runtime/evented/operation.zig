//! Unsupported `std.Io` operations shared by all native evented backends.

const std = @import("std");
const Io = std.Io;

pub fn bindIp(
    userdata: ?*anyopaque,
    address: *const Io.net.IpAddress,
    options: Io.net.IpAddress.BindOptions,
) Io.net.IpAddress.BindError!Io.net.Socket {
    std.log.err("datagram binding is not supported by the TCP reactor backend", .{});
    return Io.failingNetBindIp(userdata, address, options);
}

pub fn listenUnix(
    userdata: ?*anyopaque,
    address: *const Io.net.UnixAddress,
    options: Io.net.UnixAddress.ListenOptions,
) Io.net.UnixAddress.ListenError!Io.net.Socket.Handle {
    std.log.err("Unix sockets are not supported by the TCP reactor backend", .{});
    return Io.failingNetListenUnix(userdata, address, options);
}

pub fn connectUnix(
    userdata: ?*anyopaque,
    address: *const Io.net.UnixAddress,
) Io.net.UnixAddress.ConnectError!Io.net.Socket.Handle {
    std.log.err("Unix sockets are not supported by the TCP reactor backend", .{});
    return Io.failingNetConnectUnix(userdata, address);
}

pub fn pair(
    userdata: ?*anyopaque,
    options: Io.net.Socket.CreatePairOptions,
) Io.net.Socket.CreatePairError![2]Io.net.Socket {
    std.log.err("socket pairs are not supported by the TCP reactor backend", .{});
    return Io.failingNetSocketCreatePair(userdata, options);
}

pub fn writeFile(
    userdata: ?*anyopaque,
    fd: Io.net.Socket.Handle,
    header: []const u8,
    reader: *Io.File.Reader,
    limit: Io.Limit,
) Io.net.Stream.Writer.WriteFileError!usize {
    std.log.err("sendfile is not supported by the TCP reactor backend; use streaming writes", .{});
    return Io.failingNetWriteFile(userdata, fd, header, reader, limit);
}

pub fn lookup(
    userdata: ?*anyopaque,
    host: Io.net.HostName,
    results: *Io.Queue(Io.net.HostName.LookupResult),
    options: Io.net.HostName.LookupOptions,
) Io.net.HostName.LookupError!void {
    std.log.err(
        "DNS lookup is not supported by the TCP reactor backend; use numeric IP addresses",
        .{},
    );

    return Io.failingNetLookup(userdata, host, results, options);
}
