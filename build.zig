const std = @import("std");
const builtin = @import("builtin");

pub const HostApi = enum {
    alsa,
    asihpi,
    asio,
    coreaudio,
    dsound,
    jack,
    oss,
    pulseaudio,
    wasapi,
    wdmks,
    wmme,

    pub const defaults = struct {
        pub const macos: []const HostApi = &.{.coreaudio};
        pub const linux: []const HostApi = &.{ .alsa, .pulseaudio };
        pub const windows: []const HostApi = &.{.wasapi};
    };
};

fn unsupportedOs(os: std.Target.Os.Tag) noreturn {
    std.log.err("unsupported OS: {s}", .{@tagName(os)});
    std.process.exit(1);
}

fn unsupportedHostApi(os: std.Target.Os.Tag, api: HostApi) noreturn {
    std.log.err("host API {s} is unsupported on {s}", .{ @tagName(api), @tagName(os) });
    std.process.exit(1);
}

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const shared = b.option(bool, "shared", "Create shared library instead of static") orelse false;
    const maybe_host_api_opts = b.option([]const HostApi, "host-api", "Enable specific host audio APIs");
    const maybe_macos_sdk = b.option([]const u8, "macos-sdk", "Path to macOS SDK");

    // Build the main library
    const lib = try setupLib(b, target, optimize, shared, maybe_host_api_opts, maybe_macos_sdk);
    b.installArtifact(lib);

    // Setup Zig modules
    const pa = b.dependency("portaudio", .{});
    const portaudio_translate_c = b.addTranslateC(.{
        .optimize = optimize,
        .target = target,
        .root_source_file = pa.path("include/portaudio.h"),
    });
    const portaudio_mod_c = portaudio_translate_c.createModule();
    portaudio_mod_c.linkLibrary(lib);

    const portaudio_mod = b.addModule("portaudio", .{
        .root_source_file = b.path("portaudio.zig"),
        .target = target,
        .optimize = optimize,
    });
    portaudio_mod.addImport("portaudio_c", portaudio_mod_c);

    // Tests
    const root_mod_test = b.addTest(.{
        .root_module = portaudio_mod,
    });
    const root_mod_test_run = b.addRunArtifact(root_mod_test);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&root_mod_test_run.step);

    // --- Cross-Compilation Check Step ---
    const check_step = b.step("cross-compile-check", "Check compilation for multiple platforms");
    const check_targets: []const []const u8 = &.{
        "x86_64-linux-gnu",
        "aarch64-linux-gnu",
        "x86_64-windows-gnu",
        "x86_64-macos",
        "aarch64-macos",
    };

    for (check_targets) |t_str| {
        var query = std.Target.Query.parse(.{ .arch_os_abi = t_str }) catch unreachable;

        // If it's macOS, explicitly set version to 14.5 (matching lib-rtmidi)
        if (query.os_tag == .macos) {
            query.os_version_min = .{ .semver = .{ .major = 14, .minor = 5, .patch = 0 } };
        }

        const t = b.resolveTargetQuery(query);
        const check_lib = try setupLib(b, t, optimize, false, maybe_host_api_opts, maybe_macos_sdk);
        check_step.dependOn(&check_lib.step);
    }
}

