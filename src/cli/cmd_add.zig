//! Handler for the `-add` CLI action (unlocked icon fetch, locked commit, rollback).

const std = @import("std");
const rec = @import("../recurrence.zig");
const data = @import("../data.zig");
const icon = @import("../icon.zig");
const spec = @import("spec.zig");
const store = @import("store.zig");
const add_input = @import("add_input.zig");
const add_output = @import("add_output.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Diagnostic = rec.Diagnostic;
const Subscription = rec.Subscription;
const ParsedArgs = spec.ParsedArgs;
const AddInput = add_input.AddInput;
const AddResult = add_output.AddResult;

const default_icon_timeout_ms: u64 = 7_000;

const IconSaveState = struct {
    path: []const u8,
    source: []const u8,
    color: []const u8,
    created_file: ?[]const u8 = null,
};

const FetchOutcome = struct {
    result: ?icon.FetchResult = null,
    warning: ?[]const u8 = null,
};

fn fetchIconUnlocked(
    fetch_gpa: Allocator,
    tmp: Allocator,
    io: Io,
    env_map: *const std.process.Environ.Map,
    in: *const AddInput,
    diag: *Diagnostic,
) !FetchOutcome {
    const pre_rows = try data.loadSubscriptions(tmp, io, in.data_path, diag);
    if (store.hasDuplicateIdCI(pre_rows, in.id)) {
        diag.set(tmp, "Subscription id already exists: {s}", .{in.id});
        return error.CliError;
    }
    if (icon.fetchIcon(fetch_gpa, io, env_map, in.id, in.name, in.domain, in.explicit_color, default_icon_timeout_ms)) |res| {
        return .{ .result = res };
    } else |err| {
        const warn = if (err == error.CurlNotFound)
            try std.fmt.allocPrint(
                tmp,
                "curl not found in PATH; added subscription without an icon. Install curl to fetch icons, put an image in icons/ next to subscriptions.json and run -set -id {s} -icon icons/<file>, or pass -icon \"\" on -add to skip.",
                .{in.id},
            )
        else
            try std.fmt.allocPrint(
                tmp,
                "Icon fetch failed ({s}); added subscription without an icon.",
                .{@errorName(err)},
            );
        return .{ .warning = warn };
    }
}

fn saveFetchedIcon(
    tmp: Allocator,
    io: Io,
    in: *const AddInput,
    rows: []const Subscription,
    fetched: *const icon.FetchResult,
    state: *IconSaveState,
    warnings: *std.ArrayList([]const u8),
) !void {
    const expected_rel = try std.fmt.allocPrint(tmp, "icons/{s}.{s}", .{ in.id, fetched.ext });
    const existed_before = store.isIconPathReferenced(rows, expected_rel);
    if (icon.saveIconFile(tmp, io, in.icons_dir, in.id, fetched.ext, fetched.data)) |saved_rel| {
        state.path = saved_rel;
        state.source = fetched.source.toString();
        if (!existed_before) state.created_file = saved_rel;
        if (in.explicit_color == null) {
            if (fetched.color) |fc| state.color = try tmp.dupe(u8, fc[0..]);
        }
    } else |err| {
        state.path = "";
        state.source = "none";
        const w = try std.fmt.allocPrint(tmp, "Icon fetch failed ({s}); added subscription without an icon.", .{@errorName(err)});
        try warnings.append(tmp, w);
    }
}

fn persistNewRow(
    tmp: Allocator,
    io: Io,
    in: *const AddInput,
    rows: []const Subscription,
    added: Subscription,
    ic_state: IconSaveState,
    diag: *Diagnostic,
) !void {
    const next_rows = try tmp.alloc(Subscription, rows.len + 1);
    @memcpy(next_rows[0..rows.len], rows);
    next_rows[rows.len] = added;
    data.saveSubscriptions(tmp, io, in.data_path, next_rows, diag) catch |err| {
        if (ic_state.created_file) |rel| _ = icon.removeIconFile(io, in.icons_dir, rel);
        return err;
    };
    if (in.explicit_icon == null and !std.mem.eql(u8, ic_state.source, "none") and ic_state.path.len > 0) {
        const referenced = try store.collectReferencedIcons(tmp, next_rows);
        icon.cleanupSiblingIcons(tmp, io, in.icons_dir, in.id, ic_state.path, referenced);
    }
}

fn commitAdd(
    tmp: Allocator,
    io: Io,
    in: *const AddInput,
    fetched_opt: ?*const icon.FetchResult,
    fetch_warning: ?[]const u8,
    diag: *Diagnostic,
) !AddResult {
    var lock = try data.Lock.acquire(tmp, io, in.data_path, data.default_lock_timeout_ms, data.default_corrupt_stale_ms, diag);
    defer lock.release(io, tmp);

    const rows = try data.loadSubscriptions(tmp, io, in.data_path, diag);
    if (store.hasDuplicateIdCI(rows, in.id)) {
        diag.set(tmp, "Subscription id already exists: {s}", .{in.id});
        return error.CliError;
    }

    var warnings: std.ArrayList([]const u8) = .empty;
    if (try store.newAccountWarning(tmp, rows, in.account)) |w| try warnings.append(tmp, w);
    if (fetch_warning) |w| try warnings.append(tmp, w);

    var ic_state: IconSaveState = .{
        .path = in.explicit_icon orelse "",
        .source = if (in.explicit_icon != null) "explicit" else "none",
        .color = in.explicit_color orelse icon.fallbackColorForName(in.name),
    };
    if (in.explicit_icon == null) {
        if (fetched_opt) |f| try saveFetchedIcon(tmp, io, in, rows, f, &ic_state, &warnings);
    }

    const added: Subscription = .{
        .id = in.id, .name = in.name, .price = in.price, .currency = in.currency,
        .cycle = in.cycle, .interval_days = in.interval_days, .next_charge = in.next_charge,
        .icon = ic_state.path, .color = ic_state.color, .account = in.account,
    };
    try persistNewRow(tmp, io, in, rows, added, ic_state, diag);
    return .{ .added = added, .icon_path = ic_state.path, .icon_source = ic_state.source, .warnings = warnings.items };
}

pub fn handle(
    fetch_gpa: Allocator,
    tmp: Allocator,
    io: Io,
    parsed: *const ParsedArgs,
    env_map: *const std.process.Environ.Map,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    diag: *Diagnostic,
) !void {
    const in = try add_input.parse(tmp, io, parsed, env_map, diag);
    var fetched: FetchOutcome = .{};
    if (in.explicit_icon == null) fetched = try fetchIconUnlocked(fetch_gpa, tmp, io, env_map, &in, diag);
    defer if (fetched.result) |*f| f.deinit(fetch_gpa);

    const fetched_ptr: ?*const icon.FetchResult = if (fetched.result) |*f| f else null;
    const res = try commitAdd(tmp, io, &in, fetched_ptr, fetched.warning, diag);
    for (res.warnings) |w| stderr.print("Warning: {s}\n", .{w}) catch {};

    if (parsed.json) {
        try add_output.writeJson(stdout, &res);
    } else {
        try add_output.writeText(tmp, stdout, in.account, &res);
    }
}
