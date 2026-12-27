//! Handler for the `-init` CLI action.

const std = @import("std");
const rec = @import("../recurrence.zig");
const data = @import("../data.zig");
const spec = @import("spec.zig");
const format = @import("format.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Diagnostic = rec.Diagnostic;
const ParsedArgs = spec.ParsedArgs;

pub fn handle(
    tmp: Allocator,
    io: Io,
    parsed: *const ParsedArgs,
    env_map: *const std.process.Environ.Map,
    stdout: *Io.Writer,
    diag: *Diagnostic,
) !void {
    const data_path = try data.resolveDataPath(tmp, io, parsed.get(.data), env_map, diag);
    const result = try data.initDataFile(tmp, io, data_path, diag);
    const created = (result == .created);

    if (parsed.json) {
        try stdout.writeAll("{\n  \"action\": \"init\",\n  \"path\": ");
        try format.writeJsonStr(stdout, data_path);
        try stdout.print(",\n  \"created\": {s}\n}}\n", .{if (created) "true" else "false"});
    } else if (created) {
        try stdout.print("Created {s}\n", .{data_path});
    } else {
        try stdout.print("Already exists: {s}\n", .{data_path});
    }
}
