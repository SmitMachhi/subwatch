//! Subscription JSON array decoding, ownership cleanup, and serialization.
//!
//! Usage notes:
//! - `decodeSubscriptions` allocates all string fields with `allocator`.
//! - Release returned slices by passing an arena allocator (or freeing each
//!   string field and the slice with the same `allocator`).
//! - `serializeSubscriptions` emits deterministic indentation and field order.

const std = @import("std");
const rec = @import("../recurrence.zig");
const schema = @import("schema.zig");
const parse = @import("parse.zig");

const Io = std.Io;
const Diagnostic = rec.Diagnostic;
const Subscription = rec.Subscription;

fn freeSubscriptionFields(allocator: std.mem.Allocator, sub: Subscription) void {
    allocator.free(sub.id);
    allocator.free(sub.name);
    allocator.free(sub.currency);
    allocator.free(sub.next_charge);
    if (sub.icon) |s| allocator.free(s);
    if (sub.color) |s| allocator.free(s);
    if (sub.account) |s| allocator.free(s);
}

fn freeSubscriptions(allocator: std.mem.Allocator, subs: []Subscription) void {
    for (subs) |sub| {
        freeSubscriptionFields(allocator, sub);
    }
    allocator.free(subs);
}

fn dupeSubscription(allocator: std.mem.Allocator, raw: parse.RawSubscription) !Subscription {
    const id_copy = try allocator.dupe(u8, raw.id);
    errdefer allocator.free(id_copy);
    const name_copy = try allocator.dupe(u8, raw.name);
    errdefer allocator.free(name_copy);
    const cur_copy = try allocator.dupe(u8, raw.currency);
    errdefer allocator.free(cur_copy);
    const next_copy = try allocator.dupe(u8, raw.next_charge);
    errdefer allocator.free(next_copy);
    const icon_copy: ?[]u8 = if (raw.icon) |s| try allocator.dupe(u8, s) else null;
    errdefer if (icon_copy) |s| allocator.free(s);
    const color_copy: ?[]u8 = if (raw.color) |s| try allocator.dupe(u8, s) else null;
    errdefer if (color_copy) |s| allocator.free(s);
    const account_copy: ?[]u8 = if (raw.account) |s| try allocator.dupe(u8, s) else null;
    errdefer if (account_copy) |s| allocator.free(s);

    return .{
        .id = id_copy,
        .name = name_copy,
        .price = raw.price,
        .currency = cur_copy,
        .cycle = raw.cycle,
        .interval_days = raw.interval_days,
        .next_charge = next_copy,
        .icon = icon_copy,
        .color = color_copy,
        .account = account_copy,
    };
}

pub fn decodeSubscriptions(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    data_path: []const u8,
    diag: *Diagnostic,
) ![]Subscription {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch |err| {
        diag.set(allocator, "Invalid JSON in {s}: {s}", .{ data_path, @errorName(err) });
        return error.InvalidJson;
    };
    defer parsed.deinit();

    if (parsed.value != .array) {
        diag.set(allocator, "subscriptions.json must contain a JSON array.", .{});
        return error.InvalidData;
    }

    const items = parsed.value.array.items;
    var list: std.ArrayList(Subscription) = .empty;
    errdefer {
        for (list.items) |sub| freeSubscriptionFields(allocator, sub);
        list.deinit(allocator);
    }
    try list.ensureTotalCapacity(allocator, items.len);

    var label_buf: [256]u8 = undefined;
    for (items, 0..) |item, i| {
        const raw = try parse.parseRawSubscription(allocator, item, i, &label_buf, diag);
        list.appendAssumeCapacity(try dupeSubscription(allocator, raw));
    }

    const owned = try list.toOwnedSlice(allocator);
    errdefer freeSubscriptions(allocator, owned);

    // Enforces case-insensitive duplicate ID rejection and full schema invariants.
    try schema.validateSubscriptions(allocator, owned, diag);
    return owned;
}

fn writeJsonStringField(
    w: *Io.Writer,
    key: []const u8,
    val: []const u8,
    trailing_comma: bool,
) !void {
    try w.print("    \"{s}\": ", .{key});
    try std.json.Stringify.encodeJsonString(val, .{}, w);
    try w.writeAll(if (trailing_comma) ",\n" else "\n");
}

pub fn serializeSubscriptions(allocator: std.mem.Allocator, subs: []const Subscription) ![]u8 {
    if (subs.len == 0) {
        return allocator.dupe(u8, "[]\n");
    }

    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;

    try w.writeAll("[\n");
    var num_buf: [64]u8 = undefined;

    for (subs, 0..) |sub, idx| {
        const has_icon = sub.icon != null;
        const has_color = sub.color != null;
        const has_account = sub.account != null;
        const has_trailing_after_next = has_icon or has_color or has_account;

        try w.writeAll("  {\n");
        try writeJsonStringField(w, "id", sub.id, true);
        try writeJsonStringField(w, "name", sub.name, true);
        const price_str = rec.formatJsonNumber(&num_buf, sub.price);
        try w.print("    \"price\": {s},\n", .{price_str});
        try writeJsonStringField(w, "currency", sub.currency, true);
        try writeJsonStringField(w, "cycle", sub.cycle.toString(), true);
        if (sub.cycle == .days) {
            if (sub.interval_days) |iv| {
                try w.print("    \"intervalDays\": {d},\n", .{iv});
            }
        }
        try writeJsonStringField(w, "nextCharge", sub.next_charge, has_trailing_after_next);
        if (sub.icon) |icon| {
            try writeJsonStringField(w, "icon", icon, has_color or has_account);
        }
        if (sub.color) |color| {
            try writeJsonStringField(w, "color", color, has_account);
        }
        if (sub.account) |acct| {
            try writeJsonStringField(w, "account", acct, false);
        }
        try w.writeAll(if (idx + 1 < subs.len) "  },\n" else "  }\n");
    }
    try w.writeAll("]\n");
    return out.toOwnedSlice();
}
