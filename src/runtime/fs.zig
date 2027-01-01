//! File and directory conveniences bound to the runtime's current I/O interface.
//! Handles own their underlying resources and must be closed; operations return
//! platform errors unless their signatures are infallible.

const std = @import("std");
const builtin = @import("builtin");
const runtime_io = @import("runtime_io");

const Io = std.Io;

/// Largest request passed to the system at once: macOS rejects 2 GiB and more.
const max_transfer = 1 << 30;

/// Standard-library path utilities used with directory handles.
pub const path = Io.Dir.path;

/// Permissions for files holding stored data: accessible only to the owner.
/// Windows files inherit the access rules of their directory.
pub const private_file: Io.File.Permissions = if (builtin.os.tag == .windows)
    .default_file
else
    .fromMode(0o600);

/// Permissions for directories created for stored data.
pub const private_dir: Io.File.Permissions = if (builtin.os.tag == .windows)
    .default_dir
else
    .fromMode(0o700);

/// An open file handle whose operations use the current runtime I/O interface.
pub const File = struct {
    /// The standard-library file handle; closing this wrapper closes the handle.
    inner: Io.File,

    /// File kind values reported by the standard library.
    pub const Kind = Io.File.Kind;

    /// Advisory lock modes supported by the standard-library file API.
    pub const Lock = Io.File.Lock;

    /// Returns a wrapper for the process standard-output handle.
    pub fn stdout() File {
        return .{ .inner = Io.File.stdout() };
    }

    /// Returns a wrapper for the process standard-error handle.
    pub fn stderr() File {
        return .{ .inner = Io.File.stderr() };
    }

    /// Closes the underlying handle; this wrapper must not be used afterward.
    pub fn close(self: File) void {
        self.inner.close(runtime_io.get());
    }

    /// Reads file metadata, propagating operating-system errors.
    pub fn stat(self: File) !Io.File.Stat {
        return self.inner.stat(runtime_io.get());
    }

    /// Reads at most `buffer.len` bytes from the current file position.
    pub fn read(self: File, buffer: []u8) !usize {
        var data: [1][]u8 = .{buffer};
        return self.inner.readStreaming(runtime_io.get(), &data);
    }

    /// Reads until the buffer fills or end-of-file; returns the bytes read.
    pub fn readAll(self: File, buffer: []u8) !usize {
        var total: usize = 0;
        while (total < buffer.len) {
            const count = try self.read(buffer[total..][0..@min(buffer.len - total, max_transfer)]);
            if (count == 0) break;

            total += count;
        }

        return total;
    }

    /// Allocates and positionally reads up to `max_bytes` starting at `offset`.
    /// The returned slice is owned by `allocator`; an optional sentinel is
    /// written after the data, and allocation/read failures are returned.
    pub fn readToEndAllocOptions(
        self: File,
        allocator: std.mem.Allocator,
        max_bytes: usize,
        comptime sentinel: ?u8,
        comptime alignment: std.mem.Alignment,
        offset: usize,
    ) !if (sentinel) |value|
        [:value]align(alignment.toByteUnits()) u8
    else
        []align(alignment.toByteUnits()) u8 {
        const io = runtime_io.get();
        const size = @min((try self.inner.stat(io)).size, max_bytes);
        const len: usize = @intCast(size);
        const extra: usize = if (sentinel == null) 0 else 1;
        const buffer = try allocator.alignedAlloc(u8, alignment, len + extra);
        const read_count = try self.inner.readPositionalAll(io, buffer[0..len], offset);
        if (sentinel) |value| {
            buffer[read_count] = value;
            return buffer[0..read_count :value];
        }

        return buffer[0..read_count];
    }

    /// Writes all bytes, retrying or suspending as required by the active I/O.
    pub fn writeAll(self: File, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len != 0) {
            const length = @min(rest.len, max_transfer);
            try self.inner.writeStreamingAll(runtime_io.get(), rest[0..length]);

            rest = rest[length..];
        }
    }

    /// Writes one streaming chunk and returns the number of bytes accepted.
    pub fn write(self: File, bytes: []const u8) !usize {
        return self.inner.writeStreaming(
            runtime_io.get(),
            &.{},
            &.{bytes},
            1,
        );
    }

    /// Creates a streaming writer using caller-owned scratch storage.
    pub fn writer(self: File, buffer: []u8) Io.File.Writer {
        return self.inner.writerStreaming(runtime_io.get(), buffer);
    }

    /// Waits until written data has reached the storage device itself.
    pub fn sync(self: File) !void {
        try self.inner.sync(runtime_io.get());

        // On macOS fsync leaves data in the drive's volatile cache. Some network
        // and external file systems do not support flushing it, so ignore errors.
        if (builtin.os.tag.isDarwin()) {
            _ = std.posix.system.fcntl(
                self.inner.handle,
                std.posix.F.FULLFSYNC,
                @as(c_int, 1),
            );
        }
    }

    /// Seeks to `offset` bytes relative to end-of-file; negative targets fail.
    pub fn seekFromEnd(self: File, offset: i64) !void {
        const io = runtime_io.get();
        const size = (try self.inner.stat(io)).size;
        const target = @as(i128, size) + offset;
        if (target < 0) return error.InvalidArgument;

        try io.vtable.fileSeekTo(io.userdata, self.inner, @intCast(target));
    }

    /// Acquires the requested file lock, potentially waiting through runtime I/O.
    pub fn lock(self: File, lock_type: Lock) !void {
        try self.inner.lock(runtime_io.get(), lock_type);
    }

    /// Attempts to acquire the lock; returns false if another handle holds it.
    pub fn tryLock(self: File, lock_type: Lock) !bool {
        return self.inner.tryLock(runtime_io.get(), lock_type);
    }

    /// Releases the file lock held through this handle.
    pub fn unlock(self: File) void {
        self.inner.unlock(runtime_io.get());
    }
};

