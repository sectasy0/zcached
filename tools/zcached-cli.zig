//! One-shot client plus local authentication-file administrator.
//!
//! Results go to standard output, diagnostics to standard error. The exit status
//! is 0 on success, 1 when the operation failed, and 2 for an unusable command line.

const std = @import("std");
const builtin = @import("builtin");
const fs = @import("fs");
const runtime_io = @import("runtime_io");
const Auth = @import("auth");
const Client = @import("client");
const DEFAULT_HOST = "127.0.0.1";
const DEFAULT_PORT = 7556;

/// Shortest secret accepted for a new credential. The file stores a fast hash,
/// so a short token could be recovered from it.
const MIN_TOKEN_LEN = 16;
const TOKEN_VARIABLE = "ZCACHED_CLI_TOKEN";

/// Server address, credentials, and transport security of a remote command.
const Options = struct {
    host: []const u8 = DEFAULT_HOST,
    port: u16 = DEFAULT_PORT,
    token: ?[]const u8 = null,
    tls: Client.TLSOptions = .{},

    /// Consumes the option at `index` with its value and returns the arguments used,
    /// or zero if it is not a connection option.
    fn parse(self: *Options, args: []const [:0]const u8, index: usize) !usize {
        const name = args[index];
        if (std.mem.eql(u8, name, "--tls")) {
            self.tls.enabled = true;
            return 1;
        }

        const is_port = std.mem.eql(u8, name, "--port");

        const target: ?*?[]const u8 = if (std.mem.eql(u8, name, "--token"))
            &self.token
        else if (std.mem.eql(u8, name, "--ca"))
            &self.tls.ca_path
        else if (std.mem.eql(u8, name, "--cert"))
            &self.tls.cert_path
        else if (std.mem.eql(u8, name, "--key"))
            &self.tls.key_path
        else if (std.mem.eql(u8, name, "--server-name"))
            &self.tls.server_name
        else
            null;

        if (target == null and !is_port and !std.mem.eql(u8, name, "--host")) return 0;

        if (index + 1 >= args.len) return error.MissingOptionValue;

        const value = args[index + 1];
        if (target) |field| {
            field.* = value;

            // Asking for a certificate check must never result in a plaintext connection.
            if (field != &self.token) {
                self.tls.enabled = true;
            }
        } else if (is_port) {
            self.port = std.fmt.parseInt(u16, value, 10) catch return error.InvalidPort;
        } else {
            self.host = value;
        }

        return 2;
    }

    /// Whether the token would cross a network unencrypted.
    fn exposesToken(self: *const Options) bool {
        return self.token != null and !self.tls.enabled and !isLoopback(self.host);
    }
};

const PrincipalEdit = struct {
    file: []const u8 = "",
    id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    token: ?[]const u8 = null,
    groups: []const u8 = "",
    allow: []const u8 = "",
    deny: []const u8 = "",
    read: []const u8 = "",
    write: []const u8 = "",
    delete: []const u8 = "",
    admin: bool = false,

    /// Sets the field named by `option` and reports whether there is one.
    fn set(self: *PrincipalEdit, option: []const u8, value: []const u8) bool {
        inline for (.{
            "file",
            "id",
            "name",
            "groups",
            "allow",
            "deny",
            "read",
            "write",
            "delete",
        }) |name| {
            if (std.mem.eql(u8, option, "--" ++ name)) {
                @field(self, name) = value;
                return true;
            }
        }

        return false;
    }
};

const usage_text =
    \\Usage:
    \\  zcached-cli [CONNECTION] COMMAND [ARG ...]
    \\  zcached-cli auth list --file PATH
    \\  zcached-cli auth add --file PATH --id ID [--name NAME] [--token TOKEN] [ACL_OPTIONS]
    \\  zcached-cli auth remove --file PATH --id ID
    \\  zcached-cli auth rotate --file PATH --id ID [--token TOKEN]
    \\  zcached-cli auth reload [CONNECTION]
    \\  zcached-cli token generate [--bytes BYTES] [--hash]
    \\
    \\CONNECTION:
    \\  --host HOST          Server address (default 127.0.0.1)
    \\  --port PORT          Server port (default 7556)
    \\  --token TOKEN        Authentication token
    \\  --tls                Use TLS and verify the server; requires --ca
    \\  --ca PATH            PEM file with the trusted CA certificates
    \\  --server-name NAME   Name expected in the server certificate (default HOST)
    \\  --cert PATH          PEM client certificate, together with --key
    \\  --key PATH           PEM client private key, together with --cert
    \\  --ca, --server-name, --cert, and --key imply --tls.
    \\
    \\ACL_OPTIONS:
    \\  --groups basic,diagnostic --allow CMD,CMD --deny CMD
    \\  --read prefix,prefix --write prefix --delete prefix --admin
    \\
    \\'auth add' creates a missing file. New tokens need at least 16 characters.
    \\
    \\Set ZCACHED_CLI_TOKEN instead of passing --token: arguments are visible in the
    \\process list and shell history. For 'auth add' and 'auth rotate' it holds the
    \\new token of the principal.
    \\
