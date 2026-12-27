//! SubWatch v2 entrypoint.

const std = @import("std");
const cli = @import("cli.zig");

pub fn main(init: std.process.Init) u8 {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;

    var stderr_buf: [1024]u8 = undefined;
    var stderr_fw: std.Io.File.Writer = .init(.stderr(), io, &stderr_buf);
    const stderr = &stderr_fw.interface;

    const raw_args = init.minimal.args.toSlice(arena) catch |err| {
        stderr.print("Error: Failed to read arguments: {s}\n", .{@errorName(err)}) catch {};
        stderr.flush() catch {};
        return 1;
    };

    const arg_tail = if (raw_args.len > 1) raw_args[1..] else raw_args[0..0];
    const args = arena.alloc([]const u8, arg_tail.len) catch |err| {
        stderr.print("Error: Failed to allocate argument slice: {s}\n", .{@errorName(err)}) catch {};
        stderr.flush() catch {};
        return 1;
    };
    for (arg_tail, 0..) |arg, i| {
        args[i] = arg;
    }

    var stdout_buf: [4096]u8 = undefined;
    var stdout_fw: std.Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const stdout = &stdout_fw.interface;

    return cli.run(gpa, io, args, init.environ_map, stdout, stderr);
}

test {
    _ = @import("recurrence.zig");
    _ = @import("icon.zig");
    _ = @import("data.zig");
    _ = @import("render.zig");
    _ = @import("cli.zig");
}