/// An open directory handle used for relative filesystem operations.
pub const Dir = struct {
    /// The standard-library directory handle; closing this wrapper closes it.
    inner: Io.Dir,

    /// One directory entry returned by iteration.
    pub const Entry = Io.Dir.Entry;

    /// Options for opening child directories.
    pub const OpenOptions = Io.Dir.OpenOptions;

    /// Options for opening existing files.
    pub const OpenFileOptions = Io.Dir.OpenFileOptions;

    /// Options for creating files.
    pub const CreateFileOptions = Io.Dir.CreateFileOptions;

    /// Closes the directory handle; do not use this wrapper afterward.
    pub fn close(self: Dir) void {
        self.inner.close(runtime_io.get());
    }

    /// Opens a file relative to this directory and transfers handle ownership.
    pub fn openFile(self: Dir, path_arg: []const u8, options: OpenFileOptions) !File {
        return .{
            .inner = try self.inner.openFile(
                runtime_io.get(),
                path_arg,
                options,
            ),
        };
    }

    /// Creates or opens a file relative to this directory.
    pub fn createFile(self: Dir, path_arg: []const u8, options: CreateFileOptions) !File {
        return .{
            .inner = try self.inner.createFile(
                runtime_io.get(),
                path_arg,
                options,
            ),
        };
    }

    /// Creates a file that did not exist before, after removing one that did. Unlike
    /// truncation, this never writes to the target of a symbolic link.
    pub fn createFresh(self: Dir, path_arg: []const u8, options: CreateFileOptions) !File {
        self.deleteFile(path_arg) catch |err| {
            if (err != error.FileNotFound) return err;
        };

        var exclusive = options;
        exclusive.exclusive = true;

        return self.createFile(path_arg, exclusive);
    }

    /// Opens a child directory relative to this directory.
    pub fn openDir(self: Dir, path_arg: []const u8, options: OpenOptions) !Dir {
        return .{
            .inner = try self.inner.openDir(
                runtime_io.get(),
                path_arg,
                options,
            ),
        };
    }

    /// Starts iteration over this directory; the iterator borrows its handle.
    pub fn iterate(self: Dir) Iterator {
        return .{ .inner = self.inner.iterate() };
    }

    /// Creates a single directory with the runtime's default permissions.
    pub fn makeDir(self: Dir, path_arg: []const u8) !void {
        try self.inner.createDir(
            runtime_io.get(),
            path_arg,
            .default_dir,
        );
    }

    /// Creates the path and any missing parent directories.
    pub fn makePath(self: Dir, path_arg: []const u8) !void {
        try self.createPath(path_arg, .default_dir);
    }

    /// Like `makePath`, but new directories are accessible only to the owner.
    pub fn makePrivatePath(self: Dir, path_arg: []const u8) !void {
        try self.createPath(path_arg, private_dir);
    }

    /// Replaces the standard `createDirPath`, which never returns if a parent exists
    /// but nothing can be created in it, as with "./name" in a deleted directory.
    fn createPath(self: Dir, path_arg: []const u8, permissions: Io.File.Permissions) !void {
        const io = runtime_io.get();

        var components = path.componentIterator(path_arg);
        var component = components.last() orelse {
            return error.BadPathName;
        };

        var parent_exists = false;
        while (true) {
            self.inner.createDir(io, component.path, permissions) catch |err| switch (err) {
                error.PathAlreadyExists => {
                    const stat = try self.inner.statFile(
                        io,
                        component.path,
                        .{ .follow_symlinks = false },
                    );

                    if (stat.kind != .directory) {
                        return error.NotDir;
                    }
                },
                error.FileNotFound => {
                    if (parent_exists) {
                        return err;
                    }

                    component = components.previous() orelse {
                        return err;
                    };

                    continue;
                },
                else => return err,
            };

            parent_exists = true;
            component = components.next() orelse return;
        }
    }

    /// Removes a file relative to this directory.
    pub fn deleteFile(self: Dir, path_arg: []const u8) !void {
        try self.inner.deleteFile(runtime_io.get(), path_arg);
    }

    /// Removes an empty child directory.
    pub fn deleteDir(self: Dir, path_arg: []const u8) !void {
        try self.inner.deleteDir(runtime_io.get(), path_arg);
    }

    /// Recursively removes a tree beneath this directory.
    pub fn deleteTree(self: Dir, path_arg: []const u8) !void {
        try self.inner.deleteTree(runtime_io.get(), path_arg);
    }

    /// Resolves a path and allocates its NUL-terminated absolute form.
    pub fn realpathAlloc(self: Dir, allocator: std.mem.Allocator, path_arg: []const u8) ![:0]u8 {
        return self.inner.realPathFileAlloc(
            runtime_io.get(),
            path_arg,
            allocator,
        );
    }

    /// Returns metadata for a path relative to this directory.
    pub fn statFile(self: Dir, path_arg: []const u8) !Io.File.Stat {
        return self.inner.statFile(
            runtime_io.get(),
            path_arg,
            .{},
        );
    }

    /// Renames a child path within this directory.
    pub fn rename(self: Dir, old_path: []const u8, new_path: []const u8) !void {
        try self.inner.rename(
            old_path,
            self.inner,
            new_path,
            runtime_io.get(),
        );
    }

    /// A stateful iterator borrowing the open directory handle.
    pub const Iterator = struct {
        /// The standard-library iterator state.
        inner: Io.Dir.Iterator,

        /// Returns the next entry, or `null` at end-of-directory.
        pub fn next(self: *Iterator) !?Entry {
            return self.inner.next(runtime_io.get());
        }
    };
};