;

pub fn main(init: std.process.Init) !void {
    var threaded_io = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded_io.deinit();

    runtime_io.runtime = threaded_io.io();

    const args = try init.minimal.args.toSlice(std.heap.page_allocator);
    defer std.heap.page_allocator.free(args);

    if (args.len < 2) {
        std.debug.print("{s}", .{usage_text});
        std.process.exit(2);
    }

    run(args) catch |err| {
        // The server's reply has already been printed.
        if (err != error.ServerError) {
            std.debug.print("zcached-cli: {s}\n", .{describe(err)});
        }

        const status = exitStatus(err);
        if (status == 2) {
            std.debug.print("Try 'zcached-cli --help'.\n", .{});
        }

        std.process.exit(status);
    };
}

fn run(args: []const [:0]const u8) !void {
    if (std.mem.eql(u8, args[1], "auth")) return runAuth(args);
    if (std.mem.eql(u8, args[1], "token")) return runToken(args);

    try runClient(args);
}

/// Explains errors whose name alone does not tell the user what to do.
fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.MissingOptionValue => "option requires a value",
        error.UnknownOption => "unknown option",
        error.InvalidPort => "--port must be a number between 0 and 65535",
        error.InvalidTokenSize => "--bytes must be a number between 16 and 4096",
        error.MissingCommand => "no command given",
        error.MissingFile => "--file is required",
        error.MissingId => "--id is required",
        error.MissingToken => "a token is required: set " ++ TOKEN_VARIABLE ++ " or use --token",
        error.UnknownAuthAction => "expected auth list, add, remove, rotate, or reload",
        error.UnknownTokenAction => "expected token generate",
        error.InvalidGroup => "unknown command group",
        error.EmptyListValue => "empty value in a comma-separated list",
        error.UnknownCommandName => "--allow or --deny names a command that the server does not have",
        error.TokenTooShort => std.fmt.comptimePrint(
            "a new token needs at least {d} characters; see 'token generate'",
            .{MIN_TOKEN_LEN},
        ),
        error.AuthFileBusy => "another process is changing files in this directory; try again",
        error.FileLocksUnsupported => "the filesystem cannot lock the directory of this file; edit a copy on a local disk",
        error.PrincipalExists => "a principal with this id already exists",
        error.PrincipalNotFound => "no principal has this id",
        error.InvalidPrincipal => "the server would reject this file: an id, name, or token is used twice, an id is empty or longer than 64 bytes, or a name or ACL entry is empty",
        error.InvalidAuthFile => "the server would reject this file: at least one principal must remain",
        error.TLSCACertificateRequired => "--tls requires --ca",
        error.TLSClientCertificatePairRequired => "--cert and --key must be used together",
        else => @errorName(err),
    };
}

/// Separates command lines that can never work from operations that failed.
fn exitStatus(err: anyerror) u8 {
    return switch (err) {
        error.MissingOptionValue,
        error.UnknownOption,
        error.InvalidPort,
        error.InvalidTokenSize,
        error.MissingCommand,
        error.MissingFile,
        error.MissingId,
        error.MissingToken,
        error.UnknownAuthAction,
        error.UnknownTokenAction,
        error.InvalidGroup,
        error.EmptyListValue,
        error.UnknownCommandName,
        error.TokenTooShort,
        error.TLSCACertificateRequired,
        error.TLSClientCertificatePairRequired,
        => 2,
        else => 1,
    };
}

/// Writes a result to standard output.
fn print(comptime format: []const u8, args: anytype) !void {
    const text = try std.fmt.allocPrint(std.heap.page_allocator, format, args);
    defer std.heap.page_allocator.free(text);

    try fs.File.stdout().writeAll(text);
}

fn isHelp(argument: []const u8) bool {
    return std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h");
}

fn runToken(args: []const [:0]const u8) !void {
    if (args.len >= 3 and isHelp(args[2])) return print(usage_text, .{});
    if (args.len < 3 or !std.mem.eql(u8, args[2], "generate")) return error.UnknownTokenAction;

    var bytes: usize = 32;
    var print_hash = false;
    var index: usize = 3;
    while (index < args.len) : (index += 1) {
        const argument = args[index];
        if (isHelp(argument)) return print(usage_text, .{});

        if (std.mem.eql(u8, argument, "--hash")) {
            print_hash = true;
            continue;
        }

        if (!std.mem.eql(u8, argument, "--bytes")) return error.UnknownOption;

        index += 1;
        if (index >= args.len) return error.MissingOptionValue;

        bytes = std.fmt.parseInt(usize, args[index], 10) catch return error.InvalidTokenSize;
        if (bytes < 16 or bytes > 4096) return error.InvalidTokenSize;
    }

    const secret = try std.heap.page_allocator.alloc(u8, bytes);
    defer std.heap.page_allocator.free(secret);

    try runtime_io.get().randomSecure(secret);

    const token = try std.fmt.allocPrint(std.heap.page_allocator, "{x}", .{secret});
    defer std.heap.page_allocator.free(token);

    try print("{s}\n", .{token});

    if (print_hash) {
        try print("sha256={s}\n", .{&tokenHash(token)});
    }
}

