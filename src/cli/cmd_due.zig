//! Handler, JSON output, and text report for the `-due` CLI action.

const std = @import("std");
const rec = @import("../recurrence.zig");
const data = @import("../data.zig");
const spec = @import("spec.zig");
const validate = @import("validate.zig");
const remind = @import("remind.zig");
const format = @import("format.zig");
const query = @import("query.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Diagnostic = rec.Diagnostic;
const Date = rec.Date;
const ParsedArgs = spec.ParsedArgs;

fn writeRemindJson(w: *Io.Writer, remind_days: []const u16) !void {
    try w.writeByte('[');
    for (remind_days, 0..) |d, i| {
        if (i > 0) try w.writeAll(", ");
        try w.print("{d}", .{d});
    }
    try w.writeByte(']');
}

fn writeAlertJson(w: *Io.Writer, item: rec.DueItem, trailing_comma: bool) !void {
    var num_buf: [64]u8 = undefined;
    const date_buf = rec.formatIsoDate(item.date);
    try w.writeAll("    {\n");
    try w.writeAll("      \"id\": ");
    try format.writeJsonStr(w, item.id);
    try w.writeAll(",\n");
    try w.writeAll("      \"name\": ");
    try format.writeJsonStr(w, item.name);
    try w.writeAll(",\n");
    try w.print("      \"price\": {s},\n", .{rec.formatJsonNumber(&num_buf, item.price)});
    try w.writeAll("      \"currency\": ");
    try format.writeJsonStr(w, item.currency);
    try w.writeAll(",\n");
    try w.print("      \"date\": \"{s}\",\n", .{date_buf[0..]});
    try w.print("      \"daysUntil\": {d},\n", .{item.days_until});
    try w.writeAll("      \"account\": ");
    if (item.account) |acct| {
        try format.writeJsonStr(w, acct);
    } else {
        try w.writeAll("null");
    }
    try w.writeAll("\n");
    try w.writeAll(if (trailing_comma) "    },\n" else "    }\n");
}

fn writeDueJson(w: *Io.Writer, report: *const rec.DueReport) !void {
    const date_buf = rec.formatIsoDate(report.date);
    try w.writeAll("{\n");
    try w.print("  \"date\": \"{s}\",\n", .{date_buf[0..]});
    try w.writeAll("  \"remind\": ");
    try writeRemindJson(w, report.remind);
    try w.writeAll(",\n");
    if (report.alerts.len == 0) {
        try w.writeAll("  \"alerts\": []\n");
    } else {
        try w.writeAll("  \"alerts\": [\n");
        for (report.alerts, 0..) |item, idx| {
            try writeAlertJson(w, item, idx + 1 < report.alerts.len);
        }
        try w.writeAll("  ]\n");
    }
    try w.writeAll("}\n");
}

fn formatDaysUntil(tmp: Allocator, days_until: u16) ![]const u8 {
    return switch (days_until) {
        0 => "today",
        1 => "tomorrow",
        else => try std.fmt.allocPrint(tmp, "in {d} days", .{days_until}),
    };
}

fn writeCleanText(w: *Io.Writer, s: []const u8) !void {
    for (s) |c| {
        const out = if (c == '\t' or c == '\r' or c == '\n') ' ' else c;
        try w.writeByte(out);
    }
}

fn writeDueText(tmp: Allocator, w: *Io.Writer, report: *const rec.DueReport) !void {
    if (report.alerts.len == 0) return;

    var date_buf: [16]u8 = undefined;
    for (report.alerts) |item| {
        const price = try rec.formatCurrency(tmp, item.price, item.currency);
        const when = try formatDaysUntil(tmp, item.days_until);
        const short_date = rec.formatShortDate(&date_buf, item.date);

        try w.print("{s}\t", .{item.id});
        try writeCleanText(w, item.name);
        try w.print(" charges {s} {s} ({s})", .{ price, when, short_date });
        if (item.account) |acct| {
            try w.writeAll(" on ");
            try writeCleanText(w, acct);
        }
        try w.writeByte('\n');
    }
}

pub fn handle(
    tmp: Allocator,
    io: Io,
    parsed: *const ParsedArgs,
    env_map: *const std.process.Environ.Map,
    now_sec: i64,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    diag: *Diagnostic,
) !void {
    const data_path = try data.resolveDataPath(tmp, io, parsed.get(.data), env_map, diag);
    const explicit_date: ?Date = if (parsed.get(.date)) |d| try validate.parseDateFlag(tmp, "-date", d, diag) else null;
    const explicit_remind: ?[]u16 = if (parsed.get(.remind)) |r| try remind.parseRemindFlag(tmp, r, diag) else null;

    var cfg = try data.loadConfig(tmp, io, data_path, diag);
    defer cfg.deinit(tmp);
    const subs = try data.loadSubscriptions(tmp, io, data_path, diag);
    const resolved_account = try query.resolveAccountFilter(tmp, tmp, subs, parsed.get(.account), diag);

    const target_date = explicit_date orelse try query.resolveTodayFromConfig(tmp, io, &cfg, env_map, now_sec, stderr);
    const remind_days: []const u16 = if (explicit_remind) |r|
        r
    else if (cfg.remind) |r|
        r
    else
        &rec.default_remind_days;

    var report = try rec.buildDueReport(tmp, subs, target_date, resolved_account, remind_days);
    defer report.deinit(tmp);

    if (parsed.json) {
        try writeDueJson(stdout, &report);
    } else {
        try writeDueText(tmp, stdout, &report);
    }
}
