//! Handler for the `-rm` CLI action.

const std = @import("std");
const rec = @import("../recurrence.zig");
const data = @import("../data.zig");
const icon = @import("../icon.zig");
const spec = @import("spec.zig");
const validate = @import("validate.zig");
const format = @import("format.zig");
const store = @import("store.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Diagnostic = rec.Diagnostic;
const Subscription = rec.Subscription;
const ParsedArgs = spec.ParsedArgs;

fn writeRmOutput(
    w: *Io.Writer,
    json: bool,
    removed: Subscription,
    removed_icon: ?[]const u8,
    icon_deleted: bool,
    icon_kept_shared: bool,
) !void {
    if (json) {
        try w.writeAll("{\n  \"action\": \"rm\",\n  \"removed\": ");
        try format.writeJsonSubscription(w, removed, "  ");
        try w.print(
            ",\n  \"iconDeleted\": {s},\n  \"iconKeptShared\": {s}\n}}\n",
            .{ if (icon_deleted) "true" else "false", if (icon_kept_shared) "true" else "false" },
        );
    } else if (icon_deleted) {
        try w.print("Removed {s} ({s}) (deleted {s})\n", .{ removed.id, removed.name, removed_icon.? });
    } else if (icon_kept_shared) {
        try w.print("Removed {s} ({s}) (kept shared {s})\n", .{ removed.id, removed.name, removed_icon.? });
    } else {
        try w.print("Removed {s} ({s})\n", .{ removed.id, removed.name });
    }
}

fn removeRowAndIcon(
    tmp: Allocator,
    io: Io,
    data_path: []const u8,
    icons_dir: []const u8,
    rows: []const Subscription,
    idx: usize,
    diag: *Diagnostic,
) !struct { removed_icon: ?[]const u8, deleted: bool, kept_shared: bool } {
    const removed = rows[idx];
    const next_rows = try tmp.alloc(Subscription, rows.len - 1);
    @memcpy(next_rows[0..idx], rows[0..idx]);
    @memcpy(next_rows[idx..], rows[idx + 1 ..]);

    const removed_icon: ?[]const u8 = if (removed.icon) |ic| (if (ic.len > 0) ic else null) else null;
    const kept_shared = if (removed_icon) |ic| store.isIconPathReferenced(next_rows, ic) else false;

    try data.saveSubscriptions(tmp, io, data_path, next_rows, diag);
    var deleted = false;
    if (removed_icon) |ic| {
        if (!kept_shared) deleted = icon.removeIconFile(io, icons_dir, ic);
    }
    return .{ .removed_icon = removed_icon, .deleted = deleted, .kept_shared = kept_shared };
}

pub fn handle(
    tmp: Allocator,
    io: Io,
    parsed: *const ParsedArgs,
    env_map: *const std.process.Environ.Map,
    stdout: *Io.Writer,
    diag: *Diagnostic,
) !void {
    const raw_id = parsed.get(.id) orelse {
        diag.set(tmp, "Missing required flag for -rm: -id.", .{});
        return error.CliError;
    };
    const id = try validate.parseIdFlag(tmp, raw_id, diag);
    const data_path = try data.resolveDataPath(tmp, io, parsed.get(.data), env_map, diag);
    const icons_dir = try data.iconsDir(tmp, data_path);

    var lock = try data.Lock.acquire(tmp, io, data_path, data.default_lock_timeout_ms, data.default_corrupt_stale_ms, diag);
    defer lock.release(io, tmp);

    const rows = try data.loadSubscriptions(tmp, io, data_path, diag);
    const idx = store.findExactIdIndex(rows, id) orelse {
        diag.set(tmp, "Subscription not found: {s}", .{id});
        return error.CliError;
    };
    const outcome = try removeRowAndIcon(tmp, io, data_path, icons_dir, rows, idx, diag);
    try writeRmOutput(stdout, parsed.json, rows[idx], outcome.removed_icon, outcome.deleted, outcome.kept_shared);
}