/// Returns the hexadecimal SHA-256 stored for a token.
fn tokenHash(token: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(token, &digest, .{});

    return std.fmt.bytesToHex(digest, .lower);
}

fn runAuth(args: []const [:0]const u8) !void {
    if (args.len < 3) return error.UnknownAuthAction;

    const action = args[2];
    if (isHelp(action)) return print(usage_text, .{});

    var edit = PrincipalEdit{};
    var options = Options{};
    var index: usize = 3;
    while (index < args.len) {
        const argument = args[index];
        if (isHelp(argument)) return print(usage_text, .{});

        if (std.mem.eql(u8, argument, "--admin")) {
            edit.admin = true;
            index += 1;

            continue;
        }

        const used = try options.parse(args, index);
        index += used;
        if (used != 0) continue;

        const value = if (index + 1 < args.len) args[index + 1] else "";
        if (!edit.set(argument, value)) return error.UnknownOption;
        if (index + 1 >= args.len) return error.MissingOptionValue;

        index += 2;
    }

    options.token = options.token orelse envToken();
    edit.token = options.token;

    const allocator = std.heap.page_allocator;
    if (std.mem.eql(u8, action, "list")) return listPrincipals(edit.file);
    if (std.mem.eql(u8, action, "reload")) return reloadRemote(options);
    if (std.mem.eql(u8, action, "add")) return addPrincipal(allocator, edit);
    if (std.mem.eql(u8, action, "remove")) return removePrincipal(allocator, edit);
    if (std.mem.eql(u8, action, "rotate")) return rotatePrincipal(allocator, edit);

    return error.UnknownAuthAction;
}

/// Returns the token for a new or replaced credential.
fn newToken(edit: PrincipalEdit) ![]const u8 {
    const token = edit.token orelse return error.MissingToken;
    if (token.len < MIN_TOKEN_LEN) return error.TokenTooShort;

    return token;
}

fn listPrincipals(path: []const u8) !void {
    var store = try AuthDocument.load(std.heap.page_allocator, path);
    defer store.deinit();

    for (store.principals.items) |principal| {
        try print(
            "{s}\t{s}\tadmin={s}\n",
            .{ principal.id, principal.name, if (principal.permissions.admin) "true" else "false" },
        );
    }
}

fn addPrincipal(allocator: std.mem.Allocator, edit: PrincipalEdit) !void {
    const id = edit.id orelse return error.MissingId;
    const name = edit.name orelse id;
    const hash = tokenHash(try newToken(edit));
    const lock = try lockAuthFile(allocator, edit.file);
    defer lock.release();

    var parsed = AuthDocument.load(allocator, edit.file) catch |err| switch (err) {
        error.FileNotFound => AuthDocument.empty(allocator),
        else => return err,
    };
    defer parsed.deinit();

    for (parsed.principals.items) |existing| {
        if (std.mem.eql(u8, existing.id, id)) return error.PrincipalExists;
    }

    const arena = parsed.arena.allocator();
    const permissions: Auth.Permissions = .{
        .groups = try splitGroups(arena, edit.groups),
        .allow = try splitStrings(arena, edit.allow),
        .deny = try splitStrings(arena, edit.deny),
        .read = try splitStrings(arena, edit.read),
        .write = try splitStrings(arena, edit.write),
        .delete = try splitStrings(arena, edit.delete),
        .admin = edit.admin,
    };

    // The server ignores names it does not know, so a misspelled denial would allow the command.
    for (permissions.allow) |command| {
        if (!std.mem.eql(u8, command, "*")) {
            try requireCommand(command);
        }
    }

    for (permissions.deny) |command| {
        if (!std.mem.eql(u8, command, "*")) {
            try requireCommand(command);
        }
    }

    try parsed.principals.append(.{
        .id = id,
        .name = name,
        .token_sha256 = &hash,
        .permissions = permissions,
    });

    try parsed.write(edit.file);
}

fn requireCommand(name: []const u8) error{UnknownCommandName}!void {
    const command = Auth.registry.parse(name) orelse return error.UnknownCommandName;
    if (!Auth.registry.spec(command).public) return error.UnknownCommandName;
}

fn removePrincipal(allocator: std.mem.Allocator, edit: PrincipalEdit) !void {
    const id = edit.id orelse return error.MissingId;
    const lock = try lockAuthFile(allocator, edit.file);
    defer lock.release();

    var parsed = try AuthDocument.load(allocator, edit.file);
    defer parsed.deinit();

    var found = false;
    var index: usize = 0;
    while (index < parsed.principals.items.len) {
        if (std.mem.eql(u8, parsed.principals.items[index].id, id)) {
            _ = parsed.principals.orderedRemove(index);
            found = true;
        } else {
            index += 1;
        }
    }

    if (!found) return error.PrincipalNotFound;

    try parsed.write(edit.file);
}

