const std = @import("std");

const optimize_names = std.StaticStringMap(std.builtin.Optimize).initComptime(.{
    .{ "debug", .debug },
    .{ "Debug", .debug },
    .{ "safe", .safe },
    .{ "ReleaseSafe", .safe },
    .{ "fast", .fast },
    .{ "ReleaseFast", .fast },
    .{ "small", .small },
    .{ "ReleaseSmall", .small },
});

fn parseOptimize(raw: ?[]const u8) std.builtin.Optimize {
    const val = raw orelse return .small;
    return optimize_names.get(val) orelse std.debug.panic(
        "invalid -Doptimize value '{s}'; expected debug|safe|fast|small or Debug|ReleaseSafe|ReleaseFast|ReleaseSmall",
        .{val},
    );
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = parseOptimize(b.option(
        []const u8,
        "optimize",
        "Optimization mode: debug|safe|fast|small or Debug|ReleaseSafe|ReleaseFast|ReleaseSmall (default: ReleaseSmall)",
    ));
    const strip = b.option(
        bool,
        "strip",
        "Strip debug symbols and unwind tables (default: true for non-debug builds)",
    ) orelse (optimize != .debug);

    const exe = b.addExecutable(.{
        .name = "subwatch",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .unwind_tables = if (strip) .none else null,
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run subwatch");
    run_step.dependOn(&run_cmd.step);
}
