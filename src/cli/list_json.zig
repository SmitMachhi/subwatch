//! JSON serializer for the `-list` report.

const std = @import("std");
const rec = @import("../recurrence.zig");
const format = @import("format.zig");

const Io = std.Io;
const writeJsonStr = format.writeJsonStr;

fn writeSubtotalsJson(w: *Io.Writer, subtotals: []const rec.AccountSubtotal) !void {
    if (subtotals.len == 0) {
        try w.writeAll("  \"subtotals\": [],\n");
        return;
    }
    var num_buf: [64]u8 = undefined;
    try w.writeAll("  \"subtotals\": [\n");
    for (subtotals, 0..) |sub, idx| {
        try w.writeAll("    {\n");
        try w.writeAll("      \"account\": ");
        if (sub.account) |acct| {
            try writeJsonStr(w, acct);
        } else {
            try w.writeAll("null");
        }
        try w.writeAll(",\n");
        try w.print("      \"remainingTotal\": {s},\n", .{rec.formatJsonNumber(&num_buf, sub.remaining_total)});
        try w.print("      \"total\": {s}\n", .{rec.formatJsonNumber(&num_buf, sub.total)});
        try w.writeAll(if (idx + 1 < subtotals.len) "    },\n" else "    }\n");
    }
    try w.writeAll("  ],\n");
}

fn writeOccurrenceJson(w: *Io.Writer, occ: rec.Occurrence, is_last: bool) !void {
    var num_buf: [64]u8 = undefined;
    const date_buf = rec.formatIsoDate(occ.date);
    try w.writeAll("    {\n");
    try w.writeAll("      \"id\": ");
    try writeJsonStr(w, occ.id);
    try w.writeAll(",\n");
    try w.writeAll("      \"name\": ");
    try writeJsonStr(w, occ.name);
    try w.writeAll(",\n");
    try w.print("      \"price\": {s},\n", .{rec.formatJsonNumber(&num_buf, occ.price)});
    try w.writeAll("      \"currency\": ");
    try writeJsonStr(w, occ.currency);
    try w.writeAll(",\n");
    try w.writeAll("      \"cycle\": ");
    try writeJsonStr(w, occ.cycle.toString());
    try w.writeAll(",\n");
    try w.print("      \"date\": \"{s}\",\n", .{date_buf[0..]});
    try w.writeAll("      \"account\": ");
    if (occ.account) |acct| {
        try writeJsonStr(w, acct);
    } else {
        try w.writeAll("null");
    }
    if (occ.cycle == .days) {
        if (occ.interval_days) |iv| {
            try w.print(",\n      \"intervalDays\": {d}\n", .{iv});
        } else {
            try w.writeAll("\n");
        }
    } else {
        try w.writeAll("\n");
    }
    try w.writeAll(if (is_last) "    }\n" else "    },\n");
}

fn writeOccurrenceArrayJson(
    w: *Io.Writer,
    key: []const u8,
    items: []const rec.Occurrence,
    trailing_comma: bool,
) !void {
    if (items.len == 0) {
        try w.print("  \"{s}\": []{s}\n", .{ key, if (trailing_comma) "," else "" });
        return;
    }
    try w.print("  \"{s}\": [\n", .{key});
    for (items, 0..) |occ, idx| {
        try writeOccurrenceJson(w, occ, idx + 1 == items.len);
    }
    try w.print("  ]{s}\n", .{if (trailing_comma) "," else ""});
}

pub fn writeListJson(w: *Io.Writer, report: *const rec.ListReport) !void {
    const month_buf = rec.formatYearMonth(report.month);
    const today_buf = rec.formatIsoDate(report.today);
    var num_buf: [64]u8 = undefined;

    try w.writeAll("{\n");
    try w.print("  \"month\": \"{s}\",\n", .{month_buf[0..]});
    try w.print("  \"today\": \"{s}\",\n", .{today_buf[0..]});
    try w.writeAll("  \"account\": ");
    if (report.account) |acct| {
        try writeJsonStr(w, acct);
    } else {
        try w.writeAll("null");
    }
    try w.writeAll(",\n");
    try w.writeAll("  \"currency\": ");
    try writeJsonStr(w, report.currency);
    try w.writeAll(",\n");

    try w.print("  \"remainingTotal\": {s},\n", .{rec.formatJsonNumber(&num_buf, report.remaining_total)});
    try w.print("  \"paidTotal\": {s},\n", .{rec.formatJsonNumber(&num_buf, report.paid_total)});
    try w.print("  \"total\": {s},\n", .{rec.formatJsonNumber(&num_buf, report.total)});

    try writeSubtotalsJson(w, report.subtotals);
    try writeOccurrenceArrayJson(w, "upcoming", report.upcoming, true);
    try writeOccurrenceArrayJson(w, "paid", report.paid, false);
    try w.writeAll("}\n");
}