fn rotatePrincipal(allocator: std.mem.Allocator, edit: PrincipalEdit) !void {
    const id = edit.id orelse return error.MissingId;
    const hash = tokenHash(try newToken(edit));
    const lock = try lockAuthFile(allocator, edit.file);
    defer lock.release();

    var parsed = try AuthDocument.load(allocator, edit.file);
    defer parsed.deinit();

    for (parsed.principals.items) |*principal| {
        if (std.mem.eql(u8, principal.id, id)) {
            principal.token_sha256 = &hash;
            return parsed.write(edit.file);
        }
    }

    return error.PrincipalNotFound;
}

/// How long an edit waits for another one, which normally takes milliseconds.
const LOCK_WAIT_MS = 10 * std.time.ms_per_s;

/// Keeps other edits away from the first read until the file is replaced, so
/// that none of them overwrites the result of another.
fn lockAuthFile(allocator: std.mem.Allocator, path: []const u8) !fs.DirectoryLock {
    if (path.len == 0) return error.MissingFile;

    const target = try resolveTarget(allocator, path);
    defer allocator.free(target);

    return fs.DirectoryLock.acquire(
        allocator,
        target,
        LOCK_WAIT_MS,
    ) catch |err| switch (err) {
        error.AlreadyLocked => error.AuthFileBusy,
        else => err,
    };
}

/// Symbolic links followed before giving up, as on Linux.
const MAX_LINKS = 40;

/// Returns the file that a change to `path` replaces: the target of a symbolic
/// link, or `path` itself if it is not a link. The caller owns the result.
///
/// Reads the links instead of asking for the name of the opened file. Another edit
/// can replace that file in the meantime, and Windows then names a deleted file in
/// a system directory, where no lock can be created.
fn resolveTarget(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    var target = try allocator.dupe(u8, path);
    errdefer allocator.free(target);

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    for (0..MAX_LINKS) |_| {
        const length = std.Io.Dir.cwd().readLink(
            runtime_io.get(),
            target,
            &buffer,
        ) catch |err| switch (err) {
            // Windows also marks ordinary files this way, for example those kept in the cloud.
            error.UnsupportedReparsePointType,
            error.NotLink,
            error.FileNotFound,
            => return target,
            else => return err,
        };

        const link = buffer[0..length];
        const next = if (fs.path.isAbsolute(link))
            try allocator.dupe(u8, link)
        else
            try fs.path.join(
                allocator,
                &.{ fs.path.dirname(target) orelse ".", link },
            );

        allocator.free(target);
        target = next;
    }

    return error.SymLinkLoop;
}

const AuthDocument = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    principals: std.array_list.Managed(Auth.PrincipalConfig),

    fn empty(allocator: std.mem.Allocator) AuthDocument {
        return .{
            .allocator = allocator,
            .arena = .init(allocator),
            .principals = .init(allocator),
        };
    }

    fn load(allocator: std.mem.Allocator, path: []const u8) !AuthDocument {
        if (path.len == 0) return error.MissingFile;

        const file = try fs.cwd().openFile(path, .{ .mode = .read_only });
        defer file.close();

        const bytes = try file.readToEndAllocOptions(
            allocator,
            Auth.loader.max_file_bytes,
            0,
            .@"1",
            0,
        );
        defer allocator.free(bytes);

        var doc = AuthDocument.empty(allocator);
        errdefer doc.deinit();

        var diagnostics: std.zon.parse.Diagnostics = undefined;
        const parsed = std.zon.parse.fromSlice(Auth.File, .{
            .gpa = allocator,
            .arena = doc.arena.allocator(),
            .source = bytes,
            .diagnostics = &diagnostics,
        }) catch |err| {
            if (err == error.ParseZon) {
                std.debug.print("{f}\n", .{diagnostics.fmt(path)});
            }

            return err;
        };

        try doc.principals.appendSlice(parsed.principals);

        return doc;
    }

    fn deinit(self: *AuthDocument) void {
        self.principals.deinit();
        self.arena.deinit();
    }

    /// Atomically replaces the file at `path` with a synced document that the server accepts.
    /// The mode and owner of an existing file are kept; on failure it is left unchanged.
    fn write(self: *AuthDocument, path: []const u8) !void {
        const io = runtime_io.get();
        const allocator = self.arena.allocator();
        var output = std.array_list.Managed(u8).init(allocator);
        try writeDocument(&output, self.principals.items);

        // Replace the file itself rather than a symbolic link to it.
        const target = try resolveTarget(allocator, path);
        const original: ?fs.File = fs.cwd().openFile(
            target,
            .{ .mode = .read_only },
        ) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        defer if (original) |file| file.close();

        var random: [8]u8 = undefined;
        try io.randomSecure(&random);

        const temp = try std.fmt.allocPrint(allocator, "{s}.{x}.tmp", .{ target, random });
        {
            const file = try fs.cwd().createFile(
                temp,
                .{ .exclusive = true, .permissions = private_permissions },
            );
            defer file.close();
            errdefer fs.cwd().deleteFile(temp) catch {};

            if (original) |existing| {
                try copyAccess(existing, file);
            }

            try file.writeAll(output.items);
            try file.inner.sync(io);
        }

        errdefer fs.cwd().deleteFile(temp) catch {};

        _ = try Auth.loader.load(allocator, allocator, temp);
        try fs.cwd().rename(temp, target);
        try fs.syncParent(target);
    }
};