fn setupLib(
    b: *std.Build,
    t: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    shared: bool,
    host_api_opts: ?[]const HostApi,
    macos_sdk: ?[]const u8,
) !*std.Build.Step.Compile {
    const pa = b.dependency("portaudio", .{});
    const pa_root = pa.path(".");

    const lib_mod = b.createModule(.{
        .target = t,
        .optimize = optimize,
        .link_libc = true,
    });
    const lib = b.addLibrary(.{
        .name = "portaudio",
        .root_module = lib_mod,
        .linkage = if (shared) .dynamic else .static,
    });

    lib_mod.addIncludePath(pa.path("include"));
    lib_mod.addIncludePath(pa.path("src/common"));
    lib.installHeadersDirectory(pa.path("include"), "", .{});
    lib_mod.addCSourceFiles(.{ .root = pa_root, .files = src_common });

    const host_apis = if (host_api_opts) |opts| opts else switch (t.result.os.tag) {
        .macos => HostApi.defaults.macos,
        .linux => HostApi.defaults.linux,
        .windows => HostApi.defaults.windows,
        else => unsupportedOs(t.result.os.tag),
    };

    var flags = std.ArrayList([]const u8).empty;
    defer flags.deinit(b.allocator);

    const is_cross = t.result.os.tag != builtin.os.tag;

    switch (t.result.os.tag) {
        .macos => {
            if (macos_sdk) |sdk_root| {
                const sdk_path_obj = b.path(sdk_root);
                lib_mod.addFrameworkPath(sdk_path_obj.path(b, "System/Library/Frameworks"));
                lib_mod.addSystemIncludePath(sdk_path_obj.path(b, "usr/include"));
            } else {
                const xcode_frameworks = b.dependency("xcode_frameworks", .{});
                lib_mod.addFrameworkPath(xcode_frameworks.path("Frameworks"));
                lib_mod.addSystemIncludePath(xcode_frameworks.path("include"));
            }

            for (host_apis) |api| {
                switch (api) {
                    .coreaudio => {
                        try flags.append(b.allocator, "-DPA_USE_COREAUDIO=1");
                        lib_mod.addIncludePath(pa.path("src/hostapi/coreaudio"));
                        lib_mod.addCSourceFiles(.{ .root = pa_root, .files = src_hostapi_coreaudio });
                        lib_mod.linkFramework("AudioToolbox", .{});
                        lib_mod.linkFramework("AudioUnit", .{});
                        lib_mod.linkFramework("CoreAudio", .{});
                        lib_mod.linkFramework("CoreServices", .{});
                    },
                    else => unsupportedHostApi(t.result.os.tag, api),
                }
            }
            lib_mod.addIncludePath(pa.path("src/os/unix"));
            lib_mod.addCSourceFiles(.{ .root = pa_root, .files = src_os_unix, .flags = flags.items });
        },
        .linux => {
            var actual_host_apis = std.ArrayList(HostApi).empty;
            defer actual_host_apis.deinit(b.allocator);

            if (is_cross) {
                const arch_name = switch (t.result.cpu.arch) {
                    .x86_64 => "x86_64-linux-gnu",
                    .aarch64 => "aarch64-linux-gnu",
                    else => unreachable,
                };

                // Try to find ALSA in vendor/linux-sdk
                const alsa_root = b.path(b.fmt("vendor/linux-sdk/{s}/alsa", .{arch_name}));
                const has_alsa = if (std.Io.Dir.cwd().openDir(b.graph.io, alsa_root.getPath(b), .{})) |_| true else |_| false;

                if (has_alsa) {
                    lib_mod.addSystemIncludePath(alsa_root.path(b, "usr/include"));
                    lib_mod.addLibraryPath(alsa_root.path(b, b.fmt("usr/lib/{s}", .{arch_name})));
                }

                // Try to find PulseAudio
                const pulse_root = b.path(b.fmt("vendor/linux-sdk/{s}/pulse", .{arch_name}));
                const has_pulse = if (std.Io.Dir.cwd().openDir(b.graph.io, pulse_root.getPath(b), .{})) |_| true else |_| false;
                if (has_pulse) {
                    lib_mod.addSystemIncludePath(pulse_root.path(b, "usr/include"));
                    lib_mod.addLibraryPath(pulse_root.path(b, b.fmt("usr/lib/{s}", .{arch_name})));
                }

                for (host_apis) |api| {
                    if (api == .alsa and !has_alsa) {
                        std.log.warn("ALSA headers not found for {s}, skipping ALSA support", .{arch_name});
                        continue;
                    }
                    if (api == .pulseaudio and !has_pulse) {
                        std.log.warn("PulseAudio headers not found for {s}, skipping Pulse support", .{arch_name});
                        continue;
                    }
                    try actual_host_apis.append(b.allocator, api);
                }
            } else {
                for (host_apis) |api| try actual_host_apis.append(b.allocator, api);
            }

            for (actual_host_apis.items) |api| {
                switch (api) {
                    .alsa => {
                        try flags.append(b.allocator, "-DPA_USE_ALSA=1");
                        lib_mod.addIncludePath(pa.path("src/hostapi/alsa"));
                        lib_mod.addCSourceFiles(.{ .root = pa_root, .files = src_hostapi_alsa });
                        lib_mod.linkSystemLibrary("asound", .{});
                    },
                    .pulseaudio => {
                        try flags.append(b.allocator, "-DPA_USE_PULSEAUDIO=1");
                        lib_mod.addIncludePath(pa.path("src/hostapi/pulseaudio"));
                        lib_mod.addCSourceFiles(.{ .root = pa_root, .files = src_hostapi_pulseaudio });
                        lib_mod.linkSystemLibrary("pulse", .{});
                    },
                    .jack => {
                        try flags.append(b.allocator, "-DPA_USE_JACK=1");
                        lib_mod.addIncludePath(pa.path("src/hostapi/jack"));
                        lib_mod.addCSourceFiles(.{ .root = pa_root, .files = src_hostapi_jack });
                        lib_mod.linkSystemLibrary("jack", .{});
                    },
                    .oss => {
                        try flags.append(b.allocator, "-DPA_USE_OSS=1");
                        lib_mod.addIncludePath(pa.path("src/hostapi/oss"));
                        lib_mod.addCSourceFiles(.{ .root = pa_root, .files = src_hostapi_oss });
                    },
                    else => unsupportedHostApi(t.result.os.tag, api),
                }
            }
            lib_mod.addIncludePath(pa.path("src/os/unix"));
            lib_mod.addCSourceFiles(.{ .root = pa_root, .files = src_os_unix, .flags = flags.items });
        },
        .windows => {
            for (host_apis) |api| {
                switch (api) {
                    .wasapi => {
                        try flags.append(b.allocator, "-DPA_USE_WASAPI=1");
                        lib_mod.addIncludePath(pa.path("src/hostapi/wasapi"));
                        lib_mod.addCSourceFiles(.{ .root = pa_root, .files = src_hostapi_wasapi });
                    },
                    .dsound => {
                        try flags.append(b.allocator, "-DPA_USE_DS=1");
                        lib_mod.addIncludePath(pa.path("src/hostapi/dsound"));
                        lib_mod.addCSourceFiles(.{ .root = pa_root, .files = src_hostapi_dsound });
                    },
                    .wmme => {
                        try flags.append(b.allocator, "-DPA_USE_WMME=1");
                        lib_mod.addIncludePath(pa.path("src/hostapi/wmme"));
                        lib_mod.addCSourceFiles(.{ .root = pa_root, .files = src_hostapi_wmme });
                    },
                    else => unsupportedHostApi(t.result.os.tag, api),
                }
            }
            lib_mod.addIncludePath(pa.path("src/os/win"));
            lib_mod.addCSourceFiles(.{ .root = pa_root, .files = src_os_win, .flags = flags.items });
            lib_mod.linkSystemLibrary("winmm", .{});
            lib_mod.linkSystemLibrary("ole32", .{});
        },
        else => unsupportedOs(t.result.os.tag),
    }

    return lib;
}

