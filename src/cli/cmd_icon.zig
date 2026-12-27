//! Handler for the `-icon` CLI action (unlocked lookup, locked update/rollback).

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
const ParsedArgs = spec.ParsedArgs;

const default_icon_timeout_ms: u64 = 7_000;

const IconTarget = struct {
    id: []const u8,
    explicit_name: ?[]const u8,
    domain: ?[]const u8,
};

const IconCommit = struct {
    saved_rel: []const u8,
    out_color: ?[]const u8,
};

fn parseIconArgs(tmp: Allocator, parsed: *const ParsedArgs, diag: *Diagnostic) !IconTarget {
    const raw_id = parsed.get(.id) orelse {
        diag.set(tmp, "Missing required flag for -icon: -id.", .{});
        return error.CliError;
    };
    return .{
        .id = try validate.parseIdFlag(tmp, raw_id, diag),
        .explicit_name = if (parsed.get(.name)) |v| try validate.parseNameFlag(tmp, v, diag) else null,
        .domain = validate.optionalTrimmed(parsed.get(.domain)),
    };
}

fn saveAndCleanupIcon(
    tmp: Allocator,
    io: Io,
    data_path: []const u8,
    icons_dir: []const u8,
    id: []const u8,
    rows: []rec.Subscription,
    idx: usize,
    fetched: *const icon.FetchResult,
    diag: *Diagnostic,
) !IconCommit {
    const expected_rel = try std.fmt.allocPrint(tmp, "icons/{s}.{s}", .{ id, fetched.ext });
    const existed_before = store.isIconPathReferenced(rows, expected_rel);
    const saved_rel = icon.saveIconFile(tmp, io, icons_dir, id, fetched.ext, fetched.data) catch |err| {
        diag.set(tmp, "Failed to save icon for \"{s}\": {s}", .{ id, @errorName(err) });
        return error.CliError;
    };

    var updated = rows[idx];
    updated.icon = saved_rel;
    const fetched_color: ?[]const u8 = if (fetched.color) |fc| try tmp.dupe(u8, fc[0..]) else null;
    if (fetched_color) |fc| updated.color = fc;
    rows[idx] = updated;

    data.saveSubscriptions(tmp, io, data_path, rows, diag) catch |err| {
        if (!existed_before) _ = icon.removeIconFile(io, icons_dir, saved_rel);
        return err;
    };
    const referenced = try store.collectReferencedIcons(tmp, rows);
    icon.cleanupSiblingIcons(tmp, io, icons_dir, id, saved_rel, referenced);

    const out_color: ?[]const u8 = blk: {
        if (updated.color) |c| {
            if (c.len > 0) break :blk c;
        }
        break :blk fetched_color;
    };
    return .{ .saved_rel = saved_rel, .out_color = out_color };
}

fn commitIconUpdate(
    tmp: Allocator,
    io: Io,
    data_path: []const u8,
    icons_dir: []const u8,
    id: []const u8,
    fetched: *const icon.FetchResult,
    diag: *Diagnostic,
) !IconCommit {
    var lock = try data.Lock.acquire(tmp, io, data_path, data.default_lock_timeout_ms, data.default_corrupt_stale_ms, diag);
    defer lock.release(io, tmp);

    const rows = try data.loadSubscriptions(tmp, io, data_path, diag);
    const idx = store.findExactIdIndex(rows, id) orelse {
        diag.set(tmp, "Subscription not found: {s}", .{id});
        return error.CliError;
    };
    return saveAndCleanupIcon(tmp, io, data_path, icons_dir, id, rows, idx, fetched, diag);
}

fn writeIconOutput(
    w: *Io.Writer,
    json: bool,
    id: []const u8,
    lookup_name: []const u8,
    source: []const u8,
    commit: IconCommit,
) !void {
    if (json) {
        try w.writeAll("{\n  \"id\": ");
        try format.writeJsonStr(w, id);
        try w.writeAll(",\n  \"name\": ");
        try format.writeJsonStr(w, lookup_name);
        try w.writeAll(",\n  \"source\": ");
        try format.writeJsonStr(w, source);
        try w.writeAll(",\n  \"icon\": ");
        try format.writeJsonStr(w, commit.saved_rel);
        try w.writeAll(",\n  \"color\": ");
        if (commit.out_color) |c| {
            try format.writeJsonStr(w, c);
        } else {
            try w.writeAll("null");
        }
        try w.writeAll(",\n  \"updatedData\": true\n}\n");
    } else {
        try w.print("Icon for {s}: {s} (source: {s})\n", .{ id, commit.saved_rel, source });
    }
}

pub fn handle(
    fetch_gpa: Allocator,
    tmp: Allocator,
    io: Io,
    parsed: *const ParsedArgs,
    env_map: *const std.process.Environ.Map,
    stdout: *Io.Writer,
    diag: *Diagnostic,
) !void {
    const target = try parseIconArgs(tmp, parsed, diag);
    const data_path = try data.resolveDataPath(tmp, io, parsed.get(.data), env_map, diag);
    const icons_dir = try data.iconsDir(tmp, data_path);

    const pre_rows = try data.loadSubscriptions(tmp, io, data_path, diag);
    const pre_idx = store.findExactIdIndex(pre_rows, target.id) orelse {
        diag.set(tmp, "Subscription not found: {s}", .{target.id});
        return error.CliError;
    };
    const lookup_name = target.explicit_name orelse pre_rows[pre_idx].name;

    var fetched = icon.fetchIcon(fetch_gpa, io, env_map, target.id, lookup_name, target.domain, null, default_icon_timeout_ms) catch |err| {
        if (err == error.CurlNotFound) {
            diag.set(tmp, "curl not found in PATH; install curl to fetch icons, or put an image in icons/ next to subscriptions.json and pass -set -id {s} -icon icons/<file>", .{target.id});
        } else {
            diag.set(tmp, "Failed to fetch icon for \"{s}\": {s}", .{ target.id, @errorName(err) });
        }
        return error.CliError;
    };
    defer fetched.deinit(fetch_gpa);

    const commit = try commitIconUpdate(tmp, io, data_path, icons_dir, target.id, &fetched, diag);
    try writeIconOutput(stdout, parsed.json, target.id, lookup_name, fetched.source.toString(), commit);
}