const private_permissions: std.Io.File.Permissions = if (builtin.os.tag == .windows)
    .default_file
else
    .fromMode(0o600);

/// Gives `target` the owner, group, and mode of `source`.
fn copyAccess(source: fs.File, target: fs.File) !void {
    if (builtin.os.tag == .windows) return;

    const io = runtime_io.get();
    const wanted = try fileOwner(source);
    const current = try fileOwner(target);
    if (!std.meta.eql(wanted, current)) {
        try target.inner.setOwner(io, wanted.uid, wanted.gid);
    }

    // Last, because creation applied the umask and a change of owner can clear mode bits.
    try target.inner.setPermissions(io, (try source.stat()).permissions);
}

const FileOwner = struct { uid: std.posix.uid_t, gid: std.posix.gid_t };

fn fileOwner(file: fs.File) !FileOwner {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var stat: linux.Statx = undefined;
        const result = linux.statx(
            file.inner.handle,
            "",
            linux.AT.EMPTY_PATH,
            .{ .UID = true, .GID = true },
            &stat,
        );

        if (linux.errno(result) != .SUCCESS) return error.StatFailed;

        return .{ .uid = stat.uid, .gid = stat.gid };
    }

    var stat: std.c.Stat = undefined;
    if (std.c.fstat(file.inner.handle, &stat) != 0) return error.StatFailed;

    return .{ .uid = stat.uid, .gid = stat.gid };
}

fn writeDocument(
    output: *std.array_list.Managed(u8),
    principals: []const Auth.PrincipalConfig,
) !void {
    try output.appendSlice(".{\n    .principals = .{\n");

    for (principals) |p| {
        try output.appendSlice("        .{ .id = ");
        try writeQuoted(output, p.id);
        try output.appendSlice(", .name = ");
        try writeQuoted(output, p.name);
        try output.appendSlice(", .token_sha256 = ");
        try writeQuoted(output, p.token_sha256);
        try output.appendSlice(", .permissions = .{\n");
        try writeEnumSlice(output, ".groups", Auth.CommandGroup, p.permissions.groups);
        try writeStringSlice(output, ".allow", p.permissions.allow);
        try writeStringSlice(output, ".deny", p.permissions.deny);
        try writeStringSlice(output, ".read", p.permissions.read);
        try writeStringSlice(output, ".write", p.permissions.write);
        try writeStringSlice(output, ".delete", p.permissions.delete);

        try output.print(
            "            .admin = {s},\n        }}, }},\n",
            .{if (p.permissions.admin) "true" else "false"},
        );
    }

    try output.appendSlice("    },\n}\n");
}

fn writeStringSlice(
    output: *std.array_list.Managed(u8),
    name: []const u8,
    values: []const []const u8,
) !void {
    if (values.len == 0) return;

    try output.print("            {s} = .{{ ", .{name});

    for (values, 0..) |value, index| {
        if (index != 0) {
            try output.appendSlice(", ");
        }

        try writeQuoted(output, value);
    }

    try output.appendSlice(" },\n");
}

fn writeQuoted(output: *std.array_list.Managed(u8), text: []const u8) !void {
    try output.append('"');

    for (text) |byte| {
        switch (byte) {
            '"' => try output.appendSlice("\\\""),
            '\\' => try output.appendSlice("\\\\"),
            '\n' => try output.appendSlice("\\n"),
            '\r' => try output.appendSlice("\\r"),
            '\t' => try output.appendSlice("\\t"),
            0...0x08, 0x0b...0x0c, 0x0e...0x1f, 0x7f => try output.print("\\x{x:0>2}", .{byte}),
            else => try output.append(byte),
        }
    }

    try output.append('"');
}

fn writeEnumSlice(
    output: *std.array_list.Managed(u8),
    name: []const u8,
    comptime T: type,
    values: []const T,
) !void {
    if (values.len == 0) return;

    try output.print("            {s} = .{{ ", .{name});

    for (values, 0..) |value, index| {
        try output.print("{s}.{s}", .{ if (index == 0) "" else ", ", @tagName(value) });
    }

    try output.appendSlice(" },\n");
}

