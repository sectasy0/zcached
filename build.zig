//! Defines executable, test, install, benchmark, and profiling steps for zcached.

const std = @import("std");
const version = @import("src/version.zig");

comptime {
    const builtin = @import("builtin");
    const zig = builtin.zig_version;
    if (zig.major != 0 or zig.minor != 17 or zig.patch < 1) {
        @compileError(
            "zcached requires Zig 0.17.1 or a later 0.17 release, found " ++
                builtin.zig_version_string,
        );
    }

    // src/version.zig is the source of the version; the package manifest has to repeat it.
    const parts = std.fmt.comptimePrint(
        "{d}.{d}.{d}",
        .{ version.major, version.minor, version.patch },
    );

    if (!std.mem.eql(u8, version.string, parts)) {
        @compileError("src/version.zig is inconsistent: " ++ version.string ++ " and " ++ parts);
    }

    const package_version = @import("build.zig.zon").version;
    if (!std.mem.eql(u8, version.string, package_version)) {
        @compileError(
            "build.zig.zon version " ++
                package_version ++
                " differs from src/version.zig " ++
                version.string,
        );
    }
}

/// Configures all build targets and exposes the project's run and test steps.
/// Target and optimization settings are shared where appropriate; TLS variants
/// are installed only when `-Dtls-enabled` is selected.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const is_windows = target.result.os.tag == .windows;
    const optimize = b.standardOptimizeOption(.{});
    const tls_enabled = b.option(bool, "tls-enabled", "Enable TLS") orelse false;

    const sanitize_thread = b.option(
        bool,
        "sanitize-thread",
        "Enable ThreadSanitizer",
    ) orelse false;

    const libc = b.addTranslateC(.{
        .root_source_file = b.path("src/runtime/libc.h"),
        .target = target,
        .optimize = optimize,
    }).createModule();

    const openssl_headers = b.addTranslateC(.{
        .root_source_file = b.path("src/server/network/openssl.h"),
        .target = target,
        .optimize = optimize,
    });

    openssl_headers.linkSystemLibrary("ssl", .{});
    openssl_headers.linkSystemLibrary("crypto", .{});

    const openssl = openssl_headers.createModule();

    const tls_openssl = b.createModule(.{
        .root_source_file = b.path("src/tls/openssl.zig"),
        .target = target,
        .optimize = optimize,
    });

    if (!is_windows) {
        tls_openssl.addImport("openssl", openssl);
    }

    const tls_stream = b.createModule(.{
        .root_source_file = b.path("src/tls/stream.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "openssl", .module = tls_openssl }},
    });

    const client_headers = b.addTranslateC(.{
        .root_source_file = b.path("include/zcached.h"),
        .target = target,
        .optimize = optimize,
    }).createModule();

    const options = b.addOptions();
    options.addOption(bool, "tls_enabled", false);

    const tls_options = b.addOptions();
    tls_options.addOption(bool, "tls_enabled", true);

    const runtime_io = b.createModule(.{
        .root_source_file = b.path("src/runtime/io.zig"),
        .target = target,
        .optimize = optimize,
    });

    const fs = b.createModule(.{
        .root_source_file = b.path("src/runtime/fs.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "runtime_io", .module = runtime_io }},
    });

    const sync = b.addModule("sync", .{
        .root_source_file = b.path("src/runtime/sync.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "runtime_io", .module = runtime_io }},
    });

    const runtime_imports = [_]std.Build.Module.Import{
        .{ .name = "runtime_io", .module = runtime_io },
        .{ .name = "fs", .module = fs },
        .{ .name = "sync", .module = sync },
        .{ .name = "c", .module = libc },
    };

    const exe = b.addExecutable(.{
        .name = "zcached",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &runtime_imports,
        }),
    });

    const exe_tls = b.addExecutable(.{
        .name = "zcached_tls",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &runtime_imports,
        }),
    });

    const e2e = b.addExecutable(.{
        .name = "zcached_e2e",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests/e2e/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &runtime_imports,
        }),
    });

    const server = b.addModule("server", .{
        .root_source_file = b.path("src/server/server.zig"),
        .imports = &runtime_imports,
    });

    const unit_tests = b.addTest(.{
        .name = "zcached-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &runtime_imports,
        }),
    });

    const io_tests = b.addTest(.{
        .name = "zcached-io-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests/runtime/evented.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "runtime_io", .module = runtime_io }},
        }),
    });

    const client = b.addModule("client", .{
        .root_source_file = b.path("src/client.zig"),
        .target = target,
        .optimize = optimize,
    });

    if (!is_windows) {
        client.linkSystemLibrary("ssl", .{});
        client.linkSystemLibrary("crypto", .{});
    } else {
        runtime_io.linkSystemLibrary("ws2_32", .{});
        runtime_io.linkSystemLibrary("mswsock", .{});
    }

    client.addImport("tls_openssl", tls_openssl);
    client.addImport("tls_stream", tls_stream);
    client.sanitize_thread = sanitize_thread;

    const reliability = b.addExecutable(.{
        .name = "zcached-reliability",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests/reliability/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "client", .module = client },
                .{ .name = "runtime_io", .module = runtime_io },
            },
        }),
    });

    const client_version: std.SemanticVersion = .{
        .major = version.major,
        .minor = version.minor,
        .patch = version.patch,
    };

    const client_static = b.addLibrary(.{
        .name = "zcached",
        .linkage = .static,
        .version = client_version,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/capi.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "client", .module = client },
                .{ .name = "runtime_io", .module = runtime_io },
            },
        }),
    });

    const client_shared = b.addLibrary(.{
        .name = "zcached",
        .linkage = .dynamic,
        .version = client_version,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/capi.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "client", .module = client },
                .{ .name = "runtime_io", .module = runtime_io },
            },
        }),
    });

    const install_client_static = b.addInstallArtifact(client_static, .{
        .dest_sub_path = b.fmt(
            "libzcached-{s}.{s}",
            .{ version.string, if (is_windows) "lib" else "a" },
        ),
    });

    const install_client_shared = b.addInstallArtifact(client_shared, .{});

    const install_client_header = b.addInstallFile(
        b.path("include/zcached.h"),
        "include/zcached.h",
    );

    const client_step = b.step(
        "client",
        "Build and install static and shared zcached client libraries",
    );

    client_step.dependOn(&install_client_static.step);
    client_step.dependOn(&install_client_shared.step);
    client_step.dependOn(&install_client_header.step);

    const client_tests = b.addTest(.{
        .name = "zcached-client-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests/client/client.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "client", .module = client },
                .{ .name = "runtime_io", .module = runtime_io },
            },
        }),
    });

    const capi_tests = b.addTest(.{
        .name = "zcached-capi-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests/client/capi.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "capi", .module = client_headers }},
        }),
    });

    capi_tests.root_module.linkLibrary(client_static);

    const capi_memory_tests = b.addTest(.{
        .name = "zcached-capi-memory-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests/client/capi_memory.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "capi", .module = client_headers },
                .{ .name = "capi_implementation", .module = client_static.root_module },
            },
        }),
    });

    const client_integration = b.addExecutable(.{
        .name = "zcached-client-integration",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests/client/integration.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "client", .module = client },
                .{ .name = "runtime_io", .module = runtime_io },
                .{ .name = "capi", .module = client_headers },
            },
        }),
    });

    client_integration.root_module.linkLibrary(client_static);

    for ([_]*std.Build.Module{
        exe.root_module,
        e2e.root_module,
        unit_tests.root_module,
        server,
    }) |module| {
        module.addOptions("build_options", options);
    }

    exe_tls.root_module.addOptions("build_options", tls_options);

    if (!is_windows) {
        exe_tls.root_module.linkSystemLibrary("ssl", .{});
        exe_tls.root_module.linkSystemLibrary("crypto", .{});
    }

    server.addImport("tls_openssl", tls_openssl);
    server.addImport("tls_stream", tls_stream);

    for ([_]*std.Build.Module{
        exe.root_module,
        exe_tls.root_module,
        e2e.root_module,
        unit_tests.root_module,
    }) |module| {
        module.addImport("tls_openssl", tls_openssl);
        module.addImport("tls_stream", tls_stream);
    }

    e2e.root_module.addImport("server", server);

    for ([_]*std.Build.Module{
        exe.root_module,
        exe_tls.root_module,
        e2e.root_module,
        unit_tests.root_module,
    }) |module| {
        module.link_libc = true;
        module.sanitize_thread = sanitize_thread;
    }

    reliability.root_module.sanitize_thread = sanitize_thread;
    for ([_]*std.Build.Module{ runtime_io, fs, sync }) |module| {
        module.sanitize_thread = sanitize_thread;
    }

    if (!is_windows) {
        for ([_]*std.Build.Module{ exe_tls.root_module, e2e.root_module }) |module| {
            module.linkSystemLibrary("ssl", .{});
            module.linkSystemLibrary("crypto", .{});
        }
    }

    if (tls_enabled) {
        if (!is_windows) {
            unit_tests.root_module.linkSystemLibrary("crypto", .{});
            unit_tests.root_module.linkSystemLibrary("ssl", .{});
        }

        b.installArtifact(exe_tls);
    }

    b.installArtifact(exe);
    b.getInstallStep().dependOn(&install_client_static.step);
    b.getInstallStep().dependOn(&install_client_shared.step);
    b.getInstallStep().dependOn(&install_client_header.step);

    const run_cmd = b.addRunArtifact(exe);
    const run_e2e = b.addRunArtifact(e2e);
    for ([_]*std.Build.Step.Run{ run_cmd, run_e2e }) |run| {
        run.step.dependOn(b.getInstallStep());
        run.addPassthruArgs();
    }

    b.step("run", "Run the app").dependOn(&run_cmd.step);

    const benchmark = b.addExecutable(.{
        .name = "benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/benchmark.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_benchmark = b.addRunArtifact(benchmark);
    run_benchmark.addPassthruArgs();
    b.step("benchmark", "Run the benchmark").dependOn(&run_benchmark.step);

    const profile = b.addExecutable(.{
        .name = "profile",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/profile.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });

    const zcached_auth = b.createModule(.{
        .root_source_file = b.path("src/auth.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &runtime_imports,
    });

    const zcached_cli = b.addExecutable(.{
        .name = "zcached-cli",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/zcached-cli.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &runtime_imports,
        }),
    });

    zcached_cli.root_module.addImport("auth", zcached_auth);
    zcached_cli.root_module.addImport("client", client);
    b.installArtifact(zcached_cli);

    const cli_tests = b.addTest(.{
        .name = "zcached-cli-tests",
        .root_module = zcached_cli.root_module,
    });

    const run_profile = b.addRunArtifact(profile);
    run_profile.addArg("--server");
    run_profile.addArtifactArg(exe);
    run_profile.addArg("--benchmark");
    run_profile.addArtifactArg(benchmark);
    run_profile.addPassthruArgs();

    b.step(
        "profile",
        "Benchmark an isolated server with macOS Time Profiler",
    ).dependOn(&run_profile.step);

    const install_exe = b.addInstallArtifact(exe, .{});
    const install_exe_tls = b.addInstallArtifact(exe_tls, .{});
    const e2e_step = b.step("e2e", "Run e2e tests");
    run_e2e.step.dependOn(&install_exe.step);
    run_e2e.step.dependOn(&install_exe_tls.step);
    e2e_step.dependOn(&run_e2e.step);

    const run_client_e2e = b.addRunArtifact(client_integration);
    run_client_e2e.addArtifactArg(exe);
    run_client_e2e.addArtifactArg(exe_tls);
    run_client_e2e.step.dependOn(b.getInstallStep());
    b.step("e2e-client", "Run Zig and C client integration tests").dependOn(&run_client_e2e.step);

    const run_stress = b.addRunArtifact(reliability);
    run_stress.addArtifactArg(exe);
    run_stress.addArgs(&.{ "--mode", "stress" });
    run_stress.addPassthruArgs();
    run_stress.step.dependOn(&install_exe.step);
    b.step("test-stress", "Run high-concurrency server stress tests").dependOn(&run_stress.step);

    if (sanitize_thread) {
        run_stress.addArgs(&.{ "--stress-clients", "16", "--requests", "100" });
    }

    const run_soak = b.addRunArtifact(reliability);
    run_soak.addArtifactArg(exe);
    run_soak.addArgs(&.{ "--mode", "soak", "--duration-secs", "300" });
    run_soak.addPassthruArgs();
    run_soak.step.dependOn(&install_exe.step);
    b.step("test-soak", "Run long-running server soak tests").dependOn(&run_soak.step);

    const race_step = b.step("test-race", "Run high-concurrency tests with ThreadSanitizer");
    if (sanitize_thread) {
        race_step.dependOn(&run_stress.step);
    } else {
        race_step.dependOn(&b.addFail("test-race requires -Dsanitize-thread=true").step);
    }

    // Preserve terminal test output instead of using the build runner's test protocol.
    const run_unit_tests = std.Build.Step.Run.create(b, "run zcached-tests");
    run_unit_tests.addArtifactArg(unit_tests);
    run_unit_tests.addPassthruArgs();
    run_unit_tests.stdio = .inherit;

    const run_io_tests = std.Build.Step.Run.create(b, "run zcached-io-tests");
    run_io_tests.addArtifactArg(io_tests);
    run_io_tests.addPassthruArgs();
    run_io_tests.stdio = .inherit;
    unit_tests.root_module.addImport("benchmark", benchmark.root_module);
    unit_tests.root_module.addImport("profile", profile.root_module);

    const run_cli_tests = std.Build.Step.Run.create(b, "run zcached-cli-tests");
    run_cli_tests.addArtifactArg(cli_tests);
    run_cli_tests.stdio = .inherit;

    const run_client_tests = std.Build.Step.Run.create(b, "run zcached-client-tests");
    run_client_tests.addArtifactArg(client_tests);
    run_client_tests.stdio = .inherit;

    const run_capi_tests = std.Build.Step.Run.create(b, "run zcached-capi-tests");
    run_capi_tests.addArtifactArg(capi_tests);
    run_capi_tests.stdio = .inherit;

    const run_capi_memory_tests = std.Build.Step.Run.create(b, "run zcached-capi-memory-tests");
    run_capi_memory_tests.addArtifactArg(capi_memory_tests);
    run_capi_memory_tests.stdio = .inherit;

    const client_test_step = b.step("test-client", "Run Zig and C client API tests");
    client_test_step.dependOn(&run_client_tests.step);
    client_test_step.dependOn(&run_capi_tests.step);
    client_test_step.dependOn(&run_capi_memory_tests.step);

    const test_step = b.step(
        "test",
        "Run server, client, CLI, native I/O, benchmark, and profiler tests",
    );

    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_cli_tests.step);
    test_step.dependOn(&run_client_tests.step);
    test_step.dependOn(&run_capi_tests.step);
    test_step.dependOn(&run_capi_memory_tests.step);
    b.step("test-io", "Run native I/O backend tests").dependOn(&run_io_tests.step);

    const compile_windows_tests = b.step("test-windows", "Compile Windows server and client tests");
    if (!is_windows) {
        compile_windows_tests.dependOn(&b.addFail("test-windows requires a Windows -Dtarget").step);
    } else {
        compile_windows_tests.dependOn(&unit_tests.step);
        compile_windows_tests.dependOn(&io_tests.step);
        compile_windows_tests.dependOn(&client_tests.step);
        compile_windows_tests.dependOn(&capi_tests.step);
        compile_windows_tests.dependOn(&capi_memory_tests.step);
        compile_windows_tests.dependOn(&cli_tests.step);
        compile_windows_tests.dependOn(&e2e.step);
        compile_windows_tests.dependOn(&client_integration.step);
        compile_windows_tests.dependOn(&reliability.step);
    }
}
