//! IPv4/IPv6 address value helpers used by the network server.

const std = @import("std");

const IpAddress = std.Io.net.IpAddress;

/// Wraps a standard-library IP address while exposing port-aware helpers.
pub const Address = struct {
    /// The IP family, address bytes, and port represented by this value.
    ip: IpAddress,

    /// Creates an address from an already parsed standard-library IP value.
    pub fn fromIp(ip: IpAddress) Address {
        return .{ .ip = ip };
    }

    /// Constructs an IPv4 address from its four bytes and listening port.
    pub fn initIp4(bytes: [4]u8, port: u16) Address {
        return fromIp(.{ .ip4 = .{ .bytes = bytes, .port = port } });
    }

    /// Constructs an IPv6 address, including flow and interface metadata.
    pub fn initIp6(bytes: [16]u8, port: u16, flow: u32, interface_index: u32) Address {
        return fromIp(.{ .ip6 = .{
            .bytes = bytes,
            .port = port,
            .flow = flow,
            .interface = .{ .index = interface_index },
        } });
    }

    /// Parses an IP literal with the supplied port; propagates parse errors.
    pub fn parseIp(text: []const u8, port: u16) !Address {
        return fromIp(try IpAddress.parse(text, port));
    }

    /// Returns the port associated with this address.
    pub fn getPort(self: Address) u16 {
        return self.ip.getPort();
    }

    /// Replaces this address's port without changing its IP or family metadata.
    pub fn setPort(self: *Address, port: u16) void {
        var ip = self.ip;
        ip.setPort(port);
        self.* = fromIp(ip);
    }

    /// Compares the complete IP address, including its port.
    pub fn eql(a: Address, b: Address) bool {
        return a.ip.eql(&b.ip);
    }

    /// Converts an IPv4-mapped IPv6 address, as reported for IPv4 clients of an
    /// IPv6 socket, to plain IPv4. Other addresses are returned unchanged.
    pub fn unmapped(self: Address) Address {
        const mapped_prefix = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
        switch (self.ip) {
            .ip4 => return self,
            .ip6 => |ip6| {
                if (!std.mem.eql(u8, ip6.bytes[0..12], &mapped_prefix)) return self;

                return initIp4(ip6.bytes[12..16].*, ip6.port);
            },
        }
    }

    /// Formats the address and port, for example `127.0.0.1:7556` or `[::1]:7556`.
    pub fn format(self: Address, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        return self.ip.format(writer);
    }

    /// Compares IP identity while ignoring both ports and IPv4-mapped notation.
    pub fn eqlIp(a: Address, b: Address) bool {
        var a_ip = a.unmapped().ip;
        var b_ip = b.unmapped().ip;
        a_ip.setPort(0);
        b_ip.setPort(0);

        return a_ip.eql(&b_ip);
    }
};