fn splitStrings(allocator: std.mem.Allocator, input: []const u8) ![]const []const u8 {
    if (input.len == 0) return &.{};

    var values = std.array_list.Managed([]const u8).init(allocator);
    errdefer {
        for (values.items) |value| {
            allocator.free(value);
        }

        values.deinit();
    }

    var iter = std.mem.splitScalar(u8, input, ',');
    while (iter.next()) |value| {
        if (value.len == 0) return error.EmptyListValue;

        try values.append(try allocator.dupe(u8, value));
    }

    return values.toOwnedSlice();
}

fn splitGroups(allocator: std.mem.Allocator, input: []const u8) ![]const Auth.CommandGroup {
    if (input.len == 0) return &.{};

    var values = std.array_list.Managed(Auth.CommandGroup).init(allocator);
    defer values.deinit();

    var iter = std.mem.splitScalar(u8, input, ',');
    while (iter.next()) |value| {
        try values.append(
            std.meta.stringToEnum(Auth.CommandGroup, value) orelse return error.InvalidGroup,
        );
    }

    return values.toOwnedSlice();
}

fn runClient(args: []const [:0]const u8) !void {
    var options = Options{};
    var index: usize = 1;
    while (index < args.len and args[index].len > 1 and args[index][0] == '-') {
        if (isHelp(args[index])) return print(usage_text, .{});

        const used = try options.parse(args, index);
        if (used == 0) return error.UnknownOption;

        index += used;
    }

    if (index >= args.len) return error.MissingCommand;

    options.token = options.token orelse envToken();

    const arguments = try std.heap.page_allocator.alloc(Client.Value, args.len - index - 1);
    defer std.heap.page_allocator.free(arguments);

    for (args[index + 1 ..], arguments) |argument, *value| {
        value.* = .{ .str = argument };
    }

    try execute(options, .{ .command = args[index], .arguments = arguments });
}

fn envToken() ?[]const u8 {
    const value = std.c.getenv(TOKEN_VARIABLE) orelse return null;
    return if (value[0] == 0) null else std.mem.span(value);
}

fn reloadRemote(options: Options) !void {
    if (options.token == null) return error.MissingToken;

    try execute(options, .{ .command = "AUTH", .arguments = &.{.{ .str = "RELOAD" }} });
}

/// Connects, runs one command, and prints the reply.
fn execute(options: Options, request: Client.Request) !void {
    if (options.exposesToken()) {
        std.debug.print(
            "zcached-cli: warning: sending the token to {s} without encryption; use --tls\n",
            .{options.host},
        );
    }

    var evented: runtime_io.Evented = undefined;
    try evented.init(std.heap.page_allocator);
    defer evented.deinit();

    var client = try Client.Client.connect(
        std.heap.page_allocator,
        evented.io(),
        options.host,
        options.port,
        options.token,
        .{ .tls = options.tls },
    );
    defer client.deinit();

    var response = try client.execute(request);
    defer response.deinit();

    try printResponse(&response);
}

fn printResponse(response: *const Client.Response) !void {
    const wire = try response.encodeWire(std.heap.page_allocator);
    defer std.heap.page_allocator.free(wire);

    if (response.reply == .server_error) {
        std.debug.print("{s}\n", .{wire});
        return error.ServerError;
    }

    try print("{s}\n", .{wire});
}

const loopback_ip6: [16]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };

/// Whether traffic to `host` stays on this machine.
fn isLoopback(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;

    const address = std.Io.net.IpAddress.parse(host, 0) catch return false;

    return switch (address) {
        .ip4 => |ip| ip.bytes[0] == 127,
        .ip6 => |ip| std.mem.eql(u8, &ip.bytes, &loopback_ip6),
    };
}

test "serializes and reparses edited auth principals" {
    const principal: Auth.PrincipalConfig = .{
        .id = "app",
        .name = "application\"one\\two",
        .token_sha256 = "2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b",
        .permissions = .{
            .groups = &.{ .basic, .diagnostic },
            .read = &.{ "app:", "shared:" },
            .write = &.{"app:"},
            .admin = false,
        },
    };

    var output = std.array_list.Managed(u8).init(std.testing.allocator);
    defer output.deinit();

    try writeDocument(&output, &.{principal});

    var diagnostics: std.zon.parse.Diagnostics = undefined;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const source = try std.testing.allocator.allocSentinel(u8, output.items.len, 0);
    @memcpy(source, output.items);
    defer std.testing.allocator.free(source);

    const parsed = try std.zon.parse.fromSlice(Auth.File, .{
        .gpa = std.testing.allocator,
        .arena = arena.allocator(),
        .source = source,
        .diagnostics = &diagnostics,
    });

    try std.testing.expectEqual(@as(usize, 1), parsed.principals.len);
    try std.testing.expectEqualStrings("app", parsed.principals[0].id);
    try std.testing.expectEqualStrings("application\"one\\two", parsed.principals[0].name);
    try std.testing.expectEqual(@as(usize, 2), parsed.principals[0].permissions.groups.len);
}

