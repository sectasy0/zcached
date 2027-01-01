//! Defines command-line options and parses process arguments for the server.

const std = @import("std");
const fs = @import("fs");
const version = @import("../version.zig").string;

/// Command-line options accepted by the server executable.
pub const Args = struct {
    /// Optional path to the configuration file.
    @"config-path": ?[]const u8 = null,

    /// Optional path to the log file.
    @"log-path": ?[]const u8 = null,

    /// Whether to mirror log output to standard output.
    sout: bool = false,

    /// Whether to detach the server into the background.
    daemon: bool = false,

    /// Optional path for the daemon process ID file.
    pid: ?[]const u8 = null,

    /// Whether to print the version and exit.
    version: bool = false,

    /// Whether to print command-line help and exit.
    help: bool = false,

    /// Maps each supported shorthand option to its corresponding field name.
    pub const shorthands = .{
        .c = "config-path",
        .l = "log-path",
        .s = "sout",
        .d = "daemon",
        .pid = "pid",
        .v = "version",
        .h = "help",
    };

    /// Maps each alternative long name to its corresponding field name.
    pub const aliases = .{ .config = "config-path" };
};

/// Holds both the parsed options and their parser's owned argument storage.
pub const ParserResult = struct {
    /// Parser whose argument slice must be released with `deinit`.
    parser: Parser,

    /// Parsed command-line options.
    args: Args,
};

/// Parses process arguments and provides help and version output.
pub const Parser = struct {
    /// Sentinel-terminated arguments owned by the parser allocator.
    _process_args: []const [:0]const u8 = undefined,

    /// Allocator used for the retained process-argument slice.
    _allocator: std.mem.Allocator,

    /// Parsed options associated with this parser.
    args: Args,

    /// Exit status for a command line that cannot be used.
    pub const usage_status: u8 = 2;

    /// Writes usage information to standard output.
    pub fn showHelp() !void {
        try fs.File.stdout().writeAll(
            \\Usage: zcached [OPTIONS]
            \\
            \\Description:
            \\  zcached is a lightweight, high-performance, in-memory key-value database.
            \\
            \\Options:
            \\  -c, --config-path <path>  Configuration file; it must exist. --config is an alias.
            \\                            Default: ./zcached.conf.zon, or built-in settings without it.
            \\  -l, --log-path <path>     Log file (default: ./log/zcached.log).
            \\  -s, --sout                Also write log records to standard error.
            \\  -d, --daemon              Run in the background; not available on Windows.
            \\  -pid, --pid <path>        PID file, required with --daemon unless configured.
            \\  -v, --version             Print the version and exit.
            \\  -h, --help                Print this help and exit.
            \\
            \\Examples:
            \\  zcached --config-path /etc/zcached/zcached.conf.zon
            \\
            \\
            ,
        );
    }

    /// Writes the executable version to standard output.
    pub fn showVersion() !void {
        try fs.File.stdout().writeAll("zcached " ++ version ++ "\n");
    }

    /// Copies process arguments into allocator-owned storage and parses them.
    /// An unusable command line is explained on standard error before its error is returned.
    /// The returned parser must be deinitialized.
    pub fn parse(allocator: std.mem.Allocator, process_args: std.process.Args) !ParserResult {
        var parser = Parser{ ._allocator = allocator, .args = .{} };

        var iterator = try process_args.iterateAllocator(allocator);
        defer iterator.deinit();

        var copied_args = std.array_list.Managed([:0]const u8).init(allocator);
        errdefer {
            for (copied_args.items) |arg| {
                allocator.free(arg);
            }

            copied_args.deinit();
        }

        while (iterator.next()) |arg| {
            const owned = try allocator.dupeSentinel(u8, arg, 0);
            errdefer allocator.free(owned);

            try copied_args.append(owned);
        }

        parser._process_args = try copied_args.toOwnedSlice();
        errdefer parser.deinit();

        var rejected: []const u8 = "";
        parser.args = parseArgs(parser._process_args, &rejected) catch |err| {
            std.debug.print("zcached: {s}: {s}\nTry 'zcached --help'.\n", .{
                switch (err) {
                    error.UnknownOption => "unknown option",
                    error.MissingValue => "option requires a value",
                },
                rejected,
            });

            return err;
        };

        return .{ .parser = parser, .args = parser.args };
    }

    /// Converts an argument vector into options; argument zero is treated as the executable.
    /// On failure `rejected` names the argument that cannot be used.
    pub fn parseArgs(
        process_args: []const [:0]const u8,
        rejected: *[]const u8,
    ) error{ UnknownOption, MissingValue }!Args {
        var args = Args{};
        var index: usize = 1;
        next: while (index < process_args.len) : (index += 1) {
            const arg = process_args[index];
            rejected.* = arg;

            const fields = @typeInfo(Args).@"struct";
            inline for (fields.field_names, fields.field_types) |name, Field| {
                if (matches(arg, name)) {
                    if (Field == bool) {
                        @field(args, name) = true;
                    } else {
                        index += 1;

                        // An option in place of the value means that the value was forgotten.
                        if (index >= process_args.len or
                            process_args[index].len == 0 or
                            process_args[index][0] == '-')
                        {
                            return error.MissingValue;
                        }

                        @field(args, name) = process_args[index];
                    }

                    continue :next;
                }
            }

            return error.UnknownOption;
        }

        return args;
    }

    /// Releases the copied process-argument slice using the allocator passed to `parse`.
    pub fn deinit(self: *const Parser) void {
        for (self._process_args) |arg| {
            self._allocator.free(arg);
        }

        self._allocator.free(self._process_args);
    }

    /// Whether `arg` is the long name, the alias, or the shorthand of an option.
    fn matches(arg: []const u8, comptime name: []const u8) bool {
        if (std.mem.eql(u8, arg, "--" ++ name)) return true;

        inline for (.{ .{ Args.shorthands, "-" }, .{ Args.aliases, "--" } }) |spellings| {
            inline for (@typeInfo(@TypeOf(spellings[0])).@"struct".field_names) |spelling| {
                if (comptime !std.mem.eql(u8, @field(spellings[0], spelling), name)) continue;
                if (std.mem.eql(u8, arg, spellings[1] ++ spelling)) return true;
            }
        }

        return false;
    }
};
