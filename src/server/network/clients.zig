//! Registry of connected clients, shared by all workers.

const std = @import("std");
const sync = @import("sync");
const Address = @import("address.zig").Address;

const Clients = @This();

mutex: sync.Mutex = .{},
list: std.DoublyLinkedList = .{},
last_id: i64 = 0,

/// One connected client, stored by its connection task.
pub const Client = struct {
    registry: *Clients,

    /// Unique for the lifetime of the process.
    id: i64,
    address: Address,
    node: std.DoublyLinkedList.Node = .{},
};

/// Registers a client in place; the storage must stay valid until `remove`.
pub fn add(self: *Clients, client: *Client, address: Address) void {
    self.mutex.lock();
    defer self.mutex.unlock();

    self.last_id += 1;
    client.* = .{ .registry = self, .id = self.last_id, .address = address };
    self.list.append(&client.node);
}

pub fn remove(self: *Clients, client: *Client) void {
    self.mutex.lock();
    defer self.mutex.unlock();

    self.list.remove(&client.node);
}

/// Describes every client on its own line, oldest first. The caller owns the result.
pub fn describe(self: *Clients, allocator: std.mem.Allocator) ![]u8 {
    var output: std.array_list.Managed(u8) = .init(allocator);
    errdefer output.deinit();

    self.mutex.lock();
    defer self.mutex.unlock();

    var node = self.list.first;
    while (node) |current| : (node = current.next) {
        const client: *const Client = @fieldParentPtr("node", current);
        try output.print("id={d} addr={f} name=\r\n", .{ client.id, client.address });
    }

    return output.toOwnedSlice();
}