test "auth CLI rejects malformed group and list values" {
    try std.testing.expectError(error.InvalidGroup, splitGroups(std.testing.allocator, "unknown"));
    try std.testing.expectError(error.EmptyListValue, splitStrings(std.testing.allocator, "app:,"));
}

test "generated tokens have the requested encoded length" {
    var secret: [32]u8 = undefined;
    try std.testing.io.randomSecure(&secret);

    var encoded: [64]u8 = undefined;
    _ = try std.fmt.bufPrint(&encoded, "{x}", .{secret});
    try std.testing.expectEqual(@as(usize, 64), encoded.len);
}

fn writeAuthFile(path: []const u8, principals: []const Auth.PrincipalConfig) !void {
    var output = std.array_list.Managed(u8).init(std.testing.allocator);
    defer output.deinit();

    try writeDocument(&output, principals);
    try fs.cwd().makePath("./tmp");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = output.items });
}

fn readAuthFile(path: []const u8) ![]u8 {
    const file = try fs.cwd().openFile(path, .{});
    defer file.close();

    return file.readToEndAllocOptions(std.testing.allocator, 1024 * 1024, null, .@"1", 0);
}

const test_principal: Auth.PrincipalConfig = .{
    .id = "app",
    .name = "application",
    .token_sha256 = "2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b",
    .permissions = .{ .groups = &.{.basic} },
};

const test_token = "0123456789abcdef";

test "auth edits keep the mode of the file and follow symbolic links" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const path = "./tmp/cli-mode-auth.zon";
    const link = "./tmp/cli-link-auth.zon";
    for ([_]std.posix.mode_t{ 0o600, 0o640 }) |mode| {
        fs.cwd().deleteFile(link) catch {};
        try writeAuthFile(path, &.{test_principal});
        defer fs.cwd().deleteFile(path) catch {};

        try std.Io.Dir.cwd().symLink(std.testing.io, "cli-mode-auth.zon", link, .{});
        defer fs.cwd().deleteFile(link) catch {};

        {
            const file = try fs.cwd().openFile(path, .{});
            defer file.close();

            try file.inner.setPermissions(std.testing.io, .fromMode(mode));
        }

        try addPrincipal(
            std.testing.allocator,
            .{ .file = link, .id = "second", .token = test_token },
        );

        try std.testing.expectEqual(
            mode,
            (try fs.cwd().statFile(path)).permissions.toMode() & 0o777,
        );

        var document = try AuthDocument.load(std.testing.allocator, path);
        defer document.deinit();

        try std.testing.expectEqual(@as(usize, 2), document.principals.items.len);
    }
}

test "auth edits follow chained and dangling symbolic links" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    const root = "./tmp/cli-links";
    fs.cwd().deleteTree(root) catch {};
    defer fs.cwd().deleteTree(root) catch {};

    try fs.cwd().makePath(root ++ "/real");

    // The links are in another directory than the file, which does not exist at first.
    try cwd.symLink(io, "second.zon", root ++ "/first.zon", .{});
    try cwd.symLink(io, "real/auth.zon", root ++ "/second.zon", .{});

    try addPrincipal(
        std.testing.allocator,
        .{ .file = root ++ "/first.zon", .id = "one", .token = test_token },
    );

    try addPrincipal(
        std.testing.allocator,
        .{ .file = root ++ "/first.zon", .id = "two", .token = test_token ++ "2" },
    );

    var document = try AuthDocument.load(std.testing.allocator, root ++ "/real/auth.zon");
    defer document.deinit();

    try std.testing.expectEqual(@as(usize, 2), document.principals.items.len);

    try cwd.symLink(io, "loop.zon", root ++ "/loop.zon", .{});

    try std.testing.expectError(
        error.SymLinkLoop,
        resolveTarget(std.testing.allocator, root ++ "/loop.zon"),
    );
}

test "simultaneous auth edits are all kept" {
    const path = "./tmp/cli-parallel-auth.zon";
    try fs.cwd().makePath("./tmp");
    fs.cwd().deleteFile(path) catch {};
    defer fs.cwd().deleteFile(path) catch {};

    const Work = struct {
        fn add(index: usize, result: *anyerror!void) void {
            var id: [8]u8 = undefined;
            var token: [32]u8 = undefined;
            result.* = addPrincipal(std.heap.page_allocator, .{
                .file = path,
                .id = std.fmt.bufPrint(&id, "id{d}", .{index}) catch unreachable,
                .token = std.fmt.bufPrint(&token, "{d:0>20}", .{index}) catch unreachable,
            });
        }
    };

    var threads: [16]std.Thread = undefined;
    var results: [threads.len]anyerror!void = undefined;
    for (&threads, &results, 0..) |*thread, *result, index| {
        thread.* = try std.Thread.spawn(.{}, Work.add, .{ index, result });
    }

    for (threads) |thread| {
        thread.join();
    }

    for (results) |result| {
        try result;
    }

    var document = try AuthDocument.load(std.testing.allocator, path);
    defer document.deinit();

    try std.testing.expectEqual(threads.len, document.principals.items.len);
}

