//! Handler for the `-set` CLI action.

const std = @import("std");
const rec = @import("../recurrence.zig");
const data = @import("../data.zig");
const spec = @import("spec.zig");
const validate = @import("validate.zig");
const format = @import("format.zig");
const store = @import("store.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Diagnostic = rec.Diagnostic;
const Subscription = rec.Subscription;
const Cycle = rec.Cycle;
const Flag = spec.Flag;
const ParsedArgs = spec.ParsedArgs;

const set_field_flags = [_]Flag{
    .name, .price, .currency, .cycle, .every, .next, .account, .icon, .color,
};

const set_field_names = "-name, -price, -currency, -cycle, -every, -next, -account, -icon, -color";

const SetPatch = struct {
    id: []const u8,
    name: ?[]const u8 = null,
    price: ?f64 = null,
    currency: ?[]const u8 = null,
    cycle: ?Cycle = null,
    every: ?u32 = null,
    next: ?[]const u8 = null,
    account: ?[]const u8 = null,
    icon: ?[]const u8 = null,
    color: ?[]const u8 = null,
};

fn parseSetPatch(tmp: Allocator, parsed: *const ParsedArgs, diag: *Diagnostic) !SetPatch {
    const raw_id = parsed.get(.id) orelse {
        diag.set(tmp, "Missing required flag for -set: -id.", .{});
        return error.CliError;
    };
    const id = try validate.parseIdFlag(tmp, raw_id, diag);

    var any_field = false;
    for (set_field_flags) |f| {
        if (parsed.get(f) != null) {
            any_field = true;
            break;
        }
    }
    if (!any_field) {
        diag.set(tmp, "-set requires at least one field to update ({s}).", .{set_field_names});
        return error.CliError;
    }

    const patch_next: ?[]const u8 = if (parsed.get(.next)) |v| blk: {
        const d = try validate.parseDateFlag(tmp, "-next", v, diag);
        const buf = rec.formatIsoDate(d);
        break :blk try tmp.dupe(u8, buf[0..]);
    } else null;

    return .{
        .id = id,
        .name = if (parsed.get(.name)) |v| try validate.parseNameFlag(tmp, v, diag) else null,
        .price = if (parsed.get(.price)) |v| try validate.parsePriceFlag(tmp, v, diag) else null,
        .currency = if (parsed.get(.currency)) |v| try validate.parseCurrencyFlag(tmp, tmp, v, diag) else null,
        .cycle = if (parsed.get(.cycle)) |v| try validate.parseCycleFlag(tmp, v, diag) else null,
        .every = if (parsed.get(.every)) |v| try validate.parseEveryFlag(tmp, v, diag) else null,
        .next = patch_next,
        .account = if (parsed.get(.account)) |v| try validate.parseAccountEmailFlag(tmp, v, diag) else null,
        .icon = if (parsed.get(.icon)) |v| validate.trimAscii(v) else null,
        .color = if (parsed.get(.color)) |v| try validate.parseColorFlag(tmp, v, diag) else null,
    };
}

fn applySetPatch(tmp: Allocator, base: Subscription, patch: *const SetPatch, diag: *Diagnostic) !Subscription {
    var updated = base;
    const target_cycle = patch.cycle orelse updated.cycle;
    if (patch.every != null and target_cycle != .days) {
        diag.set(tmp, "Flag -every is only valid when -cycle is \"days\".", .{});
        return error.CliError;
    }

    if (patch.name) |v| updated.name = v;
    if (patch.price) |v| updated.price = v;
    if (patch.currency) |v| updated.currency = v;
    updated.cycle = target_cycle;
    if (target_cycle == .days) {
        updated.interval_days = patch.every orelse updated.interval_days;
    } else {
        updated.interval_days = null;
    }
    if (patch.next) |v| updated.next_charge = v;
    if (patch.account) |v| updated.account = v;
    if (patch.icon) |v| updated.icon = v;
    if (patch.color) |v| updated.color = v;
    return updated;
}

fn writeSetOutput(
    tmp: Allocator,
    w: *Io.Writer,
    json: bool,
    updated: Subscription,
    acct_warn: ?[]const u8,
) !void {
    if (json) {
        try w.writeAll("{\n  \"action\": \"set\",\n  \"subscription\": ");
        try format.writeJsonSubscription(w, updated, "  ");
        if (acct_warn) |warn| {
            try w.writeAll(",\n  \"warning\": ");
            try format.writeJsonStr(w, warn);
        }
        try w.writeAll("\n}\n");
    } else {
        var cycle_buf: [64]u8 = undefined;
        const cycle_text = rec.formatCycleLabel(&cycle_buf, updated.cycle, updated.interval_days);
        const price_str = try rec.formatCurrency(tmp, updated.price, updated.currency);
        try w.print(
            "Updated {s} ({s}) \u{2014} {s} {s}, next {s}\n",
            .{ updated.id, updated.name, price_str, cycle_text, updated.next_charge },
        );
    }
}

pub fn handle(
    tmp: Allocator,
    io: Io,
    parsed: *const ParsedArgs,
    env_map: *const std.process.Environ.Map,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    diag: *Diagnostic,
) !void {
    const patch = try parseSetPatch(tmp, parsed, diag);
    const data_path = try data.resolveDataPath(tmp, io, parsed.get(.data), env_map, diag);

    var lock = try data.Lock.acquire(
        tmp,
        io,
        data_path,
        data.default_lock_timeout_ms,
        data.default_corrupt_stale_ms,
        diag,
    );
    defer lock.release(io, tmp);

    const rows = try data.loadSubscriptions(tmp, io, data_path, diag);
    const idx = store.findExactIdIndex(rows, patch.id) orelse {
        diag.set(tmp, "Subscription not found: {s}", .{patch.id});
        return error.CliError;
    };

    const acct_warn: ?[]const u8 = if (patch.account) |pa| try store.newAccountWarning(tmp, rows, pa) else null;
    const updated = try applySetPatch(tmp, rows[idx], &patch, diag);

    rows[idx] = updated;
    try data.saveSubscriptions(tmp, io, data_path, rows, diag);

    if (acct_warn) |w| stderr.print("Warning: {s}\n", .{w}) catch {};
    try writeSetOutput(tmp, stdout, parsed.json, updated, acct_warn);
}