const src_common = &.{
    "src/common/pa_allocation.c",
    "src/common/pa_converters.c",
    "src/common/pa_cpuload.c",
    "src/common/pa_debugprint.c",
    "src/common/pa_dither.c",
    "src/common/pa_front.c",
    "src/common/pa_process.c",
    "src/common/pa_ringbuffer.c",
    "src/common/pa_stream.c",
    "src/common/pa_trace.c",
};

const src_os_unix = &.{
    "src/os/unix/pa_pthread_util.c",
    "src/os/unix/pa_unix_hostapis.c",
    "src/os/unix/pa_unix_util.c",
};

const src_os_win = &.{
    "src/os/win/pa_win_coinitialize.c",
    "src/os/win/pa_win_hostapis.c",
    "src/os/win/pa_win_util.c",
    "src/os/win/pa_win_version.c",
    "src/os/win/pa_win_waveformat.c",
    "src/os/win/pa_win_wdmks_utils.c",
    "src/os/win/pa_x86_plain_converters.c",
};

const src_hostapi_alsa = &.{
    "src/hostapi/alsa/pa_linux_alsa.c",
};

const src_hostapi_asihpi = &.{
    "src/hostapi/asihpi/pa_linux_asihpi.c",
};

const src_hostapi_coreaudio = &.{
    "src/hostapi/coreaudio/pa_mac_core.c",
    "src/hostapi/coreaudio/pa_mac_core_blocking.c",
    "src/hostapi/coreaudio/pa_mac_core_utilities.c",
};

const src_hostapi_dsound = &.{
    "src/hostapi/dsound/pa_win_ds.c",
    "src/hostapi/dsound/pa_win_ds_dynlink.c",
};

const src_hostapi_jack = &.{
    "src/hostapi/jack/pa_jack.c",
};

const src_hostapi_oss = &.{
    "src/hostapi/oss/pa_unix_oss.c",
};

const src_hostapi_pulseaudio = &.{
    "src/hostapi/pulseaudio/pa_linux_pulseaudio.c",
    "src/hostapi/pulseaudio/pa_linux_pulseaudio_block.c",
    "src/hostapi/pulseaudio/pa_linux_pulseaudio_cb.c",
};

const src_hostapi_wasapi = &.{
    "src/hostapi/wasapi/pa_win_wasapi.c",
};

const src_hostapi_wdmks = &.{
    "src/hostapi/wdmks/pa_win_wdmks.c",
};

const src_hostapi_wmme = &.{
    "src/hostapi/wmme/pa_win_wmme.c",
};