/// Makes a rename or creation of `file_path` durable by syncing its directory.
/// Windows journals directory changes and offers no equivalent operation.
pub fn syncParent(file_path: []const u8) !void {
    if (builtin.os.tag == .windows) {
        return;
    }

    const dir = try cwd().openDir(path.dirname(file_path) orelse ".", .{ .iterate = true });
    defer dir.close();

    while (true) {
        switch (std.posix.errno(std.posix.system.fsync(dir.inner.handle))) {
            // Some filesystems do not support syncing directories.
            .SUCCESS, .INVAL => return,
            .INTR => continue,
            .IO => return error.InputOutput,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

/// Takes an exclusive advisory lock by creating `lock_path` or opening it.
/// Returns `AlreadyLocked` if another process holds it. The operating system
/// drops the lock when the file closes or the process ends, so a crash never
/// leaves it behind.
pub fn acquireLock(lock_path: []const u8) !File {
    const file = try cwd().createFile(
        lock_path,
        .{ .truncate = false, .permissions = private_file },
    );
    errdefer file.close();

    if (!try file.tryLock(.exclusive)) {
        return error.AlreadyLocked;
    }

    return file;
}

/// Exclusive right to replace files in one directory, held until `release`.
pub const DirectoryLock = struct {
    file: File,

    /// Waits up to `timeout_ms` for the lock on the directory of `file_path`.
    /// POSIX locks the directory itself, which leaves no lock file behind that
    /// another user could not open; Windows needs a file next to `file_path`.
    pub fn acquire(
        allocator: std.mem.Allocator,
        file_path: []const u8,
        timeout_ms: i64,
    ) !DirectoryLock {
        const deadline = runtime_io.awakeMilliseconds() + timeout_ms;
        while (true) {
            if (try tryAcquire(allocator, file_path)) |file| {
                return .{ .file = file };
            }

            if (runtime_io.awakeMilliseconds() >= deadline) {
                return error.AlreadyLocked;
            }

            runtime_io.sleepNanoseconds(10 * std.time.ns_per_ms);
        }
    }

    pub fn release(self: DirectoryLock) void {
        self.file.close();
    }

    fn tryAcquire(allocator: std.mem.Allocator, file_path: []const u8) !?File {
        if (builtin.os.tag == .windows) {
            const lock_path = try std.fmt.allocPrint(allocator, "{s}.lock", .{file_path});
            defer allocator.free(lock_path);

            return acquireLock(lock_path) catch |err| {
                if (err == error.AlreadyLocked) {
                    return null;
                } else {
                    return err;
                }
            };
        }

        const dir = try cwd().openDir(path.dirname(file_path) orelse ".", .{ .iterate = true });
        errdefer dir.close();

        while (true) {
            switch (std.posix.errno(std.posix.system.flock(
                dir.inner.handle,
                std.posix.LOCK.EX | std.posix.LOCK.NB,
            ))) {
                .SUCCESS => return .{ .inner = .{
                    .handle = dir.inner.handle,
                    .flags = .{ .nonblocking = false },
                } },
                .AGAIN => {
                    dir.close();
                    return null;
                },
                .INTR => continue,
                // Network filesystems may support locks on files only.
                else => return error.FileLocksUnsupported,
            }
        }
    }
};

/// Returns a wrapper for the process current working directory.
pub fn cwd() Dir {
    return .{ .inner = .cwd() };
}