test "auth add accepts a wildcard denial" {
    const path = "./tmp/cli-deny-auth.zon";
    try writeAuthFile(path, &.{test_principal});
    defer fs.cwd().deleteFile(path) catch {};

    try addPrincipal(
        std.testing.allocator,
        .{ .file = path, .id = "off", .token = test_token, .deny = "*" },
    );

    var document = try AuthDocument.load(std.testing.allocator, path);
    defer document.deinit();

    try std.testing.expectEqualStrings("*", document.principals.items[1].permissions.deny[0]);
}

test "auth add creates a missing file for the owner only" {
    const path = "./tmp/cli-new-auth.zon";
    try fs.cwd().makePath("./tmp");
    fs.cwd().deleteFile(path) catch {};
    defer fs.cwd().deleteFile(path) catch {};

    try addPrincipal(std.testing.allocator, .{ .file = path, .id = "app", .token = test_token });

    if (builtin.os.tag != .windows) {
        try std.testing.expectEqual(
            @as(std.posix.mode_t, 0o600),
            (try fs.cwd().statFile(path)).permissions.toMode() & 0o777,
        );
    }
}

test "auth edits that the server would reject leave the file unchanged" {
    const path = "./tmp/cli-rejected-auth.zon";
    try writeAuthFile(path, &.{test_principal});
    defer fs.cwd().deleteFile(path) catch {};

    const before = try readAuthFile(path);
    defer std.testing.allocator.free(before);

    const long_id: [65]u8 = @splat('i');
    for ([_]struct { edit: PrincipalEdit, failure: anyerror }{
        .{
            .edit = .{ .file = path, .id = "new", .name = "application", .token = test_token },
            .failure = error.InvalidPrincipal,
        },
        .{
            .edit = .{ .file = path, .id = &long_id, .token = test_token },
            .failure = error.InvalidPrincipal,
        },
        .{
            .edit = .{ .file = path, .id = "app", .token = test_token },
            .failure = error.PrincipalExists,
        },
        .{
            .edit = .{ .file = path, .id = "new", .token = "too short" },
            .failure = error.TokenTooShort,
        },
        .{ .edit = .{ .file = path, .id = "new" }, .failure = error.MissingToken },
        .{
            .edit = .{ .file = path, .id = "new", .token = test_token, .deny = "FLUSHH" },
            .failure = error.UnknownCommandName,
        },
        .{
            .edit = .{ .file = path, .id = "new", .token = test_token, .allow = "PEXPIREAT" },
            .failure = error.UnknownCommandName,
        },
    }) |case| {
        try std.testing.expectError(case.failure, addPrincipal(std.testing.allocator, case.edit));
    }

    try std.testing.expectError(
        error.InvalidAuthFile,
        removePrincipal(std.testing.allocator, .{ .file = path, .id = "app" }),
    );

    try std.testing.expectError(
        error.TokenTooShort,
        rotatePrincipal(std.testing.allocator, .{ .file = path, .id = "app", .token = "short" }),
    );

    const after = try readAuthFile(path);
    defer std.testing.allocator.free(after);

    try std.testing.expectEqualStrings(before, after);

    // Failed edits must not leave their temporary files behind.
    const directory = try fs.cwd().openDir("./tmp", .{ .iterate = true });
    defer directory.close();

    var entries = directory.iterate();
    while (try entries.next()) |entry| {
        if (std.mem.startsWith(u8, entry.name, "cli-rejected-auth.zon.")) {
            try std.testing.expect(!std.mem.endsWith(u8, entry.name, ".tmp"));
        }
    }
}

test "certificate options enable TLS and tokens are flagged on plaintext connections" {
    for ([_]struct { argv: []const [:0]const u8, exposed: bool }{
        .{ .argv = &.{ "--host", "192.0.2.1", "--token", "t" }, .exposed = true },
        .{ .argv = &.{ "--host", "2001:db8::1", "--token", "t" }, .exposed = true },
        .{ .argv = &.{ "--host", "cache.example", "--token", "t" }, .exposed = true },
        .{ .argv = &.{ "--host", "192.0.2.1" }, .exposed = false },
        .{ .argv = &.{ "--host", "192.0.2.1", "--token", "t", "--tls" }, .exposed = false },
        .{
            .argv = &.{ "--host", "192.0.2.1", "--token", "t", "--ca", "ca.pem" },
            .exposed = false,
        },
        .{ .argv = &.{ "--host", "127.0.0.2", "--token", "t" }, .exposed = false },
        .{ .argv = &.{ "--host", "::1", "--token", "t" }, .exposed = false },
        .{ .argv = &.{ "--token", "t" }, .exposed = false },
    }) |case| {
        var options = Options{};
        var index: usize = 0;
        while (index < case.argv.len) {
            index += try options.parse(case.argv, index);
        }

        try std.testing.expectEqual(case.exposed, options.exposesToken());
    }
}
