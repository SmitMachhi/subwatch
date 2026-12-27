//! Shared text column padding and JSON formatting primitives for CLI output.

const std = @import("std");
const rec = @import("../recurrence.zig");

const Io = std.Io;
const Subscription = rec.Subscription;

pub fn displayWidth(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

fn writeSpaces(w: *Io.Writer, count: usize) !void {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        try w.writeByte(' ');
    }
}

pub fn writePadRight(w: *Io.Writer, s: []const u8, width: usize) !void {
    try w.writeAll(s);
    const dw = displayWidth(s);
    if (width > dw) try writeSpaces(w, width - dw);
}

pub fn writePadLeft(w: *Io.Writer, s: []const u8, width: usize) !void {
    const dw = displayWidth(s);
    if (width > dw) try writeSpaces(w, width - dw);
    try w.writeAll(s);
}

pub fn writeJsonStr(w: *Io.Writer, s: []const u8) !void {
    try std.json.Stringify.encodeJsonString(s, .{}, w);
}

fn writeJsonOptionalTail(w: *Io.Writer, sub: Subscription, indent: []const u8) !void {
    if (sub.icon) |ic| {
        try w.print("{s}  \"icon\": ", .{indent});
        try writeJsonStr(w, ic);
        try w.writeAll(if (sub.color != null or sub.account != null) ",\n" else "\n");
    }
    if (sub.color) |col| {
        try w.print("{s}  \"color\": ", .{indent});
        try writeJsonStr(w, col);
        try w.writeAll(if (sub.account != null) ",\n" else "\n");
    }
    if (sub.account) |acct| {
        try w.print("{s}  \"account\": ", .{indent});
        try writeJsonStr(w, acct);
        try w.writeAll("\n");
    }
}

pub fn writeJsonSubscription(w: *Io.Writer, sub: Subscription, indent: []const u8) !void {
    var num_buf: [64]u8 = undefined;
    const price_str = rec.formatJsonNumber(&num_buf, sub.price);
    const has_tail = (sub.icon != null) or (sub.color != null) or (sub.account != null);

    try w.writeAll("{\n");
    try w.print("{s}  \"id\": ", .{indent});
    try writeJsonStr(w, sub.id);
    try w.writeAll(",\n");

    try w.print("{s}  \"name\": ", .{indent});
    try writeJsonStr(w, sub.name);
    try w.writeAll(",\n");

    try w.print("{s}  \"price\": {s},\n", .{ indent, price_str });

    try w.print("{s}  \"currency\": ", .{indent});
    try writeJsonStr(w, sub.currency);
    try w.writeAll(",\n");

    try w.print("{s}  \"cycle\": ", .{indent});
    try writeJsonStr(w, sub.cycle.toString());
    try w.writeAll(",\n");

    if (sub.cycle == .days) {
        if (sub.interval_days) |iv| {
            try w.print("{s}  \"intervalDays\": {d},\n", .{ indent, iv });
        }
    }

    try w.print("{s}  \"nextCharge\": ", .{indent});
    try writeJsonStr(w, sub.next_charge);
    try w.writeAll(if (has_tail) ",\n" else "\n");

    try writeJsonOptionalTail(w, sub, indent);
    try w.print("{s}}}", .{indent});
}
