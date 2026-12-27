//! Handler, JSON output, and text report for the `-due` CLI action.

const std = @import("std");
const rec = @import("../recurrence.zig");
const data = @import("../data.zig");
const spec = @import("spec.zig");
const validate = @import("validate.zig");
const format = @import("format.zig");
const query = @import("query.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Diagnostic = rec.Diagnostic;
const Date = rec.Date;
const ParsedArgs = spec.ParsedArgs;

fn writeDueArrayJson(w: *Io.Writer, key: []const u8, items: []const rec.DueItem, trailing_comma: bool) !void {
    if (items.len == 0) {
        try w.print("  \"{s}\": []{s}\n", .{ key, if (trailing_comma) "," else "" });
        return;
    }
    var num_buf: [64]u8 = undefined;
    try w.print("  \"{s}\": [\n", .{key});
    for (items, 0..) |item, idx| {
        const date_buf = rec.formatIsoDate(item.date);
        try w.writeAll("    {\n");
        try w.writeAll("      \"id\": ");
        try format.writeJsonStr(w, item.id);
        try w.writeAll(",\n");
        try w.writeAll("      \"name\": ");
        try format.writeJsonStr(w, item.name);
        try w.writeAll(",\n");
        try w.print("      \"price\": {s},\n", .{rec.formatJsonNumber(&num_buf, item.price)});
        try w.print("      \"date\": \"{s}\",\n", .{date_buf[0..]});
        try w.writeAll("      \"account\": ");
        if (item.account) |acct| {
            try format.writeJsonStr(w, acct);
        } else {
            try w.writeAll("null");
        }
        try w.writeAll("\n");
        try w.writeAll(if (idx + 1 < items.len) "    },\n" else "    }\n");
    }
    try w.print("  ]{s}\n", .{if (trailing_comma) "," else ""});
}

fn writeDueJson(w: *Io.Writer, report: *const rec.DueReport) !void {
    try w.writeAll("{\n");
    try writeDueArrayJson(w, "today", report.today, true);
    try writeDueArrayJson(w, "tomorrow", report.tomorrow_items, false);
    try w.writeAll("}\n");
}

fn writeDueSection(
    tmp: Allocator,
    w: *Io.Writer,
    label: []const u8,
    date_str: []const u8,
    items: []const rec.DueItem,
    currency: []const u8,
) !void {
    if (items.len == 0) {
        try w.print("{s} ({s}): none\n", .{ label, date_str });
        return;
    }
    try w.print("{s} ({s}) ({d}):\n", .{ label, date_str, items.len });

    const prices = try tmp.alloc([]u8, items.len);
    var name_w: usize = 0;
    var price_w: usize = 0;
    var acct_w: usize = 0;

    for (items, 0..) |item, i| {
        const p = try rec.formatCurrency(tmp, item.price, currency);
        prices[i] = p;
        const a = item.account orelse "No account";
        name_w = @max(name_w, format.displayWidth(item.name));
        price_w = @max(price_w, format.displayWidth(p));
        acct_w = @max(acct_w, format.displayWidth(a));
    }

    for (items, 0..) |item, i| {
        const acct_str = item.account orelse "No account";
        try w.writeAll("  ");
        try format.writePadRight(w, item.name, name_w);
        try w.writeAll("  ");
        try format.writePadLeft(w, prices[i], price_w);
        try w.writeAll("  ");
        try format.writePadRight(w, acct_str, acct_w);
        try w.print("  [{s}]\n", .{item.id});
    }
}

fn writeDueText(tmp: Allocator, w: *Io.Writer, report: *const rec.DueReport) !void {
    const scope = report.account orelse "All accounts";
    const date_buf = rec.formatIsoDate(report.date);
    const tmr_buf = rec.formatIsoDate(report.tomorrow);
    try w.print("Due check for {s} ({s})\n\n", .{ date_buf[0..], scope });
    try writeDueSection(tmp, w, "Today", date_buf[0..], report.today, report.currency);
    try writeDueSection(tmp, w, "Tomorrow", tmr_buf[0..], report.tomorrow_items, report.currency);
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

    var cfg = try data.loadConfig(tmp, io, data_path, diag);
    defer cfg.deinit(tmp);
    const subs = try data.loadSubscriptions(tmp, io, data_path, diag);
    const resolved_account = try query.resolveAccountFilter(tmp, tmp, subs, parsed.get(.account), diag);

    const target_date = explicit_date orelse try query.resolveTodayFromConfig(tmp, io, &cfg, env_map, now_sec, stderr);
    const default_currency = cfg.currency orelse query.default_currency_fallback;

    var report = try rec.buildDueReport(tmp, subs, target_date, resolved_account, default_currency);
    defer report.deinit(tmp);

    if (parsed.json) {
        try writeDueJson(stdout, &report);
    } else {
        try writeDueText(tmp, stdout, &report);
    }
}
